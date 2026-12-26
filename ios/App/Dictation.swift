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
    /// Results for sessions started inside the app (Action Button, meeting notes).
    @Published var appResult: (session: String, raw: String, text: String)?
    @Published var appPII: (session: String, reason: String)?
    @Published var liveTranscript = ""

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var transcript = ""
    private var committed = ""   // finished segments of a long recording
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
            try startEngine()
        } catch {
            setError("マイクを開始できませんでした: \(error.localizedDescription)")
            return
        }
        observeAudioSession()
        warm = true
        lastActivity = Date()
        lastCommand = Store.d.string(forKey: Store.command) ?? ""
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    /// Records alongside other audio: videos and music keep playing (mixWithOthers, no ducking),
    /// play out of the speaker so the mic can hear them (defaultToSpeaker), and no echo
    /// cancellation removes them (measurement mode), so their speech is transcribed too.
    /// A2DP only (not HFP) so AirPods keep high-quality playback instead of switching to call mode.
    private func startEngine() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .measurement,
                          options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try? s.setPrefersNoInterruptionsFromSystemAlerts(true)
        try? s.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try s.setActive(true)
        if let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? s.setPreferredInput(builtIn)
        }
        if engine.isRunning { engine.stop() }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            self?.request?.append(buf)
        }
        engine.prepare()
        try engine.start()
    }

    private var observing = false

    /// If another app (a video player, a call, Siri) interrupts or changes the audio route,
    /// restart the mic so recording carries on.
    private func observeAudioSession() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        let restart: (Notification) -> Void = { [weak self] _ in
            guard let self, self.warm else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { try? self.startEngine() }
        }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.ended.rawValue { restart(n) }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main, using: restart)
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main, using: restart)
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.warm, !self.engine.isRunning else { return }
            restart(n)
        }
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
            pendingRaw = ""
            cancel()
        case "force":
            sendPending(session: parts[1])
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
        committed = ""
        startRecognitionTask()
        recording = true
        Store.d.set(session, forKey: Store.session)
        Store.d.set("", forKey: Store.partial)
        Store.d.set("", forKey: Store.result)
        Store.d.set("recording", forKey: Store.status)
        DispatchQueue.main.async { self.status = "聞き取り中…" }
    }

    /// Starts (or restarts, for long recordings) a recognition task. When a segment finishes
    /// while still recording, its text is kept and a new task continues listening.
    private func startRecognitionTask() {
        guard let recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        // On-device by default (private). "High accuracy" lets Apple's server recognize, which is better with kanji.
        if recognizer.supportsOnDeviceRecognition, !Store.d.bool(forKey: Store.serverRecognition) {
            req.requiresOnDeviceRecognition = true
        }
        let words = (Store.d.string(forKey: Store.dictionary) ?? "").split(separator: "\n").map(String.init)
        if !words.isEmpty { req.contextualStrings = words }
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let segment = result.bestTranscription.formattedString
                self.transcript = self.committed + segment
                Store.d.set(self.transcript, forKey: Store.partial)
                DispatchQueue.main.async { self.liveTranscript = self.transcript }
                if result.isFinal {
                    if self.recording {
                        self.committed += segment + (segment.isEmpty ? "" : "\n")
                        self.startRecognitionTask()
                    } else { self.finalReceived = true }
                }
            }
            if error != nil {
                if self.recording { self.committed = self.transcript + "\n"; self.startRecognitionTask() }
                else { self.finalReceived = true }
            }
        }
    }

    // MARK: sessions started inside the app (Action Button / Shortcuts, meeting notes)

    @discardableResult
    func startInApp(kind: String) -> String {
        let id = "app-" + UUID().uuidString
        appResult = nil
        appPII = nil
        liveTranscript = ""
        requestPermissions { ok in
            guard ok else { self.setError("マイクと音声認識を許可してください（設定アプリ → Koe）"); return }
            self.warmUp()
            self.start(session: id, mode: Store.currentMode, kind: kind)
        }
        return id
    }

    func stopInApp() { stopRecording() }
    func cancelInApp() { pendingRaw = ""; cancel() }
    func sendPendingInApp() { sendPending(session: sessionID) }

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

            // Privacy check on the device before anything leaves it.
            var checked = raw
            if kind == "2" { checked += "\n" + (Store.d.string(forKey: Store.askContext) ?? "") }
            if kind == "1" { checked += "\n" + (Store.d.string(forKey: Store.lastResult) ?? "") }
            // The built-in AI never sends anything out, so there is nothing to warn about.
            let hits = Engine.isLocal ? [] : PII.detect(checked)
            if !hits.isEmpty {
                self.pendingRaw = raw
                Store.d.set(raw, forKey: Store.result)
                Store.d.set(hits.joined(separator: "・"), forKey: Store.piiReason)
                Store.d.set("pii", forKey: Store.status)
                let reason = hits.joined(separator: "・")
                DispatchQueue.main.async {
                    self.status = "個人情報があるためAIに送っていません"
                    if session.hasPrefix("app-") { self.appPII = (session, reason) }
                }
                return
            }
            await self.process(raw: raw, session: session, mode: mode, kind: kind)
        }
    }

    private var pendingRaw = ""

    /// The user chose "send anyway" after the privacy warning.
    private func sendPending(session: String) {
        guard session == sessionID, !pendingRaw.isEmpty else { return }
        let raw = pendingRaw
        pendingRaw = ""
        Store.d.set("processing", forKey: Store.status)
        Task { await self.process(raw: raw, session: session, mode: self.mode, kind: self.kind) }
    }

    private func process(raw: String, session: String, mode: Mode, kind: String) async {
        do {
            let text: String
            if kind == "1" {
                let last = Store.d.string(forKey: Store.lastResult) ?? ""
                text = try await Claude.edit(text: last, instruction: raw)
            } else if kind == "2" {
                text = try await Claude.ask(question: raw, context: Store.d.string(forKey: Store.askContext) ?? "")
            } else if kind == "3" {
                text = Replacements.apply(try await Claude.meetingNotes(transcript: raw))
            } else {
                var polished = raw
                do {
                    polished = try await Claude.polish(raw: raw, mode: mode)
                } catch where Engine.current != .claude {
                    // Don't lose what was said: insert it as is and say why.
                    if session == self.sessionID {
                        Store.d.set("整文せずに入れました。\(error.localizedDescription)", forKey: Store.notice)
                    }
                }
                text = Replacements.apply(polished)
            }
            guard session == self.sessionID else { return }
            if session.hasPrefix("app-") {
                DispatchQueue.main.async { self.appResult = (session, raw, text) }
            }
            Store.d.set(text, forKey: Store.result)
            Store.d.set("done", forKey: Store.status)
            // Privacy: only Ask questions are kept in history; dictation is never stored.
            if kind == "2" { History.add(HistoryItem(mode: "ask", raw: raw, text: text)) }
            self.lastActivity = Date()
            DispatchQueue.main.async { self.status = "完了" }
        } catch {
            self.setError(error.localizedDescription)
        }
    }

    private func setError(_ message: String) {
        Store.d.set(message, forKey: Store.errorMessage)
        Store.d.set("error", forKey: Store.status)
        DispatchQueue.main.async { self.status = message }
    }
}
