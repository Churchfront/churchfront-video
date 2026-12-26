import XCTest
import Network
import CueATEM

/// BirdDog P200s: VISCA over IP with BirdDog's own numbers, and its web API for presets.
/// The pretend camera answers as real ones (firmware 5.5.114) were seen to.
final class BirdDogTests: XCTestCase {
    /// Held for the whole test: it stops answering once it's let go.
    private var fake: FakeBirdDog?

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "ptzCameras")
        BirdDogAPI.port = 8080
        fake = nil
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func start(format: String = "1080p59.94") throws -> (FakeBirdDog, PTZController, PTZCamera) {
        let fake = try FakeBirdDog(format: format)
        self.fake = fake
        BirdDogAPI.port = fake.apiPort
        var cam = PTZCamera(); cam.host = "127.0.0.1"; cam.port = fake.port; cam.proto = .birdDog
        let ptz = PTZController(load: false)
        ptz.cameras = [cam]
        return (fake, ptz, cam)
    }

    func testConfigNamesTheProtocolAndGetsThePort() throws {
        let c = try JSONDecoder().decode(PTZCamera.self, from: Data(#"{"host":"192.0.2.5","proto":"birdDog"}"#.utf8))
        XCTAssertEqual(c.proto, .birdDog)
        XCTAssertEqual(c.port, 52381)
    }

    /// It has no color temperature and refuses to be asked for one; exposure must still show.
    func testExposureIsReadInBirdDogUnits() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil && ptz.models[cam.id] != nil }
        let e = try XCTUnwrap(ptz.exposure[cam.id], "exposure was never reported")
        XCTAssertEqual(e.value.shutter, 125)     // position 9 at 59.94
        XCTAssertEqual(e.value.iris, 680)        // position 9
        XCTAssertEqual(e.value.gain, 321)        // position 10: 32.1 dB
        XCTAssertEqual(e.value.wb, "tungsten")   // indoor
        XCTAssertFalse(e.gainAuto)
        XCTAssertTrue(e.kelvinList.isEmpty)
        XCTAssertEqual(ptz.models[cam.id], "BirdDog P200A4_A5")
        XCTAssertFalse(fake.commands.contains { $0.count > 3 && $0[1] == 0x09 && $0[3] == 0x20 }, "asked for color temperature")
    }

    func testFiftyHzCamerasUseTheirOwnShutterSpeeds() throws {
        let (_, ptz, cam) = try start(format: "1080p50")
        wait(3) { ptz.exposure[cam.id]?.value.shutter == 120 }
        XCTAssertEqual(ptz.exposure[cam.id]?.value.shutter, 120)
    }

    func testSettingExposureSendsBirdDogPositions() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil }
        ptz.setExposure(PTZExposure(gain: 71, shutter: 60, iris: 160), camera: cam.id)
        let want: [[UInt8]] = [[0x81, 0x01, 0x04, 0x39, 0x03, 0xFF],
                               [0x81, 0x01, 0x04, 0x4A, 0, 0, 0, 6, 0xFF],
                               [0x81, 0x01, 0x04, 0x4B, 0, 0, 1, 1, 0xFF],
                               [0x81, 0x01, 0x04, 0x4C, 0, 0, 0, 3, 0xFF]]
        wait(2) { want.allSatisfy(fake.commands.contains) }
        for w in want { XCTAssertTrue(fake.commands.contains(w), "never sent \(w)") }
    }

    func testDriveStaysWithinTheCamerasSpeedsAndStops() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.drive(x: 1, y: 1, camera: cam.id)
        let full: [UInt8] = [0x81, 0x01, 0x06, 0x01, 21, 18, 0x02, 0x01, 0xFF]
        wait(1) { fake.commands.contains(full) }
        XCTAssertTrue(fake.commands.contains(full))
        ptz.stopDrive(camera: cam.id)
        let stop: [UInt8] = [0x81, 0x01, 0x06, 0x01, 1, 1, 0x03, 0x03, 0xFF]
        wait(1) { fake.commands.contains(stop) }
        XCTAssertTrue(fake.commands.contains(stop))
    }

    /// Pan stands still on step 1, so the slowest manual speed has to use step 2.
    func testTheSlowestManualPanStillMoves() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.manualSpeed = 0.25
        for (x, way) in [(1.0, UInt8(0x02)), (-1.0, UInt8(0x01))] {
            ptz.drive(x: x, y: 0, camera: cam.id)
            let want: [UInt8] = [0x81, 0x01, 0x06, 0x01, 2, 1, way, 0x03, 0xFF]
            wait(1) { fake.commands.contains(want) }
            XCTAssertTrue(fake.commands.contains(want), "never sent \(want)")
        }
    }

    /// Going back to where someone was last seen leaves the zoom alone when it's asked to.
    func testGoingBackCanLeaveTheZoomAlone() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        let isZoom: ([UInt8]) -> Bool = { $0.count > 3 && $0[1] == 0x01 && $0[2] == 0x04 && $0[3] == 0x47 }
        let isMove: ([UInt8]) -> Bool = { $0.count > 3 && $0[1] == 0x01 && $0[2] == 0x06 && $0[3] == 0x02 }
        let p = PTZPosition(pan: 294, tilt: 5, zoom: 8000)
        ptz.trackGo(to: p, zoom: false, camera: cam.id)
        wait(1) { fake.commands.contains(where: isMove) }
        wait(0.2)
        XCTAssertTrue(fake.commands.contains(where: isMove))
        XCTAssertFalse(fake.commands.contains(where: isZoom))
        ptz.trackGo(to: p, zoom: true, camera: cam.id)
        wait(1) { fake.commands.contains(where: isZoom) }
        XCTAssertTrue(fake.commands.contains(where: isZoom))
    }

    func testPositionInDegreesAndInCounts() throws {
        let (_, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil }
        var degrees: PTZPosition?, counts: PTZPosition?
        ptz.readPosition(camera: cam.id) { degrees = $0 }
        wait(1) { degrees != nil }
        ptz.readShotPosition(camera: cam.id) { counts = $0 }
        wait(1) { counts != nil }
        XCTAssertEqual(counts, PTZPosition(pan: 294, tilt: -5, zoom: 0))
        XCTAssertEqual(degrees?.pan, 3101)       // 294 counts at 9.48 a degree
        XCTAssertEqual(degrees?.zoom, 6370)
    }

    /// Zoom positions and the angles of view measured for them.
    func testZoomUsesTheMeasuredAngles() {
        let u = VISCAUnits.birdDogP200()
        XCTAssertEqual(u.fov(zoom: 0), 63.7, accuracy: 0.01)
        XCTAssertEqual(u.fov(zoom: 11000), 12.9, accuracy: 0.01)
        XCTAssertEqual(u.fov(zoom: 16384), 2.4, accuracy: 0.01)
        XCTAssertEqual(u.fov(zoom: 12500), 8.88, accuracy: 0.05)
        XCTAssertEqual(u.fov(zoom: 20000), 2.4, accuracy: 0.01)
    }

    func testTrackingSpeedsBecomeTheCamerasSteps() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.trackDriveRaw(pan: 290, tilt: -360, camera: cam.id)
        let want: [UInt8] = [0x81, 0x01, 0x06, 0x01, 2, 2, 0x02, 0x02, 0xFF]
        wait(1) { fake.commands.contains(want) }
        XCTAssertTrue(fake.commands.contains(want))
    }

    func testPresetsGoThroughTheWebAPI() throws {
        let (fake, ptz, cam) = try start()
        ptz.recall(3, camera: cam.id)
        wait(2) { fake.posts.contains { $0.hasPrefix("/recall") } }
        XCTAssertEqual(fake.posts.first, #"/recall {"Preset":"Preset-3"}"#)
        XCTAssertFalse(fake.commands.contains { $0.count > 3 && $0[3] == 0x3F }, "recalled over VISCA as well")
        var why: String?
        ptz.deleteCameraPreset(3, camera: cam.id) { why = $0 }
        wait(1) { why != nil }
        XCTAssertNotNil(why)
    }

    /// An answer that's lost on the way must not leave the next exposure read taking the wrong one.
    func testALostHeartbeatDoesNotUpsetExposure() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil }
        XCTAssertNotNil(ptz.exposure[cam.id])
        wait(1)
        // The next heartbeat goes unanswered, and exposure is set and read back straight after.
        fake.silent = true
        let asked = fake.heard
        wait(6) { fake.heard > asked }
        XCTAssertGreaterThan(fake.heard, asked)
        fake.silent = false
        ptz.setExposure(PTZExposure(wb: "auto"), camera: cam.id)      // shown at once; the camera says tungsten
        XCTAssertEqual(ptz.exposure[cam.id]?.value.wb, "auto")
        wait(1.3) { ptz.exposure[cam.id]?.value.wb == "tungsten" }
        XCTAssertEqual(ptz.exposure[cam.id]?.value.wb, "tungsten")
    }

    private let stop: [UInt8] = [0x81, 0x01, 0x06, 0x01, 1, 1, 0x03, 0x03, 0xFF]

    /// UDP loses packets: a stop that goes missing is sent again, or the camera would carry on.
    func testALostStopIsSentAgain() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.drive(x: 1, y: 0, camera: cam.id)
        wait(0.2)
        fake.lose(stop, times: 2)
        ptz.stopDrive(camera: cam.id)
        wait(2) { fake.commands.contains(self.stop) }
        XCTAssertEqual(fake.lost.count, 2)
        XCTAssertTrue(fake.commands.contains(stop), "the stop never arrived")
        // Acknowledged: that's the end of it.
        wait(0.8)
        XCTAssertEqual(fake.commands.filter { $0 == self.stop }.count, 1)
    }

    /// The network can go for longer than that, with nothing to show it on this end.
    func testAStopIsKeptUpThroughALongSilence() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.drive(x: 1, y: 0, camera: cam.id)
        wait(0.2)
        fake.silent = true
        ptz.stopDrive(camera: cam.id)
        wait(5)
        fake.silent = false
        wait(2) { fake.commands.contains(self.stop) }
        XCTAssertTrue(fake.commands.contains(stop), "gave up on the stop")
    }

    /// Nor does it depend on the camera having been heard to take the drive.
    func testAStopIsKeptUpWhenTheDriveWasNeverAcknowledged() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        fake.answer([0x81, 0x01, 0x06, 0x01, 21, 1, 0x02, 0x03, 0xFF], with: [])
        ptz.drive(x: 1, y: 0, camera: cam.id)
        wait(0.1)
        fake.silent = true
        ptz.stopDrive(camera: cam.id)
        wait(5)
        fake.silent = false
        wait(2) { fake.commands.contains(self.stop) }
        XCTAssertTrue(fake.commands.contains(stop), "gave up on the stop")
    }

    /// A preset isn't sent while a stop can't get through: the stop comes first.
    func testAPresetDoesNotReplaceAStopThatIsNotGettingThrough() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        ptz.drive(x: 1, y: 0, camera: cam.id)
        wait(0.2)
        fake.lose(stop, times: 6)
        ptz.stopDrive(camera: cam.id)
        ptz.recall(3, camera: cam.id)
        wait(4) { fake.commands.contains(self.stop) }
        XCTAssertTrue(fake.commands.contains(stop))
        XCTAssertTrue(fake.posts.isEmpty)
    }

    func testFrameRates() {
        for f in ["1080p25", "1080i50", "2160p50"] { XCTAssertEqual(BirdDogAPI.isFiftyHz(f), true, f) }
        for f in ["1080p59.94", "1080p29.97", "720p60", "1080p24"] { XCTAssertEqual(BirdDogAPI.isFiftyHz(f), false, f) }
        for f in ["", "none", "1080p"] { XCTAssertNil(BirdDogAPI.isFiftyHz(f), f) }
    }

    /// Sending it again must not cut short a move that came after it.
    func testALostStopGivesWayToANewMove() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        fake.lose(stop, times: 100)
        ptz.stopDrive(camera: cam.id)
        wait(1) { !fake.lost.isEmpty }
        ptz.trackGo(to: PTZPosition(pan: 294, tilt: 5, zoom: 0), zoom: false, camera: cam.id)
        wait(0.1)
        let before = fake.lost.count
        wait(1)
        XCTAssertEqual(fake.lost.count, before)
    }

    /// Any of the exposure answers can be lost; the others must still go where they belong.
    func testALostExposureAnswerIsAskedForAgain() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil }
        for ask: [UInt8] in [[0x81, 0x09, 0x04, 0x4A, 0xFF], [0x81, 0x09, 0x04, 0x39, 0xFF], [0x81, 0x09, 0x04, 0x35, 0xFF]] {
            let had = fake.lost.count
            fake.lose(ask, times: 1)
            ptz.setExposure(PTZExposure(shutter: 60, wb: "auto"), camera: cam.id)   // shown at once; the camera says otherwise
            wait(4) { ptz.exposure[cam.id]?.value.wb == "tungsten" }
            XCTAssertEqual(fake.lost.count, had + 1)
            let e = try XCTUnwrap(ptz.exposure[cam.id])
            XCTAssertEqual(e.value.shutter, 125)
            XCTAssertEqual(e.value.iris, 680)
            XCTAssertEqual(e.value.gain, 321)
            XCTAssertEqual(e.value.wb, "tungsten")
            XCTAssertFalse(e.gainAuto)
        }
    }

    /// A preset that doesn't happen must leave the camera standing.
    func testAFailedPresetStopsTheCamera() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        fake.refusing = true
        ptz.drive(x: 1, y: 0, camera: cam.id)
        ptz.recall(3, camera: cam.id)
        wait(3) { fake.commands.contains(self.stop) }
        XCTAssertEqual(fake.posts.count, 1)
        XCTAssertTrue(fake.commands.contains(stop), "left moving")
    }

    /// Zooming meanwhile says nothing about the pan, which still has to stop.
    func testAFailedPresetStopsThePanEvenAfterAZoom() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        fake.refusing = true
        ptz.drive(x: 1, y: 0, camera: cam.id)
        ptz.recall(3, camera: cam.id)
        ptz.zoom(1, camera: cam.id)
        wait(3) { fake.commands.contains(self.stop) }
        XCTAssertTrue(fake.commands.contains(stop), "left moving")
        XCTAssertFalse(fake.commands.contains([0x81, 0x01, 0x04, 0x07, 0x00, 0xFF]), "stopped a zoom that came later")
    }

    /// A move to a place is sent again if it's lost; if it never gets there, the camera stops.
    func testALostMoveIsSentAgainOrStopped() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        let go: [UInt8] = [0x81, 0x01, 0x06, 0x02, 4, 3, 0, 1, 2, 6, 0, 0, 0, 5, 0xFF]
        ptz.drive(x: 1, y: 0, camera: cam.id)
        wait(0.2)
        fake.lose(go, times: 2)
        ptz.trackGo(to: PTZPosition(pan: 294, tilt: 5, zoom: 0), zoom: false, camera: cam.id)
        wait(2) { fake.commands.contains(go) }
        XCTAssertTrue(fake.commands.contains(go))
        wait(0.5)
        XCTAssertFalse(fake.commands.contains(stop))
        fake.lose(go, times: 100)
        ptz.trackGo(to: PTZPosition(pan: 294, tilt: 5, zoom: 0), zoom: false, camera: cam.id)
        wait(6) { fake.commands.contains(self.stop) }
        XCTAssertTrue(fake.commands.contains(stop), "left moving")
    }

    /// A move can fail after the camera has taken it on, or be turned down naming a socket.
    func testAMoveThatFailsEndsInAStop() throws {
        let go: [UInt8] = [0x81, 0x01, 0x06, 0x02, 4, 3, 0, 1, 2, 6, 0, 0, 0, 5, 0xFF]
        for answers: [[UInt8]] in [[[0x90, 0x41, 0xFF], [0x90, 0x61, 0x41, 0xFF]], [[0x90, 0x60, 0x02, 0xFF]], [[0x90, 0x61, 0x02, 0xFF]]] {
            let (fake, ptz, cam) = try start()
            wait(3) { ptz.online.contains(cam.id) }
            fake.answer(go, with: answers)
            ptz.drive(x: 1, y: 0, camera: cam.id)
            wait(0.2)
            ptz.trackGo(to: PTZPosition(pan: 294, tilt: 5, zoom: 0), zoom: false, camera: cam.id)
            wait(2) { fake.commands.contains(self.stop) }
            XCTAssertTrue(fake.commands.contains(stop), "left moving after \(answers)")
        }
    }

    /// Which position a shutter speed is depends on the frame rate, so a change waits for it.
    func testAShutterSpeedWaitsForTheFrameRate() throws {
        let (fake, ptz, cam) = try start(format: "")
        wait(3) { ptz.exposure[cam.id] != nil }
        let fiftieth: [UInt8] = [0x81, 0x01, 0x04, 0x4A, 0, 0, 0, 6, 0xFF]
        ptz.setExposure(PTZExposure(shutter: 50), camera: cam.id)
        ptz.setExposure(PTZExposure(wb: "daylight"), camera: cam.id)      // nothing to wait for
        wait(0.5)
        XCTAssertTrue(fake.commands.contains([0x81, 0x01, 0x04, 0x35, 0x02, 0xFF]))
        XCTAssertFalse(fake.commands.contains(fiftieth))
        fake.format = "1080p50"
        wait(3) { fake.commands.contains(fiftieth) }
        XCTAssertTrue(fake.commands.contains(fiftieth))
    }

    /// Saving an exposure waits for the camera's answers, and says so if they never come.
    func testSavingAnExposureWaitsForIt() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.exposure[cam.id]?.value.shutter != nil }
        fake.lose([0x81, 0x09, 0x04, 0x4B, 0xFF], times: 2)
        var worked: Bool?
        ptz.saveShot("Lost", camera: cam.id, kind: .exposure) { worked = $0 }
        wait(4) { worked != nil }
        XCTAssertEqual(worked, true)
        XCTAssertEqual(fake.lost.count, 2)
        XCTAssertEqual(ptz.cameras.first?.shots.first?.exposure?.iris, 680)
        fake.silent = true
        worked = nil
        ptz.saveShot("Never", camera: cam.id, kind: .exposure) { worked = $0 }
        wait(6) { worked != nil }
        XCTAssertEqual(worked, false)
        XCTAssertEqual(ptz.cameras.first?.shots.count, 1)
    }

    /// The web API can be slower to start than the rest of the camera.
    func testTheFrameRateIsAskedForUntilItAnswers() throws {
        let (fake, ptz, cam) = try start(format: "")
        wait(3) { ptz.exposure[cam.id] != nil }
        XCTAssertNil(ptz.exposure[cam.id]?.value.shutter)     // not known yet, so not guessed
        XCTAssertEqual(ptz.exposure[cam.id]?.shutterList, [])
        fake.format = "1080p50"
        wait(7) { ptz.exposure[cam.id]?.value.shutter == 120 }
        XCTAssertEqual(ptz.exposure[cam.id]?.value.shutter, 120)
    }

    /// Other things answer on port 8080, some with far more than was asked for.
    func testABigAnswerIsGivenUpOn() throws {
        let (fake, _, _) = try start()
        let fetch = SmallFetch(timeout: 3)
        var about: Data??, big: Data??
        let base = "http://127.0.0.1:\(fake.apiPort)"
        fetch.get(try XCTUnwrap(URL(string: base + "/about"))) { d in DispatchQueue.main.async { about = .some(d) } }
        fetch.get(try XCTUnwrap(URL(string: base + "/big"))) { d in DispatchQueue.main.async { big = .some(d) } }
        fetch.finish()
        wait(4) { about != nil && big != nil }
        XCTAssertNotNil(about ?? nil)
        XCTAssertTrue(big != nil && big! == nil, "took a big answer")
    }

    /// Cameras get switched on after the app, and unplugged while it runs.
    func testACameraThatStartsLateAndLeavesIsNoticed() throws {
        let (fake, ptz, cam) = try start()
        wait(3) { ptz.online.contains(cam.id) }
        XCTAssertTrue(ptz.online.contains(cam.id))
        fake.silent = true
        wait(16) { !ptz.online.contains(cam.id) }
        XCTAssertFalse(ptz.online.contains(cam.id), "still shown as answering")
        fake.silent = false
        wait(6) { ptz.online.contains(cam.id) }
        XCTAssertTrue(ptz.online.contains(cam.id), "didn't come back by itself")
    }
}

