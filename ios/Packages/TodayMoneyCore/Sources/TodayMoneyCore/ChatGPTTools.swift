import Foundation

public enum MoneyMCP {
    public struct Invalid: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    private static let collections = Set("""
        acfSettings atfSettings banks cards debitCards employers transactions incomes tempIncomes
        salaryRecords salaryAllocations shiftPlans fixedPayments cardAdjustments cardStatementImports
        statementReconciliations largeExpensePlans transferPlans reimbursements assetSnapshots
        categories dailyGoals monthlyGoals dailyCorrections monthlyCorrections eventGoals dayClosings
        monthReviews budgetRebalanceHistory merchantRules savedScenarios savedSearches quickInputRules
        notices systemNotices notificationSettings feedbackSettings tags favoriteTagMap mailImports
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    public static func read(_ tool: String, args: JSONValue, doc: MoneyDocument, now: Date = Date()) throws -> JSONValue {
        let today = Dates.ymd(now)
        switch tool {
        case "mymoney_overview":
            return .object([
                "today": .string(today), "currency": .string("JPY"),
                "collections": .array(collections.sorted().map(JSONValue.string)),
                "spentToday": .number(doc.spent(on: today)), "spentThisMonth": .number(doc.spentMonth(Dates.ym(now))),
                "deposits": .number(doc.banks.reduce(0) { $0 + $1.balance }),
            ])
        case "mymoney_records":
            return try records(args, doc: doc)
        case "mymoney_acf":
            return try forecast(args, doc: doc, now: now, today: today)
        default:
            throw Invalid("未対応の閲覧ツールです。")
        }
    }

    private static func records(_ args: JSONValue, doc: MoneyDocument) throws -> JSONValue {
        let name = try text(args, "collection")
        guard collections.contains(name) else { throw Invalid("閲覧できる項目は概要で確認できます。") }
        let offset = try pageValue(args, "offset", fallback: 0, range: 0...1_000_000)
        let limit = try pageValue(args, "limit", fallback: 10, range: 1...30)
        let id = args["id"]?.stringValue
        let value = doc[name]
        let entries: [JSONValue]
        if let list = value?.arrayValue {
            entries = list.filter { id == nil || $0["id"]?.stringValue == id }
        } else if let fields = value?.objectValue {
            entries = fields.keys.sorted().filter { id == nil || id == $0 }.map {
                .object(["key": .string($0), "value": fields[$0] ?? .null])
            }
        } else {
            entries = value.map { [$0] } ?? []
        }
        var page: [JSONValue] = []
        var bytes = 0
        for entry in entries.dropFirst(offset).prefix(limit) {
            let safe = name == "mailImports" ? mailSummary(entry) : redacted(entry)
            let size = safe.data.count
            if bytes + size > 60_000 {
                if page.isEmpty {
                    page.append(.object(["id": entry["id"] ?? .null, "omitted": .bool(true)]))
                }
                break
            }
            page.append(safe)
            bytes += size
        }
        let end = offset + page.count
        return .object(["collection": .string(name),
                        "entries": .array(page), "total": .number(Double(entries.count)),
                        "nextOffset": end < entries.count ? .number(Double(end)) : .null])
    }

    private static func mailSummary(_ value: JSONValue) -> JSONValue {
        let fields = ["id", "status", "type", "date", "amount", "merchant", "sourceName", "parsedAt"]
        return .object((value.objectValue ?? [:]).filter { fields.contains($0.key) })
    }

    private static func redacted(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let fields):
            let excluded: Set<String> = ["accesstoken", "refreshtoken", "clientsecret", "token", "password",
                "accountnumber", "cardnumber", "raw", "rawbody", "payload", "snippet", "bodytext", "bodyhtml"]
            return .object(fields.filter { !excluded.contains($0.key.lowercased()) }.mapValues(redacted))
        case .array(let entries):
            return .array(entries.map(redacted))
        default:
            return value
        }
    }

    private static func forecast(_ args: JSONValue, doc: MoneyDocument, now: Date, today: String) throws -> JSONValue {
        let offset = try pageValue(args, "offset", fallback: 0, range: 0...365)
        let limit = try pageValue(args, "limit", fallback: 14, range: 1...30)
        var sample = doc
        if let settings = args["settings"] { try updateACF(settings, doc: &sample) }
        if let scenario = args["largeExpense"] {
            let date = try checkedDate(scenario)
            guard date >= today, date <= Dates.addDays(today, 120) else {
                throw Invalid("試算の大型支出は今日から120日以内の日付を指定してください。")
            }
            var record = LargeExpensePlan(id: "mcp-scenario")
            record.name = try text(scenario, "name", fallback: "ChatGPTの試算")
            record.date = date
            record.amount = try amount(scenario)
            record.paymentMethod = try text(scenario, "paymentMethod", fallback: "other")
            record.paymentId = try text(scenario, "paymentId", fallback: "")
            try validatePayment(record.paymentMethod, id: record.paymentId, doc: sample)
            record.linkedBankId = sample.paymentBankId(method: record.paymentMethod, id: record.paymentId)
            record.priority = "required"
            record.category = "その他"
            sample.largeExpensePlans = sample.largeExpensePlans + [record]
            try updateACF(.object(["includeRequiredLargeExpenses": .bool(true)]), doc: &sample)
        }
        let result: AcfForecast
        if let plan = args["plan"] {
            guard let days = plan.objectValue, days.count <= 100 else { throw Invalid("支出予定は100日まで指定できます。") }
            var amounts: [String: Double] = [:]
            for (date, value) in days {
                guard validDate(date), date >= today, date <= Dates.addDays(today, 120),
                      let amount = value.intValue, (0...100_000_000).contains(amount) else {
                    throw Invalid("支出予定は今日から120日以内の日付と0円以上の整数で指定してください。")
                }
                amounts[date] = Double(amount)
            }
            result = sample.acfForecast(today: today, plan: amounts, lightweight: false, now: now)
        } else {
            result = sample.acfForecast(today: today, now: now)
        }
        let index = sample.acfIndex(result, today: today)
        let rows = result.rows.dropFirst(offset).prefix(limit).map { row in
            JSONValue.object(["date": .string(row.date), "balance": .number(row.forecastBalance),
                "income": .number(row.income), "mandatoryOutflow": .number(row.mandatoryOutflow),
                "cardPayment": .number(row.cardPayment), "fixedPayment": .number(row.fixedPayment),
                "largeExpense": .number(row.largeExpense), "safeBudget": .number(row.safeTotalBudget),
                "cashShortage": .number(row.cashShortage), "reserveShortage": .number(row.reserveShortage),
                "status": .string(row.status), "events": .array(row.events.prefix(12).map {
                    .object(["label": .string(String($0.label.prefix(100))), "amount": .number($0.amount), "type": .string($0.type)])
                }), "eventCount": .number(Double(row.events.count))])
        }
        let risks = result.risks.map {
            JSONValue.object(["severity": .string($0.severity), "date": .string($0.date),
                "title": .string($0.title), "detail": .string($0.detail), "action": .string($0.action)])
        }
        let end = offset + rows.count
        return .object([
            "currency": .string("JPY"), "today": .string(today),
            "simulation": .bool(args["settings"] != nil || args["plan"] != nil || args["largeExpense"] != nil),
            "end": .string(result.endDate), "budgetEnd": .string(result.budgetEnd),
            "settings": .object(sample.acfStoredSettings.json), "status": .string(result.status),
            "remainingToday": .number(result.remainingToday), "safeCashBudget": .number(result.safeCashBudget),
            "safeCreditBudget": .number(result.safeCreditBudget), "safeTotalBudget": .number(result.safeTotalBudget),
            "monthEndForecast": .number(result.monthEndForecast), "minimumBalance": .number(result.minForecastBalance),
            "minimumDate": .string(result.minForecastDate), "firstNegativeDate": .string(result.firstNegativeDate),
            "firstReserveBreachDate": .string(result.firstReserveBreachDate),
            "planFeasible": .bool(result.planFeasible), "planShortage": .number(result.planShortageTotal),
            "confidence": .object(["score": .number(Double(result.confidence.score)),
                "reasons": .array(result.confidence.reasons.map { .string($0.text) })]),
            "index": .object(["value": .string(index.text), "label": .string(index.label), "surplus": .number(index.surplus),
                "start": .string(index.start), "end": .string(index.end)]),
            "risks": .array(risks), "rows": .array(rows),
            "nextOffset": end < result.rows.count ? .number(Double(end)) : .null,
        ])
    }

    public static func edit(_ tool: String, args: JSONValue, doc: inout MoneyDocument, now: Date, today: String) throws -> JSONValue {
        switch tool {
        case "mymoney_acf_update":
            try updateACF(args["settings"] ?? .null, doc: &doc)
            return .object(doc.acfStoredSettings.json)
        case "mymoney_action":
            let operation = try text(args, "operation")
            return try action(operation, args: args["values"] ?? .null, doc: &doc, now: now, today: today)
        default:
            throw Invalid("未対応の変更ツールです。")
        }
    }

    private static func updateACF(_ value: JSONValue, doc: inout MoneyDocument) throws {
        guard let patch = value.objectValue, !patch.isEmpty else { throw Invalid("ACF設定を指定してください。") }
        let switches: Set<String> = ["useWeekdayWeights", "includeRequiredLargeExpenses", "riskNotifications",
            "creditFallbackEnabled", "creditAllowAllCategories", "c100Mode", "initialized"]
        let lists: Set<String> = ["creditAllowedCategoryIds", "creditAllowedMerchants", "creditBlockedMerchants"]
        for (key, value) in patch {
            let valid: Bool
            switch key {
            case "reserveFloor": valid = (0...100_000_000).contains(value.intValue ?? -1)
            case "creditDailyLimit": valid = (0...99_999_998).contains(value.intValue ?? -1)
            case "creditAggressiveness": valid = (0...100).contains(value.intValue ?? -1)
            case "indexEndDay": valid = (1...31).contains(value.intValue ?? 0)
            case "indexEndDate": valid = value.stringValue.map { $0.isEmpty || validDate($0) } ?? false
            case "preferredCardId": valid = value.stringValue.map { $0.isEmpty || doc.card($0) != nil } ?? false
            case _ where switches.contains(key): valid = value.boolValue != nil
            case _ where lists.contains(key):
                valid = value.arrayValue.map { $0.count <= 100 && $0.allSatisfy { ($0.stringValue?.count ?? 251) <= 250 } } ?? false
            default: valid = false
            }
            guard valid else { throw Invalid("ACF設定「\(key)」の項目または値が無効です。") }
        }
        doc["acfSettings"] = (doc["acfSettings"] ?? .object([:])).merging(value)
    }

    private static func action(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date, today: String) throws -> JSONValue {
        switch operation {
        case "create_expense", "update_expense":
            return try expense(operation, args: args, doc: &doc, now: now, today: today)
        case "delete_expense":
            let id = try text(args, "id")
            guard doc.transactions.contains(where: { $0.id == id }) else { throw Invalid("支出が見つかりません。") }
            doc.deleteTransaction(id, now: now, today: today)
            return .string(id)
        case "create_bank", "update_bank":
            let old = operation == "update_bank" ? doc.bank(try text(args, "id")) : nil
            guard operation == "create_bank" || old != nil else { throw Invalid("口座が見つかりません。") }
            var bank = old ?? Bank(id: MoneyDocument.uid("bank", now: now), name: "")
            bank.name = try text(args, "name", fallback: bank.name.isEmpty ? nil : bank.name)
            bank.label = try text(args, "label", fallback: bank.label)
            if let threshold = try optionalAmount(args, "threshold") { bank.threshold = threshold }
            doc.banks = old == nil ? doc.banks + [bank] : doc.banks.map { $0.id == bank.id ? bank : $0 }
            if args["amount"] != nil {
                doc.reconcileBankBalance(bank.id, balance: try amount(args, range: -1_000_000_000...1_000_000_000),
                                         memo: "ChatGPTで残高を更新", now: now, today: today)
            }
            return .string(bank.id)
        case "create_card", "update_card":
            return try editCard(operation, args: args, doc: &doc, now: now)
        case "create_debit_card", "update_debit_card":
            let old = operation == "update_debit_card" ? doc.debit(try text(args, "id")) : nil
            guard operation == "create_debit_card" || old != nil else { throw Invalid("デビットカードが見つかりません。") }
            let bank = try text(args, "bankId", fallback: old?.bankId)
            guard doc.bank(bank) != nil else { throw Invalid("紐づける口座を確認してください。") }
            var debit = old ?? DebitCard(id: MoneyDocument.uid("debit", now: now), name: "", bankId: bank)
            debit.name = try text(args, "name", fallback: old?.name)
            debit.bankId = bank
            doc.debitCards = old == nil ? doc.debitCards + [debit] : doc.debitCards.map { $0.id == debit.id ? debit : $0 }
            return .string(debit.id)
        case "create_employer", "update_employer":
            return try editEmployer(operation, args: args, doc: &doc, now: now)
        case "reconcile_bank":
            let id = try text(args, "id")
            guard doc.bank(id) != nil else { throw Invalid("口座が見つかりません。") }
            doc.reconcileBankBalance(id, balance: try amount(args, range: -1_000_000_000...1_000_000_000),
                memo: try text(args, "memo", fallback: "ChatGPTで残高を修正"), now: now, today: today)
            return .string(id)
        case "set_card_statement":
            let id = try text(args, "id"), month = try text(args, "month")
            let status = try text(args, "status"), mode = try text(args, "balanceMode")
            let date = args["date"] == nil ? "" : try checkedDate(args)
            guard doc.card(id) != nil, Dates.isYM(month), let status = StatementStatus(rawValue: status),
                  ["keep", "apply", "reconciled", "none"].contains(mode) else { throw Invalid("カードの請求条件が無効です。") }
            doc.setCardStatement(id, billingMonth: month, amount: try amount(args, range: 0...100_000_000), paymentDate: date,
                                 status: status, balanceMode: mode, now: now, today: today)
            return .string(id)
        case "create_temp_income":
            let target = try text(args, "target"), bank = try text(args, "id", fallback: "")
            guard (target == "cash" && bank.isEmpty) || (target == "bank" && doc.bank(bank) != nil) else {
                throw Invalid("入金先を確認してください。")
            }
            doc.recordTempIncome(date: try checkedDate(args), amount: try amount(args), sourceName: try text(args, "name"),
                toType: target, bankId: bank, memo: try text(args, "memo", fallback: ""), now: now, today: today)
            return .string(doc.tempIncomes.last?.id ?? "")
        case "confirm_temp_income", "delete_temp_income":
            let id = try text(args, "id")
            guard doc.tempIncomes.contains(where: { $0.id == id }) else { throw Invalid("臨時収入が見つかりません。") }
            if operation == "delete_temp_income" {
                doc.deleteTempIncome(id, now: now, today: today)
            } else {
                guard let received = args["received"]?.boolValue else { throw Invalid("入金済みか指定してください。") }
                doc.confirmTempIncome(id, received: received, now: now, today: today)
            }
            return .string(id)
        case "create_salary", "update_salary":
            return try salary(operation, args: args, doc: &doc, now: now)
        case "set_daily_goal", "set_monthly_goal":
            let kind: GoalPlan.Kind = operation == "set_daily_goal" ? .daily : .monthly
            let key = kind == .daily ? try checkedDate(args) : try text(args, "month")
            guard kind == .daily || (Dates.isYM(key) && key >= String(today.prefix(7))) else {
                throw Invalid("対象月は今月以降をYYYY-MMで指定してください。")
            }
            var draft = doc.createGoalPlan(kind, key, today: today)
            draft.total = try amount(args)
            draft.categories = doc.scaleGoalCategories(draft.categories, total: draft.total, unit: kind == .daily ? 100 : 500)
            if kind == .monthly { doc.goalEnsureDaily(&draft, force: true, today: today) }
            do { try doc.commitGoalPlan(draft, now: now, today: today) }
            catch let problem as GoalError { throw Invalid(problem.localizedDescription) }
            return .string(key)
        case "apply_acf_budget":
            let month = try text(args, "month")
            guard Dates.isYM(month) else { throw Invalid("対象月をYYYY-MMで指定してください。") }
            let forecast = doc.acfForecast(today: today, now: now)
            guard let changed = doc.applyAcfSafeBudgetToMonthlyPlan(month: month, forecast: forecast, today: today) else {
                throw Invalid("指定月に反映できるACF予算がありません。")
            }
            return .number(Double(changed))
        case "create_large_expense", "update_large_expense":
            return try largeExpense(operation, args: args, doc: &doc, now: now)
        case "create_fixed_payment", "update_fixed_payment":
            return try fixedPayment(operation, args: args, doc: &doc, now: now, today: today)
        case "complete_large_expense":
            let id = try text(args, "id")
            guard doc.largeExpensePlans.contains(where: { $0.id == id }) else { throw Invalid("大型支出が見つかりません。") }
            doc.completeLargeExpense(id, now: now, today: today)
            return .string(id)
        case "record_fixed_payment":
            let id = try text(args, "id")
            guard let record = doc.recordFixedPayment(id, date: try checkedDate(args), now: now, today: today) else {
                throw Invalid("固定支払いを記録できませんでした。")
            }
            return .string(record.id)
        case "create_transfer":
            try doc.addTransferPlan(from: text(args, "from"), to: text(args, "to"), amount: amount(args), date: checkedDate(args), now: now)
            return .null
        case "record_transfer", "undo_transfer":
            let id = try text(args, "id")
            if operation == "record_transfer" {
                try doc.executeTransferPlan(id, now: now, today: today)
            } else {
                try doc.undoTransferPlan(id, now: now, today: today)
            }
            return .string(id)
        case "apply_mail":
            return .number(Double(try doc.applyMailItems([text(args, "id")], now: now, today: today)))
        default:
            throw Invalid("未対応の編集操作です。")
        }
    }

    private static func expense(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date, today: String) throws -> JSONValue {
        var previous: Transaction?
        if operation == "update_expense" {
            let id = try text(args, "id")
            guard let record = doc.transactions.first(where: { $0.id == id }), record.amount > 0 else {
                throw Invalid("編集できる支出が見つかりません。")
            }
            previous = record
        }
        let date = try checkedDate(args, fallback: previous?.date)
        let yen: Double
        if args["amount"] == nil, let previous {
            yen = previous.amount
        } else {
            yen = try amount(args)
        }
        let category = try text(args, "category", fallback: previous?.category)
        let merchant = try text(args, "merchant", fallback: previous?.merchant ?? category)
        let memo = try text(args, "memo", fallback: previous?.memo ?? "")
        let method = try text(args, "paymentMethod", fallback: previous?.paymentMethod)
        let payment = try text(args, "paymentId", fallback: method == previous?.paymentMethod ? previous?.paymentId ?? "" : "")
        try validatePayment(method, id: payment, doc: doc)
        if var record = previous {
            if record.paymentMethod != method || record.paymentId != payment {
                record.linkedBankId = method == "debit" ? doc.paymentBankId(method: method, id: payment) : ""
            }
            record.date = date
            record.amount = yen
            record.category = category
            record.merchant = merchant
            record.memo = memo
            record.paymentMethod = method
            record.paymentId = payment
            doc.updateTransaction(record, now: now, today: today)
            return .string(record.id)
        }
        guard let record = doc.recordExpense(date: date, amount: yen, category: category, merchant: merchant,
            paymentMethod: method, paymentId: payment, memo: memo, now: now, today: today) else {
            throw Invalid("支出を記録できませんでした。")
        }
        return .string(record.id)
    }

    private static func validatePayment(_ method: String, id: String, doc: MoneyDocument) throws {
        let valid: Bool
        switch method {
        case "bank": valid = doc.bank(id) != nil
        case "card": valid = doc.card(id) != nil
        case "debit": valid = doc.debit(id) != nil || doc.bank(id) != nil
        case "cash", "other": valid = id.isEmpty
        default: valid = false
        }
        guard valid else { throw Invalid("支払方法と口座・カードIDを確認してください。") }
    }

    private static func largeExpense(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date) throws -> JSONValue {
        let list = doc.largeExpensePlans
        var record: LargeExpensePlan
        if operation == "update_large_expense" {
            let id = try text(args, "id")
            guard let old = list.first(where: { $0.id == id }), old.status == "planned",
                  old.linkedTransactionId.isEmpty, old.linkedTransactionIds.isEmpty else {
                throw Invalid("未記帳の大型支出予定を指定してください。")
            }
            record = old
        } else {
            record = LargeExpensePlan(id: MoneyDocument.uid("large", now: now))
        }
        record.name = try text(args, "name", fallback: record.name.isEmpty ? nil : record.name)
        record.date = try checkedDate(args, fallback: record.date.isEmpty ? nil : record.date)
        let amountChanged = args["amount"] != nil || operation == "create_large_expense"
        if amountChanged { record.amount = try amount(args) }
        record.priority = try text(args, "priority", fallback: record.priority)
        record.status = try text(args, "status", fallback: record.status)
        guard ["required", "optional"].contains(record.priority),
              ["planned", "postponed", "cancelled"].contains(record.status) else {
            throw Invalid("大型支出の優先度または状態が無効です。")
        }
        let method = try text(args, "paymentMethod", fallback: record.paymentMethod)
        let payment = try text(args, "paymentId", fallback: method == record.paymentMethod ? record.paymentId : "")
        if record.splits.isEmpty {
            try validatePayment(method, id: payment, doc: doc)
            record.paymentMethod = method
            record.paymentId = payment
            record.linkedBankId = doc.paymentBankId(method: method, id: payment)
        } else if amountChanged || args["paymentMethod"] != nil || args["paymentId"] != nil {
            throw Invalid("支払方法を分割した大型支出の金額・支払方法はiPhoneで編集してください。")
        }
        record.category = try text(args, "category", fallback: record.category)
        record.memo = try text(args, "memo", fallback: record.memo)
        doc.largeExpensePlans = list.contains { $0.id == record.id } ? list.map { $0.id == record.id ? record : $0 } : list + [record]
        return .string(record.id)
    }

    private static func fixedPayment(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date, today: String) throws -> JSONValue {
        let list = doc.fixedPayments
        var record: FixedPayment
        if operation == "update_fixed_payment" {
            let id = try text(args, "id")
            guard let old = list.first(where: { $0.id == id }) else { throw Invalid("固定支払いが見つかりません。") }
            record = old
        } else {
            record = FixedPayment(id: MoneyDocument.uid("fixed", now: now))
        }
        record.name = try text(args, "name", fallback: record.name.isEmpty ? nil : record.name)
        if args["amount"] != nil || operation == "create_fixed_payment" { record.amount = try amount(args) }
        record.day = try pageValue(args, "day", fallback: record.day, range: 1...31)
        guard (1...31).contains(record.day) else { throw Invalid("支払い日を1〜31で指定してください。") }
        record.frequency = try text(args, "frequency", fallback: record.frequency)
        let start = record.startMonth.isEmpty ? String(today.prefix(7)) : record.startMonth
        record.startMonth = try text(args, "month", fallback: start)
        record.annualMonth = try pageValue(args, "annualMonth", fallback: record.annualMonth, range: 1...12)
        guard Dates.isYM(record.startMonth), ["monthly", "bimonthly", "yearly"].contains(record.frequency),
              record.frequency != "yearly" || (1...12).contains(record.annualMonth) else {
            throw Invalid("固定支払いの開始月・頻度・支払い月を確認してください。")
        }
        let method = try text(args, "paymentMethod", fallback: record.paymentMethod)
        let payment = try text(args, "paymentId", fallback: method == record.paymentMethod ? record.paymentId : "")
        try validatePayment(method, id: payment, doc: doc)
        record.paymentMethod = method
        record.paymentId = payment
        record.category = try text(args, "category", fallback: record.category)
        doc.fixedPayments = list.contains { $0.id == record.id } ? list.map { $0.id == record.id ? record : $0 } : list + [record]
        return .string(record.id)
    }

    private static func editCard(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date) throws -> JSONValue {
        let old = operation == "update_card" ? doc.card(try text(args, "id")) : nil
        guard operation == "create_card" || old != nil else { throw Invalid("カードが見つかりません。") }
        let name = try text(args, "name", fallback: old?.name)
        var card = old ?? Card(id: MoneyDocument.uid("card", now: now), name: name)
        card.name = name
        card.company = try text(args, "company", fallback: card.company)
        card.bankId = try text(args, "bankId", fallback: card.bankId)
        guard card.bankId.isEmpty || doc.bank(card.bankId) != nil else { throw Invalid("引落口座を確認してください。") }
        if let limit = try optionalAmount(args, "creditLimit") { card.limit = limit }
        if args["closingType"] != nil || args["closingDay"] != nil {
            let closing = try text(args, "closingType", fallback: "day")
            switch closing {
            case "month_end": card.closingDay = .monthEnd
            case "unset": card.closingDay = nil
            case "day":
                let day = try pageValue(args, "closingDay", fallback: 0, range: 1...31)
                guard day > 0 else { throw Invalid("締め日を1〜31で指定してください。") }
                card.closingDay = .day(day)
            default: throw Invalid("締め日の種類を確認してください。")
            }
        }
        if args["dueDay"] != nil {
            let day = try pageValue(args, "dueDay", fallback: 0, range: 0...31)
            card.dueDay = day > 0 ? day : nil
        }
        doc.cards = old == nil ? doc.cards + [card] : doc.cards.map { $0.id == card.id ? card : $0 }
        return .string(card.id)
    }

    private static func editEmployer(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date) throws -> JSONValue {
        let old = operation == "update_employer" ? doc.employer(try text(args, "id")) : nil
        guard operation == "create_employer" || old != nil else { throw Invalid("勤務先が見つかりません。") }
        var record = old ?? Employer(json: .object([:]))
        if old == nil {
            record.id = MoneyDocument.uid("emp", now: now)
            record.payType = "month_end"
            record.payMonthOffset = 1
        }
        record.name = try text(args, "name", fallback: old?.name)
        if let hourly = try optionalAmount(args, "hourly") { record.hourly = hourly }
        if let transport = try optionalAmount(args, "transport") { record.transport = transport }
        if let transportCap = try optionalAmount(args, "transportCap") { record.transportCap = transportCap }
        record.transportUnit = try text(args, "transportUnit", fallback: record.transportUnit.isEmpty ? "per_shift" : record.transportUnit)
        record.closingType = try text(args, "closingType", fallback: record.closingType)
        record.closingDay = try pageValue(args, "closingDay", fallback: record.closingDay, range: 1...31)
        record.payType = try text(args, "payType", fallback: record.payType)
        record.payDay = try pageValue(args, "dueDay", fallback: record.payDay, range: 1...31)
        record.payMonthOffset = try pageValue(args, "payMonthOffset", fallback: record.payMonthOffset, range: 0...3)
        record.bankId = try text(args, "bankId", fallback: record.bankId)
        guard ["per_shift", "monthly"].contains(record.transportUnit),
              record.closingType == "month_end" || (record.closingType == "day" && (1...31).contains(record.closingDay)),
              record.payType == "month_end" || (record.payType == "day" && (1...31).contains(record.payDay)),
              record.bankId.isEmpty || doc.bank(record.bankId) != nil else {
            throw Invalid("交通費・締め日・給料日・入金先を確認してください。")
        }
        doc.employers = old == nil ? doc.employers + [record] : doc.employers.map { $0.id == record.id ? record : $0 }
        return .string(record.id)
    }

    private static func salary(_ operation: String, args: JSONValue, doc: inout MoneyDocument, now: Date) throws -> JSONValue {
        let gross = try amount(args, range: 0...100_000_000)
        var list = doc.salaryRecords
        let transport = try optionalAmount(args, "transport")
        let paid = args["received"]?.boolValue
        let receivedAmount = try optionalAmount(args, "receivedAmount")
        let receivedDate = try args["receivedDate"].map { value in
            let date = value.stringValue ?? ""
            guard validDate(date), date <= Dates.ymd(now) else { throw Invalid("入金日は今日までの日付を指定してください。") }
            return date
        }
        var record: SalaryRecord
        if operation == "create_salary" {
            let id = try text(args, "id"), month = try text(args, "month")
            guard let employer = doc.employer(id), Dates.isYM(month),
                  !list.contains(where: { $0.employerId == id && $0.month == month }) else {
                throw Invalid("勤務先と勤務月を確認してください。同じ勤務先と勤務月の給与は編集できます。")
            }
            let date = args["date"] == nil ? Payroll.payDate(employer, workMonth: month) : try checkedDate(args)
            record = SalaryRecord(id: MoneyDocument.uid("salary", now: now), employerId: id, month: month, date: date,
                                  gross: gross, transport: transport ?? 0, status: "予定", source: "manual")
        } else {
            let id = try text(args, "id")
            guard let old = list.first(where: { $0.id == id }) else { throw Invalid("給与が見つかりません。") }
            if paid != nil || receivedAmount != nil || receivedDate != nil {
                guard doc.linkedIncome(for: old) == nil else { throw Invalid("この給与は紐づいた入金記録から修正してください。") }
            }
            record = old
            record.gross = gross
            if let transport { record.transport = transport }
        }
        if paid == true {
            guard let receivedAmount, let receivedDate else { throw Invalid("実際の入金額と入金日を指定してください。") }
            record.status = "入金済"
            record.receivedAmount = receivedAmount
            record.actualReceivedDate = receivedDate
        } else if paid == false {
            record.status = "予定"
            var raw = record.json.objectValue ?? [:]
            raw.removeValue(forKey: "receivedAmount")
            raw.removeValue(forKey: "actualReceivedDate")
            record = SalaryRecord(json: .object(raw))
        } else if receivedAmount != nil || receivedDate != nil {
            throw Invalid("入金済みか指定してください。")
        }
        record.source = "manual"
        record.manualAt = ISODate.now(now)
        if let index = list.firstIndex(where: { $0.id == record.id }) {
            list[index] = record
        } else {
            list.append(record)
        }
        doc.salaryRecords = list
        return .string(record.id)
    }

    private static func optionalAmount(_ args: JSONValue, _ key: String) throws -> Double? {
        guard let value = args[key] else { return nil }
        guard let amount = value.intValue, (0...100_000_000).contains(amount) else {
            throw Invalid("「\(key)」は0円以上の整数で指定してください。")
        }
        return Double(amount)
    }

    private static func validDate(_ date: String) -> Bool {
        Dates.isYMD(date) && date >= "1900-01-01" && date <= "2199-12-31" && Dates.ymd(Dates.date(date)) == date
    }

    private static func checkedDate(_ args: JSONValue, fallback: String? = nil) throws -> String {
        let date = try text(args, "date", fallback: fallback)
        guard validDate(date) else { throw Invalid("日付をYYYY-MM-DDで指定してください。") }
        return date
    }

    private static func text(_ args: JSONValue, _ key: String, fallback: String? = nil) throws -> String {
        let value = args[key] == nil ? fallback : args[key]?.stringValue
        guard let value, value.count <= 1000, fallback != nil || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Invalid("「\(key)」の値を確認してください。")
        }
        return value
    }

    private static func amount(_ args: JSONValue, range: ClosedRange<Int64> = 1...100_000_000) throws -> Double {
        guard let amount = args["amount"]?.intValue, range.contains(amount) else { throw Invalid("金額を円の整数で指定してください。") }
        return Double(amount)
    }

    private static func pageValue(_ args: JSONValue, _ key: String, fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let value = args[key] else { return fallback }
        guard let number = value.intValue, range.contains(Int(number)) else { throw Invalid("「\(key)」の値を確認してください。") }
        return Int(number)
    }
}
