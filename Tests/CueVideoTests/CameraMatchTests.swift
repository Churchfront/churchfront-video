import XCTest
import Network
import CoreGraphics
import CueATEM
@testable import CueVideo

/// A pretend camera's picture: how its readings respond to its color temperature, iris and
/// gain, the way a real camera's do (roughly), with its own sensor quirks.
private struct SimCamera {
    var exposure = CameraExposure()
    /// The light on the scene, in kelvin.
    var light = 4300.0
    /// How strongly the picture's warmth follows the setting (ln(R/B) per mired).
    var slope = 0.007
    /// The sensor's own warmth and green-magenta lean.
    var warmthOffset = 0.0, tintOffset = 0.0
    /// The scene's brightness in linear light at f/1.0 and 0 gain.
    var scene = 0.004
    /// Stops of light per gain unit (a PTZOptics level here).
    var stopsPerGain = 0.5
    /// A camera whose picture ignores its settings (it's looking at something else).
    var frozen: PictureReading?
    /// Extra warmth in the whole picture from what's behind the person (a wood wall, an
    /// orange LED screen): the skin doesn't have it.
    var backdropWarmth = 0.0
    /// Whether the picture has a face in it.
    var seesFace = true

    static func ptzOptics(kelvin: Int, iris: Int, gain: Int) -> SimCamera {
        var c = SimCamera()
        c.exposure.gainIsLevel = true
        c.exposure.gainList = Array(0...14)
        c.exposure.shutterList = VISCAUnits.ptzOptics.shutter.values.sorted()
        c.exposure.irisList = VISCAUnits.ptzOptics.iris.values.sorted()
        c.exposure.kelvinList = Array(stride(from: 2500, through: 8000, by: 100))
        c.exposure.value = PTZExposure(gain: gain, shutter: 60, iris: iris, wb: "kelvin", kelvin: kelvin)
        return c
    }

    var reading: PictureReading {
        if let frozen { return frozen }
        let v = exposure.value
        let k = Double(v.wb == "kelvin" ? (v.kelvin ?? 5600) : 5600)
        // Setting a higher color temperature than the light makes the picture warmer.
        let warmth = slope * (1e6 / light - 1e6 / k) + warmthOffset
        let stops = -2 * log2(Double(v.iris ?? 280) / 100) + Double(v.gain ?? 0) * stopsPerGain
        let linear = min(1, scene * pow(2, stops))
        let y = 255 * pow(linear, 1 / 2.2)
        let rb = y * exp(-tintOffset)
        let w = warmth + backdropWarmth
        var r = PictureReading(averageRed: y, averageGreen: y, averageBlue: y, brightness: y, clipped: 0, crushed: 0,
                               midRed: rb * exp(w / 2), midGreen: y, midBlue: rb * exp(-w / 2))
        if seesFace {
            // Skin: warmer than grey by its own nature (the same on every camera), lit the same.
            let skin = warmth + 0.4
            r.face = FaceSample(box: CGRect(x: 0.45, y: 0.2, width: 0.1, height: 0.18), red: rb * exp(skin / 2), green: y,
                                blue: rb * exp(-skin / 2), brightness: y * 1.1, clipped: 0)
        }
        return r
    }

    /// What the camera does with a change (each value snapped as the camera would).
    mutating func apply(_ e: PTZExposure) {
        if let g = e.gain { exposure.value.gain = CameraMatcher.nearest(g, exposure.gainList) }
        if let i = e.iris { exposure.value.iris = CameraMatcher.nearest(i, exposure.irisList) }
        if let k = e.kelvin { exposure.value.wb = "kelvin"; exposure.value.kelvin = CameraMatcher.nearest(k, exposure.kelvinList) }
        else if let w = e.wb { exposure.value.wb = w }
    }
}

/// Runs a matcher against a pretend camera until it finishes; returns it and the changes sent.
private func simulate(_ cam: inout SimCamera, to ref: SimCamera, color: Bool = true, exposure: Bool = true, rounds: Int = 8,
                      on basis: MatchBasis = .picture) -> (CameraMatcher, [PTZExposure]) {
    var m = CameraMatcher(color: color, exposure: exposure, gainIsLevel: cam.exposure.gainIsLevel)
    var sent: [PTZExposure] = []
    for _ in 0..<rounds where !m.finished {
        guard let p = cam.reading.on(basis), let r = ref.reading.on(basis) else { break }
        if let c = m.step(cam: p, ref: r, now: cam.exposure) { sent.append(c); cam.apply(c) }
    }
    return (m, sent)
}

