import Foundation

// ATF is a fixed daily card-spend scenario. ACF independently optimizes the budget.
private struct ATFDay: Encodable {
    var date: String
    var openingBalance: Double
    var income: Double
    var cashOut: Double
    var forecastBalance: Double
    var dailyCard = 0.0, cardPayment = 0.0, cardPurchased = 0.0
    var cardUnpaid = 0.0, cardShortage = 0.0
    var events: [AcfEvent]
    var availableByCard: [String: JSONValue] = [:]
}

public extension MoneyDocument {
    var sharedATFSettings: JSONValue {
        let saved = root["atfSettings"]
        return .object([
            "id": .string("atf"), "reserveFloor": .number(max(0, (saved?["reserveFloor"]?.doubleValue ?? 15000).rounded())),
            "dailyCardSpend": .number(min(100000, max(0, (saved?["dailyCardSpend"]?.doubleValue ?? 500).rounded()))),
            "birthdayReduction": .number(atfBirthdayReduction),
            "birthdayFee": saved?["birthdayFee"]?.doubleValue.map { .number(max(0,$0.rounded())) } ?? .null,
            "renewPassCash": .bool(saved?["renewPassCash"]?.boolValue ?? true),
            "extraEarlyShifts": .bool(saved?["extraEarlyShifts"]?.boolValue ?? false),
            "extraLateShifts": .bool(saved?["extraLateShifts"]?.boolValue ?? false),
            "asOf": saved?["asOf"] ?? .null
        ])
    }

    var sharedACFSettings: JSONValue {
        var settings = acfStoredSettings.json
        settings["id"] = .string("acf")
        // Keep a user's setting distinct from the higher effective salary reserve.
        settings["reserveFloor"] = root["acfSettings"]?["reserveFloor"] ?? .number(15000)
        return .object(settings)
    }

    func sharedForecast(today: String) throws -> [String: JSONValue] {
        let f = acfForecast(today: today)
        let index = acfIndex(f, today: today)
        var result = try atfProjection(today: today, end: acfVisibleEnd(today))
        result["atfSettings"] = sharedATFSettings
        result["acfSettings"] = sharedACFSettings
        result["acfEffectiveSettings"] = .object(acfSettings.json)
        result["acfDays"] = try .from(f.rows)
        result["acfRisks"] = try .from(f.risks)
        result["acfIndexEvents"] = try .from(index.events)
        result["acfIndex"] = .object([
            "start": .string(index.start), "end": .string(index.end), "custom": .bool(index.custom),
            "value": index.value.isFinite ? .number(index.value) : .null, "text": .string(index.text),
            "have": .number(index.have), "need": .number(index.need), "balance": .number(index.balance),
            "reserve": .number(index.reserve), "surplus": .number(index.surplus), "income": .number(index.income),
            "out": .number(index.out), "label": .string(index.label), "sentence": .string(index.sentence)
        ])
        var overview: [String: JSONValue] = [
            "startDate": .string(f.startDate), "endDate": .string(f.endDate), "budgetEnd": .string(f.budgetEnd),
            "initialized": .bool(acfStoredSettings.initialized), "status": .string(f.status),
            "reserveFloor": .number(f.reserveFloor), "currentDeposits": .number(f.currentDeposits),
            "protectedCashNow": .number(f.protectedCashNow), "freeCashNow": .number(f.freeCashNow),
            "futureCardPayments": .number(f.futureCardPayments), "futureMandatoryPayments": .number(f.futureMandatoryPayments),
            "safeCreditCapacity": .number(f.safeCreditCapacity), "safeTotalBudget": .number(f.safeTotalBudget),
            "safeCashBudget": .number(f.safeCashBudget), "safeCreditBudget": .number(f.safeCreditBudget),
            "remainingToday": .number(f.remainingToday), "maxSpendToday": .number(f.maxSpendToday),
            "maxSpendTodayCash": .number(f.maxSpendTodayCash), "maxSpendTodayCredit": .number(f.maxSpendTodayCredit),
            "monthEndForecast": .number(f.monthEndForecast), "endForecast": .number(f.endForecast),
            "minForecastBalance": .number(f.minForecastBalance), "minForecastDate": .string(f.minForecastDate),
            "minMandatoryBalance": .number(f.minMandatoryBalance), "minMandatoryDate": .string(f.minMandatoryDate),
            "explicitPlan": .bool(f.explicitPlan), "storedPlanUsed": .bool(f.storedPlanUsed),
            "planFeasible": .bool(f.planFeasible), "planShortageTotal": .number(f.planShortageTotal),
            "planShortageDate": .string(f.planShortageDate), "desiredBudgetToday": .number(f.desiredBudgetToday),
            "todayShortage": .number(f.todayShortage), "todayMode": .string(f.todayMode),
            "cardAllowedSummary": .string(f.cardAllowedSummary), "creditFallbackStartDate": .string(f.creditFallbackStartDate),
            "cashDaysRemaining": f.cashDaysRemaining.map { .number(Double($0)) } ?? .null,
            "cashShortage": .number(f.cashShortage), "reserveShortage": .number(f.reserveShortage),
            "minimumCashShortageDate": .string(f.minimumCashShortageDate), "firstNegativeDate": .string(f.firstNegativeDate),
            "firstReserveBreachDate": .string(f.firstReserveBreachDate)
        ]
        let b = f.mandatoryBreakdown
        overview["mandatoryBreakdown"] = .object(["card":.number(b.card),"fixed":.number(b.fixed),"large":.number(b.large),"other":.number(b.other)])
        overview["nextCardPayment"] = f.nextCardPayment.map { .object(["date":.string($0.date),"amount":.number($0.amount)]) } ?? .null
        overview["confidence"] = .object(["score":.number(Double(f.confidence.score)), "label":.string(f.confidence.label),
            "reasons":.array(f.confidence.reasons.map { .object(["text":.string($0.text),"action":.string($0.action)]) })])
        result["acf"] = .object(overview)
        result["acfCards"] = .array(cards.map { c in
            let exposure = projectedCardExposure(c.id, end: f.endDate, today: today)
            return .object(["id":.string(c.id),"name":.string(c.name),"current":.number(exposure.current),
                "max":.number(exposure.max),"minAvailable":.number(exposure.minAvailable),
                "availableNow":.number(exposure.availableNow),"limit":.number(exposure.limit)])
        })
        return result
    }

