import Foundation
import SwiftData
import SwiftUI
import TodayMoneyCore

/// 画面共通の状態。データ（MoneyDocument）を持ち、変更はすべて `commit` を通して保存する。
@MainActor
@Observable
final class AppModel {
    private(set) var doc: MoneyDocument
    var errorMessage: String?
    var toast: String?
    /// 直前の変更を取り消せる時（トーストに「元に戻す」を出す）
    var undoReason: String?
    /// 画面の再描画のきっかけ（保存のたびに増える）
    private(set) var revision = 0

    let chatGPT = ChatGPTBridge()
    private let context: ModelContext?
    static let snapshotLimit = 20

    init(doc: MoneyDocument, context: ModelContext?) {
        self.doc = doc
        self.context = context
        Feedback.settings = doc.feedbackSettings
    }

    /// 保存先から読み込む。初めて起動した時は Web 版と同じ初期データから始める
    static func live(container: ModelContainer) -> AppModel {
        let context = ModelContext(container)
        do {
            if let stored = try context.fetch(FetchDescriptor<StoredDocument>(predicate: #Predicate { $0.key == "main" })).first {
                return AppModel(doc: try MoneyDocument(data: stored.json), context: context)
            }
        } catch {
            let m = AppModel(doc: MoneyDocument(), context: nil)
            m.errorMessage = "保存したデータを読めませんでした。データは消していません。（\(error)）"
            return m
        }
        let model = AppModel(doc: firstRunDocument(), context: context)
        model.persist()
        return model
    }

    static func firstRunDocument() -> MoneyDocument {
        guard let url = Bundle.main.url(forResource: "first-run", withExtension: "json"),
              let data = try? Data(contentsOf: url), let doc = try? MoneyDocument(data: data) else { return MoneyDocument() }
        return doc
    }

    /// 画面のプレビュー・UI テスト用
    static func preview() -> AppModel { AppModel(doc: firstRunDocument(), context: nil) }

    var today: String { Dates.ymd() }
    var thisMonth: String { Dates.ym() }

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

    /// データを変える。変える前の状態を復元ポイントに残してから保存する
    @discardableResult
    func commit(_ reason: String, silent: Bool = false, _ mutate: (inout MoneyDocument) throws -> Void) -> Bool {
        let before = doc
        do {
            var next = doc
            try mutate(&next)
            guard next != before else { return true }
            snapshot(before, reason: reason)
            do {
                try saveDocument(next)
            } catch {
                context?.rollback()
                throw error
            }
            undoBase = before; undoReason = reason; undoAt = Date()
            doc = next
            publish()
            if !silent { Feedback.play(reason.contains("削除") ? .delete : .success) }
            return true
        } catch let e as StatementError {
            errorMessage = e.message
        } catch {
            errorMessage = "保存できませんでした。変更は取り消しました。（\(error)）"
        }
        Feedback.play(.error)
        return false
    }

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

    func applyChatGPT(_ tool: String, arguments: JSONValue) throws -> JSONValue {
        guard context != nil, Self.containerFailure == nil else { throw MoneyMCP.Invalid("端末に記録を保存できません。") }
        guard arguments["revision"]?.stringValue == ChatGPTBridge.revision(doc) else {
            throw MoneyMCP.Invalid("iPhoneのデータが変わりました。最新の情報を読み込んでから変更してください。")
        }
        let before = doc
        var result = JSONValue.null
        var validation: MoneyMCP.Invalid?
        let saved = change("ChatGPTで変更") { document, now, today in
            do {
                result = try MoneyMCP.edit(tool, args: arguments, doc: &document, now: now, today: today)
            } catch let problem as MoneyMCP.Invalid {
                validation = problem
                throw problem
            }
        }
        if let validation { throw validation }
        guard saved else { throw MoneyMCP.Invalid("MyMoneyの保存処理を完了できませんでした。") }
        if doc != before { done("ChatGPTからの変更を保存しました") }
        return .object(["result": result, "revision": .string(ChatGPTBridge.revision(doc))])
    }

    private func persist() {
        do {
            try saveDocument(doc)
            publish()
        } catch {
            context?.rollback()
            errorMessage = "端末に保存できませんでした。（\(error.localizedDescription)）"
        }
    }

    private func publish() {
        revision += 1
        Feedback.settings = doc.feedbackSettings
        Notifications.scheduleSoon(doc: doc)
        QuickActions.update(doc: doc)
        WidgetBridge.publish(doc: doc)
    }

    private func saveDocument(_ document: MoneyDocument) throws {
        guard let context else { return }
        let data = document.exportJSON().data
        if let stored = try context.fetch(FetchDescriptor<StoredDocument>(predicate: #Predicate { $0.key == "main" })).first {
            stored.json = data; stored.updatedAt = .now
        } else {
            context.insert(StoredDocument(json: data))
        }
        try context.save()
    }

    private func snapshot(_ d: MoneyDocument, reason: String) {
        guard let context else { return }
        context.insert(StoredSnapshot(reason: reason, json: d.exportJSON().data))
        if let all = try? context.fetch(FetchDescriptor<StoredSnapshot>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])), all.count > Self.snapshotLimit {
            for old in all.dropFirst(Self.snapshotLimit) { context.delete(old) }
        }
    }

    /// 直前の変更の前の状態（「元に戻す」用。アプリを閉じると消える）
    private var undoBase: MoneyDocument?

    /// 直前の変更を取り消す（その前の状態に戻す。今の状態は復元ポイントに残る）
    func undo() {
        guard let base = undoBase, let reason = undoReason else { return }
        commit("元に戻す（\(reason)）", silent: true) { $0 = base }
        undoBase = nil; undoReason = nil
        toast = "「\(reason)」を取り消しました"
        Feedback.play(.delete)
    }

    /// 変更のあとに「元に戻す」付きで知らせる
    func done(_ message: String) {
        toast = message
        undoToast = undoAt.map { Date().timeIntervalSince($0) < 3 } ?? false
    }
    var undoToast = false
    private var undoAt: Date?

    var snapshots: [StoredSnapshot] {
        (try? context?.fetch(FetchDescriptor<StoredSnapshot>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
    }

    func restore(_ s: StoredSnapshot) {
        do {
            let d = try MoneyDocument(data: s.json)
            commit("復元（\(s.reason)）") { $0 = d }
            toast = "\(s.createdAt.formatted(date: .abbreviated, time: .shortened))の状態に戻しました"
        } catch {
            errorMessage = "復元ポイントを読めませんでした。（\(error)）"
        }
    }

    // MARK: Web 版とのやり取り

    /// Web 版の「バックアップを書き出す」で作った .json を読み込む（今のデータは復元ポイントに残す）
    func importBackup(_ data: Data) throws -> (employers: Int, salary: Int, transactions: Int) {
        let d = try MoneyDocument(data: data)
        guard d["employers"] != nil || d["transactions"] != nil || d["salaryRecords"] != nil else {
            throw ImportError.notMoneyData
        }
        var clean = d.root; clean.removeValue(forKey: "backupMeta")
        commit("バックアップの読み込み") { $0 = MoneyDocument(root: clean) }
        return (doc.employers.count, doc.salaryRecords.count, doc.transactions.count)
    }

    func exportBackup() -> Data { doc.exportJSON().data }

    enum ImportError: LocalizedError {
        case notMoneyData
        var errorDescription: String? { "My Money のバックアップではないようです（勤務先・給与・支出が見つかりません）。" }
    }
}
