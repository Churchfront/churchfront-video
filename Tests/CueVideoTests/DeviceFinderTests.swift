import XCTest
@testable import CueVideo

final class DeviceFinderTests: XCTestCase {
    func testAP200IsNamedWithItsProtocol() throws {
        let f = try XCTUnwrap(DeviceFinder.birdDog(Data(#"{"HardwareVersion":"BirdDog P200A4_A5","HostName":"camera-a"}"#.utf8), host: "192.0.2.7"))
        XCTAssertEqual(f.name, "camera-a")
        XCTAssertEqual(f.host, "192.0.2.7")
        XCTAssertTrue(f.kind.contains("proto birdDog"))
    }

    func testOtherDevicesOnThatPortAreIgnored() {
        XCTAssertNil(DeviceFinder.birdDog(Data(#"{"HardwareVersion":"Something else"}"#.utf8), host: "192.0.2.7"))
        XCTAssertNil(DeviceFinder.birdDog(Data(#"{"HardwareVersion":"BirdDog P200A4_A5","x":""#.utf8) + Data(repeating: 0x20, count: 70_000) + Data(#""}"#.utf8), host: "192.0.2.7"))
        XCTAssertNil(DeviceFinder.birdDog(Data("<html></html>".utf8), host: "192.0.2.7"))
    }
}
