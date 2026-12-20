import Foundation
import CoreGraphics
import CueATEM

// MARK: - Picture reading

/// One picture's averages, as numbers (Snapshots.reading makes them).
struct PictureReading: Equatable {
    var averageRed: Double, averageGreen: Double, averageBlue: Double
    /// Mean brightness, 0 to 255.
    var brightness: Double
    /// Percent of the picture clipped to white, or crushed to black.
    var clipped: Double, crushed: Double
    /// Averages over the mid-tones only (nil when too little of the picture is mid-tone).
    var midRed: Double? = nil, midGreen: Double? = nil, midBlue: Double? = nil
    /// The skin of the largest face in the picture (nil when there's no face big enough to read).
    var face: FaceSample? = nil

    var redOverGreen: Double? { midRed.flatMap { r in midGreen.map { r / $0 } } }
    var blueOverGreen: Double? { midBlue.flatMap { b in midGreen.map { b / $0 } } }
    /// ln(red ÷ blue): higher is warmer (more orange).
    var warmth: Double? {
        guard let r = midRed, let b = midBlue, r > 0, b > 0 else { return nil }
        return log(r / b)
    }
    /// ln(green ÷ the mean of red and blue): positive is greener, negative more magenta.
    var tint: Double? {
        guard let r = midRed, let g = midGreen, let b = midBlue, r > 0, g > 0, b > 0 else { return nil }
        return log(g / (r * b).squareRoot())
    }

    /// Two readings averaged (two frames in a row, to steady the numbers). A face seen in
    /// only one of the two frames is kept as it is.
    static func average(_ a: PictureReading, _ b: PictureReading) -> PictureReading {
        func m(_ x: Double?, _ y: Double?) -> Double? { x.flatMap { x in y.map { (x + $0) / 2 } } }
        var face = a.face ?? b.face
        if let f = a.face, let g = b.face { face = FaceSample.average(f, g) }
        return PictureReading(averageRed: (a.averageRed + b.averageRed) / 2, averageGreen: (a.averageGreen + b.averageGreen) / 2,
                              averageBlue: (a.averageBlue + b.averageBlue) / 2, brightness: (a.brightness + b.brightness) / 2,
                              clipped: (a.clipped + b.clipped) / 2, crushed: (a.crushed + b.crushed) / 2,
                              midRed: m(a.midRed, b.midRed), midGreen: m(a.midGreen, b.midGreen), midBlue: m(a.midBlue, b.midBlue),
                              face: face)
    }

    /// The reading to compare on: the whole picture, or just the face's skin as if it were
    /// the whole picture (nil when there's no face).
    func on(_ basis: MatchBasis) -> PictureReading? {
        switch basis {
        case .picture: return self
        case .face:
            guard let f = face, let r = f.red, let g = f.green, let b = f.blue else { return nil }
            return PictureReading(averageRed: r, averageGreen: g, averageBlue: b, brightness: f.brightness,
                                  clipped: f.clipped, crushed: 0, midRed: r, midGreen: g, midBlue: b)
        }
    }
}

/// The skin of one face: the middle of the face (cheeks, nose and mouth, clear of hair, eyes
/// and background), so its color is the person's skin under the light, whatever is behind them.
struct FaceSample: Equatable {
    /// Where the face is, 0 to 1 with the origin top left.
    var box: CGRect
    /// Skin color, averaged over the pixels with no channel clipped or nearly black (nil when
    /// too few are left to tell).
    var red: Double?, green: Double?, blue: Double?
    /// Mean brightness of the skin, 0 to 255, clipped pixels included.
    var brightness: Double
    /// Percent of the skin clipped to white.
    var clipped: Double

    static func average(_ a: FaceSample, _ b: FaceSample) -> FaceSample {
        func m(_ x: Double?, _ y: Double?) -> Double? { x.flatMap { x in y.map { (x + $0) / 2 } } ?? x ?? y }
        return FaceSample(box: a.box, red: m(a.red, b.red), green: m(a.green, b.green), blue: m(a.blue, b.blue),
                          brightness: (a.brightness + b.brightness) / 2, clipped: (a.clipped + b.clipped) / 2)
    }
}

/// What a match compares: faces when both cameras see one, otherwise the whole picture.
enum MatchBasis: Equatable {
    case face, picture

    /// Faces when both pictures have a face whose skin can be read.
    static func choose(cam: PictureReading, ref: PictureReading) -> MatchBasis {
        cam.on(.face) != nil && ref.on(.face) != nil ? .face : .picture
    }
}

