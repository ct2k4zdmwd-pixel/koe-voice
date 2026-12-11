import AVFoundation
import Foundation
import Speech

/// Runs in the main app. Keeps the microphone "warm" in the background so the keyboard
/// can start and stop dictation without switching apps each time (same idea as other
/// AI voice keyboards: iOS does not let a keyboard extension use the microphone itself).
final class Dictation: ObservableObject {
    static let shared = Dictation()

    @Published var warm = false
    @Published var recording = false
    @Published var status = ""

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var transcript = ""
    private var finalReceived = false

    private var sessionID = ""
    private var mode: Mode = .clean
    private var kind = "0"   // 0 dictation, 1 speak-to-edit, 2 ask
    private var lastCommand = ""
    private var lastActivity = Date()
    private var timer: Timer?

    /// Mic stays on this long after the last dictation, then turns off to save battery.
    private let idleTimeout: TimeInterval = 300

    // MARK: permissions

    func requestPermissions(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { auth in
            AVAudioApplication.requestRecordPermission { mic in
                DispatchQueue.main.async { done(auth == .authorized && mic) }
            }
        }
    }

    // MARK: warm loop

    func warmUp() {
        guard !warm else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try s.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
                self?.request?.append(buf)
            }
            engine.prepare()
            try engine.start()
        } catch {
            setError("マイクを開始できませんでした: \(error.localizedDescription)")
            return
        }
        warm = true
        lastActivity = Date()
        lastCommand = Store.d.string(forKey: Store.command) ?? ""
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func coolDown() {
        if recording { stopRecording() }
        timer?.invalidate(); timer = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        warm = false
        Store.d.set(0, forKey: Store.heartbeat)
    }

    private func tick() {
        Store.d.set(Date().timeIntervalSince1970, forKey: Store.heartbeat)
        let cmd = Store.d.string(forKey: Store.command) ?? ""
        if cmd != lastCommand {
            lastCommand = cmd
            handle(command: cmd)
        }
        if !recording, Date().timeIntervalSince(lastActivity) > idleTimeout { coolDown() }
    }

    // MARK: commands

    /// "start|<id>|<mode>|<edit>" or "stop|<id>"
    func handle(command: String) {
        let parts = command.split(separator: "|").map(String.init)
        guard parts.count >= 2 else { return }
        switch parts[0] {
        case "start":
            let mode = parts.count > 2 ? (Mode(rawValue: parts[2]) ?? .clean) : .clean
            start(session: parts[1], mode: mode, kind: parts.count > 3 ? parts[3] : "0")
        case "stop" where parts[1] == sessionID:
            stopRecording()
        case "cancel" where parts[1] == sessionID:
            cancel()
        default: break
        }
    }

    /// Called from the koe:// URL when the keyboard had to open the app.
    func open(url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard url.host == "record", let id = q("id") else { return }
        requestPermissions { ok in
            guard ok else { self.setError("マイクと音声認識を許可してください（設定アプリ → Koe）"); return }
            self.warmUp()
            self.start(session: id, mode: Mode(rawValue: q("mode") ?? "") ?? .clean, kind: q("edit") ?? "0")
        }
    }

    private func start(session: String, mode: Mode, kind: String) {
        if recording { cancel() }
        warmUp()
        sessionID = session
        self.mode = mode
        self.kind = kind
        transcript = ""
        finalReceived = false
        lastActivity = Date()

        recognizer = SFSpeechRecognizer(locale: Locale(identifier: Store.localeID))
        guard let recognizer, recognizer.isAvailable else {
            setError("この言語の音声認識が使えません"); return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        let words = (Store.d.string(forKey: Store.dictionary) ?? "").split(separator: "\n").map(String.init)
        if !words.isEmpty { req.contextualStrings = words }
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                self.transcript = result.bestTranscription.formattedString
                Store.d.set(self.transcript, forKey: Store.partial)
                if result.isFinal { self.finalReceived = true }
            }
            if error != nil { self.finalReceived = true }
        }
        recording = true
        Store.d.set(session, forKey: Store.session)
        Store.d.set("", forKey: Store.partial)
        Store.d.set("", forKey: Store.result)
        Store.d.set("recording", forKey: Store.status)
        DispatchQueue.main.async { self.status = "聞き取り中…" }
    }

    private func cancel() {
        task?.cancel(); task = nil
        request = nil
        recording = false
        Store.d.set("idle", forKey: Store.status)
    }

    private func stopRecording() {
        guard recording else { return }
        recording = false
        request?.endAudio()
        Store.d.set("processing", forKey: Store.status)
        DispatchQueue.main.async { self.status = "AIが整えています…" }
        let session = sessionID, mode = self.mode, kind = self.kind

        Task {
            // wait briefly for the recognizer's final result
            for _ in 0..<15 where !self.finalReceived { try? await Task.sleep(nanoseconds: 100_000_000) }
            self.task = nil
            self.request = nil
            let raw = self.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { self.setError("声が聞き取れませんでした"); return }
            do {
                let text: String
                if kind == "1" {
                    let last = Store.d.string(forKey: Store.lastResult) ?? ""
                    text = try await Claude.edit(text: last, instruction: raw)
                } else if kind == "2" {
                    text = try await Claude.ask(question: raw, context: Store.d.string(forKey: Store.askContext) ?? "")
                } else {
                    text = try await Claude.polish(raw: raw, mode: mode)
                }
                guard session == self.sessionID else { return }
                Store.d.set(text, forKey: Store.result)
                Store.d.set("done", forKey: Store.status)
                History.add(HistoryItem(mode: kind == "1" ? "edit" : kind == "2" ? "ask" : mode.rawValue, raw: raw, text: text))
                self.lastActivity = Date()
                DispatchQueue.main.async { self.status = "完了" }
            } catch {
                self.setError(error.localizedDescription)
            }
        }
    }

    private func setError(_ message: String) {
        Store.d.set(message, forKey: Store.errorMessage)
        Store.d.set("error", forKey: Store.status)
        DispatchQueue.main.async { self.status = message }
    }
}
