import XCTest
import Darwin
import CueATEM

/// The switcher connection must come back on its own, without quitting the app, whatever
/// went wrong: the switcher unreachable at launch (laptop on a phone hotspot), the network
/// changing, a hello that's answered but never finishes, or the switcher going quiet.
/// These run the real connection code against a pretend switcher on this Mac.
final class ATEMReconnectTests: XCTestCase {

    private func wait(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func connected(_ fake: FakeSwitcher) -> ATEMClient {
        let atem = ATEMClient()
        atem.connect("127.0.0.1", port: fake.port)
        return atem
    }

    /// Launched where the switcher can't be reached, then the network changes and it can:
    /// the app connects by itself.
    func testConnectsOnceTheSwitcherBecomesReachable() throws {
        let fake = try FakeSwitcher(startUp: false)
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(6) { if case .offline = atem.link { return true }; return false }
        guard case .offline = atem.link else { return XCTFail("should say offline while unreachable, says \(atem.link)") }
        XCTAssertFalse(atem.isOnline)

        try fake.up()
        wait(10) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "never reconnected after the switcher became reachable: \(atem.link)")
        XCTAssertEqual(atem.state.inputs[1]?.long, "Camera 1")
    }

    /// After many failures the retries are five seconds apart; a network change tries again
    /// at once on a new socket instead of waiting.
    func testNetworkChangeRetriesRightAway() throws {
        let fake = try FakeSwitcher(startUp: false)
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(25)                                          // enough failures to reach the longest wait
        try fake.up()
        let hellosBefore = fake.hellos
        atem.networkChanged("test: joined Wi-Fi")
        let t0 = Date()
        wait(3) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "a network change should reconnect at once: \(atem.link)")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5)
        XCTAssertGreaterThan(fake.hellos, hellosBefore)
    }

    /// The switcher answers the hello but never finishes sending its state (the stuck
    /// "Connecting" seen in the field). The app gives up on that connection and opens a new one.
    func testStalledHandshakeIsRetried() throws {
        let fake = try FakeSwitcher()
        fake.finishHandshake = false
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(2)
        XCTAssertFalse(atem.isOnline)
        wait(4) { fake.hellos >= 2 }
        XCTAssertGreaterThanOrEqual(fake.hellos, 2, "a hello that never finished was left hanging")
        fake.finishHandshake = true
        wait(10) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "should connect once the switcher finishes: \(atem.link)")
    }

    /// The switcher resends its hello reply if it isn't sure we got it. That must not put an
    /// online connection back into Connecting (the stuck label seen in the field) or stop commands.
    func testResentHelloReplyKeepsItOnline() throws {
        let fake = try FakeSwitcher()
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(5) { atem.isOnline }
        XCTAssertTrue(atem.isOnline)
        fake.resendHelloReply()
        fake.resendHelloReply()
        wait(1)
        XCTAssertEqual(atem.link, .online, "a resent hello reply knocked it back to \(atem.link)")
        atem.setPreview(2)
        wait(2) { fake.commands.contains("CPvI") }
        XCTAssertTrue(fake.commands.contains("CPvI"), "the preview command didn't go out")
    }

    /// The switcher goes quiet (cable pulled, Wi-Fi dropped), even if packets from an old
    /// session still arrive: the app notices, says offline, and reconnects when it's back.
    func testSilenceIsNoticedAndRecovered() throws {
        let fake = try FakeSwitcher()
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(5) { atem.isOnline }
        XCTAssertTrue(atem.isOnline)
        fake.silent = true
        fake.staleSessionPings = true
        wait(6) { !atem.isOnline }
        guard case .offline = atem.link else { return XCTFail("silence wasn't noticed: \(atem.link)") }
        XCTAssertNotNil(atem.offlineSince)
        fake.silent = false
        fake.staleSessionPings = false
        wait(10) { atem.isOnline }
        XCTAssertTrue(atem.isOnline, "didn't reconnect after the switcher came back: \(atem.link)")
        XCTAssertNil(atem.offlineSince)
    }

    /// Commands made while offline are not sent, and are logged as not sent.
    func testCommandsWhileOfflineAreNotSent() throws {
        let fake = try FakeSwitcher(startUp: false)
        let atem = connected(fake)
        defer { atem.disconnect() }
        wait(1)
        atem.setPreview(2)
        wait(1) { !atem.sentLog.isEmpty }
        XCTAssertEqual(atem.sentLog.last?.sent, false)
        XCTAssertFalse(fake.commands.contains("CPvI"))
    }
}

/// A pretend ATEM on 127.0.0.1 that behaves like the real one where it matters here: a new
/// session for every hello, its state sent and resent until acknowledged, a ping twice a
/// second, and acknowledgements only accepted for the right session. It can be taken down
/// and brought back on the same port, stall a hello, go quiet, or resend its hello reply.
final class FakeSwitcher {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private(set) var port: UInt16 = 0
    private var client: sockaddr_in?
    private var session: UInt16 = 0x8000
    private var pid: UInt16 = 0
    private var unacked: [UInt16: [UInt8]] = [:]
    private var running = true
    private var _hellos = 0
    private var _commands: [String] = []
    private var _finish = true, _silent = false, _stale = false

