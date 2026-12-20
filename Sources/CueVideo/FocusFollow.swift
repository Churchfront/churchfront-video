import Foundation
import CueATEM

/// Where a camera's focus should be at each zoom, learned from where focus landed sharp.
/// Pure, so it can be tested.
///
/// Older PTZOptics in manual focus don't move the focus when they zoom, so a sharp shot goes
/// soft as it zooms. Each time focus lands sharp (the Focus button, or a touch-up) the zoom
/// and focus pair is kept. While the camera zooms, focus is moved by how much the learned
/// curve changes between the zoom it was sharp at and the zoom now: the curve's shape comes
/// from all the pairs, and where it sits comes from the latest sharp spot (the person may be
/// nearer or farther than when the other pairs were learned).
struct FocusCurve: Codable, Equatable {
    struct Point: Codable, Equatable { var zoom: Int; var focus: Int }
    private(set) var points: [Point] = []
    /// The latest sharp spot: what the prediction is measured from.
    private(set) var anchor: Point?

    /// Pairs closer in zoom than this replace each other.
    static let sameZoom = 150

    mutating func learn(zoom: Int, focus: Int) {
        points.removeAll { abs($0.zoom - zoom) < Self.sameZoom }
        points.append(Point(zoom: zoom, focus: focus))
        points.sort { $0.zoom < $1.zoom }
        if points.count > 40 { points.remove(at: points.indices.dropFirst().dropLast().randomElement() ?? 1) }
        anchor = Point(zoom: zoom, focus: focus)
    }

    /// Focus moved by hand (the wheel) at a zoom: the new sharp spot, but not learned (it
    /// may not be sharp).
    mutating func moved(zoom: Int, focus: Int) { anchor = Point(zoom: zoom, focus: focus) }

    /// The curve at a zoom: straight lines between the learned pairs, flat past the ends.
    func curve(_ z: Int) -> Double? {
        guard let first = points.first, let last = points.last else { return nil }
        if z <= first.zoom { return Double(first.focus) }
        if z >= last.zoom { return Double(last.focus) }
        let i = points.lastIndex { $0.zoom <= z }!
        let a = points[i], b = points[i + 1]
        return Double(a.focus) + Double(b.focus - a.focus) * Double(z - a.zoom) / Double(b.zoom - a.zoom)
    }

    /// Where focus should be at this zoom. Nil until there's a sharp spot and at least two
    /// pairs far enough apart in zoom to show the curve.
    func focus(at z: Int) -> Int? {
        guard let a = anchor, points.count >= 2, let now = curve(z), let then = curve(a.zoom) else { return nil }
        return Int((Double(a.focus) + now - then).rounded())
    }
}

/// Keeps the PTZOptics' focus with their zoom: reads each camera's zoom several times a
/// second and moves the focus along the learned curve while it zooms. Once the zoom stops,
/// a camera not on Live gets a quick touch-up (about a second of slow crossings around
/// where focus should be), which also teaches the curve. On Live it only follows the curve,
/// so the picture never visibly hunts on air.
final class FocusFollow {
    static let shared = FocusFollow()

    private var curves: [UUID: FocusCurve] = [:]
    private var lastZoom: [UUID: Int] = [:]
    /// A zoom change waiting for a touch-up: when the zoom last moved.
    private var zoomMovedAt: [UUID: Date] = [:]
    private var reading: Set<UUID> = []
    private var lastTouchUp: [UUID: Date] = [:]
    /// When each camera's zoom was last read: every 0.15 s while it's zooming or just has,
    /// otherwise once a second, so a camera isn't asked seven questions a second all service.
    private var lastRead: [UUID: Date] = [:]
    private var timer: Timer?
    private var ptz: PTZController { Booth.shared.ptz }

    private init() {
        if let d = UserDefaults.standard.data(forKey: "focusCurves"),
           let c = try? JSONDecoder().decode([String: FocusCurve].self, from: d) {
            for (k, v) in c { if let id = UUID(uuidString: k) { curves[id] = v } }
        }
    }

    func attach() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func save() {
        let c = Dictionary(uniqueKeysWithValues: curves.map { ($0.key.uuidString, $0.value) })
        if let d = try? JSONEncoder().encode(c) { UserDefaults.standard.set(d, forKey: "focusCurves") }
    }

    /// Focus landed sharp at this zoom.
    func learned(_ id: UUID, focus: Int) {
        ptz.readZoom(camera: id) { [weak self] z in
            DispatchQueue.main.async {
                guard let self, let z else { return }
                self.curves[id, default: FocusCurve()].learn(zoom: z, focus: focus)
                self.lastZoom[id] = z
                self.zoomMovedAt[id] = nil
                self.save()
            }
        }
    }

    /// Focus turned by hand: follow from there.
    func movedByHand(_ id: UUID, focus: Int) {
        guard let z = lastZoom[id] else { return }
        curves[id, default: FocusCurve()].moved(zoom: z, focus: focus)
        zoomMovedAt[id] = nil
    }

    /// For Claude's status: how many zoom and focus pairs each camera has learned.
    func pairs(_ id: UUID) -> Int { curves[id]?.points.count ?? 0 }

    private func tick() {
        let booth = Booth.shared
        let liveInput = booth.atem.state.program[booth.me]
        for c in ptz.cameras where !c.host.isEmpty && !c.ownTracking && ptz.focusesFromPicture(c.id) {
            // Only cameras that have been focused here (they're in manual focus).
            guard curves[c.id]?.anchor != nil, !PictureFocus.shared.busy.contains(c.id), !reading.contains(c.id) else { continue }
            let active = ptz.zooming.contains(c.id) || zoomMovedAt[c.id] != nil
            if !active, let r = lastRead[c.id], Date().timeIntervalSince(r) < 1 { continue }
            lastRead[c.id] = Date()
            reading.insert(c.id)
            ptz.readZoom(camera: c.id) { [weak self] z in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.reading.remove(c.id)
                    guard let z else { return }
                    self.zoomed(c, to: z, live: c.atemInput != nil && c.atemInput == liveInput)
                }
            }
        }
    }

    private func zoomed(_ c: PTZCamera, to z: Int, live: Bool) {
        let id = c.id
        let before = lastZoom[id]
        lastZoom[id] = z
        if let b = before, abs(z - b) > 8 {
            zoomMovedAt[id] = Date()
            if let f = curves[id]?.focus(at: z) { ptz.moveFocus(f, camera: id) }
            return
        }
        // The zoom has stopped: touch up, off Live.
        guard let moved = zoomMovedAt[id], Date().timeIntervalSince(moved) > 0.4 else { return }
        guard !live, lastTouchUp[id].map({ Date().timeIntervalSince($0) > 5 }) ?? true else { return }
        zoomMovedAt[id] = nil
        lastTouchUp[id] = Date()
        PictureFocus.shared.focus(c, touchUp: true)
    }
}