    // Port of mm3AtfBuildForecast, using the iOS payment ledger and a rolling horizon.
    private func atfProjection(today: String, end: String) throws -> [String: JSONValue] {
        let s = sharedATFSettings
        let daily = num(s["dailyCardSpend"]), reserve = num(s["reserveFloor"])
        var scenario = self
        if s["renewPassCash"]?.boolValue == false {
            scenario.largeExpensePlans = largeExpensePlans.filter { $0.raw["atfOptionalPass"]?.boolValue != true }
        }
        var options = acfSettings
        options.includeRequiredLargeExpenses = true
        let base = scenario.acfBaseContext(start: today, settings: options, today: today, horizonEnd: end)
        let active = cards.filter { $0.limit > 0 }
        func rank(_ c: Card) -> Int { c.id == "card_seed_paypay" ? 0 : c.id == "card_seed_merpay" ? 1 : 2 }
        let order = active.sorted { rank($0) < rank($1) }
        var room: [String:Double] = [:]
        for c in active {
            if let value = c.availableSnapshot { room[c.id] = min(c.limit,max(0,value)) }
        }
        typealias Movement = (id:String, amount:Double, label:String)
        var purchases: [String:[Movement]] = [:], payments: [String:[Movement]] = [:]
        let tx = transactions
        for t in tx where t.date > today && t.paymentMethod == "card" && !t.bankApplied && !t.bankReconciled {
            purchases[t.date,default:[]].append((t.paymentId,t.amount,t.merchant))
        }
        for f in fixedPayments where f.paymentMethod == "card" {
            for d in base.dates where fixedDue(f,on:d) && !f.skippedDates.contains(d) && !fixedRecorded(f,date:d) {
                purchases[d,default:[]].append((f.paymentId,f.amount,f.name))
            }
        }
        for p in scenario.largeExpensePlans where p.priority == "required" && p.status == "planned" {
            for (part,_) in scenario.largeExpensePendingParts(p) where part.paymentMethod == "card" {
                purchases[p.date,default:[]].append((part.paymentId,atfPartAmount(part,plan:p),p.name))
            }
        }
        for m in Set(base.dates.map { String($0.prefix(7)) }) {
            for st in scenario.paymentCardItems(month:m) where st.outstandingAmount > 0 {
                payments[st.paymentDate,default:[]].append((st.cardId,st.outstandingAmount,st.cardName + " 引落"))
            }
        }
        var rows: [ATFDay] = [], balance = totalBankBalance
        var future: [String:[String:Double]] = [:], missingDue = Set<String>()
        for r in base.baseRows {
            let d = r.date
            var day = ATFDay(date:d,openingBalance:balance,income:r.income,cashOut:r.otherMandatory,
                             forecastBalance:balance,events:r.events.filter { $0.type != "card" && !($0.type == "large" && $0.amount == 0) })
            // Original example-specific shifts apply only to their two historical paydays.
            for (date,key,salary,gross,extra) in [("2026-10-25","extraEarlyShifts","salary_seed_muji_202610",57640.0,42320.0),
                                                  ("2026-11-25","extraLateShifts","salary_seed_muji_202611",34300.0,23120.0)]
                where date == d && s[key]?.boolValue == true && salaryRecords.contains(where: { $0.id == salary && $0.gross == gross }) {
                day.income += extra
                day.events.append(AcfEvent(label:"追加シフト",amount:extra,type:"income"))
            }
            balance += day.income - day.cashOut
            var bills = payments[d] ?? []
            for c in active {
                if let amount = future[d]?[c.id] { bills.append((c.id,amount,"日々のカード利用分・" + c.name + " 引落")) }
            }
            for bill in bills {
                balance -= bill.amount
                day.cardPayment += bill.amount
                if balance < 0 { day.cardUnpaid += bill.amount }
                else if let available = room[bill.id], let c = card(bill.id) { room[bill.id] = min(c.limit,available + bill.amount) }
                day.events.append(AcfEvent(label:bill.label + (balance < 0 ? "（残高不足）" : ""),amount:-bill.amount,type:"card"))
            }
            for buy in purchases[d] ?? [] where buy.amount > 0 {
                let available = room[buy.id] ?? 0
                day.cardShortage += max(0,buy.amount - available)
                if room[buy.id] != nil { room[buy.id] = max(0,available - buy.amount) }
                day.cardPurchased += buy.amount
                day.events.append(AcfEvent(label:buy.label + "・" + (card(buy.id)?.name ?? "カード"),amount:-buy.amount,type:"purchase"))
            }
            var left = daily
            for c in order where left > 0 {
                guard let available = room[c.id], available > 0 else { continue }
                let used = min(available,left)
                room[c.id] = available - used
                left -= used
                day.dailyCard += used
                let month = cardBillingMonth(c,purchase:d)
                if !month.isEmpty, let due = effectiveCardPaymentDate(c,billingMonth:month), due > d {
                    future[due,default:[:]][c.id,default:0] += used
                } else { missingDue.insert(c.id) }
                day.events.append(AcfEvent(label:"日々のカード利用・" + c.name,amount:-used,type:"purchase"))
            }
            if left > 0 {
                day.cardShortage += left
                day.events.append(AcfEvent(label:"日々のカード利用枠が不足",amount:-left,type:"risk"))
            }
            day.forecastBalance = balance
            for c in active { day.availableByCard[c.id] = room[c.id].map(JSONValue.number) ?? .null }
            rows.append(day)
        }
        let known = !active.isEmpty && active.allSatisfy { room[$0.id] != nil } && missingDue.isEmpty
        let months = Dictionary(grouping:rows) { String($0.date.prefix(7)) }
        let monthly: [JSONValue] = months.keys.sorted().compactMap { m in
            guard let days = months[m], let low = days.min(by: { $0.forecastBalance < $1.forecastBalance }), let last = days.last else { return nil }
            let min = low.forecastBalance
            let status = !known ? "要確認" : min < 0 || days.contains(where: { $0.cardShortage > 0 }) ? "不足" :
                min < reserve ? "危険" : min < reserve + 5000 ? "注意" : "安全"
            return .object(["id":.string(m),"month":.string(m),"status":.string(status),"minForecastDate":.string(low.date),
                            "minForecastBalance":.number(min),"safetyHeadroom":.number(min-reserve),"monthEndForecast":.number(last.forecastBalance)])
        }
        let summary: JSONValue = .object([
            "startDate":.string(today),"endDate":.string(end),"known":.bool(known),"currentDeposits":.number(totalBankBalance),
            "reserveFloor":.number(reserve),"dailyCardSpend":.number(daily),"endForecast":.number(balance),
            "firstCashShortage":.string(rows.first { $0.forecastBalance < 0 }?.date ?? ""),
            "firstReserveBreach":.string(rows.first { $0.forecastBalance < reserve }?.date ?? ""),
            "firstCardShortage":.string(rows.first { $0.cardShortage > 0 }?.date ?? ""),
            "missingDueCardIds":.array(missingDue.sorted().map(JSONValue.string)),
            "missingAvailabilityCardIds":.array(active.filter { room[$0.id] == nil }.map { .string($0.id) })
        ])
        return ["atf":summary,"atfDays":try .from(rows),"atfMonths":.array(monthly)]
    }
}

