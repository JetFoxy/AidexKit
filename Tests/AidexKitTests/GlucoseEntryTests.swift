@testable import AidexKit
import XCTest

final class GlucoseEntryTests: XCTestCase {
    func testAcceptsADecimalPointAndADecimalComma() {
        XCTAssertEqual(GlucoseEntry.parse("5.5"), 5.5)
        XCTAssertEqual(GlucoseEntry.parse("5,5"), 5.5)
    }

    func testAcceptsWholeNumbers() {
        XCTAssertEqual(GlucoseEntry.parse("120"), 120)
    }

    func testIgnoresSurroundingWhitespace() {
        XCTAssertEqual(GlucoseEntry.parse("  6,1 "), 6.1)
    }

    func testAcceptsALeadingSeparator() {
        XCTAssertEqual(GlucoseEntry.parse(",5"), 0.5)
    }

    func testRejectsEmptyAndNonNumericInput() {
        XCTAssertNil(GlucoseEntry.parse(""))
        XCTAssertNil(GlucoseEntry.parse("  "))
        XCTAssertNil(GlucoseEntry.parse("abc"))
        XCTAssertNil(GlucoseEntry.parse("5,5mmol"))
    }

    func testRejectsMoreThanOneSeparator() {
        XCTAssertNil(GlucoseEntry.parse("5,5,5"))
        XCTAssertNil(GlucoseEntry.parse("5.5,5"))
    }

    func testRejectsNegativeAndNonFiniteValues() {
        XCTAssertNil(GlucoseEntry.parse("-5,5"))
        XCTAssertNil(GlucoseEntry.parse("inf"))
        XCTAssertNil(GlucoseEntry.parse("nan"))
    }
}
