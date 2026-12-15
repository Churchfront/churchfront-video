import SwiftUI
import AppKit
import CueATEM

/// How Stream Decks are set up, in the setup file under `streamDeck`.
struct StreamDeckSetup: Codable, Hashable {
    var on = true
    /// Percent.
    var brightness = 80
    /// Keys chosen by hand, by the deck's number of keys ("15", "32", "8", "6"): what each key
    /// does, row by row, as DeckKeys names them. A longer list is more pages. A size that's
    /// left out gets the standard layout, made from the sources, keys and bumpers in Setup.
    var layouts: [String: [String]] = [:]

    init() {}
    private enum Keys: String, CodingKey { case on, brightness, layouts }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        brightness = min(100, max(5, try c.decodeIfPresent(Int.self, forKey: .brightness) ?? 80))
        layouts = try c.decodeIfPresent([String: [String]].self, forKey: .layouts) ?? [:]
    }
}

/// What a key looks like. Two equal faces are the same picture, so it isn't sent again.
struct DeckFace: Equatable, Hashable {
    enum Tone { case plain, live, next, busy, take, video, dim }
    var title = ""
    var caption = ""
    var icon: String? = nil
    var tone = Tone.plain
    /// Held down now.
    var down = false
}

/// What Stream Deck keys do and show. A key is named by a word or a word and a name:
/// fade, cut, black, preaching, more (the next page), source:3 (puts input 3 on Next),
/// key:Lower thirds, bumper:Welcome, shot:1 (the camera on Next's first saved place),
/// mute:1001 (an audio input), macro:Preaching On. Empty is a blank key.
final class DeckKeys {
    let booth: Booth
    let bumpers: BumperPlayer
    let preaching: Preaching
    /// The setup to use; tests bring their own.
    private let setup: () -> CueConfig

    init(booth: Booth = .shared, bumpers: BumperPlayer = .shared, preaching: Preaching = .shared, setup: (() -> CueConfig)? = nil) {
        self.booth = booth; self.bumpers = bumpers; self.preaching = preaching
        self.setup = setup ?? { booth.store.config }
    }

    private var sources: [VolunteerSource] {
        let c = setup()
        return c.sources.isEmpty ? c.cameras.compactMap(\.atemInput).map { VolunteerSource(input: $0) } : c.sources
    }

    private func sourceName(_ input: Int) -> String {
        if let l = setup().sources.first(where: { $0.input == input })?.label, !l.isEmpty { return l }
        return booth.store.label(input, booth.atem.state)
    }

    /// The switcher is there to take commands (the real one, or offline mode's pretend one).
    var ready: Bool { booth.atem.simulated || booth.atem.link == .online }

    // MARK: Layout

    /// The keys for a deck, row by row; more than one page's worth when they don't fit.
    func layout(_ model: DeckModel) -> [String] {
        if let mine = setup().streamDeck.layouts["\(model.keys)"], !mine.isEmpty {
            let pages = (mine.count + model.keys - 1) / model.keys
            return mine + Array(repeating: "", count: pages * model.keys - mine.count)
        }
        return standard(model)
    }

    /// Fade and Cut at the bottom left of every page, with the sources, then the on/off
    /// buttons, then the bumpers filling the rest. Black comes last, away from Fade and Cut.
    func standard(_ model: DeckModel) -> [String] {
        let c = setup()
        var flow = sources.map { "source:\($0.input)" } + c.keys.map { "key:\($0.label)" }
        if preaching.macros != nil { flow.append("preaching") }
        if !c.freeshow.host.isEmpty { flow += c.freeshow.bumpers.map { "bumper:\($0.name)" } }
        flow.append("black")
        let n = model.keys, fade = n - model.columns, cut = fade + 1
        // The Neo has its own page buttons, so it needs no More key.
        let onePage = flow.count <= n - 2
        let more = onePage || model.pageKeys ? nil : n - 1
        var out: [String] = []
        repeat {
            for i in 0..<n {
                if i == fade { out.append("fade") } else if i == cut { out.append("cut") } else if i == more { out.append("more") }
                else { out.append(flow.isEmpty ? "" : flow.removeFirst()) }
            }
        } while !flow.isEmpty
        return out
    }

