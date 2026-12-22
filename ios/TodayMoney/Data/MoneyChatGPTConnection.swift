import CryptoKit
import Foundation
import Observation
import Security
import TodayMoneyCore

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func fingerprint(_ data: Data) -> String { base64URL(Data(SHA256.hash(data: data))) }

struct MoneyChatGPTChange: Decodable, Equatable {
    let action: String
    let id: String?
    let revision: String?
    let date: String
    let amount: Int
    let category: String
    let merchant: String
    let paymentMethod: String
    let paymentId: String
    let memo: String
    let previewOnly: Bool

    let collection: String?
    let field: String?
    let before: String?
    let after: String?

    func apply(to doc: inout MoneyDocument, today: String) throws {
        if action == "delete" {
            guard ExtendedRecords.enabled, let id, !id.isEmpty,
                  let row = doc.transactions.first(where: { $0.id == id }), row.amount > 0,
                  doc.transactions.filter({ $0.id == id }).count == 1, Self.revision(row) == revision else {
                throw StatementError("削除対象が変更されました。もう一度取得してください。")
            }
            doc.deleteTransaction(id,today:today)
            return
        }
        if action == "field" {
            guard ExtendedRecords.enabled else { throw StatementError("全期間の共有がオフです。") }
            if let collection, let id, let field, let before, let after,
               ["atfSettings","acfSettings"].contains(collection) ||
               (collection == "cards" && ["availableSnapshot","limit","closingDay","dueDay"].contains(field)) ||
               (collection == "largeExpensePlans" && ["atfInstallments","atfFee","atfOptionalPass"].contains(field)) {
                try doc.setForecastField(collection:collection,id:id,field:field,before:JSONValue.parse(before),after:JSONValue.parse(after))
                return
            }
            guard let collection, ExtendedRecords.collections.contains(collection), let field, let before, let after, let id,
                  var rows = doc[collection]?.arrayValue, let index = rows.firstIndex(where: { $0["id"]?.stringValue == id }),
                  rows.filter({ $0["id"]?.stringValue == id }).count == 1 else { throw StatementError("対象の記録が見つかりません。") }
            if field == "amount", !["transactions","fixedPayments","largeExpensePlans","transferPlans"].contains(collection) { throw StatementError("関連する入出金の確認が必要です。") }
            rows[index] = try ExtendedRecords.edited(rows[index],field:field,before:before,after:after)
            if field == "balance" {
                guard collection == "banks", let balance = rows[index][field]?.doubleValue else { throw StatementError("残高が不正です。") }
                doc.reconcileBankBalance(id,balance:balance,memo:"ChatGPTで残高を照合",today:today)
            } else if collection == "transactions" {
                guard let amount = rows[index]["amount"]?.doubleValue, amount > 0 else { throw StatementError("支出額が不正です。") }
                doc.updateTransaction(Transaction(json:rows[index]),today:today)
            } else {
                doc[collection] = .array(rows)
            }
            return
        }
        guard date.range(of: #"^[1-9]\d{3}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
              Dates.ymd(Dates.date(date)) == date, (1...100_000_000).contains(amount),
              !merchant.isEmpty, merchant.count <= 160, memo.count <= 400,
              doc.categories.contains(where: { $0.name == category }),
              PaymentChoice.all(doc).contains(where: { $0.method == paymentMethod && $0.id == paymentId }) else {
            throw StatementError("日付、金額、カテゴリ、支払い方法を確認してください。")
        }
        if action == "add" {
            guard doc.recordExpense(date: date, amount: Double(amount), category: category, merchant: merchant,
                paymentMethod: paymentMethod, paymentId: paymentId, memo: memo, source: "chatgpt", today: today) != nil else {
                throw StatementError("支出を記録できませんでした。")
            }
            return
        }
        guard action == "edit", let id, var old = doc.transactions.first(where: { $0.id == id }),
              old.amount > 0, revision == Self.revision(old) else {
            throw StatementError("元の支出が変更されたか見つかりません。ChatGPTで取得し直してください。")
        }
        old.date = date; old.amount = Double(amount); old.category = category
        old.merchant = merchant; old.paymentMethod = paymentMethod; old.paymentId = paymentId; old.memo = memo
        doc.updateTransaction(old, today: today)
    }

    static func revision(_ expense: Transaction) -> String {
        let fields = [expense.id, expense.date, String(expense.amount), expense.category, expense.merchant,
                      expense.paymentMethod, expense.paymentId, expense.memo, expense.updatedAt, expense.createdAt,
                      expense.bankEffectAt, expense.linkedBankId, String(expense.bankApplied), String(expense.bankReconciled)]
        return fingerprint(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }
}

struct MoneyChatGPTProposal: Decodable, Equatable, Identifiable {
    let id: String
    let change: MoneyChatGPTChange
}

private struct MoneyChatGPTSnapshot: Encodable {
    struct Expense: Encodable {
        let id: String
        let revision: String
        let date: String
        let amount: Int
        let category: String
        let merchant: String
        let paymentMethod: String
        let paymentId: String
    }
    struct Payment: Encodable {
        let method: String
        let id: String
        let label: String
    }
    let from: String
    let through: String
    let complete: Bool
    let expenses: [Expense]
    let categories: [String]
    let payments: [Payment]
    let recordsJSON: String?
    let monthIncome: Int
    let monthExpense: Int

    init(_ doc: MoneyDocument, now: Date = .now) {
        recordsJSON = ExtendedRecords.records(doc, today: Dates.ymd(now))
        let first = Dates.ymd(Dates.calendar.date(byAdding: .day, value: -89, to: now) ?? now)
        let today = Dates.ymd(now)
        let month = Dates.ym(now)
        let limit = 850
        let rows = doc.transactions.filter { $0.date >= first && $0.date <= today }.sorted { $0.date > $1.date }
        let shared = rows.prefix(limit).filter { $0.id.utf8.count <= 180 && $0.paymentId.utf8.count <= 180 }
        from = first
        through = today
        complete = shared.count == rows.count
        expenses = shared.map { row in
            Expense(id: row.id, revision: MoneyChatGPTChange.revision(row), date: row.date,
                    amount: Self.yen(row.amount), category: Self.shortText(row.category, bytes: 120), merchant: Self.shortText(row.merchant, bytes: 180),
                    paymentMethod: Self.shortText(row.paymentMethod, bytes: 20), paymentId: row.paymentId)
        }
        categories = doc.categories.map(\.name).filter { !$0.isEmpty && $0.count <= 100 }.prefix(200).map { $0 }
        payments = PaymentChoice.all(doc).filter { $0.id.utf8.count <= 180 }.prefix(200)
            .map { Payment(method: $0.method, id: $0.id, label: Self.shortText($0.label, bytes: 180)) }
        monthExpense = Self.yen(doc.transactions.filter { $0.date.hasPrefix(month) && $0.date <= today }.reduce(0) { $0 + $1.amount })
        monthIncome = Self.yen(doc.incomes.filter { $0.date.hasPrefix(month) && $0.date <= today }.reduce(0) { $0 + $1.amount })
    }

    private static func yen(_ amount: Double) -> Int {
        guard amount.isFinite else { return 0 }
        return Int(max(-9e14, min(9e14, amount.rounded())))
    }

    private static func shortText(_ value: String, bytes: Int) -> String {
        var length = 0
        return String(value.prefix { character in
            length += character.utf8.count
            return length <= bytes
        })
    }
}

@MainActor
@Observable
final class MoneyChatGPTConnection {
    static let shared = MoneyChatGPTConnection()
    private static let endpoint = URL(string: "https://mymoney-chatgpt.at5tram98.workers.dev")!
    private static let receiptKey = "myMoneyChatGPTReceipts"
    private(set) var connected = UserDefaults.standard.bool(forKey: "moneyChatGPTConnected")
    private(set) var deviceFingerprint: String?
    private(set) var pairCode: String?
    private(set) var lastSyncedAt: Date?
    private(set) var proposals: [MoneyChatGPTProposal] = []
    private(set) var busy = false
    var message: String?
    @ObservationIgnored private var uploadedRevision: Int?
    @ObservationIgnored private var uploadedSharing = false
    @ObservationIgnored private var uploadedDay = ""
    @ObservationIgnored private var uploadedAt: Date?


    func prepare() {
        do { deviceFingerprint = fingerprint(Data(try Self.deviceKey(create: true).utf8)) }
        catch { message = error.localizedDescription }
    }

    func connect(_ model: AppModel) async {
        guard !busy else { return }
        guard model.canSyncLedger else { message = "端末の保存先を開いてから接続してください。"; return }
        await run {
            _ = try await request("/device/connect", payload: Empty(), as: Ack.self)
            connected = true
            UserDefaults.standard.set(true, forKey: "moneyChatGPTConnected")
            deviceFingerprint = nil
            try await sync(model)
        }
    }

    func issuePairCode() async {
        guard connected, !busy else { return }
        await run { pairCode = try await request("/device/pair", payload: Empty(), as: Pair.self).code }
    }

    func hidePairCode() { pairCode = nil }

    func syncIfConnected(_ model: AppModel) async {
        guard connected, !busy, model.canSyncLedger else { return }
        await run { try await sync(model) }
    }

    /// Poll the inbox without recomputing or uploading the ledger when it is unchanged.
    func refreshIfNeeded(_ model: AppModel, changesOnly: Bool = false) async {
        guard connected, model.canSyncLedger, !Task.isCancelled else { return }
        if changesOnly {
            while busy {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        guard connected, !busy, model.canSyncLedger, !Task.isCancelled else { return }
        let changed = uploadedRevision != model.revision || uploadedSharing != ExtendedRecords.enabled || uploadedDay != model.today
        if changed || (uploadedAt?.timeIntervalSinceNow ?? -.infinity) <= -60 {
            await syncIfConnected(model)
        } else if !changesOnly {
            await run {
                let response = try await request("/device/poll", payload: Empty(), as: SyncReply.self)
                if response.syncedAt == 0 {
                    try await sync(model)
                } else {
                    try await receive(response, model: model)
                }
            }
        }
    }

    func resolve(_ proposal: MoneyChatGPTProposal, approve: Bool, model: AppModel) async {
        guard connected, !busy, model.canSyncLedger, proposals.contains(proposal) else { return }
        await run {
            let status: String
            if Self.applied(proposal.id, in: model.doc) {
                status = "applied"
            } else if !approve {
                status = "rejected"
            } else if proposal.change.previewOnly {
                var copy = model.doc
                try proposal.change.apply(to: &copy, today: model.today)
                status = "verified"
            } else {
                let saved = model.commit("ChatGPTからの変更", requiresDurableSave: true) { doc in
                    try proposal.change.apply(to: &doc, today: model.today)
                    let cutoff = Date.now.timeIntervalSince1970 - 35 * 86_400
                    var receipts = (doc[Self.receiptKey]?.objectValue ?? [:]).filter { num($0.value) >= cutoff }
                    receipts[proposal.id] = .number(Date.now.timeIntervalSince1970)
                    doc[Self.receiptKey] = .object(receipts)
                }
                guard saved else { return }
                status = "applied"
            }
            _ = try await request("/device/result", payload: Outcome(id: proposal.id, status: status), as: Ack.self)
            try await sync(model)
        }
    }

    func disconnect() async {
        guard connected, !busy else { return }
        await run {
            _ = try await request("/device/disconnect", payload: Empty(), as: Ack.self)
            UserDefaults.standard.removeObject(forKey: "moneyChatGPTConnected")
            uploadedRevision = nil
            connected = false
            pairCode = nil; lastSyncedAt = nil; proposals = []; deviceFingerprint = nil
            SecItemDelete(Self.keyQuery as CFDictionary)
        }
    }

    private func sync(_ model: AppModel) async throws {
        let revision = model.revision
        let document = model.doc
        let sharing = ExtendedRecords.enabled
        let snapshot = await Task.detached(priority: .utility) { MoneyChatGPTSnapshot(document) }.value
        try Task.checkCancellation()
        guard document == model.doc, sharing == ExtendedRecords.enabled, model.canSyncLedger else { return }
        let payload = SnapshotPayload(snapshot: snapshot)
        let response = try await request("/device/sync", payload: payload, as: SyncReply.self)
        uploadedRevision = revision
        uploadedSharing = sharing
        uploadedDay = snapshot.through
        uploadedAt = Date()
        try await receive(response, model: model)
    }

    private func receive(_ response: SyncReply, model: AppModel) async throws {
        lastSyncedAt = Date(timeIntervalSince1970: response.syncedAt / 1_000)
        proposals = response.pending
        for proposal in response.pending where Self.applied(proposal.id, in: model.doc) {
            _ = try await request("/device/result", payload: Outcome(id: proposal.id, status: "applied"), as: Ack.self)
            proposals.removeAll { $0.id == proposal.id }
        }
    }

    private static func applied(_ id: String, in doc: MoneyDocument) -> Bool { doc[receiptKey]?[id] != nil }

    private func run(_ operation: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await operation()
            message = nil
        } catch where Task.isCancelled {} catch {
            message = error.localizedDescription
        }
    }

    private func request<P: Encodable, R: Decodable>(_ path: String, payload: P, as type: R.Type) async throws -> R {
        var request = URLRequest(url: Self.endpoint.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + (try Self.deviceKey(create: false)), forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 403 { throw StatementError("このiPhoneを接続先で承認してから、もう一度お試しください。") }
        guard status == 200 else { throw StatementError("ChatGPT連携に接続できませんでした（\(status ?? 0)）。") }
        return try JSONDecoder().decode(type, from: data)
    }

    private static let keyQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "MyMoney.ChatGPT.Device",
        kSecAttrAccount as String: "device",
    ]

    private static func deviceKey(create: Bool) throws -> String {
        var query = keyQuery
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let token = String(data: data, encoding: .utf8) { return token }
        guard status == errSecItemNotFound, create else { throw StatementError("このiPhoneの接続キーを利用できません。") }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw StatementError("接続キーを発行できませんでした。")
        }
        let token = base64URL(Data(bytes))
        var attributes = keyQuery
        attributes[kSecValueData as String] = Data(token.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw StatementError("接続キーをキーチェーンに保存できませんでした。")
        }
        return token
    }

    private struct Empty: Encodable {}
    private struct SnapshotPayload: Encodable { let snapshot: MoneyChatGPTSnapshot }
    private struct Outcome: Encodable { let id: String; let status: String }
    private struct Ack: Decodable { let ok: Bool }
    private struct Pair: Decodable { let code: String }
    private struct SyncReply: Decodable { let syncedAt: Double; let pending: [MoneyChatGPTProposal] }
}

private enum ExtendedRecords {
    // Set once during a developer-launched installation. A later toggle always wins.
    private static let initialChoice: Void = {
        if ProcessInfo.processInfo.environment["CHATGPT_SHARE_RECORDS"] == "1" {
            UserDefaults.standard.set(true, forKey: "shareExtendedRecords")
        }
    }()
    static var enabled: Bool {
        _ = initialChoice
        return UserDefaults.standard.bool(forKey: "shareExtendedRecords")
    }
    static func clean(_ v: JSONValue) -> JSONValue {
        switch v {
        case .array(let a): return .array(a.map(clean))
        case .object(let o):
            return .object(o.filter { key,_ in
                !["secret","password","token","authorization","credential","apikey","privatekey","passcode","pin","mailbody","rawmail","gmail","chatgpt","cookie","accountnumber","cardnumber","cvv","cvc","authkey","accesskey","lockcode"].contains(where: key.lowercased().contains)
            }.mapValues(clean))
        default: return v
        }
    }

    static func edited(_ old: JSONValue, field: String, before: String, after: String) throws -> JSONValue {
        guard enabled, let current = clean(old)[field], current.canonical == before,
              let replacement = try? JSONValue.parse(after), current != replacement else { throw NSError(domain: "ChatGPT", code: 409, userInfo: [NSLocalizedDescriptionKey:"同期し直して変更内容を確認してください。"]) }
        switch (current,replacement) {
        case (.string,.string(let s)) where ["name","title","notes","memo","description","room","place","label","merchant","subjectName","location","icon","comment","sourceName"].contains(field) && s.count <= 500 && (!["title","name"].contains(field) || !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty): break
        case (.bool,.bool) where ["visible","flagged","hidden","enabled","archived","hideAfterEnd","autoBreak"].contains(field): break
        case (.number,.number(let n)) where ["amount","balance","threshold","hourly","transport","transportCap","order","hourlyWage","hourlyRate","budget","targetAmount","estimateMinutes","monthlyBudget","goalAmount"].contains(field) && n >= 0 && n <= (field == "estimateMinutes" ? 10080 : 100000000) && n.rounded() == n: break
        default: throw NSError(domain: "ChatGPT",code:422,userInfo:[NSLocalizedDescriptionKey:"この項目または値は変更できません。"])
        }
        return old.merging(.object([field:replacement]))
    }
}

private extension ExtendedRecords {
    static let collections = Set("banks cards categories debitCards employers eventGoals fixedPayments incomes largeExpensePlans salaryRecords shiftPlans tags tempIncomes transactions transferPlans shiftSettings assetSnapshots budgetRebalanceHistory dailyGoals dayClosings favoriteTagMap merchantRules monthReviews monthlyGoals notices notificationSettings pushPreferences quickInputRules reimbursements salaryAllocations sidebarFavoriteOrder sidebarFavorites statementReconciliations cardAdjustments dailyCorrections monthlyCorrections feedbackSettings profile".split(separator:" ").map(String.init))
    static func records(_ doc: MoneyDocument, today: String) -> String? {
        guard enabled else { return nil }
        let serialized: String = doc.memo("chatgpt-full|" + today) {
            var data = doc.root.filter { collections.contains($0.key) }
            // Include reconciled fields only. No message text, attachments or original statement files.
            func selected(_ values: [JSONValue], keys: Set<String>) -> JSONValue {
                .array(values.map { .object(($0.objectValue ?? [:]).filter { keys.contains($0.key) }) })
            }
            data["mailImports"] = selected(doc.mailImports, keys:["id","date","merchant","amount","category","status","paymentId","transactionId"])
            data["cardStatementImports"] = selected(doc["cardStatementImports"]?.arrayValue ?? [], keys:["id","cardId","paymentMonth","paymentDate","officialTotal","calculatedTotal","status"])
            data["statementRows"] = .array(doc.cardStatementImports.flatMap { statement in
                statement.rows.map { row -> JSONValue in
                    let keep = Set(["id","transactionDate","merchant","originalAmount","currentPaymentAmount","fee","adjustment","carryOver","installmentCurrent","installmentTotal","category","reviewStatus","included","linkedTransactionId","direction"])
                    var fields = (row.json.objectValue ?? [:]).filter { keep.contains($0.key) }
                    fields["importId"] = .string(statement.id)
                    return .object(fields)
                }
            })
            data["transactions"] = .array(doc.transactions.map {
                $0.json.merging(.object(["revision":.string(MoneyChatGPTChange.revision($0))]))
            })
            var sanitized = clean(.object(data)).objectValue ?? [:]
            do {
                let forecast = try doc.sharedForecast(today:today)
                sanitized.merge(forecast) { _, next in next }
            } catch {
                sanitized["forecastError"] = .string("forecast_unavailable")
            }
            return JSONValue.object(sanitized).canonical
        }
        return serialized
    }
}
