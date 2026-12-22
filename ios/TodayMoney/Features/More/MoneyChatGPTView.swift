import SwiftUI
import TodayMoneyCore

struct MoneyChatGPTView: View {
    @Environment(AppModel.self) private var model
    @State private var link = MoneyChatGPTConnection.shared
    @State private var proposal: MoneyChatGPTProposal?
    @AppStorage("shareExtendedRecords") private var extended = false
    @State private var disconnect = false

    var body: some View {
        List {
            Section {
                LabeledContent("接続", value: link.connected ? "接続済み" : "未接続")
                if let date = link.lastSyncedAt {
                    LabeledContent("最終同期", value: date.formatted(date: .numeric, time: .shortened))
                }
                if link.busy { ProgressView("処理中") }
                if let message = link.message { Text(message).foregroundStyle(.red) }
            } footer: {
                Text("通常は直近90日の支出、当月の収支合計、カテゴリと支払い方法を連携します。拡張すると全期間の家計記録、残高、メモ、予算、取込明細、ATFのカード利用試算、ACFの資金見通しと設定を共有します。メール本文は含みません。")
            }
            if link.connected {
                Toggle("全期間の家計記録を共有", isOn: $extended)
                    .onChange(of: extended) { Task { await link.syncIfConnected(model) } }
                Section("ChatGPT") {
                    Button("今すぐ同期") { Task { await link.syncIfConnected(model) } }
                    Button("接続コードを発行") { Task { await link.issuePairCode() } }
                    if let code = link.pairCode {
                        Text(code).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        Text("Business版のChatGPTでMyMoneyを接続する画面に入力してください。コードは10分・1回限りです。").font(.footnote)
                        Button("コードを隠す") { link.hidePairCode() }
                    }
                }
                Section("確認待ちの変更") {
                    if link.proposals.isEmpty { Text("確認待ちはありません").foregroundStyle(.secondary) }
                    ForEach(link.proposals) { item in
                        Button { proposal = item } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.change.merchant)
                                if item.change.action != "field" { Text("\(item.change.previewOnly ? "書き込みテスト" : item.change.action == "delete" ? "削除" : item.change.action == "edit" ? "編集" : "追加")  \(item.change.date)  \(item.change.amount)円")
                                    .font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                Button("接続を解除", role: .destructive) { disconnect = true }
            } else {
                Section("iPhoneの登録") {
                    Button("登録確認コードを表示") { link.prepare() }
                    if let identifier = link.deviceFingerprint {
                        Text(identifier).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        Text("接続先でこのiPhoneが承認されたら、下のボタンを押してください。").font(.footnote)
                        Button("承認済みのiPhoneを接続") { Task { await link.connect(model) } }
                    }
                }
            }
        }
        .navigationTitle("ChatGPT連携")
        .confirmationDialog("接続を解除しますか？", isPresented: $disconnect, titleVisibility: .visible) {
            Button("接続を解除", role: .destructive) { Task { await link.disconnect() } }
        } message: {
            Text("ChatGPTからのアクセスとクラウドの同期データを削除します。iPhoneの家計データは残ります。")
        }
        .sheet(item: $proposal) { item in
            NavigationStack {
                let c = item.change
                List {
                    if c.action == "field" {
                        Section("記録の編集") {
                            Text(c.merchant)
                            Text(c.id ?? "")
                            Text("変更前  " + (c.before ?? ""))
                            Text("変更後  " + (c.after ?? ""))
                            if c.field == "balance" { Text("家計簿内の残高を照合し、これまでの取引を反映済みにします。").foregroundStyle(.orange) }
                        }
                    } else {
                    if let old = model.doc.transactions.first(where: { $0.id == c.id }) {
                        Section("変更前") {
                            LabeledContent("内容", value: old.merchant)
                            LabeledContent("金額", value: "\(old.amount.formatted())円")
                            LabeledContent("日付", value: old.date)
                            LabeledContent("カテゴリ", value: old.category)
                            LabeledContent("支払い方法", value: paymentLabel(old.paymentMethod, old.paymentId))
                            if !old.memo.isEmpty { LabeledContent("メモ", value: old.memo) }
                        }
                    }
                    if c.action == "delete" {
                        Text("上記の支出を削除し、家計簿の残高への反映を取り消します。").foregroundStyle(.red)
                    } else {
                    Section(c.action == "edit" ? "変更後" : "追加する支出") {
                        LabeledContent("内容", value: c.merchant)
                        LabeledContent("金額", value: "\(c.amount)円")
                        LabeledContent("日付", value: c.date)
                        LabeledContent("カテゴリ", value: c.category)
                        LabeledContent("支払い方法", value: paymentLabel(c.paymentMethod, c.paymentId))
                        if !c.memo.isEmpty { LabeledContent("メモ", value: c.memo) }
                    }
                    }
                    }
                    Section {
                        Button(c.previewOnly ? "保存せずに検証" : c.action == "delete" ? "承認して支出を削除" : "承認して家計簿に保存", role: c.action == "delete" ? .destructive : nil) { resolve(item, approve: true) }
                        Button("承認しない", role: .destructive) { resolve(item, approve: false) }
                    } footer: {
                        Text(c.previewOnly ? "このテストで家計データは変わりません。" : "内容を確認してから承認してください。入力内容に応じて家計簿内の口座残高にも反映されます。")
                    }
                    .disabled(link.busy)
                }
                .navigationTitle("変更の確認")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { proposal = nil } } }
            }
        }
    }

    private func paymentLabel(_ method: String, _ id: String) -> String {
        PaymentChoice.all(model.doc).first { $0.method == method && $0.id == id }?.label ?? "利用できない支払い方法"
    }

    private func resolve(_ item: MoneyChatGPTProposal, approve: Bool) {
        proposal = nil
        Task { await link.resolve(item, approve: approve, model: model) }
    }
}