    /// Everything a key can be set to, in groups, for Setup.
    func choices() -> [(group: String, items: [(id: String, name: String)])] {
        let c = setup(), s = booth.atem.state
        var out: [(group: String, items: [(id: String, name: String)])] = [
            ("Take", [("fade", "Fade"), ("cut", "Cut"), ("black", "Black")]),
            ("Put on Next", sources.map { ("source:\($0.input)", sourceName($0.input)) }),
        ]
        var onOff = c.keys.map { ("key:\($0.label)", $0.label) }
        if preaching.macros != nil { onOff.append(("preaching", "Preaching")) }
        out.append(("On / Off", onOff))
        out.append(("Stream videos", c.freeshow.bumpers.map { ("bumper:\($0.name)", $0.name) }))
        out.append(("Camera on Next", (1...8).map { ("shot:\($0)", "Saved shot \($0)") }))
        out.append(("Mute", AudioChannels.list(c.audio, s.audio).map { ("mute:\($0.input)", AudioChannels.name($0, s, booth.store)) }))
        out.append(("Macros", s.macros.keys.sorted().map { ("macro:\(s.macros[$0] ?? "")", s.macros[$0] ?? "") }.filter { !$0.1.isEmpty }))
        return out.filter { !$0.items.isEmpty }
    }

    // MARK: Faces

    /// What a key shows now. Nil is a blank key.
    func face(_ id: String) -> DeckFace? {
        guard !id.isEmpty else { return nil }
        if id == "more" { return DeckFace(title: "More", icon: "arrow.right") }
        guard var f = lit(id) else { return DeckFace(title: Self.split(id).name, caption: "MISSING", tone: .dim) }
        // Nothing to run: say so, rather than look ready.
        if !ready { f.tone = .dim; f.caption = "NO SWITCHER" }
        return f
    }

    private func lit(_ id: String) -> DeckFace? {
        let s = booth.atem.state, me = booth.me, c = setup()
        let (kind, name) = Self.split(id)
        switch kind {
        case "fade":
            let on = s.inTransition[me] ?? false
            return DeckFace(title: "Fade", caption: on ? "FADING" : "", tone: .take)
        case "cut": return DeckFace(title: "Cut", tone: .take)
        case "black":
            let on = s.ftbBlack[me] ?? false, going = s.ftbInTransition[me] ?? false
            return DeckFace(title: "Black", caption: on ? "IN BLACK" : (going ? "FADING" : "OFF"), icon: "power", tone: on || going ? .live : .plain)
        case "source":
            guard let i = Int(name) else { return nil }
            let live = s.program[me] == i, next = s.preview[me] == i
            return DeckFace(title: sourceName(i), caption: live ? "LIVE" : (next ? "NEXT" : ""), tone: live ? .live : (next ? .next : .plain))
        case "key":
            guard let k = key(name, c) else { return nil }
            let on = k.isOn(s)
            return DeckFace(title: k.label, caption: on ? "ON AIR" : "OFF", icon: "power", tone: on ? .live : .plain)
        case "preaching":
            guard let m = preaching.macros else { return nil }
            let running = s.macroRunning == m.on || s.macroRunning == m.off
            return DeckFace(title: "Preaching", caption: running ? "RUNNING" : (preaching.on ? "ON" : "OFF"), icon: "power",
                            tone: running ? .busy : (preaching.on ? .live : .plain))
        case "bumper":
            guard let b = bumper(name, c) else { return nil }
            guard bumpers.current?.id == b.id else { return DeckFace(title: b.name, icon: b.loop ? "repeat" : "play.fill", tone: .video) }
            switch bumpers.phase {
            case .starting: return DeckFace(title: b.name, caption: "STARTING", icon: "stop.fill", tone: .busy)
            case .ending: return DeckFace(title: b.name, caption: "ENDING", icon: "stop.fill", tone: .busy)
            default:
                let t = Int((bumpers.timeLeft ?? 0).rounded(.up))
                return DeckFace(title: b.name, caption: b.loop ? "LOOPING" : String(format: "%d:%02d", t / 60, t % 60), icon: "stop.fill", tone: .live)
            }
        case "shot":
            guard let n = Int(name), n > 0 else { return nil }
            guard let cam = booth.cameraOnNext, let item = shot(n, cam) else { return DeckFace(title: "Shot \(n)", icon: "camera", tone: .dim) }
            return DeckFace(title: Self.name(item), caption: cam.name.uppercased(), icon: "camera", tone: onLive(cam) ? .dim : .plain)
        case "mute":
            guard let i = Int(name), let a = s.audio[i] else { return nil }
            let label = AudioChannels.name(AudioChannels.list(c.audio, s.audio).first { $0.input == i } ?? AudioChannel(input: i), s, booth.store)
            return DeckFace(title: label, caption: a.mix == 0 ? "MUTED" : "ON", icon: a.mix == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            tone: a.mix == 0 ? .busy : .plain)
        case "macro":
            guard let m = macro(name) else { return nil }
            return DeckFace(title: name, caption: s.macroRunning == m ? "RUNNING" : "", icon: "wand.and.stars", tone: s.macroRunning == m ? .busy : .plain)
        default: return nil
        }
    }

