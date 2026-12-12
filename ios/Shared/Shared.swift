import Foundation
import Security

/// App and keyboard share settings and the live dictation state through an App Group.
enum AppGroup {
    static let base = "group.com.koevoice.app"

    /// Sideloading tools sometimes rename the group to "<base>.<TEAMID>", so try both.
    static let identifier: String = {
        var candidates = [base]
        if let team = teamID() { candidates.append("\(base).\(team)") }
        for id in candidates where FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil {
            return id
        }
        return base
    }()

    static var defaults: UserDefaults { UserDefaults(suiteName: identifier) ?? .standard }

    /// Reads the signing team prefix from a throwaway keychain item's access group.
    private static func teamID() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "koe.teamid.probe",
            kSecAttrService as String: "koe",
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data("x".utf8)
            status = SecItemAdd(add as CFDictionary, &result)
        }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let prefix = group.split(separator: ".").first else { return nil }
        return String(prefix)
    }
}

enum Mode: String, CaseIterable, Identifiable {
    case clean, summary, bullets, email, chat, write, english
    var id: String { rawValue }

    var label: String {
        switch self {
        case .clean: return "整文"
        case .summary: return "要約"
        case .bullets: return "箇条書き"
        case .email: return "メール"
        case .chat: return "チャット"
        case .write: return "代筆"
        case .english: return "英訳"
        }
    }

    var instruction: String {
        switch self {
        case .clean: return "話し言葉を自然な書き言葉に整えてください。「えー」「あの」などのフィラー、言い直し、重複を取り除き、句読点と改行を適切に入れてください。内容は足さず、意味は変えないでください。途中で言い直した場合は最後の意図を採用してください。箇条書きや手順として話された部分はリストにしてください。"
        case .summary: return "話した内容の要点を短く要約してください。最初に1行の結論、その後に必要なら補足を2〜3行で。"
        case .bullets: return "話した内容を整理して箇条書きにしてください。手順があれば番号付きリストにしてください。"
        case .email: return "話した内容をもとに、丁寧で簡潔なビジネスメールの本文を作ってください。宛名と署名は入れないでください。"
        case .chat: return "話した内容を、LINEやSlackで送るカジュアルで短いメッセージに整えてください。"
        case .write: return "話した内容は『こういう文章を書いて』という依頼です。依頼どおりの文章を作成してください。"
        case .english: return "話した内容を整えた上で、自然な英語に翻訳してください。英文のみを出力してください。"
        }
    }
}

/// Keys and helpers for the shared store. Both processes poll it.
enum Store {
    // settings
    static let apiKey = "apiKey"
    static let model = "model"
    static let locale = "locale"
    static let dictionary = "dictionary"
    static let mode = "mode"
    static let history = "history"
    // live state written by the app
    static let heartbeat = "heartbeat"      // Double, time the app was last alive and warm
    static let session = "session"          // String, id of the current dictation
    static let status = "status"            // idle / recording / processing / done / error
    static let partial = "partial"          // live transcript
    static let result = "result"            // final text
    static let errorMessage = "error"
    static let piiReason = "piiReason"      // what personal info was found (status "pii")
    static let lastResult = "lastResult"    // last text inserted, used by speak-to-edit
    static let askContext = "askContext"    // selected or nearby text sent with an Ask question
    // commands written by the keyboard
    static let autoSwitchPrivate = "autoSwitchPrivate"  // Bool, default true
    static let command = "command"          // "start|<id>|<mode>|<edit>" or "stop|<id>"

    static var d: UserDefaults { AppGroup.defaults }

    static var currentMode: Mode {
        get { Mode(rawValue: d.string(forKey: mode) ?? "") ?? .clean }
        set { d.set(newValue.rawValue, forKey: mode) }
    }

    static var modelID: String { d.string(forKey: model) ?? "claude-haiku-5-5" }
    static var localeID: String { d.string(forKey: locale) ?? "ja-JP" }

    static var autoSwitchInPrivateFields: Bool {
        d.object(forKey: autoSwitchPrivate) as? Bool ?? true
    }

    static var appIsWarm: Bool {
        Date().timeIntervalSince1970 - d.double(forKey: heartbeat) < 2.5
    }
}

struct HistoryItem: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var mode: String
    var raw: String
    var text: String
}

enum History {
    /// Only Ask questions are kept. Older dictation entries are dropped on load.
    static func load() -> [HistoryItem] {
        guard let data = Store.d.data(forKey: Store.history) else { return [] }
        let all = (try? JSONDecoder().decode([HistoryItem].self, from: data)) ?? []
        let asks = all.filter { $0.mode == "ask" }
        if asks.count != all.count, let d = try? JSONEncoder().encode(asks) { Store.d.set(d, forKey: Store.history) }
        return asks
    }
    static func add(_ item: HistoryItem) {
        var all = load()
        all.insert(item, at: 0)
        if let data = try? JSONEncoder().encode(Array(all.prefix(100))) {
            Store.d.set(data, forKey: Store.history)
        }
    }
}
