import Foundation
import CueATEM

/// Auto tracking for one axis (pan or tilt) of a VISCA camera such as a PTZOptics.
///
/// These cameras offer only fixed speed steps, and the slowest (1.74°/s on a PTZOptics 30X)
/// crosses a third of a tight shot every second. The picture Churchfront Video sees is about
/// half a second old. Steering such a camera by starting it and deciding from the picture when
/// to stop either overshoots, or (predicting ahead) flips between moving and stopped every
/// frame, which is the jitter seen at River Run on 2026-12-20. So an axis works in three modes:
///
/// - **Still**: the camera isn't moving. Once the picture shows where the last move left them
///   (the move's end plus the picture delay), if they're outside the dead zone it nudges.
/// - **Nudging**: one move of a set size: the step that suits the distance, run for exactly as
///   long as that angle takes at its measured speed, then a stop. A little short of the full
///   distance, so it never overshoots; anything left is the next nudge's job.
/// - **Driving**: for someone walking or at the frame's edge. A steady speed
///   that ramps up and down through the steps. Its own smooth speed is kept apart from the step
///   sent, so slowing and turning back pass through a stop instead of rounding back up to the
///   slowest step (which once carried the person out of the shot). It hands back to Still, and
///   a fresh picture, as soon as they're not walking and nearly on the mark, or once the speed
///   it wants is below the slowest step.
struct VISCAAxis {
    enum Mode: String { case still, nudging, driving }
    let tilt: Bool
    var units = VISCAUnits.ptzOptics
    private(set) var mode = Mode.still
    /// Driving's smooth speed, frames a second. Never rounded to a step.
    private(set) var rate = 0.0
    /// The nudge under way: its speed (hundredths of a degree a second) and when it ends.
    private(set) var nudge: (speed: Double, until: Date)?
    /// No new nudge before this: the picture has to show where the last move left them.
    private(set) var quietUntil = Date.distantPast
    /// The speed last asked of the camera, hundredths of a degree a second.
    private(set) var sent = 0.0
    /// When it last stopped and which way it had been going, so it never turns straight back.
    private var stopped: (at: Date, dir: Double)?

    /// A nudge goes this share of the way, so it ends short of the mark rather than past it.
    static let nudgeShare = 0.85
    /// A nudge aims to take about this long: long enough to be smooth, short enough to be quick.
    static let nudgeTime = 0.4
    /// Standing, they can wander this much past the dead zone before a nudge: every start and
    /// stop at the slowest step shows, so a few deliberate moves look calmer than many small
    /// ones. (At River Run on 2026-12-20 a slow drift drew five nudges in three seconds.)
    static let nudgeSlack = 1.35
    /// At least this long between the starts of two nudges, unless they're near the edge.
    static let nudgeEvery = 2.0
    /// Drifting away from the mark, a nudge aims this far past it (a share of the frame), so
    /// the drift brings them back through the middle instead of straight out again.
    static let driftLead = 0.05

    init(tilt: Bool, units: VISCAUnits = .ptzOptics) {
        self.tilt = tilt
        self.units = units
    }

    struct Input {
        var now: Date
        /// How far off the mark they are in the latest picture, a share of the frame (positive:
        /// pan right or tilt up), and the same guessed ahead by the picture delay while moving.
        var error: Double
        var predicted: Double
        /// Whether they're walking, and how fast (frames a second, same sign as error).
        var walking: Bool
        var walkSpeed: Double
        /// Their slow drift, frames a second (same sign as error), however slight.
        var drift = 0.0
        /// 0 to 1: how close they are to the edge of the frame they're heading for.
        var urgency: Double
        /// The dead zone: closer than this to the mark is close enough.
        var dead: Double
        /// The angle of view along this axis, degrees, and how fast the camera really turns
        /// against its table (1 when the table is right).
        var fov: Double
        var gain = 1.0
        /// How long since the last picture, and how old a picture is when it arrives.
        var dt: Double
        var latency: Double
        /// The tracking speed setting, and how hard to pull toward the mark.
        var speed = 1.0
        var correction = 1.2
        /// False stops this axis (tilt turned off).
        var enabled = true
    }

    /// The speed to send now (hundredths of a degree a second; a measured step or 0).
    mutating func next(_ i: Input) -> Double {
        let out = decide(i)
        if sent != 0, out == 0 || out * sent < 0 { stopped = (i.now, sent) }
        sent = out
        return out
    }

    /// The speed once a nudge has run its time (called when it's due to end).
    mutating func endNudge(at now: Date) -> Double {
        guard mode == .nudging, let n = nudge, now >= n.until.addingTimeInterval(-0.005) else { return sent }
        mode = .still
        nudge = nil
        if sent != 0 { stopped = (now, sent) }
        sent = 0
        return 0
    }

    /// Stop now and forget the move under way (tracking stopped, or the person was lost).
    mutating func reset() {
        mode = .still; rate = 0; nudge = nil; sent = 0; stopped = nil
        quietUntil = .distantPast
    }

