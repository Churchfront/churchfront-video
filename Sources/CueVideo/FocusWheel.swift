import SwiftUI
import AppKit
import CueATEM

/// Turning a camera's focus by hand, like a lens's focus ring. For VISCA cameras (PTZOptics),
/// whose focus can be read and set by position. A turn puts the camera in manual focus, reads
/// where the lens is, and then sends each new position, at most about fourteen a second (the
/// newest wins), so the lens follows the wheel without a backlog of steps. The lens stops at
/// its own end, which moves with the zoom, so every turn starts from a fresh read.
final class FocusRing: ObservableObject {
    static let shared = FocusRing()
    /// Focus units per point of drag. The lens's range is about 0x2000 at wide zoom, so end to
    /// end is about fifteen lengths of the wheel: a drag across it is a deliberate turn, and a
    /// long zoom, where a few units show, isn't thrown out of focus by a flick. (Was 12, times
    /// the camera speed dial: far too quick at River Run, 2026-12-20.)
    static let unitsPerPoint = 4.0
    /// Fine focus (the Fine switch, or Option held) turns a fifth as far.
    static let fineShare = 0.2
    /// One click of the ‹ › buttons, in points of drag: 8 units, or 1.6 in fine.
    static let notchPoints = 2.0
    /// The furthest position asked for. Further than any lens goes; it stops at its end.
    static let top = 0x2000

    /// The camera being turned right now, for lighting up its wheel.
    @Published private(set) var turning: UUID?
    private var camera: UUID?
    /// Where the lens is, as far as we know: nil until the read at the start of a turn answers.
    private var position: Double?
    /// Turning done before that read answered, added once it does.
    private var owed = 0.0
    private var lastSent: Int?
    private var lastSendAt = Date.distantPast
    private var flushQueued = false
    private var scrollEnd: DispatchWorkItem?
    private var ptz: PTZController { Booth.shared.ptz }

    /// Where a turn of `units` from `position` goes: nearer is bigger, held within the lens's range.
    static func next(_ position: Double, _ units: Double) -> Double { min(Double(top), max(0, position + units)) }

    /// Focus units for a drag or scroll of `points`; `fine` is a fifth of that.
    static func units(points: Double, fine: Bool) -> Double { points * unitsPerPoint * (fine ? fineShare : 1) }

    func begin(_ id: UUID) {
        camera = id
        turning = id
        position = nil
        owed = 0
        lastSent = nil
        ptz.autoFocus(false, camera: id)
        ptz.readFocus(camera: id) { [weak self] f in
            guard let self, self.camera == id, self.position == nil, let f else { return }
            self.position = Self.next(Double(f), self.owed)
            self.owed = 0
            self.lastSent = f
            self.flush()
        }
    }

    /// Positive is nearer.
    func turn(_ units: Double) {
        guard camera != nil else { return }
        if let p = position { position = Self.next(p, units); flush() } else { owed += units }
    }

    func end() {
        flush()
        turning = nil
    }

    /// A scroll-wheel or trackpad turn: starts a turn if none is going, and ends it once the
    /// scrolling has paused.
    func scroll(_ id: UUID, _ units: Double) {
        if turning != id { begin(id) }
        turn(units)
        scrollEnd?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.end() }
        scrollEnd = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func flush() {
        guard let id = camera, let p = position else { return }
        let want = Int(p.rounded())
        guard want != lastSent else { return }
        let wait = 0.07 - Date().timeIntervalSince(lastSendAt)
        if wait > 0 {
            guard !flushQueued else { return }
            flushQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.flushQueued = false
                self?.flush()
            }
            return
        }
        lastSendAt = Date()
        lastSent = want
        ptz.moveFocus(want, camera: id)
        FocusFollow.shared.movedByHand(id, focus: want)
    }
}

/// The focus wheel under the Focus button: drag it left for near and right for far, or
/// scroll over it; ‹ and › step a notch. Fine turns it a fifth as far (Option held swaps).
/// It leaves the camera in manual focus.
struct FocusWheel: View {
    let camera: PTZCamera
    @EnvironmentObject var store: ConfigStore
    @AppStorage("focusFine") private var fineSwitch = false
    @ObservedObject private var ring = FocusRing.shared
    @ObservedObject private var focuser = PictureFocus.shared
    /// How far the ribs have rolled, so the ring is seen to turn.
    @State private var phase: CGFloat = 0
    @State private var lastX: CGFloat?