final class CameraMatchSteppingTests: XCTestCase {

    func testColorTemperatureStepsUntilTheWarmthMatches() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 5600, iris: 180, gain: 0)
        cam.slope = 0.009; cam.warmthOffset = 0.02  // a different sensor
        let (m, sent) = simulate(&cam, to: ref, exposure: false)
        XCTAssertTrue(m.color == .matched || m.color == .closest, "\(m.color)")
        XCTAssertLessThanOrEqual(abs(CameraMatcher.warmthError(cam.reading, ref.reading)!), MatchTolerance.warmth + 0.02)
        XCTAssertLessThan(cam.exposure.value.kelvin!, 5600, "it was warmer than the reference, so its color temperature should go down")
        XCTAssertLessThanOrEqual(sent.count, 5)
        XCTAssertTrue(sent.allSatisfy { $0.iris == nil && $0.gain == nil }, "color only was asked for")
    }

    func testCoolerCameraGoesUpInColorTemperature() {
        let ref = SimCamera.ptzOptics(kelvin: 5600, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 4300, iris: 180, gain: 0)
        let (m, _) = simulate(&cam, to: ref, exposure: false)
        XCTAssertTrue(m.color == .matched || m.color == .closest, "\(m.color)")
        XCTAssertGreaterThan(cam.exposure.value.kelvin!, 5300)
    }

    func testDarkerCameraOpensItsIrisFirst() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 5000, iris: 280, gain: 0)  // f/2.8 against f/1.8
        let (m, sent) = simulate(&cam, to: ref, color: false)
        XCTAssertTrue(m.exposure == .matched || m.exposure == .closest, "\(m.exposure)")
        XCTAssertEqual(cam.exposure.value.iris, 180)
        XCTAssertEqual(cam.exposure.value.gain, 0, "the iris alone was enough; gain adds noise")
        XCTAssertNil(sent.first?.gain)
    }

    func testDarkerCameraWithTheIrisWideOpenAddsGain() {
        var ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        ref.scene = 0.008  // a brighter-looking scene: a stop more
        var cam = SimCamera.ptzOptics(kelvin: 5000, iris: 200, gain: 0)
        let (m, _) = simulate(&cam, to: ref, color: false)
        XCTAssertTrue(m.exposure == .matched || m.exposure == .closest, "\(m.exposure)")
        XCTAssertEqual(cam.exposure.value.iris, 180, "opens the iris all the way first")
        XCTAssertGreaterThan(cam.exposure.value.gain!, 0, "then adds gain")
        XCTAssertLessThanOrEqual(abs(CameraMatcher.brightnessError(cam.reading, ref.reading)!), 0.15)
    }

    func testBrighterCameraTakesGainAwayBeforeClosingTheIris() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 2)
        let (m, sent) = simulate(&cam, to: ref, color: false)
        XCTAssertTrue(m.exposure == .matched || m.exposure == .closest, "\(m.exposure)")
        XCTAssertNotNil(sent.first?.gain)
        XCTAssertNil(sent.first?.iris)
        XCTAssertEqual(cam.exposure.value.gain, 0)
        XCTAssertEqual(cam.exposure.value.iris, 180)
    }

    func testStopsAtTheEndOfItsColorRange() {
        var ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        ref.warmthOffset = 0.9  // the reference is far warmer than this camera can go
        var cam = SimCamera.ptzOptics(kelvin: 7000, iris: 180, gain: 0)
        let (m, _) = simulate(&cam, to: ref, exposure: false, rounds: 20)
        guard case .limit(let why) = m.color else { return XCTFail("\(m.color)") }
        XCTAssertTrue(why.contains("8000 K"), why)
        XCTAssertEqual(cam.exposure.value.kelvin, 8000)
    }

    func testStopsWhenThePictureDoesntRespond() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 5000, iris: 400, gain: 0)
        var other = cam; other.warmthOffset = 0.2; other.scene = 0.001
        cam.frozen = other.reading  // pointed at something else: changes do nothing
        let (m, sent) = simulate(&cam, to: ref, rounds: 20)
        guard case .stuck = m.color, case .stuck = m.exposure else { return XCTFail("\(m.color) \(m.exposure)") }
        XCTAssertLessThanOrEqual(sent.count, 4, "it should give up after two rounds of no progress")
    }

    func testFromAutoWhiteBalanceItStartsInColorTemperatureMode() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 4500, iris: 180, gain: 0)
        cam.exposure.value.wb = "daylight"
        var m = CameraMatcher(color: true, exposure: false, gainIsLevel: true)
        let first = m.step(cam: cam.reading, ref: ref.reading, now: cam.exposure)
        XCTAssertEqual(first?.wb, "kelvin")
        XCTAssertEqual(first?.kelvin, 5600, "daylight starts from 5600 K")
    }

    func testAlreadyMatchedChangesNothing() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = ref
        let (m, sent) = simulate(&cam, to: ref)
        XCTAssertEqual(m.color, .matched)
        XCTAssertEqual(m.exposure, .matched)
        XCTAssertTrue(sent.isEmpty)
    }

    func testDescribesWhatsLeft() {
        XCTAssertEqual(CameraMatcher.describe(warmth: 0.01, tint: 0, brightness: 0.02), "matches")
        XCTAssertEqual(CameraMatcher.describe(warmth: 0.1, tint: nil, brightness: -0.2), "11% warmer, 13% darker")
    }

    func testReadingFromAPicture() throws {
        // An orange-ish mid-grey: red 160, green 128, blue 100.
        let w = 32, h = 18
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: px.count, by: 4) { px[i] = 160; px[i + 1] = 128; px[i + 2] = 100; px[i + 3] = 255 }
        let ctx = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let r = try XCTUnwrap(Snapshots.reading(try XCTUnwrap(ctx.makeImage())))
        XCTAssertEqual(r.redOverGreen!, 160.0 / 128, accuracy: 0.02)
        XCTAssertEqual(r.blueOverGreen!, 100.0 / 128, accuracy: 0.02)
        XCTAssertGreaterThan(r.warmth!, 0)
        // The JSON camera_snapshots gives is unchanged in shape.
        let d = Snapshots.measure(r)
        XCTAssertEqual(d["cast"] as? String, "warm (orange)")
        XCTAssertNotNil(d["brightness"]); XCTAssertNotNil(d["clipped_percent"])
    }
}