/// A pretend P200: VISCA over UDP, and the web API.
final class FakeBirdDog {
    private let udp: NWListener, tcp: NWListener
    private let queue = DispatchQueue(label: "fake.birddog")
    private let lock = NSLock()
    private var _commands: [[UInt8]] = [], _posts: [String] = [], _silent = false, _refusing = false, _heard = 0
    private var _format: String, _losing: (what: [UInt8], times: Int)?, _lost: [[UInt8]] = [], _answers: [[UInt8]: [[UInt8]]] = [:]
    let port: UInt16, apiPort: UInt16

    var commands: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return _commands }
    /// Packets that came in, answered or not.
    var heard: Int { lock.lock(); defer { lock.unlock() }; return _heard }
    /// The video format its web API gives; empty for an API that isn't ready.
    var format: String {
        get { lock.lock(); defer { lock.unlock() }; return _format }
        set { lock.lock(); _format = newValue; lock.unlock() }
    }
    /// Answers this message like this, not as usual.
    func answer(_ what: [UInt8], with: [[UInt8]]) { lock.lock(); _answers[what] = with; lock.unlock() }
    private func special(_ v: [UInt8]) -> [[UInt8]]? { lock.lock(); defer { lock.unlock() }; return _answers[v] }
    /// Whether its web API turns down every POST.
    var refusing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _refusing }
        set { lock.lock(); _refusing = newValue; lock.unlock() }
    }
    /// Loses this message on its way here, so many times.
    func lose(_ what: [UInt8], times: Int) { lock.lock(); _losing = (what, times); lock.unlock() }
    var lost: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return _lost }
    private func loses(_ v: [UInt8]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let l = _losing, l.what == v, l.times > 0 else { return false }
        _losing = (l.what, l.times - 1); _lost.append(v)
        return true
    }
    /// "/path body" of each POST.
    var posts: [String] { lock.lock(); defer { lock.unlock() }; return _posts }
    var silent: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _silent }
        set { lock.lock(); _silent = newValue; lock.unlock() }
    }

    init(format: String) throws {
        _format = format
        udp = try NWListener(using: .udp, on: .any)
        tcp = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        var onUDP: ((NWConnection) -> Void)?, onTCP: ((NWConnection) -> Void)?
        let q = queue
        udp.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        tcp.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        udp.newConnectionHandler = { c in q.async { c.start(queue: q); onUDP?(c) } }
        tcp.newConnectionHandler = { c in q.async { c.start(queue: q); onTCP?(c) } }
        udp.start(queue: q); tcp.start(queue: q)
        guard ready.wait(timeout: .now() + 3) == .success, ready.wait(timeout: .now() + 3) == .success,
              let u = udp.port?.rawValue, let t = tcp.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        port = u; apiPort = t
        onUDP = { [weak self] in self?.visca($0) }
        onTCP = { [weak self] in self?.http($0, Data()) }
    }

    deinit { udp.cancel(); tcp.cancel() }

    private func visca(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, err in
            guard let self else { return }
            self.lock.lock(); self._heard += 1; self.lock.unlock()
            if let d = data.map({ [UInt8]($0) }), d.count > 8, !self.silent {
                if d[0] == 0x02 {
                    c.send(content: Data([0x02, 0x01, 0, 1, 0, 0, 0, 0, 0x01]), completion: .idempotent)
                } else if !self.loses(Array(d[8...])) {
                    let v = Array(d[8...])
                    self.lock.lock(); self._commands.append(v); self.lock.unlock()
                    for r in self.special(v) ?? self.replies(v) {
                        c.send(content: Data([0x01, 0x11, 0, UInt8(r.count)] + d[4..<8] + r), completion: .idempotent)
                    }
                }
            }
            if err == nil { self.visca(c) }
        }
    }

    private func replies(_ v: [UInt8]) -> [[UInt8]] {
        guard v[1] == 0x09 else { return [[0x90, 0x41, 0xFF], [0x90, 0x51, 0xFF]] }
        switch (v[2], v[3]) {
        case (0x06, 0x12): return [[0x90, 0x50, 0, 1, 2, 6, 0xF, 0xF, 0xF, 0xB, 0xFF]]
        case (0x04, 0x47): return [[0x90, 0x50, 0, 0, 0, 0, 0xFF]]
        case (0x04, 0x00): return [[0x90, 0x50, 0x02, 0xFF]]
        case (0x04, 0x39): return [[0x90, 0x50, 0x03, 0xFF]]
        case (0x04, 0x35): return [[0x90, 0x50, 0x01, 0xFF]]
        case (0x04, 0x4A), (0x04, 0x4B): return [[0x90, 0x50, 0, 0, 0, 9, 0xFF]]
        case (0x04, 0x4C): return [[0x90, 0x50, 0, 0, 0, 0xA, 0xFF]]
        default: return [[0x90, 0x60, 0x02, 0xFF]]
        }
    }

    private func http(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            let text = String(decoding: got + (data ?? Data()), as: UTF8.self)
            let parts = text.components(separatedBy: "\r\n\r\n")
            let post = text.hasPrefix("POST")
            guard parts.count > 1, !post || parts[1].hasSuffix("}") else {
                if err == nil, !done { self.http(c, Data(text.utf8)) } else { c.cancel() }
                return
            }
            let path = String(text.split(separator: " ")[1])
            var body = "{}"
            if post { self.lock.lock(); self._posts.append("\(path) \(parts[1])"); self.lock.unlock() }
            else if path == "/about" { body = #"{"HardwareVersion":"BirdDog P200A4_A5","HostName":"camera-a"}"# }
            else if path == "/big" { body = String(repeating: "x", count: 200_000) }
            else if path == "/encodesetup", !self.format.isEmpty { body = "{\"VideoFormat\":\"\(self.format)\"}" }
            let status = post && self.refusing ? "500 Internal Server Error" : "200 OK"
            let reply = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}