// MARK: - What can be put back

/// The settings a match may change on one camera, saved before it changes any, so the
/// camera can be put back exactly. A part is saved only when Churchfront Video can set it
/// back to exactly what it is: otherwise the match leaves that part alone.
struct SavedCameraSettings: Codable, Equatable {
    var cameraID: UUID
    var name: String
    var host: String
    var saved: Date
    /// Manual gain, shutter and iris (all three), or nil: exposure is left alone.
    var exposure: PTZExposure?
    /// White balance: a mode (auto, daylight, tungsten) or kelvin with its value, or nil: left alone.
    var whiteBalance: PTZExposure?

    /// What to save from a camera's fresh reading, and why any part can't be saved.
    static func from(_ x: CameraExposure, camera: PTZCamera, now: Date = Date()) -> (SavedCameraSettings, exposureWhy: String?, colorWhy: String?) {
        // Whole seconds: the file keeps no more, so a copy read back compares equal.
        var s = SavedCameraSettings(cameraID: camera.id, name: camera.name, host: camera.host,
                                    saved: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)))
        var exposureWhy: String?, colorWhy: String?
        let v = x.value
        if x.gainAuto || x.shutterAuto || x.irisAuto {
            exposureWhy = x.allAuto ? "it's on auto exposure" : "part of its exposure is on auto"
        } else if let g = v.gain, let sh = v.shutter, let i = v.iris,
                  x.gainList.contains(g), x.shutterList.contains(sh), x.irisList.contains(i) {
            s.exposure = PTZExposure(gain: g, shutter: sh, iris: i)
        } else {
            exposureWhy = "Churchfront Video can't read all of its gain, shutter and iris"
        }
        switch v.wb {
        case "kelvin":
            if let k = v.kelvin, x.kelvinList.contains(k) { s.whiteBalance = PTZExposure(wb: "kelvin", kelvin: k) }
            else { colorWhy = "Churchfront Video can't read its color temperature" }
        case "auto", "daylight", "tungsten":
            if x.kelvinList.isEmpty { colorWhy = "it has no color temperature setting Churchfront Video can use" }
            else { s.whiteBalance = PTZExposure(wb: v.wb) }
        case nil: colorWhy = "Churchfront Video can't read its white balance"
        default: colorWhy = "its white balance is in a mode Churchfront Video can't set back (\(CameraExposure.wbText(v.wb, v.kelvin)))"
        }
        return (s, exposureWhy, colorWhy)
    }

    /// The command that puts the camera back.
    var restore: PTZExposure {
        var e = exposure ?? PTZExposure()
        if let w = whiteBalance { e.wb = w.wb; e.kelvin = w.kelvin }
        return e
    }

    /// What differs between the saved settings and a fresh reading (empty: it's back).
    func differences(_ x: CameraExposure) -> [String] {
        var d: [String] = []
        if let e = exposure {
            if x.gainAuto || x.shutterAuto || x.irisAuto { d.append("exposure is on auto, saved as manual") }
            if x.value.gain != e.gain { d.append("gain \(x.gainLabel(x.value.gain)), saved \(x.gainLabel(e.gain))") }
            if x.value.shutter != e.shutter { d.append("shutter \(CameraExposure.shutterText(x.value.shutter)), saved \(CameraExposure.shutterText(e.shutter))") }
            if x.value.iris != e.iris { d.append("iris \(CameraExposure.irisText(x.value.iris)), saved \(CameraExposure.irisText(e.iris))") }
        }
        if let w = whiteBalance {
            let same = x.value.wb == w.wb && (w.wb != "kelvin" || x.value.kelvin == w.kelvin)
            if !same { d.append("white balance \(CameraExposure.wbText(x.value.wb, x.value.kelvin)), saved \(CameraExposure.wbText(w.wb, w.kelvin))") }
        }
        return d
    }

    var summary: String {
        var parts: [String] = []
        if let e = exposure { parts.append("gain \(e.gain.map(String.init) ?? "?"), \(CameraExposure.shutterText(e.shutter)), \(CameraExposure.irisText(e.iris))") }
        if let w = whiteBalance { parts.append(CameraExposure.wbText(w.wb, w.kelvin)) }
        return parts.joined(separator: ", ")
    }
}

