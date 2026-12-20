import Foundation

/// The decisions for focusing from the picture, kept apart from the camera so they can be
/// tested against a pretend lens with real timing.
///
/// Measured on River Run's PTZOptics 30X (Cam 2, 2026-12-20): at a long zoom the picture went
/// from sharp to badly blurred over about 25 focus units, the slowest focus speed runs about
/// 30 units a second, the camera says where its lens is in under 20 ms even while it moves,
/// and the picture shows the lens about half a second late. So looking at a handful of
/// positions far apart jumps straight over focus. Instead the lens runs continuously and
/// every frame is scored:
///
/// 1. A quick pass (300 to 750 units a second) runs until sharpness has risen and clearly
///    fallen again: it has crossed focus. If it only gets worse, it turns back; at the
///    lens's end, it turns back.
/// 2. It jumps straight back to just past where it saw focus, then crosses it at a slower
///    speed (50 to 130 units a second), and once more the other way. Each crossing sees focus late by the picture's lag, once
///    in each direction, so the middle of the two is the true focus whatever the lag is.
/// 3. The lens goes straight there.
struct FocusScanBrain {
    enum Command: Equatable {
        /// Run the focus: positive far, negative near; magnitude is the speed (1 slowest).
        case drive(Int)
        /// Go straight to a position.
        case go(Int)
        /// Finished: the lens has been sent here.
        case done(Int)
        case failed(String)
    }

    /// With every frame scored (about 30 a second), each speed still gives several frames
    /// across the sharp band.
    var quickRate = 700.0...1600.0
    var slowRate = 150.0...350.0
    /// How late the picture shows the lens (seconds), roughly: frames from before the lens
    /// last turned are skipped by this much. The crossings cancel any error in it.
    var lag = 0.17
    /// Never hunts longer than this: then it lands on the sharpest spot it has seen.
    var giveUpAfter = 12.0

    private enum Phase { case quick, back, jump, slow, finished }
    private var phase = Phase.quick
    private var dir = 1
    private var speedStep = [Phase.quick: 6, .slow: 5]
    private var positions: [(t: Double, p: Int)] = []
    /// Frames of the current pass: when, how sharp, and where the lens was when it was taken.
    private var pass: [(t: Double, s: Double, p: Int)] = []
    private var passStart = 0.0
    private var passStartPos = 0
    private var lastSpeedCheck = 0.0
    private var turnedBack = 0
    private var endTurns = 0
    private var crossings: [Int: Int] = [:]
    /// How fast the lens ran at each crossing, for measuring the picture's real delay.
    private var crossingSpeed: [Int: Double] = [:]
    /// The picture's real delay, measured from the two crossings: each sees focus late by
    /// the same time, in opposite directions, so their gap over the lens speed is twice the
    /// error in `lag`. Nil until both crossings are in.
    private(set) var measuredLag: Double?
    private var slowReach = 400
    private var jumpTarget = 0
    /// The first pass also uses the frames from before the lens set off: they show the
    /// starting point, which is how it knows whether it's heading the wrong way.
    private var firstPass = true
    private var retries = 0
    private var startPos = 0
    private var startTime = 0.0
    /// The sharpest frame of the whole run, for when everything else fails.
    private var bestSeen: (s: Double, p: Int)?
    private var stoppedAt: Double?

    var finished: Bool { phase == .finished }
    /// For the focus log.
    var phaseName: String { "\(phase)" }
    var sharpestSeen: (score: Double, position: Int)? { bestSeen.map { ($0.s, $0.p) } }

    mutating func start(at t: Double, position: Int) -> [Command] {
        startTime = t
        startPos = position
        positions = [(t, position)]
        let go = begin(.quick, dir: 1, at: t, from: position)
        firstPass = true
        return go
    }

    /// A touch-up near where focus already nearly is (after a zoom): slow crossings only.
    /// If focus isn't close after all, it goes on to a full search.
    mutating func startTouchUp(at t: Double, position: Int) -> [Command] {
        startTime = t
        startPos = position
        positions = [(t, position)]
        slowReach = 250
        let go = begin(.slow, dir: 1, at: t, from: position)
        firstPass = true
        return go
    }

    private mutating func begin(_ p: Phase, dir: Int, at t: Double, from pos: Int) -> [Command] {
        firstPass = false
        stoppedAt = nil
        phase = p
        self.dir = dir
        pass = []
        passStart = t
        passStartPos = pos
        lastSpeedCheck = t
        return [.drive(dir * (speedStep[p] ?? 1))]
    }