/// A made-up picture: `background` everywhere, and in `face` (0 to 1, origin top left) a face:
/// dark eyes and brows across the top half, `skin` below.
private func picture(width w: Int = 320, height h: Int = 180, background: (UInt8, UInt8, UInt8),
                     face: CGRect, skin: (UInt8, UInt8, UInt8), clippedRows: Int = 0) throws -> CGImage {
    var px = [UInt8](repeating: 255, count: w * h * 4)
    let fx0 = Int(face.minX * Double(w)), fx1 = Int(face.maxX * Double(w))
    let fy0 = Int(face.minY * Double(h)), fy1 = Int(face.maxY * Double(h))
    for y in 0..<h { for x in 0..<w {
        let i = (y * w + x) * 4
        var c = background
        if x >= fx0, x < fx1, y >= fy0, y < fy1 {
            let t = Double(y - fy0) / Double(fy1 - fy0)
            c = t < 0.45 ? (30, 25, 20) : skin
            if t >= 0.45, y - Int(Double(fy0) + 0.48 * Double(fy1 - fy0)) < clippedRows { c = (255, 255, 255) }
        }
        px[i] = c.0; px[i + 1] = c.1; px[i + 2] = c.2
    } }
    let ctx = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    return try XCTUnwrap(ctx.makeImage())
}

