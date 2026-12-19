import Foundation
import TodayMoneyCore
import UserNotifications

/// ローカル通知の予約（Core の notificationPlan を、端末の通知として予約し直す）
@MainActor
enum Notifications {
    private static var pendingTask: Task<Void, Never>?

    /// データが変わった時に呼ぶ。続けて変わった時は最後の1回だけ予約し直す
    static func scheduleSoon(doc: MoneyDocument) {
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await reschedule(doc: doc)
        }
    }

    /// 予約し直しの世代（続けて呼ばれた時、古い方の途中結果で上書きしない。監査 B11）
    private static var generation = 0

    /// 最後の予約の結果（通知設定の画面に出す）
    struct Result: Codable { var at: Date; var planned: Int; var scheduled: Int; var failed: Int; var authorized: Bool }
    static var lastResult: Result? {
        get { UserDefaults.standard.data(forKey: "notifyLastResult").flatMap { try? JSONDecoder().decode(Result.self, from: $0) } }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "notifyLastResult") }
    }

    /// 差分だけ予約し直す：計画にない予約だけ消し、増えた・変わったものだけ足す。最後に件数と ID を照合する
    static func reschedule(doc: MoneyDocument, now: Date = Date()) async {
        generation += 1
        let gen = generation
        let center = UNUserNotificationCenter.current()
        let st = await center.notificationSettings().authorizationStatus
        guard st == .authorized || st == .provisional || st == .ephemeral else {
            lastResult = Result(at: now, planned: 0, scheduled: 0, failed: 0, authorized: false)
            return
        }
        let d = UserDefaults.standard
        let today = Dates.ymd(now)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm"
        let plan = doc.notificationPlan(today: today, nowTime: f.string(from: now),
                                        payments: d.object(forKey: "notifyPayments") as? Bool ?? true,
                                        salary: d.object(forKey: "notifySalary") as? Bool ?? true, now: now)
        func comps(_ n: PlannedNotice) -> DateComponents {
            let dp = Dates.parts(n.date), tp = n.time.split(separator: ":").compactMap { Int($0) }
            return DateComponents(year: dp.y, month: dp.m, day: dp.d, hour: tp.first ?? 9, minute: tp.count > 1 ? tp[1] : 0)
        }
        let pending = await center.pendingNotificationRequests()
        guard gen == generation else { return }
        let wanted = Dictionary(plan.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // 計画にない予約だけ消す（同じものは残す）
        let same: Set<String> = Set(pending.compactMap { r in
            guard let n = wanted[r.identifier], r.content.title == n.title, r.content.body == n.body,
                  (r.trigger as? UNCalendarNotificationTrigger)?.dateComponents == comps(n) else { return nil }
            return r.identifier
        })
        let stale = pending.map(\.identifier).filter { !same.contains($0) && !$0.hasPrefix(Signing.idPrefix) }
        if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }
        var failed = 0
        for n in plan where !same.contains(n.id) {
            guard gen == generation else { return }
            let c = UNMutableNotificationContent()
            c.title = n.title; c.body = n.body; c.sound = .default
            c.userInfo = ["target": n.target]
            c.threadIdentifier = String(n.id.prefix { $0 != ":" })
            do { try await center.add(UNNotificationRequest(identifier: n.id, content: c, trigger: UNCalendarNotificationTrigger(dateMatching: comps(n), repeats: false))) }
            catch { failed += 1 }
        }
        guard gen == generation else { return }
        await Signing.schedule(center: center, now: now)
        // 照合：予約された ID が計画と同じか
        let after = Set(await center.pendingNotificationRequests().map(\.identifier).filter { !$0.hasPrefix(Signing.idPrefix) })
        let missing = Set(plan.map(\.id)).subtracting(after).count
        lastResult = Result(at: now, planned: plan.count, scheduled: plan.count - missing, failed: max(failed, missing), authorized: true)
        Diagnostics.record(.notify, ok: missing == 0 && failed == 0, "計画\(plan.count)・予約\(plan.count - missing)・失敗\(max(failed, missing))")
    }
}

/// 通知を押した時に、その画面を開く。アプリを開いている間も通知を出す
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    @MainActor weak var model: AppModel?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let target = response.notification.request.content.userInfo["target"] as? String ?? "home"
        await MainActor.run {
            if let url = URL(string: "mymoney://\(target)") { model?.open(url) }
        }
    }
}
