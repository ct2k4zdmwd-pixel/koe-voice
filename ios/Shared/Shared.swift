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

    /// Typeless-style: turns speech into text you could send as is.
    static let clean = Mode(rawValue: "clean", label: "しっかり整文", instruction: """
    話した内容を、そのまま人に送れる読みやすい文章に整えてください（しっかり整える）。
    - 「えー」「あの」「なんか」「まあ」などのフィラー、言いよどみを削除する
    - 言い直し・訂正は最後の意図だけを残す（例：「明日、いや明後日に」→「明後日に」）
    - 同じことを何度か繰り返した部分は1つにまとめる
    - 話し言葉の崩れ（「〜じゃないですか」「〜って感じで」など）は自然な書き言葉に直すが、話者の口調（敬語／タメ口）は保つ
    - 句読点・改行・段落を適切に入れる。列挙や手順は「・」の箇条書きや番号付きリストにする
    - 内容は足さない・削らない・意味を変えない。事実や数字はそのまま
    例）入力「えーと明日の会議なんですけど、あの、10時から、あ、いや11時からで、で、資料はえー3つあって、見積もりとスケジュールと、あと議事録です」
    出力「明日の会議は11時からです。資料は次の3つです。
    ・見積もり
    ・スケジュール
    ・議事録」
    """)

    /// Aqua Voice-style: keeps what you said, only light cleanup.
    static let light = Mode(rawValue: "light", label: "ほぼそのまま", instruction: """
    話した内容を、言葉づかいや語順をできるだけそのまま残して文字にしてください（軽く整えるだけ）。
    - 音声認識の誤変換・誤字だけを直す
    - 句読点と、話の切れ目での改行を入れる
    - 「えー」「あのー」など意味のない間投詞だけ削除する。それ以外の言葉は削らない
    - 言い直しや繰り返しも基本的にそのまま残す。箇条書きへの変換や言い換え・要約はしない
    - 話者のニュアンス・口調・言い回しを変えない
    例）入力「えーと明日の会議なんですけどあの10時からあいや11時からで資料は3つあって見積もりとスケジュールと議事録です」
    出力「明日の会議なんですけど、10時から、いや11時からで、資料は3つあって、見積もりとスケジュールと議事録です。」
    """)

    static let builtIn: [Mode] = [
        .clean,
        .light,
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

    /// All modes in the order the user arranged (drag to reorder in the Koe app).
    static var allCases: [Mode] {
        let all = builtIn + custom
        let order = AppGroup.defaults.stringArray(forKey: "modeOrder") ?? []
        guard !order.isEmpty else { return all }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return all.enumerated().sorted { a, b in
            (rank[a.element.rawValue] ?? order.count + a.offset) < (rank[b.element.rawValue] ?? order.count + b.offset)
        }.map(\.element)
    }

    static func saveOrder(_ modes: [Mode]) {
        AppGroup.defaults.set(modes.map(\.rawValue), forKey: "modeOrder")
    }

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
    static let geminiKey = "geminiKey"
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
    static let notice = "notice"            // shown once after inserting (e.g. the built-in AI failed)
    static let piiReason = "piiReason"      // what personal info was found (status "pii")
    static let lastResult = "lastResult"    // last text inserted, used by speak-to-edit
    static let askContext = "askContext"    // selected or nearby text sent with an Ask question
    // commands written by the keyboard
    static let autoSwitchPrivate = "autoSwitchPrivate"  // Bool, default true
    static let serverRecognition = "serverRecognition"  // Bool, default false: Apple's server ASR (more accurate kanji)
    static let command = "command"          // "start|<id>|<mode>|<edit>" or "stop|<id>"

    static var d: UserDefaults { AppGroup.defaults }

    static var currentMode: Mode {
        get { Mode(rawValue: d.string(forKey: mode) ?? "") ?? .clean }
        set { d.set(newValue.rawValue, forKey: mode) }  // stores the id
    }

    static var modelID: String {
        switch d.string(forKey: model) {
        case "claude-opus-5-5": return "claude-opus-5-6"        // picked before the 5.6 models came out
        case "claude-sonnet-5-5": return "claude-sonnet-5-6"
        case let id?: return id
        case nil: return "claude-haiku-5-5"
        }
    }
    static var localeID: String { d.string(forKey: locale) ?? "ja-JP" }

    static var autoSwitchInPrivateFields: Bool {
        d.object(forKey: autoSwitchPrivate) as? Bool ?? true
    }

    static var appIsWarm: Bool {
        Date().timeIntervalSince1970 - d.double(forKey: heartbeat) < 2.5
    }
}

/// Which AI turns speech into text: the iPhone's own model (free, nothing leaves the phone), Gemini or Claude (API keys).
/// Shared, because the keyboard can switch it too.
enum Engine: CaseIterable {
    case onDevice, gemini, claude

    static let onDeviceID = "apple-on-device"