final class CameraMatchFaceTests: XCTestCase {
    let box = CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.5)

    func testSkinIsReadFromTheFaceNotWhatsBehindIt() throws {
        let skin: (UInt8, UInt8, UInt8) = (200, 150, 120)
        let onBlue = try XCTUnwrap(Snapshots.skin(try picture(background: (20, 40, 200), face: box, skin: skin), face: box))
        let onOrange = try XCTUnwrap(Snapshots.skin(try picture(background: (230, 120, 30), face: box, skin: skin), face: box))
        for f in [onBlue, onOrange] {
            XCTAssertEqual(f.red!, 200, accuracy: 3); XCTAssertEqual(f.green!, 150, accuracy: 3); XCTAssertEqual(f.blue!, 120, accuracy: 3)
        }
        // The whole pictures disagree about warmth; the faces don't.
        let a = try XCTUnwrap(Snapshots.reading(try picture(background: (20, 40, 200), face: box, skin: skin)))
        let b = try XCTUnwrap(Snapshots.reading(try picture(background: (230, 120, 30), face: box, skin: skin)))
        XCTAssertGreaterThan(abs(a.warmth! - b.warmth!), 1)
        var fa = a, fb = b
        fa.face = onBlue; fb.face = onOrange
        XCTAssertEqual(CameraMatcher.warmthError(fa.on(.face)!, fb.on(.face)!)!, 0, accuracy: 0.02)
    }

    func testClippedSkinIsLeftOutOfTheColorButCountsForBrightness() throws {
        let img = try picture(background: (50, 50, 50), face: box, skin: (200, 150, 120), clippedRows: 12)
        let f = try XCTUnwrap(Snapshots.skin(img, face: box))
        XCTAssertEqual(f.red!, 200, accuracy: 3); XCTAssertEqual(f.blue!, 120, accuracy: 3)
        XCTAssertGreaterThan(f.clipped, 5)
        XCTAssertGreaterThan(f.brightness, 0.2126 * 200 + 0.7152 * 150 + 0.0722 * 120 + 5)
    }

    func testATinyFaceIsntRead() throws {
        let tiny = CGRect(x: 0.5, y: 0.5, width: 0.01, height: 0.02)
        XCTAssertNil(Snapshots.skin(try picture(background: (50, 50, 50), face: tiny, skin: (200, 150, 120)), face: tiny))
    }

    func testNoFaceInAPlainPicture() throws {
        XCTAssertTrue(Snapshots.faceBoxes(try picture(background: (90, 90, 90), face: .zero, skin: (0, 0, 0))).isEmpty)
        XCTAssertNil(try XCTUnwrap(Snapshots.reading(try picture(background: (90, 90, 90), face: .zero, skin: (0, 0, 0)))).face)
    }

    func testFacesAreComparedOnlyWhenBothCamerasSeeOne() {
        let with = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var without = with; without.seesFace = false
        XCTAssertEqual(MatchBasis.choose(cam: with.reading, ref: with.reading), .face)
        XCTAssertEqual(MatchBasis.choose(cam: without.reading, ref: with.reading), .picture)
        XCTAssertEqual(MatchBasis.choose(cam: with.reading, ref: without.reading), .picture)
        // A face whose skin was all clipped can't be compared.
        var blown = with.reading; blown.face?.red = nil
        XCTAssertEqual(MatchBasis.choose(cam: blown, ref: with.reading), .picture)
    }

    func testAFaceInOnlyOneOfTheTwoFramesIsKept() {
        let a = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0).reading
        var b = a; b.face = nil
        XCTAssertEqual(PictureReading.average(a, b).face, a.face)
        XCTAssertEqual(PictureReading.average(b, a).face, a.face)
    }

    func testADifferentBackdropDoesntPullTheColorOffOnFaces() {
        // Same camera settings and light; only what's behind the person differs.
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = ref; cam.backdropWarmth = 0.25
        var onPicture = cam
        let (mp, sentP) = simulate(&onPicture, to: ref, exposure: false, on: .picture)
        XCTAssertFalse(sentP.isEmpty, "On the whole picture the backdrop looks like a color difference")
        XCTAssertNotEqual(onPicture.exposure.value.kelvin, 5000)
        _ = mp
        let (mf, sentF) = simulate(&cam, to: ref, exposure: false, on: .face)
        XCTAssertEqual(mf.color, .matched)
        XCTAssertTrue(sentF.isEmpty)
        XCTAssertEqual(cam.exposure.value.kelvin, 5000)
    }

    func testOnFacesItFindsTheSameColorTemperatureDespiteTheBackdrop() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 4200, iris: 180, gain: 0); cam.backdropWarmth = -0.3
        let (m, _) = simulate(&cam, to: ref, exposure: false, on: .face)
        XCTAssertTrue(m.color == .matched || m.color == .closest, "\(m.color)")
        XCTAssertEqual(Double(cam.exposure.value.kelvin ?? 0), 5000, accuracy: 100)
    }

    func testFaceDetailsReachClaude() {
        let d = Snapshots.measure(SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0).reading)
        let face = d["face"] as? [String: Any]
        XCTAssertNotNil(face?["skin_rgb"]); XCTAssertNotNil(face?["brightness"]); XCTAssertNotNil(face?["box"])
    }

    func testForgettingHistoryLetsItStartAfresh() {
        let ref = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 0)
        var cam = SimCamera.ptzOptics(kelvin: 4000, iris: 180, gain: 0)
        var m = CameraMatcher(color: true, exposure: false, gainIsLevel: true)
        if let c = m.step(cam: cam.reading, ref: ref.reading, now: cam.exposure) { cam.apply(c) }
        m.forgetHistory()
        for _ in 0..<8 where !m.finished {
            if let c = m.step(cam: cam.reading.on(.face)!, ref: ref.reading.on(.face)!, now: cam.exposure) { cam.apply(c) }
        }
        XCTAssertTrue(m.color == .matched || m.color == .closest, "\(m.color)")
    }
}

