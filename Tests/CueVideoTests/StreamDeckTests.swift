import XCTest
import ImageIO
@testable import CueATEM
@testable import CueVideo

/// What a Stream Deck is sent and how its messages are read.
final class DeckModelTests: XCTestCase {
    func testNewerDecksGetJPEGInNumberedPieces() {
        let image = (0..<2500).map { UInt8($0 % 251) }
        let m = DeckModel.standard.imageMessages(key: 7, image)
        XCTAssertEqual(m.count, 3)
        XCTAssertTrue(m.allSatisfy { $0.count == 1024 })
        XCTAssertEqual(Array(m[0][0..<8]), [0x02, 0x07, 7, 0, 0xF8, 0x03, 0, 0])
        XCTAssertEqual(Array(m[2][0..<8]), [0x02, 0x07, 7, 1, UInt8((2500 - 2032) & 0xFF), UInt8((2500 - 2032) >> 8), 2, 0])
        let back = m.flatMap { p -> [UInt8] in let n = Int(p[4]) | Int(p[5]) << 8; return Array(p[8..<(8 + n)]) }
        XCTAssertEqual(back, image)
    }

    func testMiniGetsBMPWithItsOwnHeader() {
        let m = DeckModel.mini.imageMessages(key: 0, [UInt8](repeating: 9, count: 2000))
        XCTAssertEqual(Array(m[0][0..<6]), [0x02, 0x01, 0, 0, 0, 1])
        XCTAssertEqual(Array(m[1][0..<6]), [0x02, 0x01, 1, 0, 1, 1])
        XCTAssertEqual(m[0].count, 1024)
    }

    func testFirstModelCountsKeysFromTheRightAndTakesTwoPieces() {
        let first = DeckModel.find(0x60)!
        let m = first.imageMessages(key: 0, [UInt8](repeating: 1, count: 15606))
        XCTAssertEqual(m.count, 2)
        XCTAssertEqual(m[0].count, 8191)
        XCTAssertEqual(Array(m[1][0..<6]), [0x02, 0x01, 2, 0, 1, 5])
        var raw = [UInt8](repeating: 0, count: 16); raw[0] = 1; raw[5] = 1
        XCTAssertEqual(first.pressed(raw)?.firstIndex(of: true), 0)
    }

    func testReadsKeysAndIgnoresDials() {
        var m = [UInt8](repeating: 0, count: 512); m[0] = 1; m[2] = 15; m[4 + 6] = 1
        XCTAssertEqual(DeckModel.standard.pressed(m)?.firstIndex(of: true), 6)
        var dial = [UInt8](repeating: 1, count: 14); dial[1] = 3
        XCTAssertNil(DeckModel.plus.pressed(dial))
        XCTAssertNil(DeckModel.standard.pressed([1, 0]))
    }

    func testPicturesComeOutInEachDecksForm() throws {
        let face = DeckArt.draw(DeckFace(title: "Wide shot", caption: "LIVE", tone: .live), pixels: 72)!
        let jpeg = DeckModel.standard.encode(face)
        XCTAssertEqual(Array(jpeg[0..<2]), [0xFF, 0xD8])
        let small = DeckArt.draw(DeckFace(title: "Cut"), pixels: 80)!
        let bmp = DeckModel.mini.encode(small)
        XCTAssertEqual(bmp.count, 54 + 80 * 80 * 3)
        let src = CGImageSourceCreateWithData(Data(bmp) as CFData, nil)!
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(src, 0, nil)?.width, 80)
    }

    /// A white dot in the top left corner ends up where each deck expects it.
    func testPicturesAreTurnedForTheDeck() {
        func dot(_ p: Int) -> CGImage {
            let c = CGContext(data: nil, width: p, height: p, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.setFillColor(.white); c.fill(CGRect(x: 0, y: p - 10, width: 20, height: 10))   // wide and short, top left
            return c.makeImage()!
        }
        /// (column, row from the top) is white in a BMP.
        func white(_ b: [UInt8], _ p: Int, _ x: Int, _ y: Int) -> Bool { b[54 + ((p - 1 - y) * p + x) * 3] > 128 }
        let first = DeckModel.find(0x60)!.encode(dot(72))
        XCTAssertTrue(white(first, 72, 71 - 15, 71 - 2)); XCTAssertFalse(white(first, 72, 2, 2))
        // Mini: a quarter turn left puts it bottom left, standing; the flip puts it top left.
        let mini = DeckModel.mini.encode(dot(80))
        XCTAssertTrue(white(mini, 80, 2, 15)); XCTAssertFalse(white(mini, 80, 15, 2)); XCTAssertFalse(white(mini, 80, 77, 77))
    }
}

