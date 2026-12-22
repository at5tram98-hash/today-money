import SwiftUI
import LocalAuthentication
import TodayMoneyCore

/// 下のタブ：ホーム・支払い・その他（Web 版と同じ）と、右下の「＋」（新規入力）
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("lockEnabled") private var lockEnabled = false
    @AppStorage("privacyBlur") private var privacyBlur = true
    @AppStorage("startTab") private var startTab = "home"
    @State private var launched = false
    @AppStorage("relock") private var relock = Relock.immediate.rawValue
    @State private var locked = false
    @AppStorage(Beta.bottomToast.rawValue) private var bottomToast = true
    @AppStorage(Beta.motionPolicy.rawValue) private var motionBeta = true
    @State private var lockProblem: String?
    @State private var backgroundAt: Date?

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.tab) {
            HomeScreen().tabItem { Label("ホーム", systemImage: "house.fill") }.tag(AppModel.Tab.home)
            PaymentsScreen().tabItem { Label("支払い", systemImage: "creditcard.fill") }.tag(AppModel.Tab.payments)
            MoreScreen().tabItem { Label("その他", systemImage: "square.grid.2x2.fill") }.tag(AppModel.Tab.more)
        }
        // ACFセンター：ふだんのタブの上に重ねる（下から上がってきて、下タブは左の丸いボタンにしまわれる）
        .overlay {
            if model.acfCenter != nil {
                AcfCenterView()
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                            removal: .move(edge: .bottom).combined(with: .opacity)))
                    .zIndex(1)
            }
        }
        .animation(.spring(response: 0.48, dampingFraction: 0.88), value: model.acfCenter == nil)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !model.ledgerMode.isWritable { LedgerProblemBanner() }
                if LaunchGuard.shared.safeMode { SafeModeBanner() }
            }
        }
        .sheet(item: $model.entryMode) { mode in EntrySheet(mode: mode).presentationDetents([.large]) }
        // エラーは別の窓に出す（シートを開いたまま出せる。保存に失敗しても入力中のシートが閉じない。監査 B04）
        .onChange(of: model.errorMessage) { _, m in
            guard let m else { return }
            ErrorPresenter.show(m) { model.errorMessage = nil }
        }
        // 操作の結果は画面の下（タブの上）に出す。「元に戻す」は6秒残す。VoiceOver の時は自分で閉じるまで残す（監査 UI08）
        .overlay(alignment: bottomToast ? .bottom : .top) {
            if let t = model.toast {
                HStack(spacing: 10) {
                    Image(systemName: model.undoToast ? "checkmark.circle.fill" : "info.circle.fill")
                        .font(.title3).foregroundStyle(model.undoToast ? Color.green : Color.accentColor)
                        .symbolEffect(.bounce, value: t)
                    Text(t).font(.subheadline.weight(.semibold)).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                    if model.undoToast, model.undoReason != nil {
                        Button("元に戻す") { model.undoToast = false; model.undo() }
                            .font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor)
                            .frame(minHeight: 44)
                    }
                    Button { withAnimation { model.toast = nil; model.undoToast = false } } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary).frame(width: 32, height: 44) }
                        .accessibilityLabel("閉じる")
                }
                .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 4)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                .padding(.horizontal, 16).padding(bottomToast ? .bottom : .top, bottomToast ? 96 : 8)
                .transition(.move(edge: bottomToast ? .bottom : .top).combined(with: .opacity))
                .task(id: t) {
                    if UIAccessibility.isVoiceOverRunning { return }
                    try? await Task.sleep(for: .seconds(model.undoToast ? (bottomToast ? 6.5 : 4.5) : (bottomToast ? 3 : 2.4)))
                    withAnimation { model.toast = nil; model.undoToast = false }
                }
            }
        }
        .overlay {
            if locked || (privacyBlur && phase != .active) {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    if locked {
                        VStack(spacing: 16) {
                            Image(systemName: "lock.fill").font(.largeTitle)
                            Text("My Money はロックされています").font(.headline)
                            if let lockProblem {
                                Text(lockProblem).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 32)
                            }
                            Button("もう一度試す") { unlock() }.buttonStyle(.borderedProminent)
                            if lockProblem?.contains("パスコードが設定されていない") == true {
                                Button("設定アプリを開く") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                            }
                        }
                    }
                }
            }
        }
        .animation(model.doc.feedbackSettings.motion ? .snappy : nil, value: model.toast)
        // 操作フィードバックで「アニメーション」を切った時は、画面内の動きを止める
        .modifier(MotionPolicy(appMotion: model.doc.feedbackSettings.motion, followOS: motionBeta))
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .task(id: phase == .active && !locked) {
            guard phase == .active, !locked, !LaunchGuard.shared.safeMode else { return }
            while !Task.isCancelled {
                let link = MoneyChatGPTConnection.shared
                await link.refreshIfNeeded(model)
                try? await Task.sleep(for: .seconds(link.message == nil ? 4 : 15))
            }
        }
        .task(id: phase == .active && !locked ? model.revision : nil) {
            guard phase == .active, !locked, !LaunchGuard.shared.safeMode else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await MoneyChatGPTConnection.shared.refreshIfNeeded(model, changesOnly: true)
        }
        .onOpenURL { model.open($0) }
        .onAppear {
            #if DEBUG
            // 画面確認用：-loadDocument <パス> で、そのバックアップに置き換える（復元ポイントに残る）
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-loadDocument"), i + 1 < args.count, let data = FileManager.default.contents(atPath: args[i + 1]) {
                _ = try? model.importBackup(data)
            }
            if ProcessInfo.processInfo.arguments.contains("-runIntents") {
                Task { @MainActor in
                    func log(_ s: String) { FileHandle.standardError.write(Data("[intent] \(s)\n".utf8)) }
                    do {
                        var r = RecordExpenseIntent(); r.amount = 350; r.category = CategoryEntity(id: "食費"); r.merchant = "テスト"
                        let a = try await r.perform(); log("record ok \(a)")
                        let b = try await TodayBudgetIntent().perform(); log("today ok \(b)")
                        let c = try await NextPaymentsIntent().perform(); log("next ok \(c)")
                        log("left \(model.doc.widgetSnapshot().remaining(model.today).map { String($0) } ?? "nil")")
                        model.undo(); log("undone; spent \(model.doc.spent(on: model.today))")
                    } catch { log("error \(error)") }
                }
            }
            #endif
            if ProcessInfo.processInfo.arguments.contains("-launchTiming") { FileHandle.standardError.write(Data("[launch] appeared \(Date().timeIntervalSince1970)\n".utf8)) }
            // 一般 › 起動時に開く画面（リンクから開いた時は、そちらを優先）
            if !launched { launched = true; if startTab == "payments" && model.tab == .home && model.route == nil { model.tab = .payments } }
            model.runScheduled()
            QuickActions.update(doc: model.doc)
            WidgetBridge.publish(doc: model.doc)
            if let q = QuickActions.pending { QuickActions.pending = nil; QuickActions.perform(q) }
            #if DEBUG
            Self.seedStatementForTesting(model)
            #endif
            if lockEnabled { locked = true; unlock() }
            LaunchGuard.shared.appeared()
        }
        .onChange(of: phase) { _, p in
            if p == .active { model.runScheduled(); Task { await Notifications.reschedule(doc: model.doc) } }
            // 再ロック：バックグラウンドにいた時間が設定以上ならロック（Web 版 security.relock）
            if p == .background && backgroundAt == nil { backgroundAt = Date() }
            if p == .background { LaunchGuard.shared.markStable() }
            if p == .active {
                if lockEnabled, let at = backgroundAt, let limit = (Relock(rawValue: relock) ?? .immediate).seconds, Date().timeIntervalSince(at) >= limit { locked = true }
                backgroundAt = nil
                if locked { unlock() }
            }
        }
    }

    /// Face ID / Touch ID / パスコードで解除（Web 版のパスコードの代わり）
    /// 端末の認証で解除する。認証が使えない・取り消した・失敗した時は閉じたまま（監査 B07）
    private func unlock() {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            lockProblem = Self.lockMessage(err)
            Diagnostics.record(.lock, ok: false, "認証を使えない")
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "家計のデータを表示します") { ok, e in
            Task { @MainActor in
                if ok { locked = false; lockProblem = nil; Diagnostics.record(.lock, ok: true, "解除") }
                else { lockProblem = Self.lockMessage(e as NSError?); Diagnostics.record(.lock, ok: false, "解除できなかった") }
            }
        }
    }
    static func lockMessage(_ e: NSError?) -> String {
        switch LAError.Code(rawValue: e?.code ?? 0) {
        case .passcodeNotSet: return "この iPhone にパスコードが設定されていないため、確認できません。設定アプリでパスコードを設定してください。"
        case .biometryLockout: return "Face ID が一時的に使えません。端末のパスコードで解除してください。"
        case .userCancel, .appCancel, .systemCancel: return "確認を取り消しました。もう一度お試しください。"
        case .authenticationFailed: return "確認できませんでした。もう一度お試しください。"
        default: return "確認できませんでした。（\(e?.localizedDescription ?? "不明")）"
        }
    }
}

