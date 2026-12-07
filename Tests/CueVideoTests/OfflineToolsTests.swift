import XCTest
import CueATEM
@testable import CueVideo

/// Claude's switcher tools must say so when nothing was sent, and get_status must say when
/// the switcher state is old. Runs the same code the control server runs, against
/// Tools/fake_atem.py, through a switcher that goes away and comes back.
final class OfflineToolsTests: XCTestCase {
    private var fake: Process?
    private var fakeLog = Pipe()
    private var fakeOutput = ""
    private let port: UInt16 = 19_910

    override class func setUp() {
        // Any CUEVIDEO_ setting makes the config store read-only, so nothing here can be
        // written over the real setup.
        setenv("CUEVIDEO_TEST", "1", 1)
    }

    override func tearDown() { stopFake(); ControlTools.atem.disconnect() }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func startFake() throws {
        let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tools/fake_atem.py")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-u", tools.path, String(port)]
        fakeLog = Pipe()
        p.standardOutput = fakeLog
        fakeLog.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            DispatchQueue.main.async { self?.fakeOutput += s }
        }
        try p.run()
        fake = p
    }

    private func stopFake() {
        fake?.terminate(); fake?.waitUntilExit(); fake = nil
        fakeLog.fileHandleForReading.readabilityHandler = nil
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = [:]
        ControlTools.call(name, args) { out = $0 }
        return out
    }

    private func switcherStatus() -> [String: Any] { call("get_status")["switcher"] as? [String: Any] ?? [:] }

    func testToolsTellTheTruthWhileOffline() throws {
        guard Booth.shared.store.readOnly else { throw XCTSkip("config store isn't read-only; not risking the real setup") }
        let atem = ControlTools.atem
        atem.connect("127.0.0.1", port: port)

        // Switcher unreachable: commands fail, nothing is claimed.
        wait(6) { if case .offline = atem.link { return true }; return false }
        var r = call("set_next", ["source": 2])
        XCTAssertNil(r["ok"], "set_next claimed success while offline: \(r)")
        XCTAssertTrue((r["error"] as? String ?? "").contains("Nothing was sent"), "\(r)")
        var st = switcherStatus()
        XCTAssertEqual(st["state_is_current"] as? Bool, false)
        XCTAssertEqual(st["stale"] as? Bool, true)

        // Switcher comes up: it connects by itself and commands go through.
        try startFake()
        wait(12) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "never connected to the fake switcher: \(atem.link)")
        r = call("set_next", ["source": 2])
        XCTAssertEqual(r["ok"] as? Bool, true, "\(r)")
        wait(2) { self.fakeOutput.contains("RX CPvI") }
        XCTAssertTrue(fakeOutput.contains("RX CPvI"), "the switcher never got the preview command")
        st = switcherStatus()
        XCTAssertEqual(st["state_is_current"] as? Bool, true)
        XCTAssertNil(st["stale"])

        // Switcher goes away: the state is marked old, with when, and commands fail again.
        stopFake()
        wait(6) { !atem.isOnline }
        st = switcherStatus()
        XCTAssertEqual(st["stale"] as? Bool, true)
        XCTAssertNotNil(st["offline_since"])
        XCTAssertTrue((st["note"] as? String ?? "").contains("may be out of date"), "\(st)")
        r = call("cut")
        XCTAssertNil(r["ok"])
        XCTAssertNotNil(r["error"])

        // And comes back without a restart.
        try startFake()
        wait(12) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "didn't reconnect when the switcher came back: \(atem.link)")
    }
}