/// The settings saved before matching, kept in a file beside the setup file so they outlast
/// a quit or a crash. The first save of a camera is kept: matching again doesn't overwrite
/// it, so Restore always goes back to before the first match. An entry goes once Restore
/// has put that camera back and read it back the same, or when someone keeps the match.
final class CameraSettingsBackup {
    static let shared = CameraSettingsBackup()
    let url: URL
    private(set) var entries: [SavedCameraSettings] = []

    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueVideo/camera-settings-before-match.json")) {
        self.url = url
        if let d = try? Data(contentsOf: url) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            entries = (try? dec.decode([SavedCameraSettings].self, from: d)) ?? []
        }
    }

    func entry(_ id: UUID) -> SavedCameraSettings? { entries.first { $0.cameraID == id } }

    /// Keeps `s` unless this camera is already saved, and writes the file. Throws if the file
    /// can't be written: then nothing may be changed.
    @discardableResult
    func keepFirst(_ s: SavedCameraSettings) throws -> SavedCameraSettings {
        if let had = entry(s.cameraID) {
            // Add a part saved now that the first save couldn't hold; never replace one.
            var merged = had
            if merged.exposure == nil { merged.exposure = s.exposure }
            if merged.whiteBalance == nil { merged.whiteBalance = s.whiteBalance }
            if merged != had { try write(entries.map { $0.cameraID == s.cameraID ? merged : $0 }) }
            return merged
        }
        try write(entries + [s])
        return s
    }

    func forget(_ ids: Set<UUID>? = nil) throws {
        try write(ids.map { ids in entries.filter { !ids.contains($0.cameraID) } } ?? [])
    }

    private func write(_ list: [SavedCameraSettings]) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try enc.encode(list).write(to: url, options: .atomic)
        entries = list
    }
}

// MARK: - Stepping (no cameras: testable with made-up readings)

/// How close is close enough.
enum MatchTolerance {
    /// ln(red ÷ blue): 0.03 is about 3%, under what most people notice cut to cut.
    static let warmth = 0.03
    /// Green or magenta left over that color temperature can't fix.
    static let tint = 0.04
    /// log2 of the brightness ratio: 0.06 is about 4%.
    static let brightness = 0.06
}

/// Where one part (color or brightness) of one camera's match stands.
enum MatchOutcome: Equatable {
    case working
    case matched
    /// As close as the camera's steps allow.
    case closest
    /// At the end of what it can do.
    case limit(String)
    /// Changes aren't bringing it closer.
    case stuck(String)
    /// Not attempted.
    case off(String)
    var finished: Bool { self != .working }
}

/// Steps one camera's color temperature and exposure toward a reference camera's picture,
/// one round at a time. Learns how far the picture really moves for each change.
struct CameraMatcher {
    var doColor: Bool
    var doExposure: Bool
    var color = MatchOutcome.working
    var exposure = MatchOutcome.working

    // Color: ln(R/B) falls by `colorSlope` for each mired the color temperature setting rises.
    var colorSlope = 0.007
    private var lastMired: Double?, lastWarmthError: Double?
    private var colorMisses = 0
    /// Largest color step in one round, in mireds (about 600 K at 5000 K).
    static let maxMiredStep = 25.0

    // Exposure: how far log2 of the picture's brightness moves for a stop of iris, and for
    // one unit of gain (a tenth of a dB, or one level).
    var irisResponse = 0.45
    var gainResponse: Double
    private let gainResponseStart: Double
    private enum Move { case iris(stops: Double), gain(units: Double) }
    private var lastMove: Move?, lastBrightnessError: Double?
    private var exposureMisses = 0
    /// Largest exposure change in one round, in stops.
    static let maxStops = 1.5

    init(color: Bool, exposure: Bool, gainIsLevel: Bool) {
        doColor = color; doExposure = exposure
        // A gain level is about 3 dB (half a stop) on these cameras; a tenth of a dB is 1/60 of a stop.
        gainResponse = gainIsLevel ? 0.45 * 0.5 : 0.45 / 60
        gainResponseStart = gainResponse
        if !color { self.color = .off("not asked") }
        if !exposure { self.exposure = .off("not asked") }
    }

    var finished: Bool { color.finished && exposure.finished }

    /// Start learning afresh: what's compared changed (a face was lost), so what was learned
    /// from the last readings doesn't carry over.
    mutating func forgetHistory() {
        lastMired = nil; lastWarmthError = nil; colorMisses = 0
        lastMove = nil; lastBrightnessError = nil; exposureMisses = 0
    }