    private mutating func decide(_ i: Input) -> Double {
        guard i.enabled, i.fov > 0 else { mode = .still; rate = 0; nudge = nil; return 0 }
        // Standing, however far off, one sized nudge is cleaner than a drive: driving from a stop
        // hovers at the slowest step's threshold and flickers on and off.
        let wantsDrive = i.walking || i.urgency > 0.3
        switch mode {
        case .nudging:
            if wantsDrive {
                // They set off, or are slipping out: carry on from the nudge's speed.
                nudge = nil
                mode = .driving
                rate = sent / 100 * i.gain / i.fov
                return drive(i)
            }
            if let n = nudge, i.now < n.until { return n.speed }
            mode = .still
            nudge = nil
            return 0
        case .driving:
            return drive(i)
        case .still:
            if wantsDrive {
                mode = .driving
                rate = 0
                return drive(i)
            }
            // The slack is for standing and slow drift; setting off at a pace, it reacts at once.
            let settingOff = i.drift * i.error > 0 && abs(i.drift) > 0.1
            guard i.now >= quietUntil, abs(i.error) > i.dead * (settingOff ? 1 : Self.nudgeSlack) else { return 0 }
            return startNudge(i)
        }
    }

    private mutating func startNudge(_ i: Input) -> Double {
        // Drifting further off: aim a little past the mark, the way they're going.
        let away = i.drift * i.error > 0 && abs(i.drift) > 0.01
        let degrees = (i.error * Self.nudgeShare + (away ? (i.error < 0 ? -1 : 1) * Self.driftLead : 0)) * i.fov
        let step = units.step(abs(degrees) / Self.nudgeTime / max(0.05, i.gain), tilt: tilt, atLeastSlowest: true)
        guard step.rate > 0 else { return 0 }
        let real = step.rate * i.gain
        let seconds = abs(degrees) / real
        // Under a twentieth of a second is less than the camera can start and stop cleanly.
        guard seconds >= 0.05 else { return 0 }
        let v = (degrees < 0 ? -1 : 1) * step.rate * 100
        // Never straight back the way it just came: wait a moment, unless they're at the edge.
        if let st = stopped, v * st.dir < 0, i.now.timeIntervalSince(st.at) < 0.4 { return 0 }
        mode = .nudging
        nudge = (v, i.now.addingTimeInterval(seconds))
        let settingOff = i.drift * i.error > 0 && abs(i.drift) > 0.1
        quietUntil = i.now.addingTimeInterval(max(settingOff ? 0 : Self.nudgeEvery, seconds + i.latency + 0.15))
        return v
    }

    /// How the OBSBOT Tail 2 follows (measured following a pastor at River Run, 2026-12-20,
    /// position read 145 times a second against where he was in its picture): its speed is
    /// about 1.4 × how far off they are beyond 0.05 of the frame, plus 0.3 of their own
    /// speed. So it lets a walker lead by 0.1 to 0.2 of the frame, never runs ahead of them,
    /// and glides in over several seconds as they come back to the middle, which is why it
    /// never overshoots someone who stops. Near the edge it pulls harder.
    static let followShare = 0.3, pull = 1.4, pullDead = 0.05

    private mutating func drive(_ i: Input) -> Double {
        let kp = Self.pull * min(1.2, i.speed) * (1 + 1.5 * i.urgency)
        let off = i.predicted
        let beyond = abs(off) <= Self.pullDead ? 0 : off - (off < 0 ? -1 : 1) * Self.pullDead
        // Near the edge it also keeps up with them fully, so a brisk walk can't carry them out.
        let follow = Self.followShare + (1 - Self.followShare) * min(1, i.urgency)
        let want = follow * i.walkSpeed + kp * beyond
        rate = AutoTracker.easeRate(from: rate, to: want, dt: i.dt, urgent: i.urgency > 0.3, speed: i.speed)
        // Back to camera units. Around the slowest step there's a gap between starting and
        // stopping, so a speed near it doesn't flicker on and off: from a stop it starts at
        // 0.6 of the slowest step, and once moving it carries on down to 0.35 of it. Slowing
        // down and turning back pass through a stop, never round up to the slowest step.
        let degPerSec = rate * i.fov / max(0.05, i.gain)
        let slowest = (tilt ? units.tiltSpeeds : units.panSpeeds).first ?? 0
        let moving = sent != 0 && sent * degPerSec > 0
        var v = 0.0
        if abs(degPerSec) >= slowest * (moving ? 0.35 : 0.6) {
            let step = units.step(degPerSec, tilt: tilt, atLeastSlowest: true)
            v = (degPerSec < 0 ? -1 : 1) * step.rate * 100
        }
        // Never straight from one way to the other: stop first, and turn back after 0.4 s
        // (at once if they're walking that way, or at the edge of the frame).
        if sent != 0, v * sent < 0 { v = 0 }
        let walkingThatWay = i.walking && i.walkSpeed * v > 0
        if sent == 0, v != 0, let st = stopped, v * st.dir < 0, i.now.timeIntervalSince(st.at) < 0.4,
           i.urgency < 0.5, !walkingThatWay { v = 0 }
        // Gliding in once they've stopped: the OBSBOT slows right down as they come back to
        // the middle. This camera can't go slower than its slowest step, so it keeps that
        // step (the way they are) until they're on the mark, instead of stopping short.
        let onMark = abs(i.predicted) < i.dead * 0.5
        if v == 0, !i.walking, !onMark, sent != 0, sent * i.predicted > 0 {
            v = (sent < 0 ? -1 : 1) * ((tilt ? units.tiltSpeeds : units.panSpeeds).first ?? 0) * 100
        }
        // Done driving: they're not walking and on the mark (or there's nothing to glide in
        // with). Stop, and let a fresh picture decide whether to nudge.
        if !i.walking, i.urgency <= 0.3, onMark || v == 0 {
            mode = .still
            rate = 0
            quietUntil = i.now.addingTimeInterval(i.latency + 0.15)
            return 0
        }
        return v
    }
}