#Preview {
    RootView().environment(AppModel.preview())
}

/// 右下の「＋」（新規入力）。タブの最初の画面だけに出す（先へ進んだ画面では隠れる）
struct EntryButton: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            Button { model.entryMode = .expense } label: {
                Image(systemName: "plus").font(.title2.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 58, height: 58)
                    .background(Color.accentColor.gradient, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            }
            .accessibilityLabel("支出を入力")
            .accessibilityHint("長押しで、臨時収入・残高・給与・カード請求を選べます")
            .padding(.trailing, 20).padding(.bottom, 16)
            .contextMenu {
                Section("新しく記録する") {
                    ForEach(EntryMode.allCases) { m in Button { model.entryMode = m } label: { Label(m.label, systemImage: m.symbol) } }
                }
            }
        }
    }
}
extension View { func entryButton() -> some View { modifier(EntryButton()) } }

#if DEBUG
extension RootView {
    /// シミュレーターでの確認用（起動引数 -seedStatement <CSVのパス>）：カード明細を1件取り込む。Release には入らない
    static func seedStatementForTesting(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-seedStatement"), i + 1 < args.count,
              let text = try? String(contentsOfFile: args[i + 1], encoding: .utf8) else { return }
        let hash = "debug-\(text.hashValue)"
        guard !model.doc.cardStatementImports.contains(where: { $0.fileName == "debug.csv" }) else { return }
        model.change("確認用のカード明細") { d, _, today in
            let p = try d.parsePayPayStatementCsv(text, today: today)
            let card = d.providerCard(p.provider)?.id ?? d.cards.first?.id ?? ""
            try d.addStatementImport(p, cardId: card, fileName: "debug.csv", fileHash: hash)
        }
    }
}
#endif


