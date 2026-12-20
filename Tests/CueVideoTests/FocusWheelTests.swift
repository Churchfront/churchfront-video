import XCTest
@testable import CueVideo

final class FocusWheelTests: XCTestCase {
    func testTurnsStayInsideTheLensRange() {
        XCTAssertEqual(FocusRing.next(1000, 500), 1500)
        XCTAssertEqual(FocusRing.next(1000, -500), 500)
        XCTAssertEqual(FocusRing.next(100, -500), 0)
        XCTAssertEqual(FocusRing.next(Double(FocusRing.top) - 10, 500), Double(FocusRing.top))
    }

    func testFineIsAFifth() {
        let normal = FocusRing.units(points: 10, fine: false)
        XCTAssertEqual(normal, 10 * FocusRing.unitsPerPoint)
        XCTAssertEqual(FocusRing.units(points: 10, fine: true), normal / 5, accuracy: 1e-9)
        XCTAssertEqual(FocusRing.units(points: -10, fine: false), -normal)
    }

    /// End to end is many wheel widths (140 points), so a drag across the wheel is a
    /// deliberate turn and never throws the lens far; fine is several times finer again.
    func testWholeRangeIsManyWheelWidths() {
        let widths = Double(FocusRing.top) / FocusRing.units(points: 140, fine: false)
        XCTAssertGreaterThan(widths, 12)
        XCTAssertLessThan(widths, 20)
        // A notch is a small touch: under a tenth of a percent of the range in fine.
        XCTAssertLessThan(FocusRing.units(points: FocusRing.notchPoints, fine: true), Double(FocusRing.top) / 1000)
    }
}