    /// Where the lens was at time t, from the reads (straight lines between them).
    func position(at t: Double) -> Int {
        guard let last = positions.last else { return 0 }
        if t >= last.t { return last.p }
        guard let i = positions.lastIndex(where: { $0.t <= t }) else { return positions[0].p }
        let a = positions[i], b = positions[min(i + 1, positions.count - 1)]
        guard b.t > a.t else { return a.p }
        return a.p + Int((Double(b.p - a.p) * (t - a.t) / (b.t - a.t)).rounded())
    }

    /// How fast the lens has been moving lately, in units a second.
    private func speed(over window: Double) -> Double {
        guard let last = positions.last, let first = positions.first(where: { $0.t >= last.t - window }), last.t > first.t else { return 0 }
        return abs(Double(last.p - first.p)) / (last.t - first.t)
    }

    mutating func position(_ p: Int, at t: Double) -> [Command] {
        positions.append((t, p))
        if positions.count > 600 { positions.removeFirst(200) }
        guard phase != .finished else { return [] }
        if t - startTime > giveUpAfter { return finish(bestSeen?.p ?? startPos, why: "took more than \(Int(giveUpAfter)) seconds") }
        if phase == .back {
            // Back where the wrong-way pass started (that stretch was all blurry): carry on
            // the other way from here.
            if abs(p - jumpTarget) <= 4 || (t - passStart > 0.4 && speed(over: 0.2) < 3) {
                return begin(.quick, dir: dir, at: t, from: p)
            }
            return []
        }
        if phase == .jump {
            // Arrived (or stopped short at the lens's end): cross focus slowly, coming back.
            if abs(p - jumpTarget) <= 4 || (t - passStart > 0.4 && speed(over: 0.2) < 3) {
                return begin(.slow, dir: -dir, at: t, from: p)
            }
            return []
        }
        // Stopped at the lens's end: turn back, once the late picture has caught up (focus
        // may be just before the end, and those frames are still on their way).
        if t - passStart > 0.5, speed(over: 0.3) < 3 {
            if stoppedAt == nil { stoppedAt = t }
        } else {
            stoppedAt = nil
        }
        if let s = stoppedAt, t - s > lag + 0.15 {
            stoppedAt = nil
            endTurns += 1
            if endTurns > 3 { return finish(bestSeen?.p ?? startPos, why: "found no sharp spot") }
            return turn(at: t, from: p)
        }
        // Keep each pass in its speed range, whatever this lens's speed steps really are.
        if t - lastSpeedCheck > 0.4, t - passStart > 0.4 {
            lastSpeedCheck = t
            let v = speed(over: 0.3), range = phase == .quick ? quickRate : slowRate
            var step = speedStep[phase] ?? 1
            if v < range.lowerBound, step < 8 { step += 1 } else if v > range.upperBound, step > 1 { step -= 1 }
            if step != speedStep[phase] { speedStep[phase] = step; return [.drive(dir * step)] }
        }
        // The slow passes went well past where focus should be: start over with a quick pass.
        if phase == .slow, abs(p - passStartPos) > slowReach {
            retries += 1
            if retries > 2 { return finish(bestSeen?.p ?? startPos, why: "lost the sharp spot") }
            crossings = [:]
            crossingSpeed = [:]
            turnedBack = 0
            return begin(.quick, dir: -dir, at: t, from: p)
        }
        return []
    }

