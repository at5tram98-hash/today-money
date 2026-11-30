import XCTest
@testable import TodayMoneyCore

/// 保存の失敗を起こせる偽の保存先（監査 DEV01）
final class FakePersistence: MoneyPersistence {
    var stored: Data?
    var snapshots: [(String, Data)] = []
    var failSave = false
    var failLoad = false
    /// 書いた内容と違うものを読み戻させる（読み戻し照合の試験）
    var corruptReadBack = false
    var saves = 0

    init(stored: Data? = nil) { self.stored = stored }
    func loadDocument() throws -> Data? {
        if failLoad { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "読み込み失敗"]) }
        if corruptReadBack, let s = stored, var d = try? MoneyDocument(data: s) { d["transactions"] = .array([]); return d.storageData }
        return stored
    }
    func save(document: Data, snapshot: (reason: String, data: Data)?) throws {
        if failSave { throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "容量不足"]) }
        saves += 1
        stored = document
        if let s = snapshot { snapshots.append((s.reason, s.data)) }
    }
}

final class LedgerStoreTests: XCTestCase {
    func sample() throws -> MoneyDocument {
        let url = Bundle.module.url(forResource: "card-compat", withExtension: "json", subdirectory: "Fixtures")!
        let fx = try JSONValue.parse(try Data(contentsOf: url))
        return try MoneyDocument(json: fx["document"]!)
    }
    func expense(_ d: inout MoneyDocument, _ amount: Double) {
        var t = Transaction(id: "tx_test_\(amount)"); t.amount = amount; t.date = "2026-11-30"; t.category = "食費"; t.merchant = "テスト"
        d.transactions = d.transactions + [t]
    }

    // B01：保存に失敗したら、画面のデータも変えず、成功も返さない
    func testSaveFailureLeavesDocumentUnchanged() throws {
        let p = FakePersistence(stored: try sample().storageData)
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        let before = store.doc
        var next = store.doc; expense(&next, 1200)
        p.failSave = true
        XCTAssertThrowsError(try store.apply(next, reason: "支出の記録")) { e in
            guard case LedgerError.saveFailed = e else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(store.doc, before, "失敗したのに画面のデータが変わった")
        XCTAssertTrue(p.snapshots.isEmpty, "失敗したのに復元ポイントだけ残った")
        // 「再起動」しても元のまま
        p.failSave = false
        XCTAssertEqual(LedgerStore(persistence: p, firstRun: { MoneyDocument() }).doc, before)
    }

    // B01：成功した時だけ反映し、復元ポイントは同じ書き込みで残る。再起動後も同じ
    func testSuccessfulSaveIsDurable() throws {
        let p = FakePersistence(stored: try sample().storageData)
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        var next = store.doc; expense(&next, 980)
        XCTAssertTrue(try store.apply(next, reason: "支出の記録"))
        XCTAssertEqual(store.doc, next)
        XCTAssertEqual(p.snapshots.count, 1)
        XCTAssertEqual(LedgerStore(persistence: p, firstRun: { MoneyDocument() }).doc, next, "再起動後に値が戻った")
        // 変わらない変更は保存しない
        let saves = p.saves
        XCTAssertFalse(try store.apply(next, reason: "同じ"))
        XCTAssertEqual(p.saves, saves)
    }

    // B02：読めない時は読み取り専用。既存の保存内容は上書きしない。一時編集は保存しない
    func testUnreadableStoreIsReadOnlyAndUntouched() throws {
        let original = try sample().storageData
        let p = FakePersistence(stored: original); p.failLoad = true
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        guard case .readOnly = store.mode else { return XCTFail("読み取り専用になっていない") }
        var next = store.doc; expense(&next, 500)
        XCTAssertThrowsError(try store.apply(next, reason: "支出"))
        XCTAssertEqual(p.stored, original)
        store.allowTemporaryEditing()
        XCTAssertTrue(try store.apply(next, reason: "支出"))
        XCTAssertEqual(store.doc, next)
        XCTAssertEqual(p.stored, original, "一時編集なのに保存先を書き換えた")
        XCTAssertEqual(p.saves, 0)
    }

    // B02：保存先そのものを開けない時も読み取り専用
    func testMissingContainerIsReadOnly() {
        let store = LedgerStore(persistence: nil, unavailableReason: "容量不足", firstRun: { MoneyDocument() })
        XCTAssertEqual(store.mode, .readOnly(reason: "容量不足"))
    }

    // 初めての起動で初期データを保存できなければ読み取り専用
    func testFirstRunSaveFailure() {
        let p = FakePersistence(); p.failSave = true
        let store = LedgerStore(persistence: p, firstRun: { var d = MoneyDocument(); d["transactions"] = .array([]); return d })
        guard case .readOnly = store.mode else { return XCTFail() }
    }

    // B03・DEV05：不正な JSON・別のアプリの JSON は読み込まない。プレビューで差分が分かる
    func testBackupPreviewAndInvalidFiles() throws {
        let p = FakePersistence(stored: try sample().storageData)
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        XCTAssertThrowsError(try store.previewBackup(Data("{".utf8)))
        XCTAssertThrowsError(try store.previewBackup(Data(#"{"hello":1}"#.utf8))) { XCTAssertEqual($0 as? LedgerError, .notMoneyData) }
        var incoming = store.doc
        expense(&incoming, 3000)
        incoming.transactions = Array(incoming.transactions.dropFirst())
        let pv = try store.previewBackup(incoming.storageData)
        XCTAssertEqual(pv.added, 1)
        XCTAssertEqual(pv.removed, 1)
        XCTAssertEqual(pv.counts.first { $0.label == "支出の記録" }?.incoming, incoming.transactions.count)
    }

    // B03：保存に失敗・読み戻しが合わない時は、完了にせず元のデータのまま
    func testBackupImportVerifiesReadBack() throws {
        let original = try sample()
        let p = FakePersistence(stored: original.storageData)
        let store = LedgerStore(persistence: p, firstRun: { MoneyDocument() })
        var incoming = original; expense(&incoming, 4321)
        let pv = try store.previewBackup(incoming.storageData)

        p.failSave = true
        XCTAssertThrowsError(try store.importBackup(pv))
        XCTAssertEqual(store.doc, original)

        p.failSave = false; p.corruptReadBack = true
        XCTAssertThrowsError(try store.importBackup(pv)) { XCTAssertEqual($0 as? LedgerError, .verifyFailed) }
        XCTAssertEqual(store.doc, original, "読み戻しが合わないのに読み込んだことになった")

        p.corruptReadBack = false
        XCTAssertNoThrow(try store.importBackup(pv))
        XCTAssertEqual(store.doc.transactions.count, incoming.transactions.count)
        XCTAssertEqual(LedgerStore(persistence: p, firstRun: { MoneyDocument() }).doc, store.doc)
    }
}