/// A pretend Stream Deck that keeps what it's sent.
final class FakeDeck: DeckLink {
    var out: [[UInt8]] = [], features: [[UInt8]] = []
    func output(_ m: [UInt8]) { out.append(m) }
    func feature(_ m: [UInt8]) { features.append(m) }
    /// The keys whose picture has been sent since last asked.
    func drawn() -> Set<Int> { defer { out = [] }; return Set(out.map { Int($0[2]) }) }
}

/// Pressing keys does what the Operate page's buttons do, against the pretend switcher.
final class StreamDeckTests: XCTestCase {
    var booth: Booth { Booth.shared }
    var atem: ATEMClient { booth.atem }
    var config = CueConfig()
    var preaching: Preaching!
    let welcome = Bumper(name: "Welcome", path: "C:\\welcome.mp4")

    override func setUp() {
        FakeFreeShow.reset()
        config = CueConfig()
        config.sources = [VolunteerSource(input: 1, label: "Wide shot"), VolunteerSource(input: 2, label: "Follow Cam"), VolunteerSource(input: 3, label: "Projection")]
        config.keys = [KeyButton(label: "Lower thirds", me: 1, keyer: 1)]
        config.freeshow = FreeShowSetup(host: "10.0.0.60", input: 3, bumpers: [welcome])
        var s = Booth.offlineState(config)
        s.macros = [0: "Preaching On", 1: "Preaching Off"]
        s.audio = [1001: ATEMAudioInput(type: 2, port: 32, mix: 1, level: ATEMAudioLevel.level(0))]
        atem.startOffline(s)
        wait(3) { self.atem.simulated && self.atem.state.program[0] == 1 && self.atem.state.macros.count == 2 && self.atem.state.preview[0] == 2 }
        let d = UserDefaults(suiteName: "StreamDeckTests")!; d.removePersistentDomain(forName: "StreamDeckTests")
        preaching = Preaching(atem: atem, defaults: d)
    }

