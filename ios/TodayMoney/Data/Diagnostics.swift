import Foundation
import TodayMoneyCore

/// 端末の中だけに残す動作の記録（監査 DEV06）。
/// 残すのは「何をして・成功したか・結果の種類」だけ。金額・お店・件名・銀行名・トークンは書かない。
/// その他 › データとバックアップ › 診断レポート から本人が書き出せる。
enum Diagnostics {
    enum Kind: String, Codable { case launch = "起動", save = "保存", backup = "バックアップ", gmail = "Gmail同期", gmailAuth = "Gmail認証", notify = "通知予約", acf = "ACF計算", lock = "ロック", crash = "異常終了", hang = "応答なし" }
    struct Entry: Codable { var at: Date; var kind: Kind; var ok: Bool; var detail: String }

    private static let limit = 300
    private static let queue = DispatchQueue(label: "MyMoney.Diagnostics")
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("diagnostics.json")
    }

    static func record(_ kind: Kind, ok: Bool, _ detail: String) {
        let e = Entry(at: Date(), kind: kind, ok: ok, detail: String(detail.prefix(120)))
        queue.async {
            var list = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? []
            list.append(e)
            if list.count > limit { list.removeFirst(list.count - limit) }
            try? JSONEncoder().encode(list).write(to: url, options: .atomic)
        }
    }

    static func entries() -> [Entry] {
        queue.sync { (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? [] }
    }

    static func clear() { queue.sync { try? FileManager.default.removeItem(at: url) } }

    /// 保存の失敗を、金額を含まない種類の名前にする
    static func kind(of e: LedgerError) -> String {
        switch e {
        case .readOnly: return "読み取り専用のため拒否"
        case .saveFailed: return "保存先への書き込み失敗"
        case .verifyFailed: return "読み戻し不一致"
        case .notMoneyData: return "My Money のデータではない"
        case .invalidJSON: return "JSON を読めない"
        }
    }

    /// 書き出す診断レポート（テキスト）
    static func report(mode: LedgerMode, build: String) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = ["My Money 診断レポート", "作成 \(f.string(from: Date()))", "版 \(build)",
                     "保存先 \(mode.isWritable ? "正常" : mode.problem ?? "")",
                     "※ 金額・お店・件名・銀行名・トークンは含みません", ""]
        for e in entries() { lines.append("\(f.string(from: e.at))  \(e.kind.rawValue)  \(e.ok ? "成功" : "失敗")  \(e.detail)") }
        return lines.joined(separator: "\n")
    }
}
