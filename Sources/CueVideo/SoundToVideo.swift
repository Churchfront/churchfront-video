import Foundation
import CueATEM

/// For bumpers set to "fade sound to the video": while one plays, every other sound source
/// that's on (the mics from the XLR input, RCA and so on) fades down to silent, so only the
/// video's own sound (FreeShow's input) is heard. When the bumper ends, each one fades back
/// up to where it was.
///
/// A source someone moves by hand while the bumper plays is left where they put it.
final class SoundToVideo {
    /// Each faded source's level before the fade, in the switcher's numbers.
    private(set) var saved: [Int: Int] = [:]
    /// The video input's audio setting before, when it had to be turned on.
    private var videoMixBefore: (input: Int, mix: Int)?
    private(set) var active = false
    private let atem: ATEMClient
    var log: (String) -> Void = { _ in }

    init(atem: ATEMClient) { self.atem = atem }

    /// The quietest level a fade passes through before going silent.
    private static let floorDB = ATEMAudioLevel.minDB

    /// Fades every other source that's on down to silent, and makes sure the video's input is heard.
    @MainActor func fadeIn(video input: Int, seconds: Double) async {
        guard !active else { return }
        active = true
        let audio = atem.state.audio
        saved = audio.filter { $0.key != input && $0.value.mix == 1 && $0.value.level > 0 }.mapValues(\.level)
        if let v = audio[input], v.mix == 0 {
            videoMixBefore = (input, v.mix)
            atem.setAudioMix(input, 1)
        }
        log("sound to the video: fading down \(Self.describe(saved))")
        await ramp(saved.mapValues { (ATEMAudioLevel.dB($0), nil) }, seconds: seconds)
    }

    /// Fades the sources back up to where they were, and puts the video's input back.
    @MainActor func fadeOut(seconds: Double) async {
        guard active else { return }
        active = false
        let audio = atem.state.audio
        // Only sources still silent: one turned up by hand during the bumper stays put.
        let back = saved.filter { (audio[$0.key]?.level ?? 0) == 0 }
        log("sound back: \(Self.describe(back))" + (back.count < saved.count ? " (others were moved by hand)" : ""))
        await ramp(back.mapValues { (nil, ATEMAudioLevel.dB($0)) }, seconds: seconds, final: back)
        if let v = videoMixBefore { atem.setAudioMix(v.input, v.mix) }
        saved = [:]; videoMixBefore = nil
    }

    /// Moves each source from one level to another (nil: silent) in even steps of dB.
    @MainActor private func ramp(_ moves: [Int: (from: Double?, to: Double?)], seconds: Double, final: [Int: Int] = [:]) async {
        guard !moves.isEmpty else { return }
        let steps = max(1, Int((seconds / 0.05).rounded()))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            for (input, m) in moves {
                let a = m.from ?? Self.floorDB, b = m.to ?? Self.floorDB
                let level: Int
                if i == steps {
                    level = final[input] ?? (m.to == nil ? 0 : ATEMAudioLevel.level(b))
                } else {
                    level = ATEMAudioLevel.level(a + (b - a) * t)
                }
                atem.setAudioLevel(input, level)
            }
            if i < steps { try? await Task.sleep(nanoseconds: UInt64(seconds / Double(steps) * 1_000_000_000)) }
        }
    }

    private static func describe(_ levels: [Int: Int]) -> String {
        levels.isEmpty ? "nothing" : levels.keys.sorted().map { i in
            "\(i) at \(ATEMAudioLevel.dB(levels[i]!).map { String(format: "%.1f dB", $0) } ?? "silent")"
        }.joined(separator: ", ")
    }
}