    // MARK: Presses

    /// Does what the key's button on the Operate page does. Returns why not, if it couldn't.
    @discardableResult func press(_ id: String) -> String? {
        guard !id.isEmpty, id != "more" else { return nil }
        guard ready else { return "The switcher isn't connected." }
        let atem = booth.atem, s = atem.state, me = booth.me, c = setup()
        let (kind, name) = Self.split(id)
        switch kind {
        case "fade": booth.fade()
        case "cut": booth.cut()
        case "black": atem.fadeToBlack(me: me)
        case "source":
            guard let i = Int(name) else { return "No such source." }
            atem.setPreview(i, me: me)
        case "key":
            guard let k = key(name, c) else { return "\(name) isn't in Setup any more." }
            k.toggle(atem)
        case "preaching":
            // As on the Operate page: not while a macro is still running.
            guard s.macroRunning == nil else { return "A macro is still running." }
            guard preaching.toggle() else { return "The switcher has no Preaching On and Off macros." }
        case "bumper":
            guard let b = bumper(name, c) else { return "\(name) isn't in Setup any more." }
            if bumpers.current?.id == b.id { bumpers.stop() } else if bumpers.phase != .ending { bumpers.play(b) }
        case "shot":
            guard let n = Int(name), let cam = booth.cameraOnNext, let item = shot(n, cam) else { return "No saved shot there for the camera on Next." }
            // A camera on air never moves from here; the Operate page asks first.
            guard !onLive(cam) else { return "\(cam.name) is on Live." }
            ShotDeckState.shared.go(item, camera: cam, booth.ptz)
        case "mute":
            guard let i = Int(name), let a = s.audio[i] else { return "No such audio input." }
            atem.setAudioMix(i, a.mix == 0 ? 1 : 0)
        case "macro":
            guard let m = macro(name) else { return "The switcher has no macro called \(name)." }
            atem.runMacro(m)
        default: return "Unknown key \(id)."
        }
        return nil
    }

    // MARK: Finding things

    static func split(_ id: String) -> (kind: String, name: String) {
        guard let i = id.firstIndex(of: ":") else { return (id, id) }
        return (String(id[..<i]), String(id[id.index(after: i)...]))
    }
    private func key(_ label: String, _ c: CueConfig) -> KeyButton? { c.keys.first { $0.label == label } }
    private func bumper(_ name: String, _ c: CueConfig) -> Bumper? { c.freeshow.bumpers.first { $0.name == name } }
    private func macro(_ name: String) -> Int? { booth.atem.state.macros.filter { $0.value == name }.keys.min() }
    private func shot(_ n: Int, _ cam: PTZCamera) -> DeckItem? {
        let items = ShotDeckState.shared.items(cam, booth.ptz)
        return items.indices.contains(n - 1) ? items[n - 1] : nil
    }
    private func onLive(_ cam: PTZCamera) -> Bool { (booth.atem.state.tally[cam.atemInput ?? -1] ?? 0) & 1 != 0 }
    private static func name(_ i: DeckItem) -> String {
        switch i { case .shot(let s): return s.name; case .preset(_, let n): return n }
    }
}

