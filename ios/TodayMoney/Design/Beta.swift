import SwiftUI

/// 実験的な機能（監査 DEV07）。見た目・操作の変更だけを切り替える。データの扱い（保存の確認など）はここで切り替えない。
/// OFF にすると、その部分だけ前の画面に戻る。入力中のデータや帳簿は変わらない。
enum Beta: String, CaseIterable, Identifiable {
    case entryPicker = "beta.entryPicker"
    case homeOrder = "beta.homeOrder"
    case acfBack = "beta.acfBack"
    case bottomToast = "beta.bottomToast"
    case motionPolicy = "beta.motionPolicy"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .entryPicker: return "新規入力の種類を「支出」＋メニューで選ぶ"
        case .homeOrder: return "ホームを「支出→支払い→残高」の順にし、たためる見出しにする"
        case .acfBack: return "ACFセンターに「戻る」ボタンを出す"
        case .bottomToast: return "操作の結果を画面の下に出し、「元に戻す」を6秒残す"
        case .motionPolicy: return "「視差効果を減らす」の時、動きを短いフェードにする"
        }
    }
    var audit: String {
        switch self { case .entryPicker: return "UI02"; case .homeOrder: return "UI04"; case .acfBack: return "UI06"; case .bottomToast: return "UI08"; case .motionPolicy: return "UI11" }
    }
    /// 既定は ON（新しい画面）
    var isOn: Bool { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? true }
}

struct BetaSettingsView: View {
    @AppStorage(Beta.entryPicker.rawValue) private var entry = true
    @AppStorage(Beta.homeOrder.rawValue) private var home = true
    @AppStorage(Beta.acfBack.rawValue) private var acf = true
    @AppStorage(Beta.bottomToast.rawValue) private var toast = true
    @AppStorage(Beta.motionPolicy.rawValue) private var motion = true
    var body: some View {
        Form {
            Section {
                Toggle(Beta.entryPicker.title, isOn: $entry)
                Toggle(Beta.homeOrder.title, isOn: $home)
                Toggle(Beta.acfBack.title, isOn: $acf)
                Toggle(Beta.bottomToast.title, isOn: $toast)
                Toggle(Beta.motionPolicy.title, isOn: $motion)
            } footer: {
                Text("見た目と操作だけを切り替えます。OFF にすると前の画面に戻ります。記録・残高・設定の値は変わりません。保存の確認・ロック・金額の入力チェックなど、お金の扱いを守る仕組みは切り替えられません。")
            }
        }
        .navigationTitle("実験的な機能")
    }
}