    func wait(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func keys() -> DeckKeys {
        DeckKeys(booth: booth, bumpers: BumperPlayer(booth: booth, session: FakeFreeShow.session, password: { nil }) { self.config.freeshow },
                 preaching: preaching) { self.config }
    }

    func message(_ model: DeckModel, _ key: Int?) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 64); m[0] = 1; if let key { m[4 + key] = 1 }
        return m
    }

    func testStandardLayout() {
        XCTAssertEqual(keys().layout(.standard), ["source:1", "source:2", "source:3", "key:Lower thirds", "preaching",
                                                  "bumper:Welcome", "black", "", "", "", "fade", "cut", "", "", ""])
        let mini = keys().layout(.mini)
        XCTAssertEqual(mini.count, 18)
        XCTAssertEqual(Array(mini[0..<6]), ["source:1", "source:2", "source:3", "fade", "cut", "more"])
        XCTAssertEqual(Set(mini).intersection(["key:Lower thirds", "preaching", "bumper:Welcome", "black"]).count, 4)
        XCTAssertFalse(keys().layout(.neo).contains("more"))
    }

    func testAKeyActsOnceAsItGoesDown() {
        let link = FakeDeck(), s = DeckSession(model: .standard, keys: keys(), link: link)
        s.start(brightness: 70)
        XCTAssertEqual(link.features.map { Array($0[0..<3]) }, [[3, 2, 0], [3, 8, 70]])
        XCTAssertEqual(link.drawn().count, 15)
        s.heard(message(.standard, 2))
        s.heard(message(.standard, 2))
        wait(2) { self.atem.state.preview[0] == 3 }
        XCTAssertEqual(atem.state.preview[0], 3); XCTAssertEqual(atem.state.program[0], 1)
        s.heard(message(.standard, nil))
        XCTAssertTrue(link.drawn().isSubset(of: [1, 2]), "only the keys that changed are sent")
        s.refresh()
        XCTAssertTrue(link.drawn().isEmpty)
        s.heard(message(.standard, 11))
        wait(2) { self.atem.state.program[0] == 3 }
        XCTAssertEqual(atem.state.program[0], 3, "Cut took Next live")
    }

    func testMoreTurnsThePageAndComesRoundAgain() {
        let link = FakeDeck(), s = DeckSession(model: .mini, keys: keys(), link: link)
        func tap(_ k: Int) { var m = [UInt8](repeating: 0, count: 7); m[0] = 1; m[1 + k] = 1; s.heard(m); m[1 + k] = 0; s.heard(m) }
        s.start(brightness: 50)
        tap(5); XCTAssertEqual(s.page, 1)
        tap(5); XCTAssertEqual(s.page, 2)
        tap(5); XCTAssertEqual(s.page, 0)
        XCTAssertEqual(atem.state.program[0], 1)
    }

    func testNeoTouchButtonsTurnThePage() {
        let s = DeckSession(model: .neo, keys: keys(), link: FakeDeck())
        config.sources += (4...9).map { VolunteerSource(input: $0, label: "In \($0)") }
        s.heard(message(.neo, 9)); s.heard(message(.neo, nil))
        XCTAssertEqual(s.page, 1)
        s.heard(message(.neo, 8)); s.heard(message(.neo, nil))
        XCTAssertEqual(s.page, 0)
    }

    func testOnOffKeys() {
        let k = keys()
        XCTAssertEqual(k.face("key:Lower thirds")?.tone, .plain)
        XCTAssertNil(k.press("key:Lower thirds"))
        wait(2) { self.atem.state.keyOnAir[0]?[0] == true }
        XCTAssertEqual(k.face("key:Lower thirds"), DeckFace(title: "Lower thirds", caption: "ON AIR", icon: "power", tone: .live))
        XCTAssertNil(k.press("mute:1001"))
        wait(2) { self.atem.state.audio[1001]?.mix == 0 }
        XCTAssertEqual(k.face("mute:1001")?.caption, "MUTED")
        XCTAssertNil(k.press("preaching"))
        XCTAssertTrue(preaching.on)
    }

    func testBumperKeyPlaysThenStops() {
        FakeFreeShow.length = 30
        let k = keys()
        XCTAssertEqual(k.face("bumper:Welcome")?.tone, .video)
        k.press("bumper:Welcome")
        wait(6) { k.bumpers.phase == .playing }
        XCTAssertEqual(k.face("bumper:Welcome")?.tone, .live)
        k.press("bumper:Welcome")
        wait(6) { k.bumpers.phase == .idle }
        XCTAssertEqual(k.bumpers.phase, .idle)
        XCTAssertEqual(k.face("bumper:Welcome")?.tone, .video)
    }

    func testThingsTakenOutOfSetupDoNothing() {
        let k = keys()
        XCTAssertEqual(k.face("key:Gone")?.caption, "MISSING")
        XCTAssertNotNil(k.press("key:Gone")); XCTAssertNotNil(k.press("bumper:Gone")); XCTAssertNotNil(k.press("nonsense"))
    }

    func testNothingIsSentWithoutASwitcher() {
        atem.connect("")
        wait(2) { !self.atem.simulated && self.atem.state.program.isEmpty }
        let k = keys(), last = atem.sentLog.last?.id
        XCTAssertNotNil(k.press("cut"))
        XCTAssertEqual(atem.sentLog.last?.id, last)
        XCTAssertEqual(k.face("cut")?.caption, "NO SWITCHER")
    }

    func testLayoutsAreKeptBySizeAndTheFileStaysReadable() throws {
        config.streamDeck.layouts["6"] = ["cut", "", "source:1"]
        XCTAssertEqual(keys().layout(.mini), ["cut", "", "source:1", "", "", ""])
        XCTAssertEqual(keys().layout(.standard).count, 15)
        let back = try JSONDecoder().decode(CueConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(back.streamDeck, config.streamDeck)
        XCTAssertTrue(try JSONDecoder().decode(CueConfig.self, from: Data("{}".utf8)).streamDeck.on, "older setup files still load")
        XCTAssertEqual(DeckKeys.placing("more", at: 5, in: ["a", "b", "c", "d", "e", "f"], perPage: 6).count, 12)
    }

    func testDrawForLooking() throws {
        guard let path = ProcessInfo.processInfo.environment["DECK_PICTURE"] else { return }
        let k = keys(); k.press("key:Lower thirds"); wait(1) { self.atem.state.keyOnAir[0]?[0] == true }
        config.freeshow.bumpers = [Bumper(name: "Service countdown", path: "x", loop: true), Bumper(name: "End of Service", path: "y", loop: true), welcome]
        let l = k.layout(.standard), px = 144, gap = 24
        let c = CGContext(data: nil, width: 5 * (px + gap), height: 3 * (px + gap), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (i, id) in l.enumerated() { c.draw(DeckArt.draw(k.face(id), pixels: px)!, in: CGRect(x: (i % 5) * (px + gap) + 12, y: (2 - i / 5) * (px + gap) + 12, width: px, height: px)) }
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, c.makeImage()!, nil); CGImageDestinationFinalize(d)
    }
}