    /// The camera's picture against the reference's, signed: positive is warmer.
    static func warmthError(_ cam: PictureReading, _ ref: PictureReading) -> Double? {
        guard let c = cam.warmth, let r = ref.warmth else { return nil }
        return c - r
    }
    /// Positive is greener than the reference, negative more magenta.
    static func tintError(_ cam: PictureReading, _ ref: PictureReading) -> Double? {
        guard let c = cam.tint, let r = ref.tint else { return nil }
        return c - r
    }
    /// log2 of the brightness ratio: positive is brighter than the reference.
    static func brightnessError(_ cam: PictureReading, _ ref: PictureReading) -> Double? {
        guard cam.brightness > 4, ref.brightness > 4 else { return nil }
        return log2(cam.brightness / ref.brightness)
    }

    /// One round: what to change on the camera (nil: nothing), given both pictures now and
    /// the camera's settings now. Updates `color` and `exposure` as each finishes.
    mutating func step(cam: PictureReading, ref: PictureReading, now: CameraExposure) -> PTZExposure? {
        var change = PTZExposure()
        if !color.finished { colorStep(cam, ref, now, &change) }
        if !exposure.finished { exposureStep(cam, ref, now, &change) }
        return change.hasExposure || change.hasWhiteBalance ? change : nil
    }

    private mutating func colorStep(_ cam: PictureReading, _ ref: PictureReading, _ now: CameraExposure, _ change: inout PTZExposure) {
        guard let err = Self.warmthError(cam, ref) else {
            color = .stuck("too little of the picture is mid-tone to judge its color"); return
        }
        let list = now.kelvinList.sorted()
        guard !list.isEmpty else { color = .off("no color temperature setting"); return }
        // Not in color temperature mode yet: start from its own preset's temperature.
        guard now.value.wb == "kelvin", let k = now.value.kelvin else {
            let start = now.value.wb == "tungsten" ? 3200 : (now.value.wb == "daylight" ? 5600 : (now.value.kelvin ?? 5600))
            change.wb = "kelvin"; change.kelvin = Self.nearest(start, list)
            lastMired = nil; lastWarmthError = nil
            return
        }
        let mired = 1e6 / Double(k)
        if let lm = lastMired, let le = lastWarmthError {
            if mired != lm {
                let seen = -(err - le) / (mired - lm)
                if seen > 0.002, seen < 0.03 { colorSlope = seen }
            }
            if abs(err) > abs(le) - 0.005 { colorMisses += 1 } else { colorMisses = 0 }
        }
        if abs(err) <= MatchTolerance.warmth { color = .matched; return }
        if colorMisses >= 2 {
            color = .stuck("its color isn't getting closer as its color temperature changes. Are both cameras pointed at the same thing, under the same light?")
            return
        }
        let delta = max(-Self.maxMiredStep, min(Self.maxMiredStep, err / colorSlope))
        let want = 1e6 / (mired + delta)
        let next = Self.nearest(Int(want.rounded()), list)
        if next == k {
            if err > 0, k == list.first { color = .limit("at its lowest color temperature (\(k) K), still warmer than the reference") }
            else if err < 0, k == list.last { color = .limit("at its highest color temperature (\(k) K), still cooler than the reference") }
            else { color = .closest }
            return
        }
        lastMired = mired; lastWarmthError = err
        change.wb = "kelvin"; change.kelvin = next
    }

