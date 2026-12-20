import Foundation
import CoreGraphics
import Combine
import CueATEM

/// Focusing from the picture, for cameras whose own autofocus can't be relied on. Older
/// PTZOptics ignore the one-push focus command in manual focus, and their autofocus doesn't
/// move the lens on a dim stage (River Run, 2026-11-25). So Churchfront Video drives the lens
/// itself, scoring every frame of the camera's picture while the lens runs, and leaves it in
/// manual focus on the sharpest spot (`FocusScanBrain` has the how and why). It reads the
/// lens's position about thirty times a second meanwhile. It's visible on that camera's
/// picture, so it's for the camera on Next.
final class PictureFocus: ObservableObject {
    static let shared = PictureFocus()
    @Published private(set) var busy: Set<UUID> = []

    private var ptz: PTZController { Booth.shared.ptz }

    /// Focuses `camera` from its picture. `done` gets nil when focused, or why not.
    func focus(_ camera: PTZCamera, touchUp: Bool = false, done: ((String?) -> Void)? = nil) {
        guard !busy.contains(camera.id) else { done?("\(camera.name) is already focusing."); return }
        guard let picture = CameraPicture.of(camera, role: .monitor) else {
            done?("\(camera.name) has no picture in Churchfront Video to focus from. Set its picture in Setup, Cameras.")
            return
        }
        busy.insert(camera.id)
        picture.retain()
        let id = camera.id, name = camera.name
        // How far behind the lens the picture runs: what the last runs on this camera
        // measured, else about 5 frames. The two crossings cancel any error in it, and
        // measure it again.
        // River Run's Cam 3 measured about 2 frames (0.05 s) on 2026-12-20.
        let lag = Self.measuredLag(camera.id) ?? 0.06
        Task { @MainActor in
            let why = await self.run(id, name, picture, lag: lag, touchUp: touchUp)
            picture.release()
            self.busy.remove(id)
            done?(why)
        }
    }