final class CameraSettingsSavingTests: XCTestCase {
    private func cam(_ name: String = "Cam 2") -> PTZCamera { var c = PTZCamera(); c.name = name; c.host = "192.168.2.154"; return c }

    func testManualPTZOpticsSavesEverything() {
        let x = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        let (s, ew, cw) = SavedCameraSettings.from(x, camera: cam())
        XCTAssertEqual(s.exposure, PTZExposure(gain: 1, shutter: 60, iris: 180))
        XCTAssertEqual(s.whiteBalance, PTZExposure(wb: "kelvin", kelvin: 5000))
        XCTAssertNil(ew); XCTAssertNil(cw)
        XCTAssertEqual(s.restore, PTZExposure(gain: 1, shutter: 60, iris: 180, wb: "kelvin", kelvin: 5000))
        XCTAssertEqual(s.differences(x), [])
    }

    func testAutoExposureIsLeftAlone() {
        var x = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        x.gainAuto = true; x.shutterAuto = true; x.irisAuto = true
        let (s, ew, _) = SavedCameraSettings.from(x, camera: cam())
        XCTAssertNil(s.exposure, "auto exposure can't be put back exactly from manual values")
        XCTAssertNotNil(ew)
        XCTAssertNotNil(s.whiteBalance)
    }

    /// The OBSBOT Tail 2 at River Run reports manual R/B white balance (read as "custom") and a
    /// shutter position that isn't in the PTZOptics table: nothing may be changed.
    func testATail2LikeReadingSavesNothing() {
        var x = SimCamera.ptzOptics(kelvin: 5000, iris: 340, gain: 8).exposure
        x.value.shutter = nil
        x.value.wb = "custom"
        let (s, ew, cw) = SavedCameraSettings.from(x, camera: cam("Tail 2"))
        XCTAssertNil(s.exposure); XCTAssertNil(s.whiteBalance)
        XCTAssertNotNil(ew); XCTAssertTrue(cw?.contains("can't set back") == true, cw ?? "")
    }

    func testAKelvinTheCameraDoesntListIsLeftAlone() {
        var x = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        x.value.kelvin = 5050
        XCTAssertNil(SavedCameraSettings.from(x, camera: cam()).0.whiteBalance)
    }

    func testDifferencesNameWhatsNotBack() {
        let x = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        let s = SavedCameraSettings.from(x, camera: cam()).0
        var now = x
        now.value.iris = 240; now.value.kelvin = 4700
        let d = s.differences(now)
        XCTAssertEqual(d.count, 2, "\(d)")
        XCTAssertTrue(d[0].contains("f/2.4") && d[0].contains("f/1.8"), d[0])
        XCTAssertTrue(d[1].contains("4700 K") && d[1].contains("5000 K"), d[1])
    }