    private mutating func exposureStep(_ cam: PictureReading, _ ref: PictureReading, _ now: CameraExposure, _ change: inout PTZExposure) {
        guard let err = Self.brightnessError(cam, ref) else { exposure = .stuck("a picture is too dark to compare"); return }
        guard let iris = now.value.iris, let gain = now.value.gain else { exposure = .off("its gain and iris aren't known"); return }
        if let move = lastMove, let le = lastBrightnessError {
            let seen = err - le
            switch move {
            case .iris(let stops) where stops != 0:
                let r = seen / stops
                if r > 0.1, r < 1.2 { irisResponse = r }
            case .gain(let units) where units != 0:
                let r = seen / units
                if r > gainResponseStart / 5, r < gainResponseStart * 4 { gainResponse = r }
            default: break
            }
            if abs(err) > abs(le) - 0.01 { exposureMisses += 1 } else { exposureMisses = 0 }
        }
        if abs(err) <= MatchTolerance.brightness { exposure = .matched; return }
        if exposureMisses >= 2 {
            exposure = .stuck("its brightness isn't getting closer as its iris and gain change. Are both cameras pointed at the same thing?")
            return
        }
        let need = -err  // log2 of the brightness to add (negative: take away)
        let irisList = now.irisList.sorted(), gainList = now.gainList.sorted()

        func tryIris() -> Bool {
            let stops = max(-Self.maxStops, min(Self.maxStops, need / irisResponse))
            // Light goes as 1/f², so a stop is a factor of √2 in f-number.
            let want = Double(iris) / pow(2, stops / 2)
            let next = Self.nearest(Int(want.rounded()), irisList)
            guard next != iris else { return false }
            change.iris = next
            lastMove = .iris(stops: 2 * log2(Double(iris) / Double(next)))
            return true
        }
        func tryGain() -> Bool {
            let units = need / gainResponse
            let capped = max(-Self.maxStops * (0.45 / gainResponse), min(Self.maxStops * (0.45 / gainResponse), units))
            let next = Self.nearest(Int((Double(gain) + capped).rounded()), gainList)
            guard next != gain else { return false }
            change.gain = next
            lastMove = .gain(units: Double(next - gain))
            return true
        }
        // More light: open the iris, then add gain. Less light: take gain away first (less
        // noise), then close the iris.
        let moved = need > 0 ? (tryIris() || tryGain()) : (gain > (gainList.first ?? gain) ? (tryGain() || tryIris()) : tryIris())
        if moved { lastBrightnessError = err; return }
        if need > 0, iris == irisList.first, gain == gainList.last {
            exposure = .limit("at its widest iris and highest gain, still darker than the reference")
        } else if need < 0, iris == irisList.last, gain == gainList.first {
            exposure = .limit("at its smallest iris and lowest gain, still brighter than the reference")
        } else {
            exposure = .closest
        }
    }

    static func nearest(_ v: Int, _ list: [Int]) -> Int {
        list.min { abs($0 - v) < abs($1 - v) } ?? v
    }

    /// "3% warmer", "5% darker": how far off a camera is, in words.
    static func describe(warmth: Double?, tint: Double?, brightness: Double?) -> String {
        var parts: [String] = []
        if let w = warmth, abs(w) > MatchTolerance.warmth {
            parts.append("\(Int((abs(exp(w) - 1) * 100).rounded()))% \(w > 0 ? "warmer" : "cooler")")
        }
        if let t = tint, abs(t) > MatchTolerance.tint {
            parts.append("\(Int((abs(exp(t) - 1) * 100).rounded()))% \(t > 0 ? "greener" : "more magenta")")
        }
        if let b = brightness, abs(b) > MatchTolerance.brightness {
            parts.append("\(Int((abs(pow(2, b) - 1) * 100).rounded()))% \(b > 0 ? "brighter" : "darker")")
        }
        return parts.isEmpty ? "matches" : parts.joined(separator: ", ")
    }
}

// MARK: - Running it on the cameras

struct CameraMatchResult: Identifiable {
    var id: UUID
    var name: String
    var matched: Bool
    /// One line for people: "Matched", "5% darker: at its widest iris and highest gain…".
    var text: String
    /// What changed: "5000 K → 4700 K, f/2.4 → f/2.0".
    var changed: String
    /// What was compared: "faces", or "whole picture" and why.
    var compared: String = ""

    var json: [String: Any] { ["camera": name, "matched": matched, "result": text, "changed": changed, "compared": compared] }
}

/// Matches cameras' color and brightness to a reference camera's picture: saves each camera's
/// settings first, then measures, steps and measures again, a few rounds. Never changes a
/// camera on Live (unless allowed), and stops changing one the moment it goes Live.
@MainActor
final class CameraMatchRun: ObservableObject {
    static let shared = CameraMatchRun()
    @Published private(set) var running = false
    @Published private(set) var restoring = false
    @Published private(set) var status = ""
    @Published private(set) var results: [CameraMatchResult] = []
    /// Bumps when the saved settings change, so the views refresh.
    @Published private(set) var savedVersion = 0
    private var cancelled = false

    static let maxRounds = 8
    /// Time for a camera to apply a change and for its picture to show it.
    static let settle: UInt64 = 2_500_000_000

    var booth: Booth { Booth.shared }
    var ptz: PTZController { booth.ptz }
    var backup: CameraSettingsBackup { CameraSettingsBackup.shared }

    func isLive(_ c: PTZCamera) -> Bool {
        guard let i = c.atemInput else { return false }
        return (booth.atem.state.tally[i] ?? 0) & 1 != 0
    }

    func cancel() { cancelled = true; status = "Stopping…" }

