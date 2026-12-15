import SwiftUI
import CueATEM

/// Setup > Stream Deck: whether one is connected, how bright it is, and what each key does.
struct StreamDeckPage: View {
    @EnvironmentObject var store: ConfigStore
    @EnvironmentObject var atem: ATEMClient
    @EnvironmentObject var booth: Booth
    @ObservedObject private var decks = StreamDecks.shared
    @ObservedObject private var bumpers = BumperPlayer.shared
    @ObservedObject private var preaching = Preaching.shared
    @AppStorage("streamDeckSize") private var size = 15
    @State private var page = 0

    private static let sizes: [DeckModel] = [.mini, .neo, .standard, .xl]
    /// The deck plugged in, or else the size picked here.
    private var model: DeckModel { decks.connected.first { $0.keys == size } ?? Self.sizes.first { $0.keys == size } ?? .standard }
    private var keys: DeckKeys { DeckKeys() }

    var body: some View {
        Group { status; layout }
            .frame(maxWidth: 820, alignment: .leading)
            .onAppear { if let m = decks.connected.first { size = m.keys } }
            .onChange(of: decks.connected) { _, c in if let m = c.first { size = m.keys; page = 0 } }
    }

    private var status: some View {
        Card(title: "Connection") {
            HStack(spacing: T.s2) {
                Circle().fill(decks.connected.isEmpty ? T.inkSubtle : T.success).frame(width: 9, height: 9)
                Text(statusText).font(.sans(13, .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            if let p = decks.problem { Text(p).font(.sans(12, .semibold)).foregroundStyle(T.warning) }
            Toggle("Use Stream Decks plugged into this Mac", isOn: Binding(get: { store.config.streamDeck.on }, set: { v in store.update { $0.streamDeck.on = v } }))
                .font(.sans(13)).toggleStyle(.checkbox)
            HStack(spacing: T.s3) {
                Text("Brightness").font(.sans(12, .semibold)).foregroundStyle(T.inkMuted)
                Slider(value: Binding(get: { Double(store.config.streamDeck.brightness) }, set: { v in store.update { $0.streamDeck.brightness = Int(v) } }), in: 5...100, step: 5)
                    .frame(width: 220)
                Text("\(store.config.streamDeck.brightness)%").font(.sans(12)).foregroundStyle(T.inkMuted)
            }
        }
    }

    private var statusText: String {
        if !store.config.streamDeck.on { return "Turned off." }
        if decks.elgatoOpen { return "The Elgato Stream Deck app is open, and only one app can use a Stream Deck. Quit it (its icon in the menu bar > Quit) and the keys appear here by themselves." }
        if !decks.connected.isEmpty { return "Connected: " + decks.connected.map(\.name).joined(separator: ", ") }
        if let u = decks.unknown { return "\(u) is plugged in, but this model isn't supported yet." }
        return "Plug a Stream Deck into this Mac with its USB cable. Its keys appear by themselves."
    }

    private var layout: some View {
        let all = keys.layout(model), pages = max(1, all.count / model.keys), shown = min(page, pages - 1)
        let mine = store.config.streamDeck.layouts["\(model.keys)"] != nil
        return Card(title: "Keys", help: "The standard layout follows Setup: add a source or a bumper and its key appears. Once you change a key here, this layout stays as you set it.") {
            HStack(spacing: T.s3) {
                Segments(items: Self.sizes.map { ("\($0.keys) keys", $0.keys) }, selection: $size)
                if pages > 1 {
                    Button("Page \(shown + 1) of \(pages)") { page = (shown + 1) % pages }.buttonStyle(CueButton())
                }
                Spacer(minLength: 0)
                if mine { Button("Back to the standard layout") { page = 0; store.update { $0.streamDeck.layouts["\(model.keys)"] = nil } }.buttonStyle(CueButton(kind: .quiet)) }
            }
            Text("Click a key to change what it does. This is how it looks on the Stream Deck now.").font(.sans(12)).foregroundStyle(T.inkMuted)
            let side: CGFloat = model.columns > 5 ? 78 : 92
            VStack(spacing: 8) {
                ForEach(0..<model.rows, id: \.self) { r in
                    HStack(spacing: 8) {
                        ForEach(0..<model.columns, id: \.self) { c in
                            key(shown * model.keys + r * model.columns + c, all, side)
                        }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(.black))
        }
    }

    private func key(_ i: Int, _ all: [String], _ side: CGFloat) -> some View {
        let id = all[i]
        return Menu {
            ForEach(keys.choices(), id: \.group) { g in
                Menu(g.group) { ForEach(g.items, id: \.id) { x in Button(x.name) { set(i, x.id, all) } } }
            }
            Divider()
            Button("More (next page)") { set(i, "more", all) }
            Button("Blank") { set(i, "", all) }
        } label: {
            if let img = DeckArt.draw(keys.face(id), pixels: Int(side * 2)) {
                Image(decorative: img, scale: 2).clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.14)))
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(width: side, height: side)
        .accessibilityLabel(id.isEmpty ? "Blank key \(i + 1)" : "Key \(i + 1): \(keys.face(id)?.title ?? id)")
    }

    private func set(_ i: Int, _ id: String, _ all: [String]) {
        store.update { $0.streamDeck.layouts["\(model.keys)"] = DeckKeys.placing(id, at: i, in: all, perPage: model.keys) }
    }
}

extension DeckKeys {
    /// The layout with one key changed. A More key on the only page adds a second page, with
    /// More in the same place so there's a way back.
    static func placing(_ id: String, at i: Int, in all: [String], perPage: Int) -> [String] {
        var out = all
        out[i] = id
        if id == "more", out.count <= perPage {
            var second = Array(repeating: "", count: perPage)
            second[i] = "more"
            out += second
        }
        return out
    }
}
