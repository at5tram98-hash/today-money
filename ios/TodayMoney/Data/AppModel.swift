import Foundation
import SwiftData
import SwiftUI
import TodayMoneyCore

/// 画面共通の状態。データ（MoneyDocument）を持ち、変更はすべて `commit` を通して保存する。
@MainActor
@Observable
final class AppModel {
    private(set) var doc: MoneyDocument
    /// 保存の決まり（保存できてから反映する。TodayMoneyCore の LedgerStore）
    private let store: LedgerStore
    /// 保存先の状態（読み取り専用・一時編集の時は画面の上に帯を出す）
    private(set) var ledgerMode: LedgerMode
    var errorMessage: String?
    var toast: String?
    /// 直前の変更を取り消せる時（トーストに「元に戻す」を出す）
    var undoReason: String?
    /// 画面の再描画のきっかけ（保存のたびに増える）
    private(set) var revision = 0

    private let persistence: SwiftDataPersistence?
    private var context: ModelContext? { persistence?.context }

    init(store: LedgerStore, persistence: SwiftDataPersistence?) {
        self.store = store
        self.persistence = persistence
        self.doc = store.doc
        self.ledgerMode = store.mode
        Feedback.settings = store.doc.feedbackSettings
        Diagnostics.record(.launch, ok: store.mode.isWritable, store.mode.problem ?? "保存先 正常")
    }

    /// 保存先から読み込む。初めて起動した時は Web 版と同じ初期データから始める。
    /// 保存先を開けない・読めない時は読み取り専用で起動し、既存の記録は上書きしない（監査 B02）
    static func live(container: ModelContainer, unavailable: String? = nil) -> AppModel {
        let p = unavailable == nil ? SwiftDataPersistence(context: ModelContext(container)) : nil
        let store = LedgerStore(persistence: p, unavailableReason: unavailable, firstRun: { firstRunDocument() })
        return AppModel(store: store, persistence: store.mode.isWritable ? p : nil)
    }

    static func firstRunDocument() -> MoneyDocument {
        guard let url = Bundle.main.url(forResource: "first-run", withExtension: "json"),
              let data = try? Data(contentsOf: url), let doc = try? MoneyDocument(data: data) else { return MoneyDocument() }
        return doc
    }

    /// 画面のプレビュー・UI テスト用
    static func preview() -> AppModel {
        let s = LedgerStore(persistence: nil, unavailableReason: "プレビュー", firstRun: { firstRunDocument() })
        s.allowTemporaryEditing()
        let m = AppModel(store: s, persistence: nil)
        return m
    }

    var today: String { Dates.ymd() }
    var thisMonth: String { Dates.ym() }
    var canSyncLedger: Bool { ledgerMode.isWritable }

    /// 読み取り専用の時に、本人が「保存しない一時編集」を選んだ（監査 B02）
    func allowTemporaryEditing() {
        store.allowTemporaryEditing()
        ledgerMode = store.mode
        doc = store.doc
    }

    // MARK: 画面の状態（保存しない）

    enum Tab: Hashable { case home, payments, more }
    var tab: Tab = .home
    /// 「＋」の新規入力（開くモード）
    var entryMode: EntryMode?
    /// 検索を開く（ショートカット・Spotlight から）
    var searchRequested = false
    /// ディープリンクで開く画面（mymoney://acf など）
    enum Route: String, Hashable { case acf, acfIndex = "acf-index", acfSettings = "acf-settings", cashflow, dayClose = "day-close", goalMonth = "goal-month", goalDay = "goal-day", analysis, timeline, goals, review, mail }
    var route: Route?
    /// ACFセンター（開いている時はそのタブ。nil なら閉じている）
    var acfCenter: AcfCenterTab?
    /// ACFセンターを開く（ACF・資金見通し・お金のタイムライン・引落準備の入口はすべてここ）
    func openAcf(_ tab: AcfCenterTab = .overview) { acfCenter = tab }
    /// ACFセンターで設定を開く（通知・リンクから）
    var acfSettingsRequested = false
    /// 支払いタブで表示する月
    var paymentMonth: String = Dates.ym()

    // MARK: 変更

