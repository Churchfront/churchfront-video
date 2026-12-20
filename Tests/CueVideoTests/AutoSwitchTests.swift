import XCTest
import CueATEM
@testable import CueVideo

/// Auto switching against a pretend switcher: what goes on Next and Live, and which cameras move.
final class AutoSwitchTests: XCTestCase {

    /// Three cameras with three shots each, on inputs 1 to 3.
    func cameras(tracking: Set<Int> = [], noShots: Set<Int> = [], movedByHand: [Int: Date] = [:],
                 at t: Double = 0, empty: Set<Int> = []) -> [DirectorCamera] {
        (1...3).map { i in
            let items: [DeckItem] = noShots.contains(i) ? [] : (0..<3).map { j in
                var s = PTZShot(name: "Cam \(i) shot \(j)", PTZPosition(pan: j * 100, tilt: 0, zoom: j * 6000))
                s.id = UUID(uuidString: String(format: "00000000-0000-0000-0000-0000000000%d%d", i, j))!
                return .shot(s)
            }
            return DirectorCamera(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)")!, name: "Cam \(i)", input: i,
                                  items: items, tracking: tracking.contains(i), movedByHand: movedByHand[i],
                                  people: empty.contains(i) ? 0 : 1,
                                  seenAt: Date(timeIntervalSince1970: 2_000_000).addingTimeInterval(t))
        }
    }

    /// Runs the director for `seconds` against a switcher that starts with `program` Live.
    /// `volunteer` can act at a given time. Returns what happened.
    struct Run {
        var program: Int, preview: Int
        var takes: [(t: Double, input: Int)] = []
        var previews: [(t: Double, input: Int)] = []
        var moves: [(t: Double, camera: UUID, onLive: Bool)] = []
        var liveShots: [String] = []
        var frames: [(t: Double, camera: UUID, size: ShotSize)] = []
    }

    func run(_ mode: DirectorMode, seconds: Double, program: Int = 1, preview: Int = 2,
             cams: @escaping (Double) -> [DirectorCamera], settings: DirectorSettings = DirectorSettings(),
             volunteer: ((Double, inout Run) -> Void)? = nil) -> (Run, DirectorBrain) {
        var brain = DirectorBrain()
        var seed: UInt64 = 42
        brain.random = { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
        brain.mode = mode
        brain.settings = settings
        var r = Run(program: program, preview: preview)
        let start = Date(timeIntervalSince1970: 2_000_000)
        var t = 0.0
        var heldShot: [Int: String] = [:]
        while t < seconds {
            volunteer?(t, &r)
            let cs = cams(t)
            for a in brain.tick(now: start.addingTimeInterval(t), cameras: cs, program: r.program, preview: r.preview, inTransition: false) {
                switch a {
                case .preview(let i): r.preview = i; r.previews.append((t, i))
                case .take:
                    let old = r.program
                    r.program = r.preview; r.preview = old
                    r.takes.append((t, r.program))
                    if let s = heldShot[r.program] { r.liveShots.append(s) }
                case .move(let id, let item):
                    let cam = cs.first { $0.id == id }!
                    r.moves.append((t, id, cam.input == r.program))
                    heldShot[cam.input] = item.key
                case .frame(let id, let size):
                    let cam = cs.first { $0.id == id }!
                    r.moves.append((t, id, cam.input == r.program))
                    r.frames.append((t, id, size))
                    heldShot[cam.input] = "frame:\(size.rawValue)"
                case .release:
                    break
                }
            }
            t += 0.25
        }
        return (r, brain)
    }

    func testSuggestNeverMovesTheLiveCameraAndSwapsAShotNotTaken() {
        let (r, _) = run(.suggest, seconds: 40, cams: { t in self.cameras(at: t) })
        XCTAssertFalse(r.moves.contains { $0.onLive }, "moved the camera on Live")
        XCTAssertTrue(r.takes.isEmpty, "Suggest never takes")
        // A shot lined up, then swapped about every 8 seconds.
        XCTAssertGreaterThanOrEqual(r.previews.count, 4)
        let gaps = zip(r.previews, r.previews.dropFirst()).map { $1.t - $0.t }
        XCTAssertTrue(gaps.dropFirst().allSatisfy { $0 >= 7.9 }, "swapped too soon: \(gaps)")
        XCTAssertFalse(r.previews.contains { $0.input == 1 }, "put the Live camera on Next")
    }

    func testTakingTheSuggestionLinesUpTheNextAndRefreshesTheOneThatCameOff() {
        var tookAt: Double?
        let (r, _) = run(.suggest, seconds: 30, cams: { t in self.cameras(at: t) }) { t, r in
            // The volunteer takes whatever is on Next at 12 s.
            if t == 12, tookAt == nil { let old = r.program; r.program = r.preview; r.preview = old; tookAt = t }
        }
        let after = r.previews.filter { $0.t > 12 }
        XCTAssertFalse(after.isEmpty, "nothing lined up after the take")
        XCTAssertNotEqual(after.first?.input, r.program, "lined up the camera now Live")
        // The camera that came off Live (input 1) gets a fresh shot once it's off Next.
        let cam1 = cameras()[0].id
        XCTAssertTrue(r.moves.contains { $0.camera == cam1 && $0.t > 12 }, "camera 1 never got a fresh shot")
        XCTAssertFalse(r.moves.contains { $0.onLive }, "moved the camera on Live")
    }

    func testTheVolunteersOwnPickStaysOnNext() {
        let (r, _) = run(.suggest, seconds: 40, cams: { t in self.cameras(at: t) }) { t, r in
            // The volunteer puts the other off-air camera on Next.
            if t == 10 { r.preview = r.preview == 3 ? 2 : 3 }
        }
        XCTAssertFalse(r.previews.contains { $0.t > 10 }, "swapped out the volunteer's pick")
    }

    func testAutoTakesShotsOnTimeWithVarietyAndNeverMovesLive() {
        let (r, _) = run(.auto, seconds: 180, cams: { t in self.cameras(at: t) })
        XCTAssertGreaterThanOrEqual(r.takes.count, 10, "too few takes in three minutes: \(r.takes.count)")
        XCTAssertLessThanOrEqual(r.takes.count, 26)
        let gaps = zip(r.takes, r.takes.dropFirst()).map { $1.t - $0.t }
        XCTAssertTrue(gaps.allSatisfy { $0 >= 6.9 }, "a shot was cut short: \(gaps)")
        XCTAssertFalse(r.moves.contains { $0.onLive }, "moved the camera on Live")
        XCTAssertFalse(zip(r.liveShots, r.liveShots.dropFirst()).contains { $0 == $1 }, "the same shot twice in a row")
        XCTAssertFalse(zip(r.takes, r.takes.dropFirst()).contains { $0.input == $1.input }, "took the camera already Live")
    }

    func testATrackingCameraIsNeverMovedButIsUsed() {
        let (r, _) = run(.auto, seconds: 120, cams: { t in self.cameras(tracking: [2], at: t) })
        let cam2 = cameras()[1].id
        XCTAssertFalse(r.moves.contains { $0.camera == cam2 }, "moved the tracking camera")
        XCTAssertTrue(r.takes.contains { $0.input == 2 }, "never used the tracking camera")
    }

    func testACameraWithNoShotsIsOfferedAsItIs() {
        let (r, _) = run(.auto, seconds: 120, cams: { t in self.cameras(noShots: [3], at: t) })
        let cam3 = cameras()[2].id
        XCTAssertFalse(r.moves.contains { $0.camera == cam3 })
        XCTAssertTrue(r.takes.contains { $0.input == 3 })
    }

    func testACameraMovedByHandIsLeftAlone() {
        let start = Date(timeIntervalSince1970: 2_000_000)
        let (r, _) = run(.suggest, seconds: 12, cams: { t in self.cameras(movedByHand: [3: start], at: t) })
        let cam3 = cameras()[2].id
        XCTAssertFalse(r.moves.contains { $0.camera == cam3 && $0.t < 15 }, "moved a camera a person just moved")
    }

    func testNeverLinesUpOrTakesACameraThatSeesNoOne() {
        let (r, _) = run(.auto, seconds: 120, cams: { t in self.cameras(at: t, empty: [3]) })
        XCTAssertFalse(r.previews.contains { $0.input == 3 }, "lined up an empty camera")
        XCTAssertFalse(r.takes.contains { $0.input == 3 }, "took an empty camera")
        XCTAssertGreaterThanOrEqual(r.takes.count, 5)
    }

    func testWithOnePersonItFramesThemAtDifferentSizes() {
        // Cameras with nothing saved, but a person in view: it frames them, varying the size.
        let (r, _) = run(.auto, seconds: 120, cams: { t in
            self.cameras(noShots: [1, 2, 3], at: t).map { var c = $0; c.canFrame = true; return c }
        })
        XCTAssertGreaterThanOrEqual(r.takes.count, 5, "too few takes")
        XCTAssertGreaterThanOrEqual(Set(r.frames.map(\.size)).count, 2, "always the same size")
        XCTAssertFalse(r.moves.contains { $0.onLive }, "re-framed the camera on Live")
    }

    func testOffDoesNothing() {
        let (r, _) = run(.off, seconds: 30, cams: { t in self.cameras(at: t) })
        XCTAssertTrue(r.moves.isEmpty && r.previews.isEmpty && r.takes.isEmpty)
    }
}
