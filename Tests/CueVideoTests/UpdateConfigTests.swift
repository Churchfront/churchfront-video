import XCTest
@testable import CueVideo

/// update_config must refuse fields the config format doesn't have, instead of dropping them
/// and saving the rest (for example {"label":"Lyrics","kind":"dsk","keyer":2} was saved as
/// {"label":"Lyrics","keyer":2}: upstream key 2 instead of DSK 2).
final class UpdateConfigTests: XCTestCase {

    private func roundTrip(_ obj: [String: Any]) throws -> [String: Any] {
        let c = try JSONDecoder().decode(CueConfig.self, from: JSONSerialization.data(withJSONObject: obj))
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as! [String: Any]
    }

    func testUnknownKeyFieldIsCaught() throws {
        let given: [String: Any] = ["keys": [["label": "Lyrics", "kind": "dsk", "keyer": 2]]]
        XCTAssertEqual(ControlTools.unknownFields(given, try roundTrip(given)), ["keys[0].kind"])
    }

    func testRightKeyFormatPasses() throws {
        let given: [String: Any] = ["keys": [["label": "Lyrics", "dsk": 2], ["label": "Lower thirds", "me": 1, "keyer": 1, "ndi": "X"]]]
        XCTAssertEqual(ControlTools.unknownFields(given, try roundTrip(given)), [])
    }

    func testNullMeansLeftOut() throws {
        let given: [String: Any] = ["sources": [["input": 9, "label": "Cam 1", "ndi": NSNull()]]]
        XCTAssertEqual(ControlTools.unknownFields(given, try roundTrip(given)), [])
    }

    func testUnknownFieldsDeeperAreCaught() throws {
        let given: [String: Any] = [
            "sources": [["input": 9, "label": "Cam 1", "rtsp_url": "x"]],
            "routes": [["label": "Lobby", "set": [["aux": 4, "source": 10010, "mix": 1]]]],
        ]
        XCTAssertEqual(Set(ControlTools.unknownFields(given, try roundTrip(given))), ["sources[0].rtsp_url", "routes[0].set[0].mix"])
    }

    func testEverySwitcherCommandIsGuarded() {
        for name in ["set_next", "set_live", "cut", "fade", "fade_to_black", "set_streaming", "set_recording", "dsk", "set_aux", "run_macro"] {
            XCTAssertTrue(ControlTools.switcherCommands.contains(name), name)
        }
        XCTAssertFalse(ControlTools.switcherCommands.contains("get_status"))
        XCTAssertFalse(ControlTools.switcherCommands.contains("camera_move"))
    }
}