    func testTheFirstSaveIsKeptAndOutlastsAQuit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("match-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let c = cam()
        let before = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        let after = SimCamera.ptzOptics(kelvin: 4600, iris: 240, gain: 3).exposure
        let b = CameraSettingsBackup(url: url)
        try b.keepFirst(SavedCameraSettings.from(before, camera: c).0)
        // Matching again later must not overwrite the settings from before the first match.
        try b.keepFirst(SavedCameraSettings.from(after, camera: c).0)
        XCTAssertEqual(b.entries.count, 1)
        XCTAssertEqual(b.entry(c.id)?.whiteBalance?.kelvin, 5000)
        XCTAssertEqual(b.entry(c.id)?.exposure?.iris, 180)
        // A fresh copy (as after a quit) reads the same from the file.
        let reopened = CameraSettingsBackup(url: url)
        XCTAssertEqual(reopened.entries, b.entries)
        try reopened.forget([c.id])
        XCTAssertTrue(CameraSettingsBackup(url: url).entries.isEmpty)
    }

    func testALaterSaveOnlyFillsInWhatTheFirstCouldntHold() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("match-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let c = cam()
        var auto = SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure
        auto.gainAuto = true; auto.shutterAuto = true; auto.irisAuto = true
        let b = CameraSettingsBackup(url: url)
        try b.keepFirst(SavedCameraSettings.from(auto, camera: c).0)
        XCTAssertNil(b.entry(c.id)?.exposure)
        let manual = SimCamera.ptzOptics(kelvin: 4000, iris: 240, gain: 2).exposure
        try b.keepFirst(SavedCameraSettings.from(manual, camera: c).0)
        XCTAssertEqual(b.entry(c.id)?.exposure?.iris, 240, "exposure wasn't saved before, so it's added")
        XCTAssertEqual(b.entry(c.id)?.whiteBalance?.kelvin, 5000, "white balance was, so it's kept")
    }

    func testAFileThatCantBeWrittenStopsTheSave() {
        let b = CameraSettingsBackup(url: URL(fileURLWithPath: "/dev/null/cant/write.json"))
        XCTAssertThrowsError(try b.keepFirst(SavedCameraSettings.from(SimCamera.ptzOptics(kelvin: 5000, iris: 180, gain: 1).exposure, camera: cam()).0))
        XCTAssertTrue(b.entries.isEmpty)
    }
}

// MARK: - Restore through the app's own camera code

/// Saves a pretend PTZOptics's settings, changes them the way a match would, puts them back
/// with the saved settings, and reads the camera back: the app's real VISCA code end to end.
final class CameraRestoreRoundTripTests: XCTestCase {
    override func tearDown() { UserDefaults.standard.removeObject(forKey: "ptzCameras") }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testRestorePutsAPTZOpticsBackExactly() throws {
        let fake = try StatefulVISCACamera()
        // As Cam 2 read on 2026-12-20: manual, 1/60, f/1.8, gain 1, 5000 K.
        fake.set(ae: 0x03, shutter: 2, iris: 12, gain: 1, wb: 0x20, colorTemp: 0x19)
        var cam = PTZCamera(); cam.name = "Cam 2"; cam.host = "127.0.0.1"; cam.port = fake.port; cam.proto = .rawTCP
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        wait(3) { fake.connected }

        func fresh() -> CameraExposure? {
            let had = ptz.exposureAnswers[cam.id] ?? 0
            ptz.refreshExposure(camera: cam.id)
            wait(3) { (ptz.exposureAnswers[cam.id] ?? 0) > had }
            return (ptz.exposureAnswers[cam.id] ?? 0) > had ? ptz.exposure[cam.id] : nil
        }
        let first = try XCTUnwrap(fresh(), "the pretend camera never answered")
        let (saved, ew, cw) = SavedCameraSettings.from(first, camera: cam)
        XCTAssertNil(ew); XCTAssertNil(cw)
        XCTAssertEqual(saved.summary, "gain 1, 1/60, f/1.8, 5000 K")

        // What a match might do: open, add gain, cool it.
        ptz.setExposure(PTZExposure(gain: 3, iris: 240, wb: "kelvin", kelvin: 4600), camera: cam.id)
        wait(1.5)
        let changed = try XCTUnwrap(fresh())
        XCTAssertFalse(saved.differences(changed).isEmpty, "the change didn't reach the pretend camera")

        ptz.setExposure(saved.restore, camera: cam.id)
        wait(1.5)
        let back = try XCTUnwrap(fresh())
        XCTAssertEqual(saved.differences(back), [], "not back as saved")
        XCTAssertEqual(fake.state, StatefulVISCACamera.State(ae: 0x03, shutter: 2, iris: 12, gain: 1, wb: 0x20, colorTemp: 0x19))
    }
}

