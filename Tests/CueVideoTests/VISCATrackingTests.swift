import XCTest
import CueATEM
@testable import CueVideo

/// Auto tracking with a VISCA camera (PTZOptics), whose slowest pan step is 1.74°/s: on a
/// tight shot that's a third of the frame a second. These run one pan axis against a pretend
/// camera and a picture that arrives half a second late, as at River Run on 2026-12-20 (Cam 2
/// at a 4.77° angle of view), where it first ran the person out of the shot and then
/// juddered, flipping between moving and stopped every frame.
final class VISCATrackingTests: XCTestCase {

    struct Run {
        /// Error (share of the frame, positive: person right of the mark) in each picture.
        var errors: [(t: Double, e: Double)] = []
        /// How many times the speed sent changed.
        var changes = 0
    }

    /// `person(t)` is where they are, degrees. The camera really turns at `realGain` times its
    /// table speed, starts and stops `lag` seconds after each command, and its picture is
    /// `latency` old with a new one every fifteenth of a second.
    func simulate(seconds: Double, fov: Double = 4.77, realGain: Double = 1, lag: Double = 0.12,
                  latency: Double = 0.45, dead: Double = 0.07, person: (Double) -> Double) -> Run {
        var axis = VISCAAxis(tilt: false)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let tick = 0.005, frame = 1.0 / 15
        var cam = 0.0, t = 0.0, nextFrame = 0.0, sent = 0.0
        var commands: [(t: Double, v: Double)] = [(0, 0)]
        var camHistory: [(t: Double, p: Double)] = [(0, 0)]
        var run = Run()
        func camAt(_ when: Double) -> Double { camHistory.last { $0.t <= when }?.p ?? 0 }
        func command(_ v: Double) {
            if v != sent { run.changes += 1; sent = v; commands.append((t, v)) }
        }
        while t < seconds {
            // The camera runs whatever it was told `lag` ago.
            let v = commands.last { $0.t <= t - lag }?.v ?? 0
            cam += v / 100 * realGain * tick
            camHistory.append((t, cam))
            if let n = axis.nudge, start.addingTimeInterval(t) >= n.until { command(axis.endNudge(at: start.addingTimeInterval(t))) }
            if t >= nextFrame {
                nextFrame += frame
                let seen = t - latency
                let e = (person(seen) - camAt(seen)) / fov
                let walkV = (person(seen) - person(seen - 0.3)) / 0.3 / fov
                let threshold = AutoTracker.viscaWalkThreshold(0.12, slowest: 1.74, gain: 1, fov: fov)
                let camNow = sent / 100 / fov
                let input = VISCAAxis.Input(now: start.addingTimeInterval(t), error: e, predicted: e + (walkV - camNow) * latency,
                                            walking: abs(walkV) > threshold, walkSpeed: abs(walkV) > threshold ? walkV : 0, drift: walkV,
                                            urgency: max(0, (abs(e) - 0.3) / 0.2), dead: dead, fov: fov,
                                            dt: frame, latency: latency)
                command(axis.next(input))
                run.errors.append((t, e))
                if ProcessInfo.processInfo.environment["SIMTRACE"] != nil {
                    print(String(format: "SIM %5.2f e %6.3f pred %6.3f walkV %6.3f walking %d mode %@ sent %5.0f rate %6.3f", t, e, input.predicted, walkV, input.walking ? 1 : 0, axis.mode.rawValue, sent, axis.rate))
                }
            }
            t += tick
        }
        return run
    }

    func testStandingOffTheMarkIsBroughtInWithAFewNudgesAndNoJudder() {
        let r = simulate(seconds: 5) { _ in 0.3 * 4.77 }      // 0.3 of the frame to the right
        let last = r.errors.last!.e
        XCTAssertLessThan(abs(last), 0.07 * VISCAAxis.nudgeSlack, "should end inside the dead zone")
        XCTAssertGreaterThan(r.errors.map(\.e).min()!, -0.07, "should never go past the mark by more than the dead zone")
        XCTAssertLessThanOrEqual(r.changes, 8, "a few moves and stops, not a start and stop every frame")
    }

    /// Drifting slowly (0.03 of the frame a second, under the slowest step on a waist shot):
    /// a few spaced-out moves, not a staircase of nudges every half second.
    func testASlowDriftDrawsFewMoves() {
        let r = simulate(seconds: 20, fov: 8.76) { t in 0.03 * 8.76 * t }
        let starts = (r.changes + 1) / 2
        XCTAssertLessThanOrEqual(starts, 6, "at most a move every three seconds or so")
        XCTAssertLessThan(r.errors.map { abs($0.e) }.max()!, 0.15, "still kept near the mark")
    }