    /// データを変える。保存先に書けたことを確かめてから画面に反映する（監査 B01）。
    /// 書けなければ何も変えず false を返す（呼び出し側はシートを閉じない・完了を出さない）
    @discardableResult
    func commit(_ reason: String, silent: Bool = false, requiresDurableSave: Bool = false, _ mutate: (inout MoneyDocument) throws -> Void) -> Bool {
        let before = doc
        do {
            var next = doc
            try mutate(&next)
            guard next != before else { return true }
            if requiresDurableSave && !ledgerMode.isWritable { throw StatementError("端末の保存先を利用できません。") }
            guard try store.apply(next, reason: reason) else { return true }
            undoBase = before; undoReason = reason; undoAt = Date()
            doc = store.doc
            afterSave()
            Diagnostics.record(.save, ok: true, ledgerMode.isWritable ? "保存" : "一時編集（保存しない）")
            if !silent { Feedback.play(reason.contains("削除") ? .delete : .success) }
            return true
        } catch let e as StatementError {
            errorMessage = e.message
        } catch let e as LedgerError {
            errorMessage = e.errorDescription
            Diagnostics.record(.save, ok: false, Diagnostics.kind(of: e))
        } catch {
            errorMessage = "保存できませんでした。変更は取り消しました。（\(error.localizedDescription)）"
            Diagnostics.record(.save, ok: false, "変更の計算でエラー")
        }
        lastFailureAt = Date()
        Feedback.play(.error)
        return false
    }

    /// 直前の保存が失敗した時刻（監査 B04：失敗したのに「保存しました」を出したり、シートを閉じたりしない）
    private var lastFailureAt: Date?
    /// 直前（1.5秒以内）の保存が失敗していなければ true。保存の後に画面を閉じる時に使う
    var saveSucceeded: Bool { lastFailureAt.map { Date().timeIntervalSince($0) > 1.5 } ?? true }

    /// mymoney://<画面> を開く（ショートカットなどから）。entry/<種類> は新規入力
    func open(_ url: URL) {
        guard url.scheme == "mymoney" else { return }
        let host = url.host ?? ""
        switch host {
        case "home": tab = .home
        case "payments": tab = .payments
        case "more": tab = .more
        case "search": tab = .home; searchRequested = true
        case "entry": entryMode = EntryMode(rawValue: url.pathComponents.dropFirst().first ?? "expense") ?? .expense
        default:
            if let r = Route(rawValue: host) {
                switch r {
                case .acf, .acfIndex: openAcf(.overview)
                case .cashflow, .timeline: openAcf(.events)
                case .acfSettings: openAcf(.overview); acfSettingsRequested = true
                default: tab = .home; route = r
                }
            }
        }
    }

    /// 起動時・画面に戻った時：日付が来た固定支払い・口座への反映を処理する（Web 版 processScheduled）
    /// 引っぱって更新：日付の切り替わり・予定の反映・お知らせ・通知・ウィジェットをやり直し、ACF を計算し直させる
    func refresh() async {
        let started = Date()
        runScheduled()
        revision += 1
        await Notifications.reschedule(doc: doc)
        WidgetBridge.publish(doc: doc)
        // すぐ終わっても、引っぱった手応えが分かるよう少しだけ待つ
        let wait = 0.6 - Date().timeIntervalSince(started)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        Feedback.play(.sync)
    }

    func runScheduled() {
        // 読み取り専用の時は自動の反映をしない（保存できないので、起動のたびにエラーを出さない）
        guard ledgerMode.isWritable else { return }
        // 安全モードの時も止める（起動直後に落ち続けた原因になりやすい自動処理）
        guard !LaunchGuard.shared.safeMode else { return }
        let now = Date(), today = Dates.ymd(now)
        var next = doc
        // 廃止した「カレンダーからシフト」の設定（iOS 版だけの項目）を消す。Web 版の設定は触らない
        if var ss = next["shiftSettings"]?.objectValue, ss["iosCalendar"] != nil { ss.removeValue(forKey: "iosCalendar"); next["shiftSettings"] = .object(ss) }
        next.processScheduled(now: now, today: today)
        // アプリ内のお知らせ（Web 版 renderAll の pruneExpiredSystemNotices・generateSystemNotices）
        next.pruneExpiredSystemNotices(today: today)
        let acf = next.acfStoredSettings
        let risk = acf.initialized && acf.riskNotifications
            ? next.acfForecast(today: today, lightweight: true, now: now).risks.first { $0.severity == "critical" || $0.severity == "warning" } : nil
        next.generateSystemNotices(today: today, now: now, acfRisk: risk)
        next.checkGoalNotice(today, now: now, today: today)
        guard next != doc else { return }
        let changedOnlyDate = { () -> Bool in var a = next, b = doc; a.meta = [:]; b.meta = [:]; return a == b }()
        commit(changedOnlyDate ? "日付の更新" : "固定支払い・予定の反映", silent: true) { $0 = next }
    }

