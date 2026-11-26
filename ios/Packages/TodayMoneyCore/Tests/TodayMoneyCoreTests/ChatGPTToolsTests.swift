import XCTest
@testable import TodayMoneyCore

final class ChatGPTToolsTests: XCTestCase {
    private let now = Dates.date("2026-11-26")

    func testACFUsesNativeCalculationAndSimulationKeepsData() throws {
        let original = MoneyDocument(root: ["acfSettings": .object(["reserveFloor": .number(15000)])])
        let live = try MoneyMCP.read("mymoney_acf", args: .object([:]), doc: original, now: now)
        XCTAssertEqual(live["remainingToday"]?.doubleValue, original.acfForecast(today: "2026-11-26", now: now).remainingToday)
        let sample = try MoneyMCP.read("mymoney_acf", args: .object(["settings": .object(["reserveFloor": .number(25000)])]),
                                       doc: original, now: now)
        XCTAssertEqual(sample["simulation"]?.boolValue, true)
        XCTAssertEqual(sample["settings"]?["reserveFloor"]?.doubleValue, 25000)
        XCTAssertEqual(original.acfStoredSettings.reserveFloor, 15000)
    }

    func testExpenseIsRecordedThroughTheLedger() throws {
        var doc = MoneyDocument()
        let record = try MoneyMCP.edit("mymoney_action", args: .object([
            "operation": .string("create_expense"),
            "values": .object(["date": .string("2026-11-26"), "amount": .number(650),
                               "category": .string("食費"), "paymentMethod": .string("cash")]),
        ]), doc: &doc, now: now, today: "2026-11-26")
        XCTAssertEqual(doc.transactions.first?.id, record.stringValue)
        XCTAssertEqual(doc.spent(on: "2026-11-26"), 650)
    }

    func testMailProjectionOmitsRawContent() throws {
        let doc = MoneyDocument(root: ["mailImports": .array([.object([
            "id": .string("example"), "amount": .number(500), "body": .string("private"), "accessToken": .string("private"),
        ])])])
        let result = try MoneyMCP.read("mymoney_records", args: .object(["collection": .string("mailImports")]), doc: doc, now: now)
        let record = result["entries"]?.arrayValue?.first
        XCTAssertEqual(record?["amount"]?.doubleValue, 500)
        XCTAssertNil(record?["body"])
        XCTAssertNil(record?["accessToken"])
    }

    func testUnknownACFSettingsAreRejected() {
        var doc = MoneyDocument()
        XCTAssertThrowsError(try MoneyMCP.edit("mymoney_acf_update", args: .object([
            "settings": .object(["otherSetting": .number(25)]),
        ]), doc: &doc, now: now, today: "2026-11-26"))
        XCTAssertEqual(doc, MoneyDocument())
    }
}
