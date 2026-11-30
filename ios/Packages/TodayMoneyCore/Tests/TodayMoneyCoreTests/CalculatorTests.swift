import XCTest
@testable import TodayMoneyCore

/// 電卓（監査 B06・T03）
final class CalculatorTests: XCTestCase {
    func testErrors() {
        XCTAssertEqual(Calculator.evaluate("100÷0"), .failure(.divideByZero))
        XCTAssertEqual(Calculator.evaluate("100+"), .failure(.trailingOperator))
        XCTAssertEqual(Calculator.evaluate("999999999999×10"), .failure(.tooLarge))
        XCTAssertEqual(Calculator.evaluate("100-300"), .failure(.negative))
    }
    func testValues() {
        XCTAssertEqual(Calculator.evaluate(""), .success(0))
        XCTAssertEqual(Calculator.evaluate("1200+300×2"), .success(1800))
        XCTAssertEqual(Calculator.evaluate("1000÷3"), .success(333))
        XCTAssertEqual(Calculator.evaluate("1000÷6"), .success(167))
        XCTAssertEqual(Calculator.evaluate("5000-1200"), .success(3800))
    }
}
