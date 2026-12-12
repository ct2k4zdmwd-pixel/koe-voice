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

/// A way of turning speech into text. Built-in modes plus the user's own custom modes.
struct Mode: Codable, Hashable, Identifiable {
    var rawValue: String   // id: built-in name, or "custom-<uuid>"
    var label: String
    var instruction: String
    var id: String { rawValue }
    var isCustom: Bool { rawValue.hasPrefix("custom-") }

    static let clean = Mode(rawValue: "clean", label: "整文", instruction: "話し言葉を自然な書き言葉に整えてください。「えー」「あの」などのフィラー、言い直し、重複を取り除き、句読点と改行を適切に入れてください。内容は足さず、意味は変えないでください。途中で言い直した場合は最後の意図を採用してください。箇条書きや手順として話された部分はリストにしてください。")

    static let builtIn: [Mode] = [
        .clean,
        Mode(rawValue: "summary", label: "要約", instruction: "話した内容の要点を短く要約してください。最初に1行の結論、その後に必要なら補足を2〜3行で。"),
        Mode(rawValue: "bullets", label: "箇条書き", instruction: "話した内容を整理して箇条書きにしてください。手順があれば番号付きリストにしてください。"),
        Mode(rawValue: "email", label: "メール", instruction: "話した内容をもとに、丁寧で簡潔なビジネスメールの本文を作ってください。宛名と署名は入れないでください。"),
        Mode(rawValue: "chat", label: "チャット", instruction: "話した内容を、LINEやSlackで送るカジュアルで短いメッセージに整えてください。"),
        Mode(rawValue: "write", label: "代筆", instruction: "話した内容は『こういう文章を書いて』という依頼です。依頼どおりの文章を作成してください。"),
        Mode(rawValue: "english", label: "英訳", instruction: "話した内容を整えた上で、自然な英語に翻訳してください。英文のみを出力してください。"),
    ]

    static let customKey = "customModes"

    /// The user's own modes, written in the Koe app.
    static var custom: [Mode] {
        get {
            guard let data = AppGroup.defaults.data(forKey: customKey) else { return [] }
            return (try? JSONDecoder().decode([Mode].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { AppGroup.defaults.set(data, forKey: customKey) }
        }
    }

    static var allCases: [Mode] { builtIn + custom }

    init(rawValue: String, label: String, instruction: String) {
        self.rawValue = rawValue
        self.label = label
        self.instruction = instruction
    }

    /// Looks a mode up by id among built-in and custom modes.
    init?(rawValue: String) {
        guard let m = Mode.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = m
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
        set { d.set(newValue.rawValue, forKey: mode) }  // stores the id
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