    /// Asks the camera for its settings and waits for its answer. Nil if it didn't answer:
    /// then nothing it shows can be trusted as the camera's own.
    func freshExposure(_ id: UUID, timeout: Double = 2.5) async -> CameraExposure? {
        let had = ptz.exposureAnswers[id] ?? 0
        ptz.refreshExposure(camera: id)
        let end = Date().addingTimeInterval(timeout)
        while (ptz.exposureAnswers[id] ?? 0) == had, Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        guard (ptz.exposureAnswers[id] ?? 0) > had else { return nil }
        return ptz.exposure[id]
    }

    /// Each camera's picture, measured twice 0.2 s apart and averaged. Read from the full size
    /// stream, where faces are bigger and found more often; a camera that gives nothing there
    /// is read from its small stream instead.
    private func readings(_ cams: [PTZCamera]) async -> [UUID: PictureReading] {
        func take(_ cams: [PTZCamera], _ role: PictureRole) async -> [UUID: PictureReading] {
            await withCheckedContinuation { k in
                Snapshots.take(cams, pictures: false, role: role) { rs in
                    var out: [UUID: PictureReading] = [:]
                    for (c, r) in zip(cams, rs) { if let m = r.reading { out[c.id] = m } }
                    k.resume(returning: out)
                }
            }
        }
        func once() async -> [UUID: PictureReading] {
            var out = await take(cams, .monitor)
            let missing = cams.filter { out[$0.id] == nil }
            if !missing.isEmpty { out.merge(await take(missing, .tile)) { a, _ in a } }
            return out
        }
        let a = await once()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let b = await once()
        var out: [UUID: PictureReading] = [:]
        for (id, x) in a { out[id] = b[id].map { PictureReading.average(x, $0) } ?? x }
        return out
    }

