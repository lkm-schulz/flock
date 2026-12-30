@testable import HerdrViewUI
import Testing

@MainActor
struct NumberFieldTests {
    @Test(arguments: [("5", 5.0), (" 12 ", 12), ("0", 1), ("-3", 1), ("99", 60), ("7.6", 8), ("7,6", 8)])
    func parsesRoundsAndClamps(text: String, expected: Double) {
        #expect(NumberField.parse(text, in: 1...60, fractionDigits: 0) == expected)
    }

    @Test func keepsAllowedFractionDigits() {
        #expect(NumberField.parse("13,54", in: 9...32, fractionDigits: 1) == 13.5)
    }

    @Test(arguments: ["", "abc", "5 s", "1.2.3", "nan", "inf"])
    func rejectsOtherText(text: String) {
        #expect(NumberField.parse(text, in: 1...60, fractionDigits: 0) == nil)
    }
}
