import SwiftUI
import TodayMoneyCore

struct ChatGPTSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var token = ""
    @State private var code = ""
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var confirmingRevoke = false

    var body: some View {
        let bridge = model.chatGPT
        Form {
            Section("端末") {
                if bridge.configured {
                    Toggle("この起動中に連携を許可", isOn: Binding(get: { bridge.enabled }, set: { bridge.setEnabled($0) }))
                    LabeledContent("中継サーバー", value: bridge.connected ? "接続中" : bridge.enabled ? "接続待ち" : "停止中")
                } else {
                    SecureField("中継サーバーの端末キー", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("端末キーを登録") {
                        do {
                            try bridge.configure(token)
                            token = ""
                        } catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(token.isEmpty)
                }
            }
            Section {
                LabeledContent("MCPサーバー") {
                    ShareLink(item: ChatGPTBridge.mcpURL) {
                        Text(ChatGPTBridge.mcpURL.absoluteString)
                            .font(.footnote)
                            .lineLimit(3)
                    }
                }
                Button("接続コードを発行") { run { code = try await bridge.pair() } }
                    .disabled(!bridge.configured || busy)
                if !code.isEmpty {
                    Text(code).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Text("発行から10分以内に、ChatGPTのOAuth画面に入力してください。")
                        .font(.footnote)
                }
            } header: {
                Text("ChatGPT Businessとの接続")
            } footer: {
                Text("連携を許可し、MyMoneyを前面で開いている間は、ChatGPTが家計データを閲覧・編集できます。画面をロックするかアプリを閉じると接続を停止します。")
            }
            if bridge.configured {
                Section {
                    Button("ChatGPTとの接続を解除", role: .destructive) { confirmingRevoke = true }
                        .disabled(busy)
                }
            }
        }
        .navigationTitle("ChatGPT連携")
        .alert("ChatGPT連携", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog("ChatGPTのアクセスを解除しますか？", isPresented: $confirmingRevoke, titleVisibility: .visible) {
            Button("解除", role: .destructive) { run { try await bridge.revoke(); code = "" } }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await operation() } catch { errorMessage = error.localizedDescription }
        }
    }
}
