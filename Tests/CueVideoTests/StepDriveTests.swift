import XCTest
import CueATEM
@testable import CueVideo

/// Following with a BirdDog P200's few speeds, in simulation: its measured speeds and delay.
final class StepDriveTests: XCTestCase {
    struct Run { var off: [Double] = [], speeds: [Double] = []
        var changesOfDirection: Int { let s = speeds.filter { $0 != 0 }; return zip(s, s.dropFirst()).filter { $0 * $1 < 0 }.count }
        func worst(after t: Double) -> Double { off.dropFirst(Int(t * 15)).map(abs).max() ?? 0 }
    }

    /// Someone at `person(t)` degrees, watched 15 times a second by a camera that acts on a
    /// speed `delay` seconds after it's sent. The deadband is the tracker's own.
    private func run(_ seconds: Double, fov: Double, speeds: [Double], delay: Double = 0.25, dead: Double = 0.08,
                     noise: Double = 0.004, smoothing: Double = 0.12, person: (Double) -> Double) -> Run {
        var d = StepDrive(), cam = 0.0, log: [(t: Double, v: Double)] = [], out = Run(), on = false, walk = 0.0, last: Double?
        let dt = 1.0 / 15
        var g = SystemNoise()
        for i in 0..<Int(seconds * 15) {
            let t = Double(i) * dt
            let then = log.last { $0.t <= t - delay }?.v ?? 0
            cam += then * dt
            let off = (person(t) - cam) / fov + g.next() * noise
            // Their speed as the tracker works it out: drift in the picture plus the camera's own turn, smoothed.
            if let l = last { walk += (((off - l) / dt + then / fov) - walk) * smoothing }
            last = off
            let walking = abs(walk) > 0.12
            if abs(off) > dead || walking { on = true } else if abs(off) < dead / 2 { on = false }
            let sent = (0..<9).map { k in log.last { $0.t <= t - Double(k) * StepDrive.delay / 9 }?.v ?? 0 }.reduce(0, +) / 9
            let v = d.next(off: off, moving: walking ? StepDrive.walk(walk, off: off) : 0, onTheWay: sent * StepDrive.delay / fov, fov: fov, gain: 1.6, on: on, speeds: speeds, dt: dt)
            log.append((t, v)); out.off.append(off); out.speeds.append(v)
        }
        return out
    }