/// A pretend PTZOptics on VISCA over TCP that keeps its exposure and white balance: commands
/// change them (gain by PTZOptics' Gain Direct, 04 0C), inquiries report them.
final class StatefulVISCACamera {
    struct State: Equatable { var ae = 0, shutter = 0, iris = 0, gain = 0, wb = 0, colorTemp = 0 }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake.visca.stateful")
    private let lock = NSLock()
    private var _state = State()
    private var _connected = false
    private(set) var port: UInt16 = 0

    var state: State { lock.lock(); defer { lock.unlock() }; return _state }
    var connected: Bool { lock.lock(); defer { lock.unlock() }; return _connected }
    func set(ae: Int, shutter: Int, iris: Int, gain: Int, wb: Int, colorTemp: Int) {
        lock.lock(); _state = State(ae: ae, shutter: shutter, iris: iris, gain: gain, wb: wb, colorTemp: colorTemp); lock.unlock()
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.lock.lock(); self._connected = true; self.lock.unlock()
            self.receive(c, [])
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let p = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        port = p
    }
    deinit { listener.cancel() }

    private func receive(_ c: NWConnection, _ held: [UInt8]) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = held + (data.map { [UInt8]($0) } ?? [])
            while let end = buf.firstIndex(of: 0xFF) {
                let m = Array(buf[...end]); buf.removeSubrange(...end)
                self.handle(m, c)
            }
            if err == nil, !done { self.receive(c, buf) }
        }
    }

    private func handle(_ m: [UInt8], _ c: NWConnection) {
        func reply(_ b: [UInt8]) { c.send(content: Data(b), completion: .idempotent) }
        func nib(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (12 - 4 * $0)) & 0x0F) } }
        func two(_ v: Int) -> [UInt8] { [0x00, 0x00, UInt8((v >> 4) & 0x0F), UInt8(v & 0x0F)] }
        lock.lock(); let s = _state; lock.unlock()
        if m.count >= 4, m[1] == 0x09 {
            switch (m[2], m[3]) {
            case (0x06, 0x12): reply([0x90, 0x50] + nib(0) + nib(0) + [0xFF])
            case (0x04, 0x47), (0x04, 0x48): reply([0x90, 0x50] + nib(0) + [0xFF])
            case (0x04, 0x39): reply([0x90, 0x50, UInt8(s.ae), 0xFF])
            case (0x04, 0x35): reply([0x90, 0x50, UInt8(s.wb), 0xFF])
            case (0x04, 0x20): reply([0x90, 0x50, UInt8(s.colorTemp), 0xFF])
            case (0x04, 0x4A): reply([0x90, 0x50] + two(s.shutter) + [0xFF])
            case (0x04, 0x4B): reply([0x90, 0x50] + two(s.iris) + [0xFF])
            case (0x04, 0x4C): reply([0x90, 0x50] + two(s.gain) + [0xFF])
            default: reply([0x90, 0x60, 0x02, 0xFF])
            }
            return
        }
        guard m.count >= 5, m[1] == 0x01 else { return }
        lock.lock()
        let low = m.count == 9 ? (Int(m[6] & 0x0F) << 4) | Int(m[7] & 0x0F) : 0
        switch (m[2], m[3]) {
        case (0x04, 0x39): _state.ae = Int(m[4])
        case (0x04, 0x35): _state.wb = Int(m[4])
        case (0x04, 0x20) where m.count == 7: _state.colorTemp = (Int(m[4] & 0x0F) << 4) | Int(m[5] & 0x0F)
        case (0x04, 0x4A) where m.count == 9: _state.shutter = low
        case (0x04, 0x4B) where m.count == 9: _state.iris = low
        case (0x04, 0x0C) where m.count == 9: _state.gain = low
        default: break
        }
        lock.unlock()
        reply([0x90, 0x41, 0xFF]); reply([0x90, 0x51, 0xFF])
    }
}
