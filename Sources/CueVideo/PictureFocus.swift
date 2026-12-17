import Foundation
import CoreGraphics
import CueATEM

/// Focusing from the picture, for cameras whose own autofocus can't be relied on. Older
/// PTZOptics ignore the one-push focus command in manual focus, and their autofocus doesn't
/// move the lens on a dim stage (River Run, 2026-11-25). So Churchfront Video drives the lens
/// itself: a coarse sweep across its range, then a fine one around the best spot, scoring each
/// position by how sharp the middle of the camera's full-size picture is, and leaves the lens
/// in manual focus on the sharpest. It takes about twelve seconds and is visible on that
/// camera's picture, so it's for the camera on Next.
final class PictureFocus: ObservableObject {
    static let shared = PictureFocus()
    @Published private(set) var busy: Set<UUID> = []

    private var ptz: PTZController { Booth.shared.ptz }

    /// Focuses `camera` from its picture. `done` gets nil when focused, or why not.
    func focus(_ camera: PTZCamera, done: ((String?) -> Void)? = nil) {
        guard !busy.contains(camera.id) else { done?("\(camera.name) is already focusing."); return }
        guard let picture = CameraPicture.of(camera, role: .monitor) else {
            done?("\(camera.name) has no picture in Churchfront Video to focus from. Set its picture in Setup, Cameras.")
            return
        }
        busy.insert(camera.id)
        picture.retain()
        func finish(_ why: String?) {
            picture.release()
            busy.remove(camera.id)
            done?(why)
        }
        ptz.readFocus(camera: camera.id) { [weak self] start in
            guard let self, let start else { finish("\(camera.name) didn't say where its focus is."); return }
            self.waitForPicture(picture, tries: 40) { ok in
                guard ok else { finish("No picture from \(camera.name) to focus with."); return }
                // The lens's far end depends on the zoom: ask for further than it goes, and
                // where it stops is the end. Then sweep from there toward near.
                self.ptz.setFocus(0x2000, camera: camera.id)
                self.settled(camera.id, last: nil, tries: 12) { far in
                    guard let far, far > 100 else { self.ptz.setFocus(start, camera: camera.id); finish("\(camera.name)'s focus didn't move."); return }
                    let range = 0...far
                    let coarse = Self.positions(in: range, count: 13).reversed().map { $0 }
                    self.sweep(camera.id, picture, coarse, settleFirst: 0.6, settle: 0.65) { scores in
                    guard let best = scores.max(by: { $0.score < $1.score }), best.score > 0 else {
                        self.ptz.setFocus(start, camera: camera.id); finish("Couldn't tell what's sharp in \(camera.name)'s picture."); return
                    }
                    let step = far / 12
                    let lo = max(0, best.position - step), hi = min(far, best.position + step)
                    self.sweep(camera.id, picture, Self.positions(in: lo...hi, count: 9).reversed().map { $0 }, settleFirst: 0.6, settle: 0.45) { fine in
                        let pick = (fine + scores).max { $0.score < $1.score } ?? best
                        self.ptz.setFocus(pick.position, camera: camera.id)
                        finish(nil)
                    }
                }
                }
            }
        }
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

    private func waitForPicture(_ p: CameraPicture, tries: Int, _ done: @escaping (Bool) -> Void) {
        if p.liveImage != nil { done(true); return }
        guard tries > 0 else { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.waitForPicture(p, tries: tries - 1, done) }
    }

    /// Visits each position in turn, lets the lens and the picture catch up, and scores it.
    /// Reads the focus until two reads agree (the lens has stopped), then gives that.
    private func settled(_ id: UUID, last: Int?, tries: Int, _ done: @escaping (Int?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.ptz.readFocus(camera: id) { f in
                if let f, f == last { done(f); return }
                if tries <= 0 { done(f); return }
                self.settled(id, last: f, tries: tries - 1, done)
            }
        }
    }

    private func sweep(_ id: UUID, _ p: CameraPicture, _ list: [Int], settleFirst: Double, settle: Double,
                       _ done: @escaping ([(position: Int, score: Double)]) -> Void) {
        var out: [(position: Int, score: Double)] = []
        func visit(_ i: Int) {
            guard i < list.count, sessionsAllow(id) else { done(out); return }
            ptz.setFocus(list[i], camera: id)
            DispatchQueue.main.asyncAfter(deadline: .now() + (i == 0 ? settleFirst : settle)) {
                // Two pictures a moment apart, averaged, so one noisy frame doesn't win.
                let a = p.liveImage.map(Self.sharpness) ?? 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    let b = p.liveImage.map(Self.sharpness) ?? 0
                    out.append((list[i], (a + b) / 2))
                    visit(i + 1)
                }
            }
        }
        visit(0)
    }

    /// Focusing stops if the camera goes away (removed in Setup).
    private func sessionsAllow(_ id: UUID) -> Bool { ptz.cameras.contains { $0.id == id } }

    /// How sharp a picture is: the strength of its strongest edges (the mean of the top 1%
    /// of edge strengths, Sobel, on a 480 by 270 grey copy of the whole picture). A dim stage
    /// is mostly noise and dark wall, which swamped a whole-picture average (River Run's
    /// Cam 4 at 24 of 255 brightness); the few real edges, a light stand or a person, stand
    /// well clear of the noise only when in focus.
    static func sharpness(_ img: CGImage) -> Double {
        let w = 480, h = 270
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