    var hellos: Int { lock.lock(); defer { lock.unlock() }; return _hellos }
    var commands: [String] { lock.lock(); defer { lock.unlock() }; return _commands }
    var finishHandshake: Bool { get { locked { _finish } } set { locked { _finish = newValue } } }
    var silent: Bool { get { locked { _silent } } set { locked { _silent = newValue } } }
    var staleSessionPings: Bool { get { locked { _stale } } set { locked { _stale = newValue } } }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    init(startUp: Bool = true) throws {
        // Find a free port, then keep using it across down and up.
        let probe = socket(AF_INET, SOCK_DGRAM, 0)
        var a = Self.addr(0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &len) } }
        port = UInt16(bigEndian: a.sin_port)
        close(probe)
        if startUp { try up() }
        Thread.detachNewThread { [weak self] in self?.receiveLoop() }
        Thread.detachNewThread { [weak self] in self?.timerLoop() }
    }

    deinit { running = false; down() }

    static func addr(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    func up() throws {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = Self.addr(port)
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard r == 0 else { close(s); throw POSIXError(.EADDRINUSE) }
        locked { fd = s }
    }

    func down() {
        lock.lock(); let s = fd; fd = -1; client = nil; unacked.removeAll(); lock.unlock()
        if s >= 0 { close(s) }
    }

    private func sendRaw(_ bytes: [UInt8]) {
        lock.lock(); let s = fd; var to = client; lock.unlock()
        guard s >= 0, to != nil else { return }
        _ = bytes.withUnsafeBytes { buf in
            withUnsafePointer(to: &to!) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(s, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }

    private static func header(flags: UInt8, length: Int, session: UInt16, ack: UInt16 = 0, id: UInt16 = 0) -> [UInt8] {
        [flags << 3 | UInt8((length >> 8) & 7), UInt8(length & 0xFF), UInt8(session >> 8), UInt8(session & 0xFF),
         UInt8(ack >> 8), UInt8(ack & 0xFF), 0, 0, 0, 0, UInt8(id >> 8), UInt8(id & 0xFF)]
    }

    private static func cmd(_ name: String, _ data: [UInt8]) -> [UInt8] {
        let n = 8 + data.count
        return [UInt8(n >> 8), UInt8(n & 0xFF), 0, 0] + Array(name.utf8) + data
    }

    private static func name(_ s: String, _ width: Int) -> [UInt8] { Array((Array(s.utf8) + [UInt8](repeating: 0, count: width)).prefix(width)) }

    /// Sends a packet that asks for an acknowledgement, and keeps it to resend until acked.
    private func reliable(_ payload: [UInt8], session s: UInt16? = nil) {
        lock.lock()
        pid = (pid + 1) % 32768
        let p = Self.header(flags: 0x01, length: 12 + payload.count, session: s ?? session, id: pid) + payload
        if s == nil { unacked[pid] = p }
        lock.unlock()
        sendRaw(p)
    }

    func resendHelloReply() {
        sendRaw(Self.header(flags: 0x02, length: 20, session: 0x53AB) + [2, 0, 0, 1, 0, 0, 0, 0])
    }

    private func dump(finish: Bool) {
        var cmds = Self.cmd("_ver", [0, 2, 0, 30]) + Self.cmd("_pin", Self.name("ATEM (fake)", 44))
        for (i, n) in [(1, "Camera 1"), (2, "Camera 2")] { cmds += Self.cmd("InPr", [0, UInt8(i)] + Self.name(n, 20) + Self.name("CAM\(i)", 4) + [UInt8](repeating: 0, count: 10)) }
        cmds += Self.cmd("PrgI", [0, 0, 0, 1]) + Self.cmd("PrvI", [0, 0, 0, 2, 0, 0, 0, 0])
        reliable(cmds)
        if finish { reliable(Self.cmd("InCm", [0, 0, 0, 0])) }
    }

    private func receiveLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while running {
            lock.lock(); let s = fd; lock.unlock()
            guard s >= 0 else { usleep(20_000); continue }
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(s, &buf, buf.count, 0, $0, &len) } }
            guard n >= 12 else { continue }
            let b = Array(buf[0..<n])
            let flags = b[0] >> 3
            let pktSession = UInt16(b[2]) << 8 | UInt16(b[3])
            if flags & 0x02 != 0 {                                   // hello: a new session
                lock.lock()
                client = from; _hellos += 1; session &+= 1; pid = 0; unacked.removeAll()
                let finish = _finish
                lock.unlock()
                resendHelloReply()
                dump(finish: finish)
                continue
            }
            lock.lock(); let mine = pktSession == session; lock.unlock()
            guard mine else { continue }                             // the real switcher ignores other sessions
            if flags & 0x10 != 0 {
                let acked = UInt16(b[4]) << 8 | UInt16(b[5])
                lock.lock(); unacked = unacked.filter { (Int(acked) - Int($0.key) + 32768) % 32768 >= 16384 }; lock.unlock()
            }
            if flags & 0x01 != 0 {
                let id = UInt16(b[10]) << 8 | UInt16(b[11])
                sendRaw(Self.header(flags: 0x10, length: 12, session: pktSession, ack: id))
                if n >= 20 { let name = String(decoding: b[16..<20], as: UTF8.self); lock.lock(); _commands.append(name); lock.unlock() }
            }
        }
    }

    private func timerLoop() {
        var tick = 0
        while running {
            usleep(100_000); tick += 1
            lock.lock(); let quiet = _silent, stale = _stale, pending = Array(unacked.values), hasClient = client != nil, s = session; lock.unlock()
            guard hasClient else { continue }
            if stale && tick % 3 == 0 { reliable([], session: s &- 100) }
            if quiet { continue }
            for p in pending { var r = p; r[0] |= 0x04 << 3; sendRaw(r) }
            if tick % 5 == 0 { reliable([]) }
        }
    }
}
