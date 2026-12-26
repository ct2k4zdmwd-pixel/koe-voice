import SwiftUI

@main
struct KoeApp: App {
    @StateObject private var dictation = Dictation.shared
    @StateObject private var router = AppRouter.shared
    @Environment(\.scenePhase) private var phase

    init() { Engine.onDeviceReady = OnDevice.unavailableReason == nil }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(dictation)
                .onOpenURL { dictation.open(url: $0) }
                .onChange(of: phase) { _, p in
                    if p == .background { Housekeeping.runIfDue() }
                    if p == .active { Engine.onDeviceReady = OnDevice.unavailableReason == nil }
                }
                .task { Housekeeping.runIfDue() }
                .sheet(item: $router.route) { r in
                    RecordSheet(meeting: r == .meeting).environmentObject(dictation)
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var dictation: Dictation
    @State private var apiKey = Store.d.string(forKey: Store.apiKey) ?? ""
    @State private var geminiKey = Store.d.string(forKey: Store.geminiKey) ?? ""
    @State private var model = Engine.current.selectedModel
    @State private var locale = Store.localeID
    @State private var dictionary = Store.d.string(forKey: Store.dictionary) ?? ""
    @State private var history: [HistoryItem] = History.load()
    @State private var customModes: [Mode] = Mode.custom
    @State private var orderedModes: [Mode] = Mode.allCases
    @State private var newModeName = ""
    @State private var newModeInstruction = ""
    @State private var replacements = Store.d.string(forKey: Replacements.key) ?? ""
    @State private var ownInfo = UserDefaults.standard.string(forKey: PII.ownInfoKey) ?? ""

    private let models = [
        (Engine.onDeviceID, "iPhone内蔵AI（無料）"),
        ("gemini-3.8-flash", "Gemini 3.8 Flash（無料枠）"),
        ("gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite（無料枠・速い）"),
        ("claude-opus-5-5", "Opus 5.5（高品質）"),
        ("claude-sonnet-5-5", "Sonnet 5.5（バランス）"),
        ("claude-haiku-5-5", "Haiku 5.5（最速・最安）"),
    ]
    private let locales = [
        ("ja-JP", "日本語"), ("en-US", "English"), ("zh-CN", "中文"),
        ("ko-KR", "한국어"), ("es-ES", "Español"), ("fr-FR", "Français"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                if dictation.recording || dictation.status == "AIが整えています…" {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("🎙️ \(dictation.status)").font(.headline)
                            Text("左上の「◀︎」で元のアプリに戻って、そのまま話してください。終わったらキーボードの「完了」を押します。")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("道具") {
                    Button { AppRouter.shared.route = .quickDictate } label: { Label("今すぐ音声入力（結果をコピー）", systemImage: "mic.fill") }
                    NavigationLink { MeetingListView().environmentObject(dictation) } label: { Label("会議メモ", systemImage: "person.3.fill") }
                    NavigationLink { FileTranscribeView() } label: { Label("音声・動画ファイルを文字起こし", systemImage: "waveform") }
                    Text("アクションボタンで使うには：設定アプリ → アクションボタン → ショートカット → Koe →「Koeで音声入力」。押すと録音が始まり、完了で整えた文章がコピーされます。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("はじめに") {
                    Text("1. 下の「AI」でモデルを選ぶ（iPhone内蔵AIはすぐ使える、GeminiとClaudeはAPIキーが必要）\n2. 設定アプリ → 一般 → キーボード → キーボード → 新しいキーボードを追加 → Koe\n3. 追加したKoeをタップして「フルアクセスを許可」をオン\n4. 入力欄で🌐を長押ししてKoeに切り替え、🎤を押す")
                        .font(.subheadline)
                    Button("マイクと音声認識を許可する") { dictation.requestPermissions { _ in } }
                }

                Section("AI") {
                    SecureField("Anthropic APIキー（sk-ant-…）", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: apiKey) { _, v in
                            Store.d.set(v.trimmingCharacters(in: .whitespaces), forKey: Store.apiKey)
                            // Until a model is picked, entering a key switches from the built-in AI to Claude.
                            if Store.d.string(forKey: Store.model) == nil { model = Engine.current.selectedModel }
                        }
                    SecureField("Gemini APIキー（使う場合だけ）", text: $geminiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: geminiKey) { _, v in
                            Store.d.set(v.trimmingCharacters(in: .whitespaces), forKey: Store.geminiKey)
                            if Store.d.string(forKey: Store.model) == nil { model = Engine.current.selectedModel }
                        }
                    Picker("モデル", selection: $model) {
                        ForEach(models, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .onChange(of: model) { _, v in Engine.select(v) }
                    if model == Engine.onDeviceID {
                        Text(OnDevice.unavailableReason.map { "⚠️ " + $0 }
                             ?? "無料です。APIキーはいりません。文章はiPhoneの外に出ません。Claudeより整文の質は落ち、💬質問ではWeb検索ができません。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if model.hasPrefix("gemini") {
                        Text("⚠️ 無料枠では、送った文章がGoogleの製品改善に使われ、人が読むこともあります。個人情報や秘密の話には使わないでください。💬質問ではWeb検索ができません。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("音声") {
                    Picker("話す言語", selection: $locale) {
                        ForEach(locales, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .onChange(of: locale) { _, v in Store.d.set(v, forKey: Store.locale) }
                    Toggle("高精度の音声認識（Appleのサーバーを使う）", isOn: Binding(
                        get: { Store.d.bool(forKey: Store.serverRecognition) },
                        set: { Store.d.set($0, forKey: Store.serverRecognition) }
                    ))
                    Text("オフ：iPhoneの中だけで文字にします（プライバシー重視）。オン：音声をAppleのサーバーで認識するので、漢字の間違いが減りますが、音声がAppleに送られます。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("マイクを待機中にする", isOn: Binding(
                        get: { dictation.warm },
                        set: { $0 ? dictation.requestPermissions { ok in if ok { dictation.warmUp() } } : dictation.coolDown() }
                    ))
                    Text("待機中は、キーボードからアプリを切り替えずに録音できます。最後に使ってから5分で自動的にオフになります。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("モードの並び順（長押ししてドラッグ）") {
                    ForEach(orderedModes) { m in
                        Label(m.isCustom ? "⭐️ " + m.label : m.label, systemImage: "line.3.horizontal")
                    }
                    .onMove { from, to in
                        orderedModes.move(fromOffsets: from, toOffset: to)
                        Mode.saveOrder(orderedModes)
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    Text("キーボード上部のモードがこの順に並びます。").font(.footnote).foregroundStyle(.secondary)
                }

                Section("自分専用のモード") {
                    ForEach(customModes) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("⭐️ " + m.label).bold()
                            Text(m.instruction).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                    .onDelete { idx in
                        customModes.remove(atOffsets: idx)
                        Mode.custom = customModes
                        orderedModes = Mode.allCases
                    }
                    TextField("モード名（例：議事録）", text: $newModeName)
                    TextField("AIへの指示（例：日付・参加者・決定事項・宿題に分けてまとめて）", text: $newModeInstruction, axis: .vertical)
                        .lineLimit(2...5)
                    Button("モードを追加") {
                        let name = newModeName.trimmingCharacters(in: .whitespaces)
                        let inst = newModeInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, !inst.isEmpty else { return }
                        customModes.append(Mode(rawValue: "custom-" + UUID().uuidString, label: name, instruction: inst))
                        Mode.custom = customModes
                        orderedModes = Mode.allCases
                        newModeName = ""; newModeInstruction = ""
                    }
                    .disabled(newModeName.isEmpty || newModeInstruction.isEmpty)
                    Text("追加したモードはキーボード上部に⭐️付きで出ます。左にスワイプで削除できます。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("マイ辞書（1行に1語）") {
                    TextEditor(text: $dictionary).frame(minHeight: 90)
                        .onChange(of: dictionary) { _, v in Store.d.set(v, forKey: Store.dictionary) }
                }

                Section("自動置き換え（1行に1つ「元→置き換え後」）") {
                    TextEditor(text: $replacements).frame(minHeight: 70)
                        .onChange(of: replacements) { _, v in Store.d.set(v, forKey: Replacements.key) }
                    Text("例：かぶしきがいしゃ→株式会社 / よろしくです→よろしくお願いいたします。AIで整えた後の文章に毎回適用します。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("プライバシー") {
                    Toggle("個人情報の入力欄では純正キーボードに切り替える", isOn: Binding(
                        get: { Store.autoSwitchInPrivateFields },
                        set: { Store.d.set($0, forKey: Store.autoSwitchPrivate) }
                    ))
                    Text("名前・生年月日・電話番号・メール・住所・カード番号・ワンタイムコードなどの欄を開くと、自動で次のキーボードに切り替えます。キーボードの並び順で、Koeのすぐ下に「日本語-ローマ字」を置いてください。パスワード欄はiPhoneが自動で純正キーボードにします。\nキーボードで打った文字と漢字変換はiPhoneの中だけで処理され、保存も送信もしません。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("AIに送らない自分の情報（1行に1つ）") {
                    TextEditor(text: $ownInfo).frame(minHeight: 70)
                        .onChange(of: ownInfo) { _, v in UserDefaults.standard.set(v, forKey: PII.ownInfoKey) }
                    Text("氏名・住所・生年月日などを書いておくと、話した内容にそれが入っているときはAIに送らず確認します。電話番号・メール・住所・カード番号・パスワードなどの形も自動で見つけます。ここに書いた内容はこのiPhoneの中にだけ保存されます。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("質問の履歴（音声入力の内容は保存しません）") {
                    if history.isEmpty { Text("まだありません").foregroundStyle(.secondary) }
                    ForEach(history.prefix(30)) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.date.formatted(date: .abbreviated, time: .shortened) + " · " + "質問")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(item.raw).font(.subheadline).bold()
                            Text(item.text).textSelection(.enabled)
                        }
                    }
                    .onDelete { idx in
                        history.remove(atOffsets: idx)
                        History.save(history)
                    }
                }
            }
            .navigationTitle("Koe")
            .onAppear { history = History.load() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                // The keyboard may have switched the AI meanwhile.
                model = Engine.current.selectedModel
            }
            .onReceive(dictation.$status) { _ in history = History.load() }
        }
    }
}