    /// Repeatable noise, -1 to 1.
    struct SystemNoise { var s: UInt64 = 7
        mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 40) / Double(1 << 23) - 1 } }

    private let pan = DriveSteps.birdDogP200.pan.map(\.speed), tilt = DriveSteps.birdDogP200.tilt.map(\.speed)

    func testSettlesOnSomeoneStandingOffTheMark() {
        for fov in [6.0, 9.3, 13, 30] { for delay in [0.15, 0.25, 0.35] {
            let r = run(6, fov: fov, speeds: pan, delay: delay) { _ in fov * 0.3 }
            XCTAssertLessThan(r.worst(after: 3), 0.12, "pan, \(fov) wide, delay \(delay)")
            XCTAssertLessThanOrEqual(r.changesOfDirection, 1, "pan hunts, \(fov) wide, delay \(delay)")
            let v = run(6, fov: fov * 9 / 16, speeds: tilt, delay: delay, dead: 0.05) { _ in -fov * 9 / 16 * 0.25 }
            XCTAssertLessThan(v.worst(after: 3), 0.16, "tilt, \(fov) wide, delay \(delay)")
            XCTAssertLessThanOrEqual(v.changesOfDirection, 2, "tilt hunts, \(fov) wide, delay \(delay)")
        } }
    }

    /// Walking across, then stopping: stays in the frame, and doesn't sail past.
    func testFollowsAWalkAndStopsWithThem() {
        for fov in [9.3, 13, 20] { for speed in [1.5, 3, 4.0] {
            let r = run(12, fov: fov, speeds: pan) { t in speed * min(max(0, t - 1), 6) }
            XCTAssertLessThan(r.worst(after: 0), 0.36, "walk \(speed), \(fov) wide")
            XCTAssertLessThan(r.worst(after: 10), 0.12, "after a walk at \(speed), \(fov) wide")
        } }
    }

    func testOnlyEverAsksForRealSpeeds() {
        let r = run(8, fov: 9.3, speeds: pan) { t in 5 * sin(t) }
        XCTAssertTrue(r.speeds.allSatisfy { v in v == 0 || pan.contains(abs(v)) })
    }

    func testSpeedsMapToTheCamerasSteps() {
        let s = DriveSteps.birdDogP200
        XCTAssertEqual(s.step(pan: 2.9), 2); XCTAssertEqual(s.step(pan: -4.9), -3); XCTAssertEqual(s.step(pan: 0.5), 0)
        XCTAssertEqual(s.step(tilt: 11.1), 3); XCTAssertEqual(s.step(tilt: -3.6), -2)
    }

    /// Walking across a close shot, then straight back the other way: still in the frame.
    func testStaysWithSomeoneTurningRound() {
        for fov in [9.3, 14, 20] { for speed in [2.0, 3, 4] {
            let r = run(12, fov: fov, speeds: pan) { t in t < 5 ? speed * max(0, t - 1) : speed * 4 - speed * min(t - 5, 4) }
            XCTAssertLessThan(r.worst(after: 5), 0.42, "turning round at \(speed), \(fov) wide")
            XCTAssertLessThan(r.worst(after: 11), 0.14, "after turning round at \(speed), \(fov) wide")
        } }
        XCTAssertEqual(StepDrive.walk(-0.5, off: -0.1), -0.5)
        XCTAssertEqual(StepDrive.walk(-0.5, off: 0.1), 0)
    }

    /// A quick walk (12 degrees a second, 14 wide), then
    /// a stop, or a turn straight back. How far off the middle they get after that.
    func testStaysWithAQuickWalkerWhoStopsOrTurns() {
        for back in [0.0, 3, 6] { for delay in [0.25, 0.35] {
            let r = run(9, fov: 14, speeds: pan, delay: delay, smoothing: 0.2) { t in t < 4 ? -12 * max(0, t - 1) : -36 + back * min(t - 4, 3) }
            // Past 0.5 is out of the picture. Turning straight back at speed goes there for a
            // moment whatever the camera does: the picture it's acting on is a third of a
            // second old. Stopping, or strolling back, must not.
            XCTAssertLessThan(r.worst(after: 4.3), back < 6 ? 0.47 : 0.6, "back at \(back), delay \(delay)")
            XCTAssertLessThan(r.worst(after: 8), 0.14, "back at \(back), delay \(delay)")
        } }
    }

    /// A tiny shape that passes for a person isn't them, near or zoomed out; they are, at either.
    func testOnlySomeoneTheRightSize() {
        let known = 0.30 * 14
        XCTAssertFalse(AutoTracker.rightSize(scale: 0.024, fov: 14.6, known: known))
        XCTAssertTrue(AutoTracker.rightSize(scale: 0.264, fov: 14.6, known: known))
        XCTAssertTrue(AutoTracker.rightSize(scale: 0.12, fov: 35, known: known))
        XCTAssertFalse(AutoTracker.rightSize(scale: 0.024, fov: 35, known: known))
        XCTAssertTrue(AutoTracker.rightSize(scale: nil, fov: 14, known: known))
    }

    /// The search goes the way they went, a bit at a time, and always comes to a stop.
    func testLooksTheWayTheyWent() {
        XCTAssertEqual(AutoTracker.wentWhere(eyeX: 0.33, walking: -1), -1)     // in the frame, walking left
        XCTAssertEqual(AutoTracker.wentWhere(eyeX: 0.9, walking: -1), 1)       // turned round: off the right
        XCTAssertEqual(AutoTracker.wentWhere(eyeX: 0.5, walking: 0.1), 0)
        var turned = 0.0, at6 = 0.0
        for i in 0..<200 {
            let gone = 0.3 + Double(i) / 10
            turned += AutoTracker.searchSpeed(gone: gone, turned: turned, wide: 40) / 10
            if gone < 6 { at6 = turned }
        }
        XCTAssertEqual(at6, 14, accuracy: 1.5)
        XCTAssertEqual(turned, 36, accuracy: 1.5)
        XCTAssertEqual(AutoTracker.searchSpeed(gone: 13, turned: 0, wide: 40), 0)
    }

    /// A camera that stops saying where it is still only turns as far as it should.
    func testTheSearchIsBoundedWithoutPositions() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var log: [(at: Date, pan: Double, tilt: Double)] = [], speed = 0.0, went = 0.0
        for i in 0..<120 {
            let gone = 0.3 + Double(i) / 10, now = t0.addingTimeInterval(Double(i) / 10)
            went += speed / 10
            let turned = AutoTracker.searched(measured: 0, log: log, from: t0, to: now)
            let next = AutoTracker.searchSpeed(gone: gone, turned: turned, wide: 40)
            if next != speed { speed = next; log.append((now, next * 100, 0)) }
        }
        XCTAssertEqual(went, 36, accuracy: 2)
        XCTAssertEqual(speed, 0)
        XCTAssertEqual(AutoTracker.searched(measured: -50, log: log, from: t0, to: t0.addingTimeInterval(1)), 50)
    }

    /// Someone who can't be measured might be them, so no one else counts as alone.
    func testAloneMeansNoOneElseItCouldBe() {
        func person(_ scale: Double?) -> TrackedPerson {
            TrackedPerson(box: .zero, core: .zero, eye: .zero, scale: scale, outline: scale == nil)
        }
        let known = 0.12 * 35
        XCTAssertEqual(AutoTracker.couldBe([person(0.12)], fov: 35, known: known, least: 0.4).count, 1)
        XCTAssertEqual(AutoTracker.couldBe([person(0.12), person(nil)], fov: 35, known: known, least: 0.4).count, 2)
        XCTAssertEqual(AutoTracker.couldBe([person(0.12), person(0.01)], fov: 35, known: known, least: 0.4).count, 1)   // a plant
    }

    /// It widens out to look for them, unless the volunteer has zoomed or
    /// zoom-to-hold-size is off: then it leaves the zoom be.
    func testWideningOnlyWhenAllowed() {
        XCTAssertEqual(AutoTracker.searchZoom(gone: 2, dir: 1, fov: 14, wide: 40, allowed: true), -0.7)
        XCTAssertEqual(AutoTracker.searchZoom(gone: 2, dir: 0, fov: 14, wide: 40, allowed: true), 0)   // looks where they were first
        XCTAssertEqual(AutoTracker.searchZoom(gone: 4, dir: 0, fov: 14, wide: 40, allowed: true), -0.7)
        XCTAssertEqual(AutoTracker.searchZoom(gone: 2, dir: 1, fov: 41, wide: 40, allowed: true), 0)
        for dir in -1...1 { XCTAssertEqual(AutoTracker.searchZoom(gone: 4, dir: dir, fov: 14, wide: 40, allowed: false), 0) }
    }

    /// On the way back every speed sent is 0, but the camera is moving: losing the picture must stop it.
    func testGoingBackCountsAsMoving() {
        var s = AutoTracker.Session(camera: UUID())
        XCTAssertFalse(s.moving)
        s.returning = true
        XCTAssertTrue(s.moving)
        s.returning = false; s.returningZoom = true
        XCTAssertTrue(s.moving)
    }

    /// Side-on, with only an outline: the eyes stay where they were in it.
    func testEyesFromAnOutline() {
        let e = TrackedPerson.eye(in: CGRect(x: 0.25, y: 0, width: 0.46, height: 0.97),
                                  from: (CGPoint(x: 0.25, y: 0.32), CGRect(x: 0.18, y: 0.07, width: 0.47, height: 0.92)))
        XCTAssertEqual(Double(e.x), 0.315, accuracy: 0.01)
        XCTAssertEqual(Double(e.y), 0.25, accuracy: 0.01)
    }

    /// Eyes and size from a face, against what the body landmarks said in the same frames.
    func testFaceGivesTheSameHeadAsTheBody() {
        for (mid, h, eye, scale) in [(0.39, 0.187, 0.34, 0.252), (0.44, 0.264, 0.38, 0.318), (0.36, 0.245, 0.30, 0.310), (0.26, 0.280, 0.20, 0.376)] {
            let p = TrackedPerson.from(face: CGRect(x: 0.4, y: mid - h / 2, width: h * 9 / 16, height: h))
            XCTAssertEqual(Double(p.eye.y), eye, accuracy: 0.02)
            XCTAssertEqual(p.scale!, scale, accuracy: 0.03)
        }
    }

    /// A head with no shoulders in view has no size of its own: its face gives it one.
    func testAFaceMeasuresABodyThatCannotBe() {
        let face = CGRect(x: 0.45, y: 0.2, width: 0.14, height: 0.25)
        let inIt = CGPoint(x: 0.52, y: 0.27)
        func body(_ eye: CGPoint, _ scale: Double?) -> TrackedPerson {
            let r = CGRect(x: eye.x - 0.05, y: eye.y - 0.05, width: 0.1, height: 0.1)
            return TrackedPerson(box: r, core: r, eye: eye, scale: scale)
        }
        var people = [body(inIt, nil), body(CGPoint(x: 0.1, y: 0.3), nil)]
        XCTAssertTrue(TrackedPerson.match([face], to: &people).isEmpty)
        XCTAssertEqual(people[0].scale ?? 0, 0.32, accuracy: 0.001)
        XCTAssertEqual(people[0].eye, inIt)          // the body's own eyes are kept
        XCTAssertFalse(people[0].faceOnly)
        XCTAssertNil(people[1].scale)                // someone else's face
        // One that was measured keeps its own size, and its face isn't a second person.
        people = [body(inIt, 0.3)]
        XCTAssertTrue(TrackedPerson.match([face], to: &people).isEmpty)
        XCTAssertEqual(people[0].scale, 0.3)
        // A face with no body near it is left to be a person by itself.
        people = [body(CGPoint(x: 0.1, y: 0.3), nil)]
        XCTAssertEqual(TrackedPerson.match([face], to: &people), [face])
    }

    /// Small leans and sways on a close shot, with the wider margin it's given: no wandering.
    func testLeavesSwayingAloneOnACloseShot() {
        let fov = 7.6
        let r = run(20, fov: fov, speeds: pan, dead: 0.095) { t in fov * 0.05 * sin(t * 1.6) }
        XCTAssertEqual(r.speeds.filter { $0 != 0 }.count, 0)
    }
}
