import XCTest
@testable import CueVideo

final class FocusCurveTests: XCTestCase {
    func testNothingUntilItHasACurve() {
        var c = FocusCurve()
        XCTAssertNil(c.focus(at: 1000))
        c.learn(zoom: 0, focus: 1000)
        XCTAssertNil(c.focus(at: 8000), "one pair shows no curve")
    }

    func testFollowsTheCurveFromTheLatestSharpSpot() {
        var c = FocusCurve()
        c.learn(zoom: 0, focus: 1000)
        c.learn(zoom: 10000, focus: 2000)
        // Sharp at zoom 10000 on 2000: halfway out, halfway down the curve.
        XCTAssertEqual(c.focus(at: 5000), 1500)
        // Someone nearer: sharp at 2300 now. The curve's shape, from there.
        c.moved(zoom: 10000, focus: 2300)
        XCTAssertEqual(c.focus(at: 5000), 1800)
        XCTAssertEqual(c.focus(at: 10000), 2300)
    }

    func testANewPairReplacesOneAtTheSameZoom() {
        var c = FocusCurve()
        c.learn(zoom: 0, focus: 1000)
        c.learn(zoom: 10000, focus: 2000)
        c.learn(zoom: 10050, focus: 2100)
        XCTAssertEqual(c.points.count, 2)
        XCTAssertEqual(c.focus(at: 10050), 2100)
    }
}