    /// データを変える（今日の日付と時刻を渡す）。変える前の状態は復元ポイントに残る
    @discardableResult
    func change(_ reason: String, _ mutate: (inout MoneyDocument, _ now: Date, _ today: String) throws -> Void) -> Bool {
        let now = Date(), today = Dates.ymd(now)
        return commit(reason) { d in
            let before = d.transactions
            try mutate(&d, now, today)
            // 支出が変わったら目標に届いたかを見る（Web 版 checkGoalNotice）
            if d.transactions != before {
                let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let new = Dictionary(d.transactions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                var days: Set<String> = []
                for (id, t) in new where old[id] != t { days.insert(t.date) }
                for (id, t) in old where new[id] == nil { days.insert(t.date) }
                for day in days.sorted() where day <= today { d.checkGoalNotice(day, now: now, today: today) }
            }
        }
    }

    /// 保存できた後の後片付け（画面の更新・通知・ショートカット・ウィジェット）
    private func afterSave() {
        revision += 1
        Feedback.settings = doc.feedbackSettings
        Notifications.scheduleSoon(doc: doc)
        QuickActions.update(doc: doc)
        WidgetBridge.publish(doc: doc)
    }

    /// 直前の変更の前の状態（「元に戻す」用。アプリを閉じると消える）
    private var undoBase: MoneyDocument?

    /// 直前の変更を取り消す（その前の状態に戻す。今の状態は復元ポイントに残る）
    func undo() {
        // 「元に戻す」は操作から約6秒まで（それより後は 復元ポイント から戻す）
        guard let base = undoBase, let reason = undoReason, undoAt.map({ Date().timeIntervalSince($0) < 12 }) ?? false else {
            toast = "時間が過ぎたため取り消せません。その他 › データとバックアップ › 復元ポイント から戻せます"
            return
        }
        guard commit("元に戻す（\(reason)）", silent: true, { $0 = base }) else { return }
        undoBase = nil; undoReason = nil
        toast = "「\(reason)」を取り消しました"
        Feedback.play(.delete)
    }

    /// 変更のあとに「元に戻す」付きで知らせる
    func done(_ message: String) {
        guard saveSucceeded else { return }
        toast = message
        undoToast = undoAt.map { Date().timeIntervalSince($0) < (Beta.bottomToast.isOn ? 6 : 3) } ?? false
    }
    var undoToast = false
    private var undoAt: Date?

    var snapshots: [StoredSnapshot] {
        (try? context?.fetch(FetchDescriptor<StoredSnapshot>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
    }

    func restore(_ s: StoredSnapshot) {
        do {
            let d = try MoneyDocument(data: s.json)
            guard commit("復元（\(s.reason)）", { $0 = d }) else { return }
            toast = "\(s.createdAt.formatted(date: .abbreviated, time: .shortened))の状態に戻しました"
        } catch {
            errorMessage = "復元ポイントを読めませんでした。（\(error)）"
        }
    }

    // MARK: Web 版とのやり取り

    /// バックアップを読み込む前の確認（件数・取引の増減・ファイルの日時。監査 B03・DEV05）
    func previewBackup(_ data: Data) throws -> BackupPreview { try store.previewBackup(data) }

    /// バックアップを読み込む。保存して読み戻し、一致した時だけ true（今のデータは復元ポイントに残る）
    func applyBackup(_ preview: BackupPreview) -> Bool {
        let before = doc
        do {
            try store.importBackup(preview)
            undoBase = before; undoReason = "バックアップの読み込み"; undoAt = Date()
            doc = store.doc
            afterSave()
            Diagnostics.record(.backup, ok: true, "読み込み・読み戻し一致")
            return true
        } catch {
            errorMessage = (error as? LedgerError)?.errorDescription ?? error.localizedDescription
            Diagnostics.record(.backup, ok: false, (error as? LedgerError).map(Diagnostics.kind(of:)) ?? "失敗")
            Feedback.play(.error)
            return false
        }
    }

    /// 画面確認用（-loadDocument）：確認なしで読み込む
    @discardableResult
    func importBackup(_ data: Data) throws -> Bool { applyBackup(try previewBackup(data)) }

    func exportBackup() -> Data { doc.exportJSON().data }

}
