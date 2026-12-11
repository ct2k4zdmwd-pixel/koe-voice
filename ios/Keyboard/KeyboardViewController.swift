import UIKit

/// The Koe keyboard. It cannot use the microphone itself (iOS rule), so it asks the Koe app
/// to record: directly when the app is already warm in the background, otherwise by opening it.
final class KeyboardViewController: UIInputViewController {
    private enum State { case idle, recording, processing }

    private var state: State = .idle { didSet { render() } }
    private var sessionID = ""
    private var isEdit = false
    private var poller: Timer?

    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private let editButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private var modeButtons: [Mode: UIButton] = [:]
    private var globeButton: UIButton!

    // MARK: layout

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = view!
        root.heightAnchor.constraint(equalToConstant: 270).isActive = true

        // mode chips
        let modeScroll = UIScrollView()
        modeScroll.showsHorizontalScrollIndicator = false
        let modeStack = UIStackView()
        modeStack.axis = .horizontal
        modeStack.spacing = 6
        for mode in Mode.allCases {
            let b = chip(mode.label)
            b.addAction(UIAction { [weak self] _ in
                Store.currentMode = mode
                self?.render()
            }, for: .touchUpInside)
            modeButtons[mode] = b
            modeStack.addArrangedSubview(b)
        }
        modeScroll.addSubview(modeStack)
        modeStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            modeStack.leadingAnchor.constraint(equalTo: modeScroll.contentLayoutGuide.leadingAnchor, constant: 8),
            modeStack.trailingAnchor.constraint(equalTo: modeScroll.contentLayoutGuide.trailingAnchor, constant: -8),
            modeStack.topAnchor.constraint(equalTo: modeScroll.contentLayoutGuide.topAnchor),
            modeStack.bottomAnchor.constraint(equalTo: modeScroll.contentLayoutGuide.bottomAnchor),
            modeStack.heightAnchor.constraint(equalTo: modeScroll.frameLayoutGuide.heightAnchor),
        ])

        // status
        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 3
        statusLabel.textAlignment = .center
        statusLabel.lineBreakMode = .byTruncatingHead

        // mic
        micButton.titleLabel?.font = .systemFont(ofSize: 30)
        micButton.tintColor = .white
        micButton.layer.cornerRadius = 36
        micButton.addAction(UIAction { [weak self] _ in self?.micTapped() }, for: .touchUpInside)
        micButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 72).isActive = true

        editButton.setTitle("✏️ 声で修正", for: .normal)
        editButton.titleLabel?.font = .systemFont(ofSize: 14)
        editButton.addAction(UIAction { [weak self] _ in self?.begin(edit: true) }, for: .touchUpInside)

        cancelButton.setTitle("やめる", for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 14)
        cancelButton.addAction(UIAction { [weak self] _ in self?.cancel() }, for: .touchUpInside)

        let micRow = UIStackView(arrangedSubviews: [editButton, micButton, cancelButton])
        micRow.axis = .horizontal
        micRow.alignment = .center
        micRow.distribution = .equalCentering

        // bottom row: globe, space, delete, return
        globeButton = key("🌐")
        globeButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        let space = key("空白")
        space.addAction(UIAction { [weak self] _ in self?.textDocumentProxy.insertText(" ") }, for: .touchUpInside)
        let delete = key("⌫")
        delete.addAction(UIAction { [weak self] _ in self?.textDocumentProxy.deleteBackward() }, for: .touchUpInside)
        let ret = key("改行")
        ret.addAction(UIAction { [weak self] _ in self?.textDocumentProxy.insertText("\n") }, for: .touchUpInside)
        let bottom = UIStackView(arrangedSubviews: [globeButton, space, delete, ret])
        bottom.axis = .horizontal
        bottom.spacing = 6
        bottom.distribution = .fill
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for b in [globeButton!, delete, ret] {
            b.widthAnchor.constraint(equalToConstant: 64).isActive = true
        }

        let main = UIStackView(arrangedSubviews: [modeScroll, statusLabel, micRow, bottom])
        main.axis = .vertical
        main.spacing = 8
        main.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(main)
        NSLayoutConstraint.activate([
            main.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            main.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            main.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            main.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
            modeScroll.heightAnchor.constraint(equalToConstant: 34),
            statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            bottom.heightAnchor.constraint(equalToConstant: 44),
        ])
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // resume a dictation that was started before the keyboard was hidden
        let status = Store.d.string(forKey: Store.status) ?? "idle"
        if let s = Store.d.string(forKey: Store.session), !s.isEmpty, s == sessionID || sessionID.isEmpty,
           status == "recording" || status == "processing" {
            sessionID = s
            state = status == "recording" ? .recording : .processing
            startPolling()
        }
        render()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        poller?.invalidate()
    }

    // MARK: actions

    private func micTapped() {
        switch state {
        case .idle: begin(edit: false)
        case .recording: send("stop|\(sessionID)"); state = .processing
        case .processing: break
        }
    }

    private func begin(edit: Bool) {
        guard hasFullAccess else {
            statusLabel.text = "設定 → 一般 → キーボード → Koe で「フルアクセスを許可」をオンにしてください"
            return
        }
        if edit, (Store.d.string(forKey: Store.lastResult) ?? "").isEmpty {
            statusLabel.text = "修正できる文章がまだありません"
            return
        }
        sessionID = UUID().uuidString
        isEdit = edit
        let mode = Store.currentMode
        if Store.appIsWarm {
            send("start|\(sessionID)|\(mode.rawValue)|\(edit ? 1 : 0)")
        } else {
            var c = URLComponents(string: "koe://record")!
            c.queryItems = [
                .init(name: "id", value: sessionID),
                .init(name: "mode", value: mode.rawValue),
                .init(name: "edit", value: edit ? "1" : "0"),
            ]
            openURL(c.url!)
        }
        Store.d.set("", forKey: Store.partial)
        state = .recording
        startPolling()
    }

    private func cancel() {
        if state != .idle { send("cancel|\(sessionID)") }
        poller?.invalidate()
        state = .idle
    }

    private func send(_ command: String) {
        Store.d.set(command, forKey: Store.command)
    }

    private func startPolling() {
        poller?.invalidate()
        poller = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        guard Store.d.string(forKey: Store.session) == sessionID else { return }
        let status = Store.d.string(forKey: Store.status) ?? ""
        switch status {
        case "recording":
            let partial = Store.d.string(forKey: Store.partial) ?? ""
            statusLabel.text = partial.isEmpty ? "聞き取り中… 話し終わったら「完了」" : partial
        case "processing":
            if state != .processing { state = .processing }
        case "done":
            poller?.invalidate()
            let text = Store.d.string(forKey: Store.result) ?? ""
            if isEdit { removeLastInserted() }
            textDocumentProxy.insertText(text)
            Store.d.set(text, forKey: Store.lastResult)
            Store.d.set("idle", forKey: Store.status)
            state = .idle
            statusLabel.text = "入力しました"
        case "error":
            poller?.invalidate()
            state = .idle
            statusLabel.text = Store.d.string(forKey: Store.errorMessage) ?? "エラーが起きました"
            Store.d.set("idle", forKey: Store.status)
        default: break
        }
    }

    /// Speak-to-edit replaces the text Koe inserted last, if it is still right before the cursor.
    private func removeLastInserted() {
        let last = Store.d.string(forKey: Store.lastResult) ?? ""
        guard !last.isEmpty, (textDocumentProxy.documentContextBeforeInput ?? "").hasSuffix(last) else { return }
        for _ in 0..<last.count { textDocumentProxy.deleteBackward() }
    }

    /// Keyboard extensions cannot call UIApplication.open directly; reach it through the responder chain.
    private func openURL(_ url: URL) {
        var responder: UIResponder? = self
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        while let r = responder {
            if r is UIApplication, r.responds(to: selector) {
                typealias Open = @convention(c) (AnyObject, Selector, URL, [AnyHashable: Any], Any?) -> Void
                let imp = r.method(for: selector)
                unsafeBitCast(imp, to: Open.self)(r, selector, url, [:], nil)
                return
            }
            responder = r.next
        }
        statusLabel.text = "Koeアプリを開いて🎤をもう一度押してください"
    }

    // MARK: rendering

    private func render() {
        guard isViewLoaded else { return }
        let current = Store.currentMode
        for (mode, b) in modeButtons {
            let on = mode == current
            b.backgroundColor = on ? .systemBlue : .secondarySystemBackground
            b.setTitleColor(on ? .white : .label, for: .normal)
        }
        globeButton.isHidden = !needsInputModeSwitchKey
        switch state {
        case .idle:
            micButton.setTitle("🎤", for: .normal)
            micButton.backgroundColor = .systemBlue
            micButton.isEnabled = true
            cancelButton.isHidden = true
            editButton.isHidden = false
            if statusLabel.text?.isEmpty ?? true { statusLabel.text = "🎤を押して話す（\(current.label)）" }
        case .recording:
            micButton.setTitle("完了", for: .normal)
            micButton.titleLabel?.font = .boldSystemFont(ofSize: 17)
            micButton.backgroundColor = .systemRed
            micButton.isEnabled = true
            cancelButton.isHidden = false
            editButton.isHidden = true
            statusLabel.text = isEdit ? "修正したい内容を話してください" : "聞き取り中… 話し終わったら「完了」"
        case .processing:
            micButton.setTitle("…", for: .normal)
            micButton.backgroundColor = .systemGray
            micButton.isEnabled = false
            cancelButton.isHidden = false
            editButton.isHidden = true
            statusLabel.text = "AIが整えています…"
        }
        if state == .idle { micButton.titleLabel?.font = .systemFont(ofSize: 30) }
    }

    private func chip(_ title: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 14)
        b.contentEdgeInsets = UIEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        b.layer.cornerRadius = 15
        return b
    }

    private func key(_ title: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 16)
        b.setTitleColor(.label, for: .normal)
        b.backgroundColor = .secondarySystemBackground
        b.layer.cornerRadius = 8
        return b
    }
}
