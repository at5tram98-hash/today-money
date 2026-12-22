import XCTest
@testable import TodayMoneyCore

final class SharedForecastTests: XCTestCase {
    func testRollingScenario() throws {
        let doc = try MoneyDocument(json:JSONValue.parse("""
        {"banks":[{"id":"bank","balance":5000}],"cards":[{"id":"c","name":"test","closingDay":"月末","dueDay":1,"limit":3000,"availableSnapshot":750}],
         "atfSettings":{"dailyCardSpend":500,"reserveFloor":4500},
         "transactions":[{"id":"t","date":"2027-01-02","amount":6000,"paymentMethod":"cash"}]}
        """))
        let result = try doc.sharedForecast(today:"2026-12-30")
        let days = try XCTUnwrap(result["atfDays"]?.arrayValue)
        XCTAssertEqual(days.count,61)
        XCTAssertEqual(days[0]["availableByCard"]?["c"], .number(250))
        XCTAssertEqual(days[1]["cardShortage"], .number(250))
        XCTAssertEqual(days[2]["cardPayment"], .number(750))
        XCTAssertEqual(days[2]["forecastBalance"], .number(4250))
        XCTAssertEqual(days[2]["availableByCard"]?["c"], .number(250))
        XCTAssertEqual(result["atf"]?["firstCashShortage"],.string("2027-01-02"))
        XCTAssertEqual(result["atf"]?["firstReserveBreach"],.string("2027-01-01"))
        XCTAssertEqual(result["atf"]?["firstCardShortage"],.string("2026-12-31"))
        XCTAssertEqual(result["atfMonths"]?.arrayValue?.count,3)
        let f = doc.acfForecast(today:"2026-12-30")
        XCTAssertEqual(result["acf"]?["maxSpendToday"],.number(f.maxSpendToday))
        XCTAssertEqual(result["acfDays"]?.arrayValue?.count,f.rows.count)
        XCTAssertEqual(result["acfIndex"]?["text"],.string(doc.acfIndex(f,today:"2026-12-30").text))
    }

    func testSettingsAndMissingAvailability() throws {
        var doc = try MoneyDocument(json:JSONValue.parse("""
        {"cards":[{"id":"c","limit":800}],"largeExpensePlans":[{"id":"p","date":"2026-12-14","amount":300,"priority":"required","paymentMethod":"card","paymentId":"c"}]}
        """))
        let initial = try doc.sharedForecast(today:"2026-12-12")
        XCTAssertEqual(initial["atf"]?["known"],.bool(false))
        XCTAssertEqual(initial["atfDays"]?.arrayValue?.first?["availableByCard"]?["c"],.null)
        try doc.setForecastField(collection:"atfSettings",id:"atf",field:"dailyCardSpend",before:.number(500),after:.number(200))
        XCTAssertThrowsError(try doc.setForecastField(collection:"atfSettings",id:"atf",field:"dailyCardSpend",before:.number(500),after:.number(300)))
        XCTAssertThrowsError(try doc.setForecastField(collection:"atfSettings",id:"atf",field:"dailyCardSpend",before:.number(200),after:.number(100001)))
        XCTAssertThrowsError(try doc.setForecastField(collection:"cards",id:"c",field:"availableSnapshot",before:.null,after:.number(801)))
        try doc.setForecastField(collection:"cards",id:"c",field:"availableSnapshot",before:.null,after:.number(800))
        try doc.setForecastField(collection:"acfSettings",id:"acf",field:"reserveFloor",before:.number(15000),after:.number(11000))
        XCTAssertEqual(doc.acfSettings.reserveFloor,11000)
        XCTAssertThrowsError(try doc.setForecastField(collection:"largeExpensePlans",id:"p",field:"atfInstallments",before:.null,after:.object(["c":.number(7)])))
        try doc.setForecastField(collection:"largeExpensePlans",id:"p",field:"atfInstallments",before:.null,after:.object(["c":.number(2)]))
        XCTAssertEqual(doc.largeExpensePlans.first?.atfInstallments["c"],2)
        let updated = try doc.sharedForecast(today:"2026-12-12")
        XCTAssertEqual(updated["atfDays"]?.arrayValue?.first?["dailyCard"],.number(200))
        XCTAssertEqual(updated["atfDays"]?.arrayValue?.first?["availableByCard"]?["c"],.number(600))
    }
}
