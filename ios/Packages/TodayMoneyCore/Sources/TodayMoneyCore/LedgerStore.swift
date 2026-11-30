import Foundation

// MARK: - 保存の決まり（監査 B01・B02・B03・DEV01）
//
// ・変更は「保存先に書けた」ことを確かめてから画面のデータに反映する（書けなければ何も変えない）
// ・復元ポイントと本体の保存は同じ1回の書き込みで行う（片方だけ成功しない）
// ・保存先を読めない／開けない時は「読み取り専用」。本人が一時編集を選んだ時だけ、保存しない編集を許す
// ・バックアップの読み込みは、書き込んだ後に読み戻して同じかを確かめてから「完了」にする

/// 端末の保存先（アプリでは SwiftData、テストでは失敗を起こせる偽物）
public protocol MoneyPersistence: AnyObject {
    /// 保存した本体（まだ何もなければ nil）
    func loadDocument() throws -> Data?
    /// 本体を保存する。snapshot があれば、同じ書き込みの中で復元ポイントも残す。失敗したら何も残さない
    func save(document: Data, snapshot: (reason: String, data: Data)?) throws
}

public enum LedgerMode: Equatable, Sendable {
    /// ふつう：変更は保存してから反映する
    case writable
    /// 保存先に問題がある：変更できない（既存の記録を上書きしないため）
    case readOnly(reason: String)
    /// 本人が選んだ一時編集：変更は画面にだけ反映し、保存しない
    case temporary(reason: String)

    public var isWritable: Bool { if case .writable = self { return true }; return false }
    public var problem: String? {
        switch self { case .writable: return nil; case .readOnly(let r), .temporary(let r): return r }
    }
}

public enum LedgerError: LocalizedError, Equatable {
    case readOnly(String)
    case saveFailed(String)
    case verifyFailed
    case notMoneyData
    case invalidJSON(String)

    public var errorDescription: String? {
        switch self {
        case .readOnly(let r): return "保存先に問題があるため、変更できません。\(r)"
        case .saveFailed(let r): return "端末に保存できませんでした。変更は反映していません。（\(r)）"
        case .verifyFailed: return "保存した内容を読み戻したところ、一致しませんでした。変更は反映していません。"
        case .notMoneyData: return "My Money のバックアップではないようです（勤務先・給与・支出が見つかりません）。"
        case .invalidJSON(let r): return "ファイルを読めませんでした。（\(r)）"
        }
    }
}

public final class LedgerStore {
    public private(set) var doc: MoneyDocument
    public private(set) var mode: LedgerMode
    private let persistence: MoneyPersistence?

    /// 保存先から読み込む。保存先がない・読めない時は読み取り専用で起動する（既存の記録は消さない）
    public init(persistence: MoneyPersistence?, unavailableReason: String? = nil, firstRun: () -> MoneyDocument) {
        self.persistence = persistence
        guard let persistence, unavailableReason == nil else {
            doc = MoneyDocument()
            mode = .readOnly(reason: unavailableReason ?? "保存先を開けませんでした。")
            return
        }
        do {
            if let data = try persistence.loadDocument() {
                doc = try MoneyDocument(data: data)
                mode = .writable
            } else {
                let first = firstRun()
                doc = first
                mode = .writable
                // 初めての起動：初期データを保存する。保存できなければ読み取り専用
                do { try persistence.save(document: first.storageData, snapshot: nil) }
                catch { mode = .readOnly(reason: "初期データを保存できませんでした。（\(error.localizedDescription)）") }
            }
        } catch {
            doc = MoneyDocument()
            mode = .readOnly(reason: "保存したデータを読めませんでした。データは消していません。（\(error.localizedDescription)）")
        }
    }

    /// 本人が「一時的に編集する（保存しない）」を選んだ時
    public func allowTemporaryEditing() {
        if case .readOnly(let r) = mode { mode = .temporary(reason: r) }
    }

