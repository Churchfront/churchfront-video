import Foundation
import CoreGraphics
import Combine
import CueATEM

/// Records how a camera moves, and where the person is in its picture, while something else
/// steers it: the camera's own people tracking (an OBSBOT Tail 2 follows well by itself), a
/// volunteer on the joystick, or Churchfront Video's tracking. It reads the camera's position
/// back to back, as fast as it answers, and finds people in every picture it can, and writes
/// both to ~/Library/Logs/CueVideo/motion-study.csv, so how a good follower moves (how far off
/// someone gets before it starts, how it speeds up and slows down, its slowest and fastest
/// speeds, how it stops) can be measured and copied.
///
/// It never moves the camera itself. `ownTracking` can turn the camera's own tracking on or
/// off first (OBSBOT, over VISCA).
final class MotionStudy {
    static let shared = MotionStudy()

    struct Summary {
        var file: URL
        var seconds: Double
        var positions: Int
        var pictures: Int
        var withPerson: Int
        var lines: [String]
    }

    private var running: UUID?
    private var until = Date.distantPast
    private var started = Date()
    private var rows: [String] = []
    private var positions: [(t: Double, pan: Int, tilt: Int, zoom: Int)] = []
    private var people: [(t: Double, x: Double, y: Double, width: Double)] = []
    private var pictures = 0
    private var feed: AnyCancellable?
    private var picture: CameraPicture?
    private var busy = false
    private var finish: ((Summary) -> Void)?
    private let vision = DispatchQueue(label: "motion-study.vision", qos: .userInitiated)

    static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CueVideo/motion-study.csv")
    }

    var isRunning: Bool { running != nil }

    /// Records `camera` for `seconds`. Answers on main with a summary once done, or a reason it couldn't start.
    func record(_ camera: PTZCamera, seconds: Double, ownTracking: Bool?, ptz: PTZController,
                done: @escaping (Result<Summary, Error>) -> Void) {
        guard running == nil else { done(.failure(Failure("A motion study is already recording."))); return }
        if let on = ownTracking {
            ptz.sendVISCA([0x81, 0x01, 0x8E, 0x00, on ? 0x02 : 0x03, 0xFF], camera: camera.id)
        }
        running = camera.id
        started = Date()
        until = started.addingTimeInterval(seconds)
        rows = ["time,kind,pan,tilt,zoom,person_x,person_y,person_width,people"]
        positions = []; people = []; pictures = 0
        finish = { s in done(.success(s)) }
        if let p = CameraPicture.of(camera) {
            picture = p
            p.retain()
            feed = p.frames.sink { [weak self] img in self?.frame(img) }
        }
        poll(camera.id, ptz)
    }

    struct Failure: LocalizedError { let message: String; init(_ m: String) { message = m }; var errorDescription: String? { message } }

    private var now: Double { Date().timeIntervalSince(started) }

    /// The next position read as soon as the last one answers (no faster than every 20 ms).
    private func poll(_ id: UUID, _ ptz: PTZController) {
        guard running == id else { return }
        guard Date() < until else { end(); return }
        let asked = Date()
        ptz.readShotPosition(camera: id) { [weak self] p in
            guard let self, self.running == id else { return }
            if let p {
                // Stamped halfway between asking and the answer.
                let t = (asked.timeIntervalSince(self.started) + self.now) / 2
                self.positions.append((t, p.pan, p.tilt, p.zoom))
                self.rows.append(String(format: "%.3f,position,%d,%d,%d,,,,", t, p.pan, p.tilt, p.zoom))
            }
            let wait = max(0, 0.02 - Date().timeIntervalSince(asked))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.poll(id, ptz) }
        }
    }

    private func frame(_ img: CGImage) {
        guard running != nil, !busy else { return }
        busy = true
        let t = now
        vision.async { [weak self] in
            let found = AutoTracker.detect(img)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                guard self.running != nil else { return }
                self.pictures += 1
                // The person it follows: the biggest in the picture.
                if let p = found.max(by: { $0.core.width < $1.core.width }) {
                    self.people.append((t, p.eye.x, p.eye.y, p.core.width))
                    self.rows.append(String(format: "%.3f,picture,,,,%.4f,%.4f,%.4f,%d", t, p.eye.x, p.eye.y, p.core.width, found.count))
                } else {
                    self.rows.append(String(format: "%.3f,picture,,,,,,,0", t))
                }
            }
        }
    }

    private func end() {
        feed = nil
        picture?.release()
        picture = nil
        running = nil
        let url = Self.file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (rows.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let f = finish
        finish = nil
        f?(Summary(file: url, seconds: now, positions: positions.count, pictures: pictures,
                   withPerson: people.count, lines: Self.describe(positions)))
    }

    /// A few plain facts about the motion, in the camera's own position counts.
    static func describe(_ p: [(t: Double, pan: Int, tilt: Int, zoom: Int)]) -> [String] {
        guard p.count > 2 else { return ["Too few position reads to say anything."] }
        let dts = zip(p, p.dropFirst()).map { $1.t - $0.t }
        let rate = Double(p.count - 1) / max(0.001, p.last!.t - p.first!.t)
        var speeds: [Double] = []
        var moves = 0, wasMoving = false
        for (a, b) in zip(p, p.dropFirst()) where b.t > a.t {
            let v = Double(b.pan - a.pan) / (b.t - a.t)
            speeds.append(v)
            let moving = b.pan != a.pan
            if moving && !wasMoving { moves += 1 }
            wasMoving = moving
        }
        let moving = speeds.filter { $0 != 0 }.map(abs).sorted()
        func pct(_ q: Double) -> Double { moving.isEmpty ? 0 : moving[min(moving.count - 1, Int(Double(moving.count) * q))] }
        return [
            String(format: "%.1f position reads a second (median gap %.0f ms).", rate, (dts.sorted()[dts.count / 2]) * 1000),
            "Pan went from \(p.map(\.pan).min()!) to \(p.map(\.pan).max()!) counts; it started moving \(moves) times.",
            String(format: "Pan speed while moving, counts a second: slowest 10%% %.0f, median %.0f, fastest 10%% %.0f.", pct(0.1), pct(0.5), pct(0.9)),
        ]
    }
}