/// Draws a key's picture.
enum DeckArt {
    static func draw(_ face: DeckFace?, pixels: Int) -> CGImage? {
        let p = CGFloat(pixels)
        guard let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.setFillColor(.black); c.fill(CGRect(x: 0, y: 0, width: p, height: p))
        guard let face else { return c.makeImage() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }

        let (fill, ink, line) = colors(face.tone)
        let box = NSBezierPath(roundedRect: NSRect(x: p * 0.03, y: p * 0.03, width: p * 0.94, height: p * 0.94), xRadius: p * 0.12, yRadius: p * 0.12)
        fill.setFill(); box.fill()
        let edge = face.down ? NSColor.white : line
        if let edge { edge.setStroke(); box.lineWidth = face.down ? p * 0.07 : p * 0.03; box.stroke() }

        // Name in the middle, with the icon above it and the state below.
        let hasIcon = face.icon != nil, hasCaption = !face.caption.isEmpty
        let top = p * (hasIcon ? 0.66 : 0.9), bottom = p * (hasCaption ? 0.29 : 0.1)
        if let icon = face.icon,
           let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: p * 0.17, weight: .bold).applying(.init(paletteColors: [ink]))) {
            img.draw(in: NSRect(x: (p - img.size.width) / 2, y: p * 0.78 - img.size.height / 2, width: img.size.width, height: img.size.height))
        }
        text(face.title.uppercased(), in: NSRect(x: p * 0.07, y: bottom, width: p * 0.86, height: top - bottom), size: p * 0.23, smallest: p * 0.125, color: ink)
        if hasCaption { text(face.caption, in: NSRect(x: p * 0.06, y: p * 0.08, width: p * 0.88, height: p * 0.2), size: p * 0.14, smallest: p * 0.1, color: ink.withAlphaComponent(0.85)) }
        return c.makeImage()
    }

    private static func colors(_ t: DeckFace.Tone) -> (NSColor, NSColor, NSColor?) {
        func gray(_ w: CGFloat) -> NSColor { NSColor(srgbRed: w, green: w, blue: w * 1.08, alpha: 1) }
        switch t {
        case .plain: return (gray(0.17), .white, nil)
        case .live: return (NSColor(T.program), .white, nil)
        case .next: return (NSColor(T.preview), .black, nil)
        case .busy: return (NSColor(T.warning), .black, nil)
        case .take: return (gray(0.3), .white, NSColor(T.program))
        case .video: return (gray(0.17), .white, NSColor(T.accent))
        case .dim: return (gray(0.08), gray(0.42), nil)
        }
    }

    /// Centred text, as large as fits without breaking a word.
    private static func text(_ s: String, in r: NSRect, size: CGFloat, smallest: CGFloat, color: NSColor) {
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byWordWrapping
        func attrs(_ z: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: NSFont.systemFont(ofSize: z, weight: .bold), .foregroundColor: color, .paragraphStyle: style]
        }
        var z = size, h: CGFloat = 0
        while true {
            let a = attrs(z)
            h = (s as NSString).boundingRect(with: NSSize(width: r.width, height: 1000), options: .usesLineFragmentOrigin, attributes: a).height
            let widest = s.split(separator: " ").map { (String($0) as NSString).size(withAttributes: a).width }.max() ?? 0
            if (h <= r.height && widest <= r.width) || z <= smallest { break }
            z -= 0.5
        }
        (s as NSString).draw(with: NSRect(x: r.minX, y: r.midY - min(h, r.height) / 2, width: r.width, height: min(h, r.height)),
                             options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs(z))
    }
}