public extension MoneyDocument {
    // Compare against the effective defaults shown to ChatGPT, then update just one setting.
    mutating func setForecastField(collection: String, id: String, field: String, before: JSONValue, after: JSONValue) throws {
        let invalid = StatementError("設定値または対象が正しくありません。再取得して確認してください。")
        guard before != after else { throw invalid }
        func within(_ lower: Int64, _ upper: Int64) -> Bool {
            guard let value = after.intValue else { return false }
            return (lower...upper).contains(value)
        }
        let current: JSONValue
        switch collection {
        case "atfSettings" where id == "atf": current = sharedATFSettings
        case "acfSettings" where id == "acf": current = sharedACFSettings
        case "cards", "largeExpensePlans":
            guard var list = self[collection]?.arrayValue,
                  let i = list.firstIndex(where: { $0["id"]?.stringValue == id }),
                  list.filter({ $0["id"]?.stringValue == id }).count == 1,
                  (list[i][field] ?? .null) == before else { throw invalid }
            switch (collection,field) {
            case ("cards","availableSnapshot"):
                guard after.isNull || (within(0,100_000_000) && num(after) <= num(list[i]["limit"])) else { throw invalid }
            case ("cards","closingDay"):
                guard after.isNull || after.stringValue == "月末" || within(1,31) else { throw invalid }
            case ("cards","dueDay"):
                guard after.isNull || within(1,31) else { throw invalid }
            case ("cards","limit"):
                guard within(0,100_000_000), num(after) >= num(list[i]["availableSnapshot"]) else { throw invalid }
            case ("largeExpensePlans","atfInstallments"):
                let plan = LargeExpensePlan(json:list[i])
                let ids = Set(largeExpensePendingParts(plan).map { $0.0 }.filter { $0.paymentMethod == "card" }.map { $0.paymentId })
                guard let counts = after.objectValue, counts.allSatisfy({ ids.contains($0.key) && (1...6).contains($0.value.intValue ?? 0) }) else { throw invalid }
            case ("largeExpensePlans","atfFee"): guard within(0,100_000_000) else { throw invalid }
            case ("largeExpensePlans","atfOptionalPass"): guard after.boolValue != nil else { throw invalid }
            default: throw invalid
            }
            list[i] = list[i].merging(.object([field:after]))
            self[collection] = .array(list)
            return
        default: throw invalid
        }
        guard current[field] == before else { throw invalid }
        switch field {
        case "birthdayFee": guard after.isNull || within(0,100_000_000) else { throw invalid }
        case "birthdayReduction": guard within(0,15000) else { throw invalid }
        case "dailyCardSpend": guard within(0,100000) else { throw invalid }
        case "reserveFloor": guard within(0,100_000_000) else { throw invalid }
        case "creditDailyLimit": guard within(0,99_999_998) else { throw invalid }
        case "creditAggressiveness": guard within(0,100) else { throw invalid }
        case "indexEndDay": guard within(1,31) else { throw invalid }
        case "indexEndDate":
            guard let date = after.stringValue, date.isEmpty || (date.count == 10 && Dates.ymd(Dates.date(date)) == date) else { throw invalid }
        case "preferredCardId":
            guard let key = after.stringValue, key.isEmpty || card(key) != nil else { throw invalid }
        case "creditAllowedCategoryIds","creditAllowedMerchants","creditBlockedMerchants":
            guard let values = after.arrayValue, values.count <= 200,
                  values.allSatisfy({ value in
                      guard let name = value.stringValue, !name.isEmpty, name.count <= 160 else { return false }
                      return field != "creditAllowedCategoryIds" || categories.contains { $0.id == name }
                  }) else { throw invalid }
        default: guard before.boolValue != nil, after.boolValue != nil else { throw invalid }
        }
        self[collection] = (self[collection] ?? .object([:])).merging(.object([field:after]))
    }
}
