import AppIntents
import AVFoundation
import Speech
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Auto replacements ("かぶしき→(株)")

enum Replacements {
    static let key = "replacements"

    /// One rule per line: `from→to` (also accepts `from=>to` or `from,to`).
    static var rules: [(String, String)] {
        (Store.d.string(forKey: key) ?? "").split(separator: "\n").compactMap { line in
            for sep in ["→", "=>", ","] where line.contains(sep) {
                let parts = line.components(separatedBy: sep)
                let from = parts[0].trimmingCharacters(in: .whitespaces)
                let to = parts.dropFirst().joined(separator: sep).trimmingCharacters(in: .whitespaces)
                return from.isEmpty ? nil : (from, to)
            }
            return nil
        }
    }

    static func apply(_ text: String) -> String {
        rules.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

// MARK: - Meeting notes (kept only on this iPhone)

struct MeetingNote: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var title: String
    var notes: String
    var transcript: String
}

enum MeetingStore {
    private static let key = "meetingNotes"
    static func load() -> [MeetingNote] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([MeetingNote].self, from: d)) ?? []
    }
    static func save(_ notes: [MeetingNote]) {
        if let d = try? JSONEncoder().encode(notes) { UserDefaults.standard.set(d, forKey: key) }
    }
}

// MARK: - Action Button / Shortcuts

/// "Koeで音声入力": opens Koe, records, and copies the polished text to the clipboard.
/// Assign it to the Action Button: Settings → Action Button → Shortcut → Koe.
struct QuickDictateIntent: AppIntent {
    static var title: LocalizedStringResource = "Koeで音声入力"
    static var description = IntentDescription("録音してAIで整え、結果をクリップボードにコピーします。")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.route = .quickDictate
        return .result()
    }
}

struct MeetingIntent: AppIntent {
    static var title: LocalizedStringResource = "Koeで会議メモ"
    static var description = IntentDescription("会議を録音してAIでメモにまとめます。")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.route = .meeting
        return .result()
    }
}

struct KoeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: QuickDictateIntent(), phrases: ["\(.applicationName)で音声入力"],
                    shortTitle: "音声入力", systemImageName: "mic.fill")
        AppShortcut(intent: MeetingIntent(), phrases: ["\(.applicationName)で会議メモ"],
                    shortTitle: "会議メモ", systemImageName: "person.3.fill")
    }
}

final class AppRouter: ObservableObject {
    static let shared = AppRouter()
    enum Route: String, Identifiable { case quickDictate, meeting; var id: String { rawValue } }
    @Published var route: Route?
}

// MARK: - Recording screen shared by quick dictation and meeting notes

struct RecordSheet: View {
    let meeting: Bool
    @EnvironmentObject var dictation: Dictation
    @Environment(\.dismiss) private var dismiss
    @State private var session = ""
    @State private var phase = "recording"   // recording / processing / done
    @State private var copied = false
    @State private var started = Date()

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if phase == "done", let r = dictation.appResult, r.session == session {
                    ScrollView { Text(r.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    if copied { Label("クリップボードにコピーしました", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    HStack {
                        Button("コピー") { UIPasteboard.general.string = r.text; copied = true }
                            .buttonStyle(.bordered)
                        ShareLink(item: r.text) { Label("共有", systemImage: "square.and.arrow.up") }
                            .buttonStyle(.bordered)
                    }
                } else if let p = dictation.appPII, p.session == session {
                    Text("⚠️ \(p.reason)が含まれているようなので、AIには送っていません。").multilineTextAlignment(.center)
                    Button("それでも送る") { phase = "processing"; dictation.sendPendingInApp() }.buttonStyle(.bordered)
                    Button("文字起こしをコピーして終わる") {
                        UIPasteboard.general.string = dictation.liveTranscript
                        dictation.cancelInApp(); dismiss()
                    }.buttonStyle(.borderedProminent)
                } else {
                    TimelineView(.periodic(from: started, by: 1)) { ctx in
                        Text(phase == "recording" ? "● 録音中 \(Self.clock(ctx.date.timeIntervalSince(started)))" : "AIがまとめています…")
                            .font(.headline).foregroundStyle(phase == "recording" ? .red : .secondary)
                    }
                    ScrollView { Text(dictation.liveTranscript.isEmpty ? "話してください" : dictation.liveTranscript)
                        .frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.secondary) }
                    if phase == "recording" {
                        Button { phase = "processing"; dictation.stopInApp() } label: {
                            Text("完了").font(.title2.bold()).frame(width: 120, height: 120)
                                .background(Circle().fill(.red)).foregroundStyle(.white)
                        }
                    } else {
                        ProgressView()
                    }
                    if meeting {
                        Text("会議メモはこのiPhoneにだけ保存されます。長い会議でも録音し続けます（画面を消しても大丈夫です）。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !dictation.status.isEmpty, phase != "done", dictation.status.contains("エラー") || dictation.status.contains("許可") {
                    Text(dictation.status).foregroundStyle(.red).font(.footnote)
                }
            }
            .padding()
            .navigationTitle(meeting ? "会議メモ" : "音声入力")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dictation.cancelInApp(); dismiss() } } }
            .onAppear {
                started = Date()
                session = dictation.startInApp(kind: meeting ? "3" : "0")
            }
            .onReceive(dictation.$appResult) { r in
                guard let r, r.session == session else { return }
                phase = "done"
                if meeting {
                    var all = MeetingStore.load()
                    let title = r.text.split(separator: "\n").first(where: { !$0.contains("■") && !$0.isEmpty }).map(String.init) ?? "会議"
                    all.insert(MeetingNote(title: String(title.prefix(40)), notes: r.text, transcript: r.raw), at: 0)
                    MeetingStore.save(all)
                } else {
                    UIPasteboard.general.string = r.text
                    copied = true
                }
            }
        }
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t); return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - File transcription (audio or video files)