    static let models: [(id: String, label: String)] = [
        (onDeviceID, "iPhone内蔵AI（無料）"),
        ("gemini-3.8-flash", "Gemini 3.8 Flash（無料枠）"),
        ("gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite（無料枠・速い）"),
        ("claude-haiku-5-5", "Claude Haiku 5.5（最速・最安）"),
        ("claude-sonnet-5-6", "Claude Sonnet 5.6（バランス）"),
        ("claude-opus-5-6", "Claude Opus 5.6（高品質）"),
    ]

    static func engine(of id: String) -> Engine {
        id == onDeviceID ? .onDevice : id.hasPrefix("gemini") ? .gemini : .claude
    }
    private static let readyKey = "onDeviceReady"
    private static let claudeModelKey = "claudeModel"    // the model to go back to
    private static let geminiModelKey = "geminiModel"

    /// Written by the app, which can ask the system whether the built-in model is usable.
    static var onDeviceReady: Bool {
        get { Store.d.bool(forKey: readyKey) }
        set { Store.d.set(newValue, forKey: readyKey) }
    }

    private static func has(_ key: String) -> Bool { !(Store.d.string(forKey: key) ?? "").isEmpty }

    static var current: Engine {
        let picked = engine(of: Store.modelID)
        if picked != .claude { return picked }
        // Claude is the default, but without its key use whichever other AI is ready.
        if !has(Store.apiKey) { return [Engine.onDevice, .gemini].first { $0.isReady } ?? .claude }
        return .claude
    }

    var isReady: Bool {
        switch self {
        case .onDevice: return Engine.onDeviceReady
        case .gemini: return Engine.has(Store.geminiKey)
        case .claude: return Engine.has(Store.apiKey)
        }
    }

    var chipTitle: String {
        switch self {
        case .onDevice: return "📱 内蔵AI"
        case .gemini: return "🔷 Gemini"
        case .claude:
            // Name the model, since price and quality differ a lot between them.
            let name = ["haiku", "sonnet", "opus"].first { selectedModel.contains($0) } ?? "claude"
            return "✨ " + name.capitalized
        }
    }

    /// The model id this AI uses now.
    var selectedModel: String {
        switch self {
        case .onDevice: return Engine.onDeviceID
        case .gemini: return Engine.geminiModel
        case .claude: return Store.d.string(forKey: Engine.claudeModelKey) ?? (Store.modelID.hasPrefix("claude") ? Store.modelID : "claude-haiku-5-5")
        }
    }

    static var geminiModel: String { Store.d.string(forKey: geminiModelKey) ?? "gemini-3.8-flash" }

    /// True when the text stays on the iPhone.
    static var isLocal: Bool { current == .onDevice }

    static func select(_ id: String) {
        Store.d.set(id, forKey: Store.model)
        if id.hasPrefix("claude") { Store.d.set(id, forKey: claudeModelKey) }
        if id.hasPrefix("gemini") { Store.d.set(id, forKey: geminiModelKey) }
    }

    /// The next AI that is ready to use, or nil when there is no other.
    static var next: Engine? {
        let all = allCases, i = all.firstIndex(of: current)!
        return (1..<all.count).map { all[(i + $0) % all.count] }.first { $0.isReady }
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
    static func save(_ items: [HistoryItem]) {
        if let data = try? JSONEncoder().encode(items) { Store.d.set(data, forKey: Store.history) }
    }
    static func add(_ item: HistoryItem) {
        var all = load()
        all.insert(item, at: 0)
        if let data = try? JSONEncoder().encode(Array(all.prefix(100))) {
            Store.d.set(data, forKey: Store.history)
        }
    }
}


/// Keeps Koe light: once a day, deletes leftovers nobody needs (temp files, web caches, old crash logs).
/// The kana-kanji learning data, dictionary, settings, meeting notes and question history are never touched.
enum Housekeeping {
    private static let lastRunKey = "housekeepingLastRun"
    private static let keep: Set<String> = ["azooKey"]

    static func runIfDue() {
        let d = UserDefaults.standard
        let last = d.double(forKey: lastRunKey)
        guard Date().timeIntervalSince1970 - last > 24 * 3600 else { return }
        d.set(Date().timeIntervalSince1970, forKey: lastRunKey)
        let fm = FileManager.default
        var dirs = [fm.temporaryDirectory]
        if let c = fm.urls(for: .cachesDirectory, in: .userDomainMask).first { dirs.append(c) }
        for dir in dirs {
            for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where !keep.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
        }
        URLCache.shared.removeAllCachedResponses()
        // Old status values in the shared container (transcripts are already cleared after use).
        if (Store.d.string(forKey: Store.status) ?? "idle") == "idle" {
            for k in [Store.partial, Store.result, Store.errorMessage, Store.piiReason] { Store.d.removeObject(forKey: k) }
        }
    }
}
