import Foundation
import MetricKit
import Observation

/// 起動の見張り（My Money 3.0 動作の安定化）
/// 起動してから10秒もたずに落ちることが3回続いたら、次は「安全モード」で開く。
/// 安全モードでは、起動時の自動処理（予定の反映・お知らせの生成・ChatGPT 連携の取得）を止めて、
/// 記録を見る・書き出す・復元することだけは確実にできるようにする。
@MainActor @Observable
final class LaunchGuard {
    static let shared = LaunchGuard()
    private let key = "launchAttemptsWithoutStable"
    private(set) var safeMode = false
    private(set) var crashedLaunches = 0
    private var stableTask: Task<Void, Never>?

    /// アプリの最初（AppModel を作る前）に1回だけ呼ぶ
    func begin() {
        let d = UserDefaults.standard
        let attempts = d.integer(forKey: key) + 1
        d.set(attempts, forKey: key)
        crashedLaunches = attempts - 1
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-safeMode") { safeMode = true; return }
        #endif
        safeMode = attempts >= 4
        if crashedLaunches > 0 {
            Diagnostics.record(.launch, ok: !safeMode, safeMode ? "直前に\(crashedLaunches)回続けて起動直後に終了したため安全モード" : "前回は起動直後に終了（\(crashedLaunches)回目）")
        }
    }

    /// 画面が出て操作できる状態が10秒続いたら「安定」とみなし、数え直す
    func appeared() {
        stableTask?.cancel()
        stableTask = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self.markStable()
        }
    }

    /// 落ちずにバックグラウンドへ移れた時も「安定」（すぐ閉じる使い方で安全モードにならないように）
    func markStable() { UserDefaults.standard.set(0, forKey: key) }

    /// 安全モードを抜ける（利用者が選んだ時）
    func leaveSafeMode() {
        safeMode = false
        UserDefaults.standard.set(0, forKey: key)
        Diagnostics.record(.launch, ok: true, "安全モードを終了")
    }
}

/// iOS が集めた「異常終了・応答なし」の記録を、診断ログに残す（端末の中だけ。中身は種類と回数だけ）
final class CrashWatcher: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashWatcher()
    /// 起動の邪魔をしないよう、画面が出て少したってから登録する（シミュレータでは MetricKit が届かないので登録しない）
    func start() {
        #if !targetEnvironment(simulator)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MXMetricManager.shared.add(self) }
        #endif
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            if let crashes = p.crashDiagnostics, !crashes.isEmpty {
                let kinds = crashes.prefix(3).map { c -> String in
                    var s = c.exceptionType.map { "例外\($0)" } ?? "終了"
                    if let sig = c.signal { s += "・シグナル\(sig)" }
                    return s
                }
                Diagnostics.record(.crash, ok: false, "\(crashes.count)件（\(kinds.joined(separator: "、"))）")
            }
            if let hangs = p.hangDiagnostics, !hangs.isEmpty {
                let longest = hangs.map { $0.hangDuration.converted(to: .seconds).value }.max() ?? 0
                Diagnostics.record(.hang, ok: false, "\(hangs.count)件（最長 \(String(format: "%.1f", longest)) 秒）")
            }
        }
    }
}