    /// Match `targets` (default: every other camera with a picture) to `reference`.
    func match(reference: UUID, targets: [UUID]? = nil, color: Bool = true, exposure: Bool = true, allowLive: Bool = false) async -> [CameraMatchResult] {
        guard !running, !restoring else { return [] }
        guard let ref = ptz.cameras.first(where: { $0.id == reference }) else { return [] }
        running = true; cancelled = false; results = []
        defer { running = false; savedVersion += 1 }
        let cams = (targets.map { ids in ptz.cameras.filter { ids.contains($0.id) } }
            ?? ptz.cameras.filter { !$0.host.isEmpty && CameraPicture.of($0, booth.store) != nil })
            .filter { $0.id != ref.id }
        var out: [UUID: CameraMatchResult] = [:]
        func finish(_ c: PTZCamera, _ matched: Bool, _ text: String, _ changed: String = "", _ compared: String = "") {
            out[c.id] = CameraMatchResult(id: c.id, name: c.name, matched: matched, text: text, changed: changed, compared: compared)
        }

        // 1. Save every camera's settings before anything changes.
        status = "Reading each camera's settings…"
        var matchers: [UUID: CameraMatcher] = [:]
        var before: [UUID: CameraExposure] = [:]
        for c in cams {
            if isLive(c), !allowLive { finish(c, false, "On Live, so left alone."); continue }
            guard let x = await freshExposure(c.id) else {
                finish(c, false, "Didn't give Churchfront Video all its settings when asked, so it was left alone."); continue
            }
            let (s, exposureWhy, colorWhy) = SavedCameraSettings.from(x, camera: c)
            let doColor = color && s.whiteBalance != nil, doExposure = exposure && s.exposure != nil
            guard doColor || doExposure else {
                let why = [color ? colorWhy : nil, exposure ? exposureWhy : nil].compactMap { $0 }.joined(separator: "; ")
                finish(c, false, "Left alone: \(why.isEmpty ? "nothing to match" : why), so it couldn't be put back exactly.")
                continue
            }
            do { try backup.keepFirst(s) } catch {
                // No saved copy, no changes: to anyone.
                status = "Couldn't save the cameras' settings (\(error.localizedDescription)). Nothing was changed."
                results = cams.map { CameraMatchResult(id: $0.id, name: $0.name, matched: false, text: "Not changed: the settings couldn't be saved first.", changed: "") }
                return results
            }
            var m = CameraMatcher(color: doColor, exposure: doExposure, gainIsLevel: x.gainIsLevel)
            if color, !doColor { m.color = .off(colorWhy ?? "") }
            if exposure, !doExposure { m.exposure = .off(exposureWhy ?? "") }
            matchers[c.id] = m
            before[c.id] = x
        }

        // 2. Rounds: measure, step, wait for the pictures to show it. Each camera compares faces
        // when it and the reference both see one in the first round (skin under the light is
        // what has to match, whatever is behind the people), otherwise the whole picture.
        var last: [UUID: (warmth: Double?, tint: Double?, brightness: Double?)] = [:]
        var basis: [UUID: MatchBasis] = [:]
        var compared: [UUID: String] = [:]
        var faceMisses: [UUID: Int] = [:]
        func errors(_ p: PictureReading, _ r: PictureReading) -> (warmth: Double?, tint: Double?, brightness: Double?) {
            (CameraMatcher.warmthError(p, r), CameraMatcher.tintError(p, r), CameraMatcher.brightnessError(p, r))
        }
        var round = 0
        while round < Self.maxRounds, !cancelled, matchers.values.contains(where: { !$0.finished }) {
            round += 1
            status = "Round \(round): measuring…"
            let active = cams.filter { matchers[$0.id].map { !$0.finished } ?? false }
            let seen = await readings([ref] + active)
            guard let r = seen[ref.id] else {
                status = "No picture from \(ref.name), the reference. Stopped."
                for c in active { matchers[c.id]?.color = .stuck("no picture from the reference"); matchers[c.id]?.exposure = .stuck("no picture from the reference") }
                break
            }
            var changedAny = false
            for c in active {
                guard var m = matchers[c.id] else { continue }
                if isLive(c), !allowLive {
                    if !m.color.finished { m.color = .stuck("went Live, so it was left as it was") }
                    if !m.exposure.finished { m.exposure = .stuck("went Live, so it was left as it was") }
                    matchers[c.id] = m; continue
                }
                guard let p = seen[c.id] else {
                    if !m.color.finished { m.color = .stuck("no picture") }
                    if !m.exposure.finished { m.exposure = .stuck("no picture") }
                    matchers[c.id] = m; continue
                }
                if basis[c.id] == nil {
                    let b = MatchBasis.choose(cam: p, ref: r)
                    basis[c.id] = b
                    compared[c.id] = b == .face ? "faces" : "whole picture: " + (p.on(.face) == nil && r.on(.face) == nil
                        ? "no face seen on \(c.name) or \(ref.name)"
                        : "no face seen on \(p.on(.face) == nil ? c.name : ref.name)")
                }
                var pc = p.on(basis[c.id] ?? .picture), rc = r.on(basis[c.id] ?? .picture)
                if pc == nil || rc == nil {
                    // The face went (turned away, walked off): wait a round for it, then finish
                    // on the whole picture rather than guess.
                    faceMisses[c.id, default: 0] += 1
                    guard faceMisses[c.id, default: 0] >= 2 else { matchers[c.id] = m; continue }
                    basis[c.id] = .picture
                    compared[c.id] = "whole picture: the face was lost partway"
                    m.forgetHistory()
                    pc = p; rc = r
                } else {
                    faceMisses[c.id] = 0
                }
                guard let camSeen = pc, let refSeen = rc else { continue }
                last[c.id] = errors(camSeen, refSeen)
                let now = ptz.exposure[c.id] ?? CameraExposure()
                if let change = m.step(cam: camSeen, ref: refSeen, now: now) {
                    ptz.setExposure(change, camera: c.id)
                    changedAny = true
                }
                matchers[c.id] = m
            }
            if changedAny, !cancelled {
                status = "Round \(round): letting the cameras settle…"
                try? await Task.sleep(nanoseconds: Self.settle)
            }
        }
        // Measure once more for the report (the last change hasn't been measured).
        if !cancelled {
            let tracked = cams.filter { matchers[$0.id] != nil }
            if !tracked.isEmpty {
                let seen = await readings([ref] + tracked)
                if let r = seen[ref.id] {
                    for c in tracked {
                        if let p = seen[c.id]?.on(basis[c.id] ?? .picture), let rr = r.on(basis[c.id] ?? .picture) { last[c.id] = errors(p, rr) }
                    }
                }
            }
        }

        // 3. Report.
        for c in cams where out[c.id] == nil {
            guard let m = matchers[c.id] else { continue }
            let x = ptz.exposure[c.id] ?? CameraExposure()
            let b = before[c.id] ?? CameraExposure()
            var changes: [String] = []
            if b.value.kelvin != x.value.kelvin || b.value.wb != x.value.wb {
                changes.append("\(CameraExposure.wbText(b.value.wb, b.value.kelvin)) → \(CameraExposure.wbText(x.value.wb, x.value.kelvin))")
            }
            if b.value.iris != x.value.iris { changes.append("\(CameraExposure.irisText(b.value.iris)) → \(CameraExposure.irisText(x.value.iris))") }
            if b.value.gain != x.value.gain { changes.append("gain \(x.gainLabel(b.value.gain)) → \(x.gainLabel(x.value.gain))") }
            let off = last[c.id]
            var notes: [String] = []
            func note(_ what: String, _ o: MatchOutcome) {
                switch o {
                case .limit(let s), .stuck(let s): notes.append("\(what): \(s)")
                case .off(let s) where s != "not asked" && !s.isEmpty: notes.append("\(what) left alone: \(s)")
                case .working: notes.append("\(what): still off after \(Self.maxRounds) rounds")
                default: break
                }
            }
            note("Color", m.color); note("Brightness", m.exposure)
            if cancelled, !m.finished { notes.append("stopped before it finished") }
            if let t = off?.tint, abs(t) > MatchTolerance.tint, m.doColor {
                notes.append("color temperature can't fix the \(t > 0 ? "green" : "magenta") left over; that needs the camera's own color settings")
            }
            let gap = CameraMatcher.describe(warmth: m.doColor ? off?.warmth : nil, tint: m.doColor ? off?.tint : nil,
                                             brightness: m.doExposure ? off?.brightness : nil)
            let matched = gap == "matches" && notes.isEmpty
            let on = compared[c.id].map { $0 == "faces" ? " on faces" : " on the \($0)" } ?? ""
            let text = matched ? "Matched\(on)." : ([gap == "matches" ? nil : gap.prefix(1).uppercased() + gap.dropFirst()].compactMap { $0 } + notes).joined(separator: ". ") + "." + (on.isEmpty ? "" : " Compared\(on).")
            finish(c, matched, text, changes.joined(separator: ", "), compared[c.id] ?? "")
        }
        results = cams.compactMap { out[$0.id] }
        let n = results.filter(\.matched).count
        status = cancelled ? "Stopped. Restore puts the cameras back." :
            "\(n) of \(results.count) matched to \(ref.name). Restore puts them back as they were."
        return results
    }