struct FileTranscribeView: View {
    @State private var picking = false
    @State private var status = ""
    @State private var transcript = ""
    @State private var result = ""
    @State private var mode = Store.currentMode
    @State private var piiReason: String?
    @State private var working = false

    var body: some View {
        Form {
            Section {
                Button { picking = true } label: { Label("ファイルを選ぶ（音声・動画）", systemImage: "doc.badge.plus") }
                    .disabled(working)
                Picker("AIの整え方", selection: $mode) {
                    Text("文字起こしだけ（AIなし）").tag(Mode(rawValue: "none", label: "なし", instruction: ""))
                    ForEach(Mode.allCases) { Text($0.label).tag($0) }
                }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                if working { ProgressView() }
            } footer: {
                Text("文字起こしはiPhoneの中で行います。AIで整える場合だけ、文字にした内容をAIに送ります。")
            }
            if let reason = piiReason {
                Section {
                    Text("⚠️ \(reason)が含まれているようなので、AIには送っていません。")
                    Button("それでも送る") { piiReason = nil; Task { await polish(force: true) } }
                }
            }
            if !result.isEmpty || !transcript.isEmpty {
                Section(result.isEmpty ? "文字起こし" : "結果") {
                    Text(result.isEmpty ? transcript : result).textSelection(.enabled)
                    Button("コピー") { UIPasteboard.general.string = result.isEmpty ? transcript : result }
                    ShareLink(item: result.isEmpty ? transcript : result)
                }
            }
        }
        .navigationTitle("ファイルを文字起こし")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.audio, .movie, .mpeg4Movie, .quickTimeMovie, .mpeg4Audio, .mp3, .wav]) { res in
            guard case .success(let url) = res else { return }
            Task { await transcribe(url) }
        }
    }

    private func transcribe(_ picked: URL) async {
        working = true; result = ""; transcript = ""; piiReason = nil
        defer { working = false }
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        status = "音声を取り出しています…"
        do {
            let audio = try await Self.extractAudio(from: picked)
            defer { try? FileManager.default.removeItem(at: audio) }
            status = "文字起こし中…（長いファイルは時間がかかります）"
            transcript = try await Self.recognize(audio)
            status = "文字起こしが終わりました"
            await polish(force: false)
        } catch {
            status = "失敗しました: \(error.localizedDescription)"
        }
    }

    private func polish(force: Bool) async {
        guard mode.rawValue != "none", !transcript.isEmpty else { return }
        if !force, !Engine.isLocal {
            let hits = PII.detect(transcript)
            if !hits.isEmpty { piiReason = hits.joined(separator: "・"); return }
        }
        working = true
        defer { working = false }
        status = "AIが整えています…"
        do {
            result = Replacements.apply(try await Claude.apply(mode: mode, to: transcript))
            status = "完了"
        } catch { status = error.localizedDescription }
    }

    /// Copies the audio track to an .m4a in a temp folder (works for video files too).
    static func extractAudio(from url: URL) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Claude.APIError(message: "このファイルは読み込めません")
        }
        export.outputURL = out
        export.outputFileType = .m4a
        await export.export()
        if let e = export.error { throw e }
        return out
    }

    static func recognize(_ url: URL) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: Store.localeID)), recognizer.isAvailable else {
            throw Claude.APIError(message: "この言語の音声認識が使えません")
        }
        let ok = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
        guard ok else { throw Claude.APIError(message: "音声認識を許可してください") }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.addsPunctuation = true
        req.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        return try await withCheckedThrowingContinuation { c in
            var done = false
            recognizer.recognitionTask(with: req) { result, error in
                guard !done else { return }
                if let result, result.isFinal { done = true; c.resume(returning: result.bestTranscription.formattedString) }
                else if let error { done = true; c.resume(throwing: error) }
            }
        }
    }
}

// MARK: - Meeting notes list

struct MeetingListView: View {
    @State private var notes = MeetingStore.load()
    @State private var recording = false
    @EnvironmentObject var dictation: Dictation

    var body: some View {
        List {
            Section {
                Button { recording = true } label: { Label("会議を録音する", systemImage: "record.circle") }
            } footer: {
                Text("録音と文字起こしはiPhoneの中で行い、まとめを作るときだけ文字にした内容をAIに送ります。メモはこのiPhoneにだけ保存されます。")
            }
            ForEach(notes) { n in
                NavigationLink {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(n.notes).textSelection(.enabled)
                            Divider()
                            Text("文字起こし").font(.headline)
                            Text(n.transcript).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        }.padding()
                    }
                    .toolbar { ShareLink(item: n.notes) }
                    .navigationTitle(n.title)
                } label: {
                    VStack(alignment: .leading) {
                        Text(n.title).lineLimit(1)
                        Text(n.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { idx in notes.remove(atOffsets: idx); MeetingStore.save(notes) }
        }
        .navigationTitle("会議メモ")
        .sheet(isPresented: $recording, onDismiss: { notes = MeetingStore.load() }) {
            RecordSheet(meeting: true).environmentObject(dictation)
        }
    }
}
