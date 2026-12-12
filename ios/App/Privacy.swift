import Foundation

/// On-device check that runs before anything is sent to the AI.
/// If personal information is found, Koe does not send it and asks the user first.
enum PII {
    /// The user's own details (name, address…), kept only in this app's local storage.
    static let ownInfoKey = "ownPersonalInfo"

    static var ownInfo: [String] {
        (UserDefaults.standard.string(forKey: ownInfoKey) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 2 }
    }

    private static let patterns: [(String, String)] = [
        ("パスワード", #"(パスワード|暗証番号|ピン番号|PIN|ログインID|パスコード)"#),
        ("メールアドレス", #"[A-Za-z0-9._%+-]+\s*(@|アットマーク)\s*[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#),
        ("電話番号", #"(\+81[-\s]?|0)\d{1,4}[-ー−\s]?\d{1,4}[-ー−\s]?\d{3,4}"#),
        ("郵便番号", #"〒?\s?\d{3}[-ー−]\d{4}"#),
        ("生年月日", #"((19|20)\d{2}|昭和|平成|令和)\s?\d{0,2}\s?年\s?\d{1,2}\s?月\s?\d{1,2}\s?日\s?(生まれ|生)?|生年月日|誕生日は"#),
        ("生年月日", #"(19|20)\d{2}[/.-]\d{1,2}[/.-]\d{1,2}"#),
        ("住所", #"(北海道|東京都|大阪府|京都府|.{2,3}県).{1,8}?(市|区|町|村).{0,12}?(\d+|[一二三四五六七八九十]+)\s?(丁目|番地?|号|[-ー−]\d+)"#),
        ("住所", #"(?<!\d)\d{1,3}[-ー−]\d{1,4}[-ー−]\d{1,4}(?!\d)"#),
        ("マイナンバー", #"マイナンバー|個人番号"#),
        ("口座番号", #"口座番号|支店番号"#),
    ]

    /// Returns labels of what was found, e.g. ["電話番号", "住所"].
    static func detect(_ text: String) -> [String] {
        var hits: [String] = []
        for (label, regex) in patterns where !hits.contains(label) {
            if text.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil { hits.append(label) }
        }
        if !hits.contains("カード番号"), hasCardNumber(text) { hits.append("カード番号") }
        let compact = text.replacingOccurrences(of: " ", with: "")
        if ownInfo.contains(where: { compact.contains($0.replacingOccurrences(of: " ", with: "")) }) {
            hits.insert("あなたの個人情報", at: 0)
        }
        return hits
    }

    /// 13–19 digit runs that pass the Luhn check.
    private static func hasCardNumber(_ text: String) -> Bool {
        let digitsOnly = text.replacingOccurrences(of: #"[\s-]"#, with: "", options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"\d{13,19}"#) else { return false }
        let ns = digitsOnly as NSString
        for m in re.matches(in: digitsOnly, range: NSRange(location: 0, length: ns.length)) {
            let digits = ns.substring(with: m.range).compactMap { $0.wholeNumberValue }
            var sum = 0
            for (i, d) in digits.reversed().enumerated() {
                let v = i % 2 == 1 ? d * 2 : d
                sum += v > 9 ? v - 9 : v
            }
            if sum % 10 == 0 { return true }
        }
        return false
    }
}