    /// Put saved cameras back (all, or the ones named), then read each one back and check.
    /// An entry is forgotten only once its camera reads back exactly as saved.
    func restore(_ ids: [UUID]? = nil, allowLive: Bool = false) async -> [CameraMatchResult] {
        guard !running, !restoring else { return [] }
        restoring = true; cancelled = false
        defer { restoring = false; savedVersion += 1 }
        status = "Putting the cameras back…"
        var out: [CameraMatchResult] = []
        let list = backup.entries.filter { ids?.contains($0.cameraID) ?? true }
        var sent: [(SavedCameraSettings, PTZCamera)] = []
        for s in list {
            guard let c = ptz.cameras.first(where: { $0.id == s.cameraID }) else {
                out.append(CameraMatchResult(id: s.cameraID, name: s.name, matched: false, text: "Not in Setup any more. Saved: \(s.summary).", changed: "")); continue
            }
            if isLive(c), !allowLive {
                out.append(CameraMatchResult(id: c.id, name: c.name, matched: false, text: "On Live, so not put back yet. Still saved: \(s.summary).", changed: "")); continue
            }
            ptz.setExposure(s.restore, camera: c.id)
            sent.append((s, c))
        }
        if !sent.isEmpty { try? await Task.sleep(nanoseconds: 1_500_000_000) }
        var done: Set<UUID> = []
        for (s, c) in sent {
            status = "Checking \(c.name)…"
            guard let x = await freshExposure(c.id) else {
                out.append(CameraMatchResult(id: c.id, name: c.name, matched: false, text: "Sent, but it didn't answer when asked to confirm. Still saved: \(s.summary).", changed: "")); continue
            }
            let d = s.differences(x)
            if d.isEmpty {
                done.insert(c.id)
                out.append(CameraMatchResult(id: c.id, name: c.name, matched: true, text: "Back as saved, and checked: \(s.summary).", changed: ""))
            } else {
                out.append(CameraMatchResult(id: c.id, name: c.name, matched: false, text: "Not back as saved: \(d.joined(separator: "; ")). Still saved.", changed: ""))
            }
        }
        if !done.isEmpty { try? backup.forget(done) }
        results = out
        let n = out.filter(\.matched).count
        status = "\(n) of \(out.count) camera\(out.count == 1 ? "" : "s") back as saved."
        return out
    }

    /// Keep the match: forget the saved settings (all, or the cameras named).
    func keep(_ ids: Set<UUID>? = nil) throws {
        try backup.forget(ids)
        savedVersion += 1
        status = "Kept as matched. The settings from before are forgotten."
    }
}
