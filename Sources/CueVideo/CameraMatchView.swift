import SwiftUI
import CueATEM
import CueDesign

/// Setup → Cameras: match the cameras' color and brightness to one camera by their pictures,
/// and put them back as they were.
struct MatchCamerasCard: View {
    @EnvironmentObject var atem: ATEMClient
    @EnvironmentObject var ptz: PTZController
    @EnvironmentObject var store: ConfigStore
    @ObservedObject var run = CameraMatchRun.shared
    @State private var reference: UUID?
    @State private var color = true
    @State private var brightness = true
    @State private var confirmKeep = false

    private var withPicture: [PTZCamera] { ptz.cameras.filter { !$0.host.isEmpty && CameraPicture.of($0, store) != nil } }
    private func isLive(_ c: PTZCamera) -> Bool { c.atemInput.map { (atem.state.tally[$0] ?? 0) & 1 != 0 } ?? false }
    /// The camera on Live is the natural reference: the others are made to cut to it cleanly.
    private var chosen: PTZCamera? {
        withPicture.first { $0.id == reference } ?? withPicture.first(where: isLive) ?? withPicture.first
    }
    private var saved: [SavedCameraSettings] { _ = run.savedVersion; return CameraSettingsBackup.shared.entries }
    private var busy: Bool { run.running || run.restoring }

    /// On Operate, beside Exposure, rather than a card in Setup.
    var embedded = false
    static let helpText = "Point every camera at the same person first, under service light. When a camera and the reference both see a face, the skin on the largest face in each picture is compared, so what's behind the person doesn't sway the match; otherwise the whole pictures are. Each other camera's color temperature is stepped until its picture has the same warmth, and its iris (then gain) until it's as bright. Before changing anything, each camera's gain, shutter, iris and white balance are saved, and Restore puts them back exactly. Anything that couldn't be put back exactly, such as auto exposure or a white balance mode Churchfront Video can't set, is left alone. Cameras on Live are never changed."

    var body: some View {
        Group {
            if embedded {
                ScrollView {
                    VStack(alignment: .leading, spacing: T.s3) {
                        HStack(spacing: T.s2) {
                            Text("Match color").panelLabel()
                            HelpButton(text: Self.helpText)
                        }
                        .frame(height: 20)
                        controls
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Card(title: "Match cameras", help: Self.helpText) { controls }
                    .frame(maxWidth: 760, alignment: .leading)
            }
        }
        .confirmationDialog("Keep the cameras as matched?", isPresented: $confirmKeep) {
            Button("Keep as matched, forget the saved settings", role: .destructive) { try? run.keep() }
        } message: {
            Text("Restore won't be able to put them back to before the match after this.")
        }
    }

    @ViewBuilder var controls: some View {
            if withPicture.count < 2 {
                Text("Needs at least two cameras with a picture (Setup, Cameras, Picture).").font(.sans(12)).foregroundStyle(T.inkMuted)
            } else {
                HStack(spacing: T.s3) {
                    Text("Match to").font(.sans(12, .semibold)).foregroundStyle(T.inkMuted)
                    MenuField(text: chosen.map { $0.name + (isLive($0) ? " (Live)" : "") } ?? "Choose", width: 180) {
                        ForEach(withPicture) { c in Button(c.name + (isLive(c) ? " (Live)" : "")) { reference = c.id } }
                    }
                    Toggle("Color", isOn: $color).toggleStyle(.checkbox).font(.sans(12))
                    Toggle("Brightness", isOn: $brightness).toggleStyle(.checkbox).font(.sans(12))
                    Spacer(minLength: 0)
                }
                HStack(spacing: T.s2) {
                    if run.running {
                        Button("Stop") { run.cancel() }.buttonStyle(CueButton(kind: .danger))
                    } else {
                        Button("Match cameras") {
                            guard let ref = chosen else { return }
                            Task { await run.match(reference: ref.id, color: color, exposure: brightness) }
                        }
                        .buttonStyle(CueButton(kind: .primary))
                        .disabled(busy || chosen == nil || !(color || brightness))
                    }
                    Button(saved.isEmpty ? "Restore" : "Restore \(saved.count) camera\(saved.count == 1 ? "" : "s")") {
                        Task { await run.restore() }
                    }
                    .buttonStyle(CueButton())
                    .disabled(busy || saved.isEmpty)
                    if !saved.isEmpty {
                        Button("Keep as matched") { confirmKeep = true }
                            .buttonStyle(CueButton())
                            .disabled(busy)
                    }
                    if !run.status.isEmpty { Text(run.status).font(.sans(12)).foregroundStyle(T.inkMuted).lineLimit(2) }
                }
            }
            if !run.results.isEmpty {
                VStack(alignment: .leading, spacing: T.s1) {
                    ForEach(run.results) { r in
                        HStack(alignment: .firstTextBaseline, spacing: T.s2) {
                            Image(systemName: r.matched ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .font(.system(size: 11)).foregroundStyle(r.matched ? T.success : T.warning)
                            Text(r.name).font(.sans(12, .semibold)).foregroundStyle(T.ink).frame(width: 90, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.text).font(.sans(12)).foregroundStyle(T.ink).fixedSize(horizontal: false, vertical: true)
                                if !r.changed.isEmpty { Text(r.changed).font(.system(size: 11, design: .monospaced)).foregroundStyle(T.inkMuted) }
                            }
                        }
                    }
                }
            }
            if !saved.isEmpty {
                VStack(alignment: .leading, spacing: T.s1) {
                    Text("Saved before matching (Restore puts these back)").font(.sans(11, .semibold)).foregroundStyle(T.inkSubtle)
                    ForEach(saved, id: \.cameraID) { s in
                        Text("\(s.name): \(s.summary)").font(.system(size: 11, design: .monospaced)).foregroundStyle(T.inkMuted)
                    }
                }
            }
    }
}