    /// The OBSBOT's way: a walker leads a little and the camera glides in behind them once
    /// they stop, so it never runs past them and swings back.
    func testNeverRunsPastSomeoneWhoStops() {
        let speed = 0.35 * 8.0
        let r = simulate(seconds: 9, fov: 8) { t in t < 0.5 ? 0 : speed * (min(t, 4.0) - 0.5) }
        // After they stop (seen from 4.45 s), the error keeps its sign: still ahead, never behind.
        let after = r.errors.filter { $0.t > 4.6 }.map(\.e)
        XCTAssertGreaterThan(after.min()!, -0.07, "never runs past them by more than the dead zone")
        XCTAssertLessThan(abs(after.last!), 0.07 * VISCAAxis.nudgeSlack, "settles on them")
    }

    func testPictureDelayIsReadFromTheCameraAndKeptSensible() throws {
        let c = try JSONDecoder().decode(PTZCamera.self, from: Data(#"{"host":"1.2.3.4","pictureDelay":0.2}"#.utf8))
        XCTAssertEqual(c.pictureDelay, 0.2)
        let wild = try JSONDecoder().decode(PTZCamera.self, from: Data(#"{"host":"1.2.3.4","pictureDelay":9}"#.utf8))
        XCTAssertEqual(wild.pictureDelay, 2)
        let back = try JSONDecoder().decode(PTZCamera.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.pictureDelay, 0.2)
    }

    func testOnTheMarkSendsNothing() {
        let r = simulate(seconds: 3) { _ in 0.03 * 4.77 }
        XCTAssertEqual(r.changes, 0)
    }

    /// The camera's real speed differs from the table (its angle of view misjudged): it still
    /// settles, never runs away, and doesn't judder.
    func testSettlesWhenTheCameraIsSlowerOrFasterThanExpected() {
        for gain in [0.7, 1.3] {
            let r = simulate(seconds: 6, realGain: gain) { _ in -0.35 * 4.77 }
            XCTAssertLessThan(abs(r.errors.last!.e), 0.07 * VISCAAxis.nudgeSlack, "gain \(gain) should settle")
            XCTAssertLessThan(r.errors.map { abs($0.e) }.max()!, 0.45, "gain \(gain) must keep them in the shot")
            XCTAssertLessThanOrEqual(r.changes, 12, "gain \(gain) shouldn't judder")
        }
    }

    /// Walking at 0.6 of the frame a second (2.9°/s) for four seconds, then standing: kept in
    /// the shot throughout (within half a frame of the middle), settled within three seconds
    /// of stopping.
    func testFollowsAWalkAndSettlesWhenTheyStop() {
        let speed = 0.6 * 4.77
        let r = simulate(seconds: 8) { t in t < 0.5 ? 0 : speed * (min(t, 4.5) - 0.5) }
        XCTAssertLessThan(r.errors.map { abs($0.e) }.max()!, 0.5, "kept in the shot")
        let after = r.errors.filter { $0.t > 7.5 }.map { abs($0.e) }
        XCTAssertLessThan(after.max()!, 0.07 * VISCAAxis.nudgeSlack, "settled after they stopped")
    }

    /// Walking right, then back left, at an unhurried 0.4 of a waist shot (8°) a second. The
    /// turn can't be seen for about 0.75 s (the picture's delay plus telling a turn from a
    /// sway), and until then camera and person part at 0.8 of a frame a second, so they drift
    /// about 0.6 of a frame off the mark whatever the camera does. What matters: it turns back
    /// at once, catches up within two seconds, and never runs on the old way (it once kept
    /// going at the slowest step and lost the person off the far side).
    func testTurnsBackWhenTheyDo() {
        let speed = 0.4 * 8.0
        let r = simulate(seconds: 9, fov: 8) { t in
            if t < 0.5 { return 0 }
            if t < 3.5 { return speed * (t - 0.5) }
            if t < 6.5 { return speed * 3 - speed * (t - 3.5) }
            return 0
        }
        XCTAssertLessThan(r.errors.map { abs($0.e) }.max()!, 0.7, "no further off than the delay makes unavoidable")
        let caughtUp = r.errors.filter { $0.t > 6.0 && $0.t < 7.0 }.map { abs($0.e) }
        XCTAssertLessThan(caughtUp.max()!, 0.2, "caught up within two seconds of the turn")
        XCTAssertLessThan(abs(r.errors.last!.e), 0.07 * VISCAAxis.nudgeSlack, "settled at the end")
    }

    /// At 4.77° the slowest step is 0.365 frames a second. Drift slower than three quarters of
    /// that doesn't count as walking; wide, the usual threshold applies.
    func testWalkThresholdFollowsTheSlowestStep() {
        XCTAssertEqual(AutoTracker.viscaWalkThreshold(0.12, slowest: 1.74, gain: 1, fov: 4.77), 0.274, accuracy: 0.001)
        XCTAssertEqual(AutoTracker.viscaWalkThreshold(0.12, slowest: 1.74, gain: 1, fov: 60), 0.12)
        XCTAssertEqual(AutoTracker.viscaWalkThreshold(0.12, slowest: 1.74, gain: 1, fov: 0), 0.12)
    }
}
