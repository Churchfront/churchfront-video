import Foundation
import AppKit
import Combine
import IOKit.hid
import CueATEM

/// One Stream Deck in use: the page it's on, what its keys show, and what they do.
final class DeckSession {
    let model: DeckModel
    let keys: DeckKeys
    private(set) var page = 0
    private weak var link: DeckLink?
    /// What each key shows now, so only changed keys are sent.
    private var shown: [Int: DeckFace?] = [:]
    private var down: [Bool]
    /// Hears why a press did nothing, or nil when one worked.
    var problem: (String?) -> Void = { _ in }

    init(model: DeckModel, keys: DeckKeys, link: DeckLink) {
        self.model = model; self.keys = keys; self.link = link
        down = Array(repeating: false, count: model.keys + 2)
    }

    func start(brightness: Int) {
        link?.feature(model.resetMessage)
        self.brightness(brightness)
        shown.removeAll()
        refresh()
    }

    func brightness(_ percent: Int) { link?.feature(model.brightnessMessage(percent)) }

    /// Back to the Elgato logo, when the app quits or lets go of the deck.
    func stop() { link?.feature(model.resetMessage); shown.removeAll() }

    private var layout: [String] { keys.layout(model) }
    private func pages(_ l: [String]) -> Int { max(1, l.count / model.keys) }
    private func id(_ key: Int, _ l: [String]) -> String {
        let i = page * model.keys + key
        return l.indices.contains(i) ? l[i] : ""
    }

    /// Sends the keys whose picture has changed.
    func refresh() {
        let l = layout
        if page >= pages(l) { page = 0 }
        for k in 0..<model.keys {
            var f = keys.face(id(k, l))
            if down[k] { f?.down = true }
            if let old = shown[k], old == f { continue }
            shown[k] = .some(f)
            guard let image = DeckArt.draw(f, pixels: model.pixels) else { continue }
            for m in model.imageMessages(key: k, model.encode(image)) { link?.output(m) }
        }
    }

    /// A message from the deck: which keys are down. A key acts once, as it goes down.
    func heard(_ message: [UInt8]) {
        guard let now = model.pressed(message) else { return }
        let l = layout
        var turn = 0
        for (k, d) in now.enumerated() where d != down[k] {
            down[k] = d
            guard d else { continue }
            if k >= model.keys { turn += k == model.keys ? -1 : 1; continue }
            let what = id(k, l)
            if what == "more" { turn += 1; continue }
            if !what.isEmpty { problem(keys.press(what)) }
        }
        if turn != 0 { let n = pages(l); page = ((page + turn) % n + n) % n }
        refresh()
    }
}

/// Runs every Stream Deck plugged into this Mac: plug one in and its keys appear.
/// The Elgato app can't share a deck, so while it's open the app leaves decks to it.
final class StreamDecks: ObservableObject {
    static let shared = StreamDecks()

    /// The models in use now.
    @Published private(set) var connected: [DeckModel] = []
    /// The Elgato app is open and has the decks.
    @Published private(set) var elgatoOpen = false
    @Published private(set) var problem: String?
    /// An Elgato device that's plugged in but isn't one the app knows.
    @Published private(set) var unknown: String?

    private static let elgatoApp = "com.elgato.StreamDeck"
    private var manager: IOHIDManager?
    private var decks: [(usb: USBDeck, session: DeckSession)] = []
    private var watch = Set<AnyCancellable>()
    private lazy var keys = DeckKeys()

    func start() {
        guard watch.isEmpty else { return }
        let booth = Booth.shared
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.publisher(for: n).receive(on: RunLoop.main).sink { [weak self] _ in self?.sync() }.store(in: &watch)
        }
        // A deck forgets its pictures while the Mac sleeps.
        ws.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            self?.decks.forEach { $0.session.start(brightness: booth.store.config.streamDeck.brightness) }
        }.store(in: &watch)
        booth.store.$config.map(\.streamDeck).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] s in
            self?.sync()
            self?.decks.forEach { $0.session.brightness(s.brightness) }
        }.store(in: &watch)
        // Anything a key shows may have changed: look again, at most 20 times a second.
        Publishers.MergeMany(booth.atem.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                             booth.ptz.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                             booth.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                             booth.store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                             BumperPlayer.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                             Preaching.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher())
            .throttle(for: .milliseconds(50), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.decks.forEach { $0.session.refresh() } }.store(in: &watch)
    }

    /// Takes the decks, or lets go of them: by the setting, and whether the Elgato app is open.
    private func sync() {
        elgatoOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.elgatoApp).isEmpty
        let want = Booth.shared.store.config.streamDeck.on && !elgatoOpen
        if want && manager == nil { open() } else if !want && manager != nil { stop(reset: !elgatoOpen) }
    }

    private func open() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: DeckModel.vendor] as CFDictionary)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { c, _, _, d in
            Unmanaged<StreamDecks>.fromOpaque(c!).takeUnretainedValue().plugged(d)
        }, me)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { c, _, _, d in
            Unmanaged<StreamDecks>.fromOpaque(c!).takeUnretainedValue().unplugged(d)
        }, me)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        manager = m
    }

    private func plugged(_ d: IOHIDDevice) {
        guard !decks.contains(where: { CFEqual($0.usb.device, d) }) else { return }
        let product = IOHIDDeviceGetProperty(d, kIOHIDProductIDKey as CFString) as? Int ?? 0
        guard let model = DeckModel.find(product) else {
            let name = IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String ?? "An Elgato device"
            if name.localizedCaseInsensitiveContains("stream deck") { unknown = name }
            return
        }
        let usb = USBDeck(device: d, model: model)
        guard usb.open() else { problem = "macOS wouldn't let the app use the \(model.name). Unplug it and plug it in again."; return }
        problem = nil
        let session = DeckSession(model: model, keys: keys, link: usb)
        session.problem = { [weak self] why in if self?.problem != why { self?.problem = why } }
        usb.heard = { [weak session] m in session?.heard(m) }
        decks.append((usb, session))
        session.start(brightness: Booth.shared.store.config.streamDeck.brightness)
        connected = decks.map(\.usb.model)
    }

    private func unplugged(_ d: IOHIDDevice) {
        unknown = nil
        guard let i = decks.firstIndex(where: { CFEqual($0.usb.device, d) }) else { return }
        decks[i].usb.close()
        decks.remove(at: i)
        connected = decks.map(\.usb.model)
    }

    /// Lets go of every deck. `reset` leaves them showing the Elgato logo.
    func stop(reset: Bool = true) {
        for d in decks { if reset { d.session.stop() }; d.usb.close() }
        decks.removeAll(); connected = []
        if let m = manager {
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
    }
}