    /// 変更を保存してから反映する。何も変わらなければ false（保存もしない）
    @discardableResult
    public func apply(_ next: MoneyDocument, reason: String) throws -> Bool {
        guard next != doc else { return false }
        switch mode {
        case .readOnly(let r): throw LedgerError.readOnly(r)
        case .temporary: doc = next; return true
        case .writable: break
        }
        guard let persistence else { throw LedgerError.readOnly("保存先がありません。") }
        do {
            try persistence.save(document: next.storageData, snapshot: (reason, doc.storageData))
        } catch {
            throw LedgerError.saveFailed(error.localizedDescription)
        }
        doc = next
        return true
    }

    /// バックアップを読み込む前に、何が変わるかを見せる（DEV05）
    public func previewBackup(_ data: Data) throws -> BackupPreview {
        let incoming: MoneyDocument
        do { incoming = try MoneyDocument(data: data) } catch { throw LedgerError.invalidJSON(error.localizedDescription) }
        guard incoming["employers"] != nil || incoming["transactions"] != nil || incoming["salaryRecords"] != nil else { throw LedgerError.notMoneyData }
        return BackupPreview(current: doc, incoming: incoming)
    }

    /// バックアップを読み込む。保存して読み戻し、同じだった時だけ成功（B03）
    public func importBackup(_ preview: BackupPreview, reason: String = "バックアップの読み込み") throws {
        var clean = preview.incoming.root; clean.removeValue(forKey: "backupMeta")
        let next = MoneyDocument(root: clean)
        let before = doc
        try apply(next, reason: reason)
        guard mode.isWritable, let persistence else { return }
        let back = try? persistence.loadDocument().flatMap { try MoneyDocument(data: $0) }
        if back != next {
            // 読み戻しが合わない：画面は元に戻し、保存先も元の内容で書き直す
            doc = before
            try? persistence.save(document: before.storageData, snapshot: nil)
            throw LedgerError.verifyFailed
        }
    }
}

/// バックアップを読み込むと何が変わるか（件数・取引の増減・ファイルの日時）
public struct BackupPreview {
    public struct Count: Identifiable, Equatable {
        public var label: String, current: Int, incoming: Int
        public var id: String { label }
    }
    public let current: MoneyDocument
    public let incoming: MoneyDocument
    public let counts: [Count]
    public let added: Int, removed: Int, changed: Int
    /// バックアップを書き出した日時・端末（Web 版 backupMeta。なければ空）
    public let exportedAt: String, source: String
    /// 今のデータより古いファイルらしい時
    public let looksOlder: Bool

    public init(current: MoneyDocument, incoming: MoneyDocument) {
        self.current = current; self.incoming = incoming
        func n(_ d: MoneyDocument, _ k: String) -> Int { d[k]?.arrayValue?.count ?? 0 }
        counts = [("支出の記録", "transactions"), ("給与の記録", "salaryRecords"), ("勤務先", "employers"), ("銀行口座", "banks"),
                  ("クレジットカード", "cards"), ("固定支払い", "fixedPayments"), ("大型支出", "largeExpensePlans"), ("臨時収入", "tempIncomes")]
            .map { Count(label: $0.0, current: n(current, $0.1), incoming: n(incoming, $0.1)) }
        let a = Dictionary(current.transactions.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let b = Dictionary(incoming.transactions.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        added = b.keys.filter { a[$0] == nil }.count
        removed = a.keys.filter { b[$0] == nil }.count
        changed = b.filter { k, v in a[k].map { $0 != v } ?? false }.count
        let meta = incoming["backupMeta"]
        exportedAt = str(meta?["exportedAt"]).isEmpty ? str(incoming["meta"]?["updatedAt"]) : str(meta?["exportedAt"])
        source = str(meta?["source"]).isEmpty ? str(meta?["app"]) : str(meta?["source"])
        let latest = { (d: MoneyDocument) -> String in
            ([str(d["meta"]?["updatedAt"])] + d.transactions.map { $0.createdAt.isEmpty ? $0.date : $0.createdAt }).max() ?? ""
        }
        let cur = latest(current), inc = latest(incoming)
        looksOlder = !cur.isEmpty && !inc.isEmpty && inc < cur
    }
}
