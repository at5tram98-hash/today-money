import Foundation
import UserNotifications

/// このアプリの署名の期限（無料の Apple ID の署名は7日で切れる。My Money 3.0）
/// アプリに同梱された embedded.mobileprovision から読む。App Store 版やシミュレータでは nil
enum Signing {
    static let expiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    /// 残り時間（時間単位）
    static func hoursLeft(now: Date = Date()) -> Int? {
        expiry.map { Int($0.timeIntervalSince(now) / 3600) }
    }

    static let idPrefix = "signing:"

    /// 期限の 3日前・1日前・6時間前に知らせる。Mac が自動で入れ直すと期限が延びるので、そのつど予約し直す
    static func schedule(center: UNUserNotificationCenter, now: Date = Date()) async {
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(idPrefix) }
        guard let expiry else { center.removePendingNotificationRequests(withIdentifiers: pending); return }
        let key = Int(expiry.timeIntervalSince1970)
        let plan: [(String, TimeInterval, String, String)] = [
            ("\(idPrefix)\(key):72", 72 * 3600, "署名の更新を待っています",
             "Mac の近くで iPhone のロックを外しておくと、自動で入れ直します（あと3日）"),
            ("\(idPrefix)\(key):24", 24 * 3600, "あと1日で My Money が開けなくなります",
             "Mac と同じ Wi‑Fi で iPhone のロックを外してください。自動で署名を更新します"),
            ("\(idPrefix)\(key):6", 6 * 3600, "署名の期限まであと6時間",
             "いま Mac の近くで iPhone のロックを外すと、そのまま使い続けられます"),
        ]
        let wanted = plan.filter { expiry.addingTimeInterval(-$0.1) > now }
        let stale = pending.filter { id in !wanted.contains { $0.0 == id } }
        if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }
        for (id, before, title, body) in wanted where !pending.contains(id) {
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body; c.sound = .default
            c.threadIdentifier = "signing"
            let at = expiry.addingTimeInterval(-before).timeIntervalSince(now)
            try? await center.add(UNNotificationRequest(identifier: id, content: c,
                                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(60, at), repeats: false)))
        }
    }
}
