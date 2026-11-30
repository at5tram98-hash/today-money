import Foundation

/// 新規入力の電卓（監査 B06：÷0・末尾の演算子・桁あふれを黙って金額にしない）
public enum CalcError: Error, Equatable, Sendable {
    case divideByZero, trailingOperator, tooLarge, negative
    public var message: String {
        switch self {
        case .divideByZero: return "0 で割ることはできません"
        case .trailingOperator: return "式が途中です（最後が演算子）"
        case .tooLarge: return "金額が大きすぎます（1兆円未満）"
        case .negative: return "結果がマイナスです"
        }
    }
}

public enum Calculator {
    static let ops: Set<Character> = ["+", "-", "×", "÷"]
    /// 1円未満は四捨五入（確認画面にも出す決まり）
    public static let roundingRule = "1円未満は四捨五入"

    /// 式を計算する。かけ算・割り算を先に計算する
    public static func evaluate(_ s: String) -> Result<Double, CalcError> {
        guard !s.isEmpty else { return .success(0) }
        if let l = s.last, ops.contains(l) { return .failure(.trailingOperator) }
        var nums: [Double] = [], opList: [Character] = [], cur = ""
        for ch in s {
            if ops.contains(ch) { nums.append(Double(cur) ?? 0); opList.append(ch); cur = "" } else { cur.append(ch) }
        }
        nums.append(Double(cur) ?? 0)
        var terms: [Double] = [nums[0]], addOps: [Character] = []
        for (i, op) in opList.enumerated() {
            let n = nums[i + 1]
            switch op {
            case "×": terms[terms.count - 1] *= n
            case "÷":
                if n == 0 { return .failure(.divideByZero) }
                terms[terms.count - 1] /= n
            default: terms.append(n); addOps.append(op)
            }
        }
        var total = terms[0]
        for (i, op) in addOps.enumerated() { total = op == "+" ? total + terms[i + 1] : total - terms[i + 1] }
        guard total.isFinite, abs(total) < 1_000_000_000_000 else { return .failure(.tooLarge) }
        if total < 0 { return .failure(.negative) }
        return .success(total.rounded())
    }
}
