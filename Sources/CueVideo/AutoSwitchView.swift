import SwiftUI

/// Off, Suggest and Auto, above the take buttons, with what it's doing and a countdown.
/// Suggest lines shots up on Next for the volunteer to take; Auto takes them too.
struct AutoSwitchBar: View {
    @ObservedObject var auto = AutoSwitch.shared

    static let width: CGFloat = 121 * 2 + T.s2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: T.s2) {
                ForEach(DirectorMode.allCases) { m in
                    PanelButton(title: m.label.uppercased(), subtitle: subtitle(m),
                                lit: auto.mode == m && m != .off ? T.accent : nil,
                                width: (Self.width - 2 * T.s2) / 3, height: 40, titleSize: 12) { auto.mode = m }
                        .help(help(m))
                }
            }
            if auto.mode != .off {
                TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
                    let left = auto.due.map { max(0, Int($0.timeIntervalSince(ctx.date).rounded(.up))) }
                    let when = left.map { auto.mode == .suggest ? " · swaps in \($0) s" : " · takes in \($0) s" } ?? ""
                    Text(auto.note + when)
                        .font(.sans(11)).foregroundStyle(T.inkSubtle).lineLimit(2)
                        .frame(width: Self.width, alignment: .leading)
                }
            }
            Menu {
                Picker("Suggest: swap a shot not taken after", selection: $auto.settings.hold) {
                    ForEach([5.0, 8, 12, 20], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                }
                Picker("Auto: each shot lasts", selection: Binding(
                    get: { Self.lengths.first { $0.1 == auto.settings.shortest && $0.2 == auto.settings.longest }?.0 ?? "Custom" },
                    set: { name in
                        if let l = Self.lengths.first(where: { $0.0 == name }) {
                            auto.settings.shortest = l.1; auto.settings.longest = l.2
                        }
                    })) {
                    ForEach(Self.lengths, id: \.0) { Text($0.0).tag($0.0) }
                }
            } label: {
                Text("Timing").font(.sans(11)).foregroundStyle(T.inkSubtle)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("How long Suggest leaves a shot on Next, and how long Auto keeps each shot on Live.")
        }
    }

    static let lengths: [(String, Double, Double)] = [
        ("Short: 5 to 10 seconds", 5, 10), ("Medium: 7 to 15 seconds", 7, 15), ("Long: 12 to 25 seconds", 12, 25),
    ]

    func subtitle(_ m: DirectorMode) -> String {
        switch m { case .off: "YOU SWITCH"; case .suggest: "YOU TAKE"; case .auto: "IT TAKES" }
    }

    func help(_ m: DirectorMode) -> String {
        switch m {
        case .off: "Switch by hand. Cameras only move when you move them."
        case .suggest: "Lines up shots on Next and moves the other cameras to fresh shots, one at a time. Take the ones you like; one not taken is swapped for another. Never moves the camera on Live."
        case .auto: "Lines up shots and takes them itself, with a fade. Never moves the camera on Live. Put something on Next yourself and it takes that instead."
        }
    }
}