/// 安全モードで開いた時の帯（My Money 3.0）
struct SafeModeBanner: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "shield.lefthalf.filled").font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text("安全モードで開きました").font(.subheadline.weight(.bold))
                Text("起動直後の終了が続いたため、自動の反映と連携を止めています。記録はそのまま残っています。")
                    .font(.caption).opacity(0.9).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("ふだんどおりに戻す") {
                        withAnimation(.snappy) { LaunchGuard.shared.leaveSafeMode() }
                        model.runScheduled()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.white.opacity(0.22), in: Capsule())
                    Button("バックアップ") { model.tab = .more }
                        .font(.caption.weight(.semibold))
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [.indigo, .purple], startPoint: .leading, endPoint: .trailing))
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// 保存先に問題がある時に、ずっと出しておく帯（監査 B02）
struct LedgerProblemBanner: View {
    @Environment(AppModel.self) private var model
    @State private var confirm = false
    var body: some View {
        let temporary: Bool = { if case .temporary = model.ledgerMode { return true }; return false }()
        VStack(alignment: .leading, spacing: 6) {
            Label(temporary ? "一時編集中：変更は保存されません" : "読み取り専用：変更は保存できません", systemImage: "externaldrive.badge.exclamationmark")
                .font(.subheadline.weight(.bold))
            Text(model.ledgerMode.problem ?? "").font(.caption).lineLimit(3)
            HStack {
                if !temporary { Button("保存しない一時編集にする") { confirm = true }.font(.caption.weight(.semibold)) }
                Spacer()
                Text("アプリを終了して開き直すと、もう一度読み込みます").font(.caption2).opacity(0.8)
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(temporary ? Color.orange : Color.red)
        .alert("保存しない一時編集にしますか？", isPresented: $confirm) {
            Button("一時編集にする", role: .destructive) { model.allowTemporaryEditing() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("端末に保存してある記録には触れません。この画面での変更は、アプリを閉じると消えます。") }
        .accessibilityElement(children: .combine)
    }
}


/// エラーを、画面の一番上の別の窓に出す（SwiftUI のシートの重なりと関係なく出る）
@MainActor
enum ErrorPresenter {
    private static var window: UIWindow?
    static func show(_ message: String, onClose: @escaping () -> Void) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { onClose(); return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        w.rootViewController = root
        w.makeKeyAndVisible()
        window = w
        let a = UIAlertController(title: "お知らせ", message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .cancel) { _ in
            window?.isHidden = true
            window = nil
            onClose()
        })
        root.present(a, animated: true)
    }
}