    mutating func frame(_ score: Double, at t: Double) -> [Command] {
        guard phase == .quick || phase == .slow else { return [] }
        // The picture runs late: a frame shows the lens as it was `lag` ago, so until the
        // picture has caught up with this pass, frames show the lens before it turned.
        guard firstPass || t - lag >= passStart else { return [] }
        let p = position(at: t - lag)
        pass.append((t, score, p))
        if bestSeen == nil || score > bestSeen!.s { bestSeen = (score, p) }
        guard pass.count >= 3 else { return [] }
        let i = pass.indices.max { pass[$0].s < pass[$1].s }!
        let top = pass[i].s
        let lowBefore = pass[...i].map(\.s).min() ?? top
        let first = pass.prefix(3).map(\.s).reduce(0, +) / 3
        let recent = pass.suffix(3).map(\.s).reduce(0, +) / 3
        // Crossed focus: it got sharper, then clearly worse again.
        let rose = phase == .quick ? 1.15 : 1.06
        if i > 0, top > rose * lowBefore, recent < 0.7 * top, score < 0.75 * top {
            let at = Self.centre(pass, top: top)
            if phase == .quick {
                // The quick pass overshoots by the lag times its speed. Jump straight back to
                // just past where it saw focus (by more than the error in that guess), then
                // cross it slowly from there.
                let v = speed(over: 0.3)
                let margin = 40 + Int(0.15 * v)
                jumpTarget = at + dir * margin
                slowReach = 2 * margin + 200
                turnedBack = 0
                phase = .jump
                passStart = t
                return [.drive(0), .go(jumpTarget)]
            }
            crossings[dir] = at
            crossingSpeed[dir] = speed(over: 0.5)
            if let a = crossings[1], let b = crossings[-1] {
                let v = ((crossingSpeed[1] ?? 0) + (crossingSpeed[-1] ?? 0)) / 2
                if v > 10 { measuredLag = lag + Double(a - b) / (2 * v) }
                return finish((a + b) / 2, why: nil)
            }
            return begin(.slow, dir: -dir, at: t, from: position(at: t))
        }
        // Only getting worse from where it started: turn back. Far from focus the picture
        // barely changes, so once the lens has gone a little way a small steady drop counts.
        let moved = abs(p - pass[0].p)
        // Smoothed over three frames, so one lucky frame doesn't look like improvement.
        let smoothTop = (2..<pass.count).map { (pass[$0].s + pass[$0 - 1].s + pass[$0 - 2].s) / 3 }.max() ?? top
        let base = pass.prefix(5).map(\.s).reduce(0, +) / Double(min(5, pass.count))
        if turnedBack < 2, smoothTop <= base * 1.08, pass.count >= 6,
           score < 0.7 * base || (moved >= (phase == .quick ? 150 : 50) && recent < 0.93 * base) {
            turnedBack += 1
            // A sharp drop means focus is right here, behind it: drive back across it.
            if score < 0.7 * base { return begin(phase, dir: -dir, at: t, from: position(at: t)) }
            return turn(at: t, from: position(at: t))
        }
        return []
    }

    /// Turn a pass round. A quick pass that went the wrong way through blur goes straight
    /// back to where it started (much faster than driving), then carries on from there.
    private mutating func turn(at t: Double, from p: Int) -> [Command] {
        if phase == .quick, abs(p - passStartPos) > 150 {
            jumpTarget = passStartPos
            firstPass = false
            phase = .back
            dir = -dir
            pass = []
            passStart = t
            return [.drive(0), .go(passStartPos)]
        }
        return begin(phase, dir: -dir, at: t, from: p)
    }

    /// Where a pass crossed focus: the middle of the frames within 85% of its best,
    /// weighted by how sharp each was, so one noisy frame doesn't decide.
    static func centre(_ pass: [(t: Double, s: Double, p: Int)], top: Double) -> Int {
        // A parabola through the log of the scores near the top: finds the peak between
        // frames, so the lens can cross focus faster and still land on it.
        let near60 = pass.filter { $0.s >= 0.6 * top && $0.s > 0 }
        if near60.count >= 4, Set(near60.map(\.p)).count >= 3 {
            let x0 = Double(near60.map(\.p).reduce(0, +)) / Double(near60.count)
            var sx = [Double](repeating: 0, count: 5), sy = [Double](repeating: 0, count: 3)
            for f in near60 {
                let x = (Double(f.p) - x0) / 100, y = log(f.s)
                var xp = 1.0
                for k in 0..<5 { sx[k] += xp; if k < 3 { sy[k] += xp * y }; xp *= x }
            }
            // Normal equations for y = a + b x + c x².
            let m = [[sx[0], sx[1], sx[2]], [sx[1], sx[2], sx[3]], [sx[2], sx[3], sx[4]]]
            func det(_ a: [[Double]]) -> Double {
                a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                    + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
            }
            let d = det(m)
            if abs(d) > 1e-12 {
                func col(_ i: Int) -> [[Double]] { m.enumerated().map { r, row in row.enumerated().map { c, v in c == i ? sy[r] : v } } }
                let b = det(col(1)) / d, c = det(col(2)) / d
                let lo = Double(near60.map(\.p).min()!), hi = Double(near60.map(\.p).max()!)
                if c < 0 {
                    let peak = x0 + 100 * (-b / (2 * c))
                    if peak >= lo, peak <= hi { return Int(peak.rounded()) }
                }
            }
        }
        let lo = 0.85 * top
        let near = pass.filter { $0.s >= lo }
        let w = near.map { $0.s - lo + 1e-9 }
        let total = w.reduce(0, +)
        guard total > 0 else { return pass.max { $0.s < $1.s }!.p }
        return Int((zip(near, w).map { Double($0.p) * $1 }.reduce(0, +) / total).rounded())
    }

    private mutating func finish(_ p: Int, why: String?) -> [Command] {
        phase = .finished
        if let why { return [.drive(0), .go(p), .failed(why)] }
        return [.drive(0), .go(p), .done(p)]
    }
}