    var body: some View {
        let busy = focuser.busy.contains(camera.id)
        let on = ring.turning == camera.id
        VStack(spacing: 3) {
            Canvas { ctx, size in
                let gap: CGFloat = 6
                var x = phase.truncatingRemainder(dividingBy: gap)
                if x < 0 { x += gap }
                while x < size.width {
                    // Ribs fade toward the sides, like a ring turning away.
                    let across = abs(x / size.width * 2 - 1)
                    ctx.fill(Path(CGRect(x: x, y: 6, width: 1.5, height: size.height - 12)),
                             with: .color(T.inkSubtle.opacity(1 - across * 0.85)))
                    x += gap
                }
            }
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: T.rSM).fill(T.surfaceSunken))
            .overlay(RoundedRectangle(cornerRadius: T.rSM).stroke(on ? T.accent : T.line))
            .background(ScrollCatcher { points in
                phase += points
                ring.scroll(camera.id, -units(points))
            })
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                if lastX == nil { lastX = 0; ring.begin(camera.id) }
                let dx = v.translation.width - (lastX ?? 0)
                lastX = v.translation.width
                phase += dx
                ring.turn(-units(dx))
            }.onEnded { _ in
                lastX = nil
                ring.end()
            })
            HStack(spacing: 4) {
                notch("chevron.left", "Near") { -1 }
                Text("Near")
                Spacer(minLength: 2)
                Button { fineSwitch.toggle() } label: {
                    Text("Fine").font(.sans(10, .semibold))
                        .foregroundStyle(fineSwitch ? T.onAction : T.inkSubtle)
                        .padding(.horizontal, 6).frame(height: 16)
                        .background(Capsule().fill(fineSwitch ? T.accent : Color.clear))
                        .overlay(Capsule().stroke(fineSwitch ? T.accent : T.line))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(fineSwitch ? "Fine focus is on: the wheel turns a fifth as far. Click for normal." : "Fine focus: the wheel turns a fifth as far, for the last touch on a long zoom.")
                Spacer(minLength: 2)
                Text("Far")
                notch("chevron.right", "Far") { 1 }
            }
            .font(.sans(10)).foregroundStyle(T.inkSubtle)
        }
        .opacity(busy ? 0.4 : 1)
        .allowsHitTesting(!busy)
        .help("Focus by hand: drag or scroll left for near, right for far, or click ‹ › for a small step. Fine turns it a fifth as far; Option held swaps. Leaves the camera in manual focus.")
    }

    /// Fine when the switch is on, unless Option is held (and the other way round).
    private var fine: Bool { fineSwitch != NSEvent.modifierFlags.contains(.option) }

    private func units(_ points: CGFloat) -> Double { FocusRing.units(points: Double(points), fine: fine) }

    /// A small step near or far, per click. Positive `way` is far (the wheel's right).
    private func notch(_ icon: String, _ name: String, _ way: @escaping () -> Double) -> some View {
        Button {
            let pts = FocusRing.notchPoints * way()
            phase += pts * 3
            ring.scroll(camera.id, -units(pts))
        } label: {
            Image(systemName: icon).font(.system(size: 9, weight: .bold))
                .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("A small step toward \(name.lowercased())")
    }
}

/// Hands scroll-wheel and trackpad scrolls over the view it sits behind to `onScroll`, in
/// points (positive is right, or down the page), and lets clicks and drags through.
struct ScrollCatcher: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ v: CatcherView, context: Context) { v.onScroll = onScroll }

    final class CatcherView: NSView {
        var onScroll: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, let w = self.window, e.window === w,
                      self.bounds.contains(self.convert(e.locationInWindow, from: nil)) else { return e }
                let d = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? e.scrollingDeltaX : -e.scrollingDeltaY
                // A mouse wheel's notches come as lines, not points.
                self.onScroll?(e.hasPreciseScrollingDeltas ? d : d * 8)
                return nil
            }
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}
