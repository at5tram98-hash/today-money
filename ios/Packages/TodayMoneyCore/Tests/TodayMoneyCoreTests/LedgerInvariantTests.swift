import XCTest
@testable import TodayMoneyCore

/// 会計データの不変条件（監査 DEV02）。
/// 現金・口座払い・カード払い・返金・削除・カードの支払済み／取消・臨時収入・固定支払い・予定の反映を
/// 決まった乱数の順番で何百回も行い、そのたびに次を確かめる：
/// ・口座払いの支出を消すと、口座残高は元に戻る（二重に戻さない）
/// ・カードの請求を「残高から引く」で支払済みにして未払いに戻すと、残高は元どおり（二重に引かない）
/// ・予定の反映（processScheduled）を2回続けても、2回目は何も変えない
/// ・保存の形（storageData）にして読み直すと、同じデータになる（再起動しても同じ）
final class LedgerInvariantTests: XCTestCase {
    struct RNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
    }

    func doc() throws -> (MoneyDocument, String) {
        let url = Bundle.module.url(forResource: "card-compat", withExtension: "json", subdirectory: "Fixtures")!
        let fx = try JSONValue.parse(try Data(contentsOf: url))
        return (try MoneyDocument(json: fx["document"]!), str(fx["today"]))
    }
    func total(_ d: MoneyDocument) -> Double { d.banks.reduce(0) { $0 + $1.balance } }

    func testRandomSequencesKeepInvariants() throws {
        var (d, today) = try doc()
        var rng = RNG(state: 20261130)
        // 照合データの残高の確認時刻（18:00）より後から始める（それより前の反映は「確認済みの残高に含まれる」扱いになるため）
        var now = Dates.date(today).addingTimeInterval(20 * 3600)
        let bankId = d.banks.first!.id, cardIds = d.cards.map(\.id)
        for step in 0..<300 {
            now = now.addingTimeInterval(10)  // 300回でも同じ日のうちに収める
            let op = Int.random(in: 0..<8, using: &rng)
            let amount = Double(Int.random(in: 1...30, using: &rng) * 100)
            let ctx = "step \(step) op \(op)"
            switch op {
            case 0: // 口座払いの支出 → 削除で元どおり
                let before = total(d)
                d.recordExpense(date: today, amount: amount, category: "食費", merchant: "テスト\(step)", paymentMethod: "bank", paymentId: bankId, now: now, today: today)
                let id = d.transactions.max { $0.createdAt < $1.createdAt }!.id
                XCTAssertEqual(total(d), before - amount, accuracy: 0.001, "\(ctx) 口座払いが残高に1回だけ反映")
                d.deleteTransaction(id, now: now, today: today)
                XCTAssertEqual(total(d), before, accuracy: 0.001, "\(ctx) 削除で残高が元に戻る")
            case 1: // 現金・カードの支出は口座残高を変えない
                let before = total(d)
                let card = Bool.random(using: &rng) && !cardIds.isEmpty
                d.recordExpense(date: today, amount: amount, category: "日用品", merchant: "テスト\(step)", paymentMethod: card ? "card" : "other", paymentId: card ? cardIds.randomElement(using: &rng)! : "", now: now, today: today)
                XCTAssertEqual(total(d), before, accuracy: 0.001, ctx)
            case 2: // 返金（マイナスの支出）を口座へ → 消すと元どおり
                let before = total(d)
                d.recordExpense(date: today, amount: -amount, category: "食費", merchant: "返金\(step)", paymentMethod: "bank", paymentId: bankId, now: now, today: today)
                let id = d.transactions.max { $0.createdAt < $1.createdAt }!.id
                d.deleteTransaction(id, now: now, today: today)
                XCTAssertEqual(total(d), before, accuracy: 0.001, "\(ctx) 返金の取消")
            case 3: // カードの支払済み（残高から引く）→ 未払いに戻す
                guard let cid = cardIds.randomElement(using: &rng), let c = d.card(cid) else { continue }
                let bm = d.billingMonth(c, forPaymentMonth: String(today.prefix(7)))
                guard d.statementStatus(cid, billingMonth: bm) != .paid, d.bank(c.bankId) != nil else { continue }
                let before = total(d)
                d.markCardStatementPaid(cid, billingMonth: bm, paid: true, balanceMode: "apply", now: now, today: today)
                let afterPay = total(d)
                XCTAssertLessThanOrEqual(afterPay, before + 0.001, ctx)
                d.markCardStatementPaid(cid, billingMonth: bm, paid: true, balanceMode: "apply", now: now, today: today)
                XCTAssertEqual(total(d), afterPay, accuracy: 0.001, "\(ctx) もう一度支払済みにしても二重に引かない")
                d.markCardStatementPaid(cid, billingMonth: bm, paid: false, now: now, today: today)
                XCTAssertEqual(total(d), before, accuracy: 0.001, "\(ctx) 未払いに戻すと残高が元どおり")
            case 4: // 臨時収入を口座へ
                let before = total(d)
                d.recordTempIncome(date: today, amount: amount, sourceName: "臨時\(step)", toType: "bank", bankId: bankId, now: now, today: today)
                XCTAssertGreaterThanOrEqual(total(d), before - 0.001, ctx)
            case 5: // 予定の反映は2回目で何も変えない
                d.processScheduled(now: now, today: today)
                let once = d
                d.processScheduled(now: now, today: today)
                var a = d, b = once; a.meta = [:]; b.meta = [:]
                XCTAssertEqual(a, b, "\(ctx) 予定の反映が冪等でない")
            case 6: // 残高の入力
                d.reconcileBankBalance(bankId, balance: 50_000 + amount, now: now, today: today)
                XCTAssertEqual(d.bank(bankId)?.balance ?? 0, 50_000 + amount, accuracy: 0.001, ctx)
            default: // 取引を1件消して、同じ id は二度と見つからない
                guard let t = d.transactions.filter({ $0.paymentMethod != "bank" }).randomElement(using: &rng) else { continue }
                let before = total(d)
                d.deleteTransaction(t.id, now: now, today: today)
                XCTAssertFalse(d.transactions.contains { $0.id == t.id }, ctx)
                XCTAssertEqual(total(d), before, accuracy: 0.001, "\(ctx) 口座以外の削除で残高は変わらない")
            }
            // 保存して読み直しても同じ（再起動）
            XCTAssertEqual(try MoneyDocument(data: d.storageData), d, "\(ctx) 保存と読み直しで変わった")
            // 取引の id は重ならない
            XCTAssertEqual(Set(d.transactions.map(\.id)).count, d.transactions.count, "\(ctx) 取引の id が重複")
        }
    }

    /// 操作 → 元に戻す（直前の状態を保存し直す）→ 再起動 で元へ戻る
    func testUndoAndRestartRestores() throws {
        let (start, today) = try doc()
        let p = FakePersistence(stored: start.storageData)
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        var next = store.doc
        next.recordExpense(date: today, amount: 1234, category: "食費", merchant: "取消テスト", paymentMethod: "bank", paymentId: start.banks.first!.id, today: today)
        try store.apply(next, reason: "支出の記録")
        try store.apply(start, reason: "元に戻す")
        XCTAssertEqual(LedgerStore(persistence: p, firstRun: { MoneyDocument() }).doc, start)
    }
}