    @MainActor private func run(_ id: UUID, _ name: String, _ picture: CameraPicture, lag: Double, touchUp: Bool) async -> String? {
        guard let start = await readFocus(id) else { return "\(name) didn't say where its focus is." }
        guard await waitForPicture(picture) else { return "No picture from \(name) to focus with." }
        ptz.autoFocus(false, camera: id)
        var brain = FocusScanBrain()
        brain.lag = lag
        let t0 = Date()
        func now() -> Double { Date().timeIntervalSince(t0) }
        var result: String?? = nil
        // A "go to" waiting for the lens to stop: PTZOptics drop a direct focus sent while
        // the lens is still running (River Run's Cam 3 coasted 40 units past focus and
        // stayed there). So stop, wait until it has, then send it, and check it got there.
        var goal: (p: Int, sent: Date?, tries: Int)?
        var lastPos: Int?
        var still = 0
        // Everything that happens goes to ~/Library/Logs/CueVideo/focus.csv (the run before
        // is kept as focus-previous.csv), to see what a real lens and picture do.
        let log = FocusLog(camera: name + (touchUp ? " (touch-up after zoom)" : ""), start: start, lag: lag)
        defer { log.close() }
        func obey(_ cmds: [FocusScanBrain.Command]) {
            for c in cmds {
                log.row(now(), "command", "\(c)", brain.phaseName)
                switch c {
                case .drive(let v): goal = nil; ptz.driveFocus(v, camera: id)
                case .go(let p): ptz.driveFocus(0, camera: id); goal = (p, nil, 0); still = 0
                case .done(let p):
                    result = .some(nil)
                    FocusFollow.shared.learned(id, focus: p)
                case .failed(let why): result = .some("Couldn't find focus on \(name) (\(why)). It's left on the sharpest picture seen.")
                }
            }
        }
        // Every new frame is scored as it arrives.
        // Every frame the camera sends is scored, off the main thread; one arriving while
        // the last is still being scored is skipped, so the scores never fall behind.
        var scoring = false
        var frames = 0, skipped = 0
        let sub = picture.allFrames.sink { img in
            guard result == nil else { return }
            let t = now()
            frames += 1
            guard !scoring else { skipped += 1; return }
            scoring = true
            Self.scorer.async {
                let score = Self.focusScore(img)
                let took = Int((now() - t) * 1000)
                DispatchQueue.main.async {
                    scoring = false
                    guard result == nil else { return }
                    log.row(t, "frame", String(format: "%.2f", score), "lens \(brain.position(at: t - lag)) \(img.width)x\(img.height) scored in \(took) ms")
                    obey(brain.frame(score, at: t))
                }
            }
        }
        defer { sub.cancel() }
        obey(touchUp ? brain.startTouchUp(at: now(), position: start) : brain.start(at: now(), position: start))
        // Sends a waiting "go to" once the lens has stopped, and again if it didn't arrive.
        func steer(_ p: Int) {
            defer { lastPos = p }
            guard var g = goal else { return }
            if abs(p - g.p) <= 2 { goal = nil; return }
            still = lastPos.map { abs($0 - p) <= 1 ? still + 1 : 0 } ?? 0
            let waited = g.sent.map { Date().timeIntervalSince($0) } ?? .infinity
            // Stopped (two reads alike) and not already on its way from our last send.
            guard still >= 1, waited > 0.25 else { return }
            if g.tries >= 6 { log.row(now(), "steer", "gave up", "lens at \(p), wanted \(g.p)"); goal = nil; return }
            g.sent = Date(); g.tries += 1
            goal = g
            log.row(now(), "steer", "go \(g.p)", "lens at \(p), try \(g.tries)")
            ptz.moveFocus(g.p, camera: id)
        }
        // Where the lens is, as often as the camera answers.
        while result == nil {
            guard ptz.cameras.contains(where: { $0.id == id }) else { ptz.driveFocus(0, camera: id); return "\(name) was removed." }
            let asked = now()
            if let p = await readFocus(id) {
                log.row(now(), "position", "\(p)", "answered in \(Int((now() - asked) * 1000)) ms")
                steer(p)
                obey(brain.position(p, at: now()))
            } else {
                log.row(now(), "position", "", "no answer")
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
            if now() > 15 {
                // The brain stops itself at 12 s; this is only if the camera stopped answering.
                ptz.driveFocus(0, camera: id)
                if let b = brain.sharpestSeen { ptz.moveFocus(b.position, camera: id) }
                return "Focusing \(name) took too long; left on the sharpest spot seen."
            }
        }
        // Make sure it lands where it decided, however the camera took the last command.
        let landing = now()
        while goal != nil, now() - landing < 3 {
            if let p = await readFocus(id) { log.row(now(), "position", "\(p)", "landing"); steer(p) }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if let g = goal {
            log.row(now(), "end", "not landed", "wanted \(g.p)")
            return "\(name)'s lens didn't go where focus is (\(g.p))."
        }
        log.row(now(), "end", "\(frames) frames", "\(skipped) skipped while scoring")
        if let m = brain.measuredLag {
            log.row(now(), "delay", String(format: "%.3f", m), String(format: "picture delay measured (used %.3f)", lag))
            Self.remember(lag: m, for: id)
        }
        return result ?? nil
    }

    private static let scorer = DispatchQueue(label: "focus-score", qos: .userInteractive)

    /// The picture delay measured on a camera's recent runs (a running average, so one odd
    /// run can't throw it far).
    static func measuredLag(_ id: UUID) -> Double? {
        let k = "focusDelay.\(id.uuidString)"
        guard UserDefaults.standard.object(forKey: k) != nil else { return nil }
        return UserDefaults.standard.double(forKey: k)
    }

    static func remember(lag m: Double, for id: UUID) {
        guard (0.03...0.8).contains(m) else { return }
        let v = measuredLag(id).map { 0.6 * $0 + 0.4 * m } ?? m
        UserDefaults.standard.set(v, forKey: "focusDelay.\(id.uuidString)")
    }

    @MainActor private func readFocus(_ id: UUID) async -> Int? {
        await withCheckedContinuation { c in ptz.readFocus(camera: id) { c.resume(returning: $0) } }
    }

    @MainActor private func waitForPicture(_ p: CameraPicture) async -> Bool {
        for _ in 0..<40 {
            if p.liveImage != nil { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// The mean without the highest and lowest, so one noisy or stale frame can't decide.
    static func trimmedMean(_ v: [Double]) -> Double {
        guard v.count > 2 else { return v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
        let s = v.sorted().dropFirst().dropLast()
        return s.reduce(0, +) / Double(s.count)
    }

    /// How sharp a picture is for focusing: mostly the middle half of the picture, read at
    /// close to full detail (the last touch of focus is in fine detail that shrinking the
    /// whole picture threw away), plus a little of the whole picture for when the subject is
    /// off center.
    static func focusScore(_ img: CGImage) -> Double {
        let w = img.width, h = img.height
        let crop = CGRect(x: w / 4, y: h / 4, width: w / 2, height: h / 2)
        let middle = img.cropping(to: crop).map { sharpness($0, width: min(640, $0.width), height: min(360, $0.height)) } ?? 0
        return 0.8 * middle + 0.2 * sharpness(img, width: 320, height: 180)
    }

    /// The Focus button: the camera's own one-push focus where it works (Canon), otherwise
    /// focusing from the picture.
    static func focusOnce(_ id: UUID?, done: ((String?) -> Void)? = nil) {
        let ptz = Booth.shared.ptz
        guard let id = id ?? ptz.selected, let cam = ptz.cameras.first(where: { $0.id == id }) else { done?("No camera."); return }
        if ptz.focusesFromPicture(id), CameraPicture.of(cam, role: .monitor) != nil { shared.focus(cam, done: done) }
        else { ptz.focusOnce(camera: id); done?(nil) }
    }

    /// `count` positions evenly across a range, ends included.
    static func positions(in r: ClosedRange<Int>, count: Int) -> [Int] {
        guard count > 1, r.upperBound > r.lowerBound else { return [r.lowerBound] }
        return (0..<count).map { r.lowerBound + (r.upperBound - r.lowerBound) * $0 / (count - 1) }
    }

    /// How sharp a picture is: the strength of its strongest edges (the mean of the top 1%
    /// of edge strengths, Sobel, on a 480 by 270 grey copy of the whole picture). A dim stage
    /// is mostly noise and dark wall, which swamped a whole-picture average (River Run's
    /// Cam 4 at 24 of 255 brightness); the few real edges, a light stand or a person, stand
    /// well clear of the noise only when in focus.
    static func sharpness(_ img: CGImage, width w: Int = 480, height h: Int = 270) -> Double {
        guard w > 2, h > 2 else { return 0 }
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        // A count of each edge strength (|gx| + |gy| is at most 2040), then the top 1%.
        var hist = [Int](repeating: 0, count: 2041)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let a = Int(px[i - w - 1]), b = Int(px[i - w]), c = Int(px[i - w + 1])
                let d = Int(px[i - 1]), f = Int(px[i + 1])
                let g = Int(px[i + w - 1]), k = Int(px[i + w]), l = Int(px[i + w + 1])
                let gx = (c + 2 * f + l) - (a + 2 * d + g)
                let gy = (g + 2 * k + l) - (a + 2 * b + c)
                hist[min(2040, abs(gx) + abs(gy))] += 1
            }
        }
        var want = max(1, (w - 2) * (h - 2) / 100), taken = 0, sum = 0
        for v in stride(from: 2040, through: 0, by: -1) where want > 0 && hist[v] > 0 {
            let n = min(want, hist[v]); sum += n * v; taken += n; want -= n
        }
        return taken == 0 ? 0 : Double(sum) / Double(taken)
    }
}

/// A focus run, row by row, for working out what a real lens and picture do.
final class FocusLog {
    private var handle: FileHandle?

    init(camera: String, start: Int, lag: Double) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CueVideo")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("focus.csv"), prev = dir.appendingPathComponent("focus-previous.csv")
        try? FileManager.default.removeItem(at: prev)
        try? FileManager.default.moveItem(at: file, to: prev)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        handle = try? FileHandle(forWritingTo: file)
        row(0, "start", camera, "focus \(start), picture lag \(lag) s, \(Date())")
    }

    func row(_ t: Double, _ kind: String, _ a: String, _ b: String) {
        let line = String(format: "%.3f", t) + ",\(kind),\(a.replacingOccurrences(of: ",", with: ";")),\(b.replacingOccurrences(of: ",", with: ";"))\n"
        handle?.write(Data(line.utf8))
    }

    func close() { try? handle?.close(); handle = nil }
}
