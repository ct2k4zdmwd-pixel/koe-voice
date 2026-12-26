import KanaKanjiConverterModuleWithDefaultDictionary
import UIKit

/// The Koe keyboard: a full Japanese (romaji kana-kanji) / English / symbol keyboard with
/// AI voice input, speak-to-edit and Ask built in, so it can replace the stock keyboard.
///
/// Privacy: typed text and kana-kanji conversion stay on the device (this extension has no
/// network code). Only voice requests the user starts are sent, by the Koe app, to the AI.
///
/// It cannot use the microphone itself (iOS rule), so for voice it asks the Koe app to record:
/// directly when the app is already warm in the background, otherwise by opening it.
final class KeyboardViewController: UIInputViewController, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }

    // MARK: typing state
    private enum Layer { case flick, japanese, english, symbols }
    /// Which kana layout the user prefers: 12-key flick (default) or romaji QWERTY.
    private var kanaLayer: Layer = Store.d.string(forKey: "kanaLayout") == "romaji" ? .japanese : .flick {
        didSet { Store.d.set(kanaLayer == .japanese ? "romaji" : "flick", forKey: "kanaLayout") }
    }
    private lazy var layer: Layer = kanaLayer
    private lazy var lettersLayer: Layer = kanaLayer     // where the symbol layer returns to
    /// Text of the current composition that is already in the document. Kana are inserted as real
    /// text (not "marked text"), so they appear immediately in every app, including Notion.
    private var shown = ""
    private var shifted = false
    private let converter = Converter()
    private var candidates: [Candidate] = []

    // MARK: voice state
    private enum VoiceState { case idle, recording, processing }
    private var voice: VoiceState = .idle { didSet { renderVoice() } }
    private var sessionID = ""
    private var kind = "0"   // 0 dictation, 1 speak-to-edit, 2 ask
    private var answer = ""
    private var poller: Timer?

    // MARK: views
    private let topBar = UIView()
    private let toolScroll = UIScrollView()
    private let toolStack = UIStackView()
    private let candidateScroll = UIScrollView()
    private let candidateStack = UIStackView()
    private let keyArea = UIStackView()
    private let overlay = UIView()
    private let statusLabel = UILabel()
    private let doneButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let answerView = UITextView()
    private let answerButtons = UIStackView()
    private let piiButtons = UIStackView()
    private var showingPII = false
    private var modeButtons: [Mode: UIButton] = [:]
    private lazy var engineChip = chip("✨ Claude")
    private var deleteTimer: Timer?

    // MARK: colors
    private let keyColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.42, alpha: 1) : .white }
    private let specialColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.26, alpha: 1) : UIColor(white: 0.70, alpha: 1) }
    private let pressedColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.55, alpha: 1) : UIColor(white: 0.85, alpha: 1) }

    // MARK: lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        DispatchQueue.global(qos: .background).async { Housekeeping.runIfDue() }
        let h = view.heightAnchor.constraint(equalToConstant: 292)
        h.priority = .init(999)
        h.isActive = true

        buildTopBar()
        keyArea.axis = .vertical
        keyArea.spacing = 9
        keyArea.distribution = .fillEqually
        buildOverlay()

        for v in [topBar, keyArea, overlay] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 40),
            keyArea.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            keyArea.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3),
            keyArea.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
            keyArea.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            overlay.topAnchor.constraint(equalTo: topBar.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        buildKeys()
        renderTopBar()
        renderVoice()
        converter.warmUp()
    }

    /// Fields for personal information. Apps mark them with a content type (the same hint AutoFill uses).
    private var isPrivateField: Bool {
        let proxy = textDocumentProxy
        if proxy.isSecureTextEntry == true { return true }
        if let t = proxy.textContentType ?? nil {
            var sensitive: Set<UITextContentType> = [
                .name, .namePrefix, .givenName, .middleName, .familyName, .nameSuffix, .nickname,
                .username, .password, .newPassword, .oneTimeCode,
                .emailAddress, .telephoneNumber,
                .fullStreetAddress, .streetAddressLine1, .streetAddressLine2, .addressCity, .addressState,
                .addressCityAndState, .sublocality, .postalCode, .countryName,
                .creditCardNumber, .organizationName, .jobTitle, .location,
            ]
            sensitive.formUnion([.birthdate, .birthdateDay, .birthdateMonth, .birthdateYear,
                                 .creditCardName, .creditCardGivenName, .creditCardFamilyName,
                                 .creditCardSecurityCode, .creditCardExpiration, .creditCardType])
            if sensitive.contains(t) { return true }
        }
        return [.phonePad, .namePhonePad, .emailAddress].contains(proxy.keyboardType ?? .default)
    }

    /// In personal-information fields: hand over to the next keyboard (stock Japanese), or if
    /// the user turned that off, stay but disable AI voice tools and conversion learning.
    private func applyPrivacy() {
        let priv = isPrivateField
        converter.learning = !priv
        privateMode = priv
        if priv && Store.autoSwitchInPrivateFields && voice == .idle {
            commitRaw()
            advanceToNextInputMode()
        }
        renderTopBar()
    }

    private var privateMode = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuildModeChips()
        haptic.prepare()
        applyPrivacy()
        // resume a dictation that was started before the keyboard was hidden (e.g. after opening the app)
        let status = Store.d.string(forKey: Store.status) ?? "idle"
        if let s = Store.d.string(forKey: Store.session), !s.isEmpty, s == sessionID || sessionID.isEmpty,
           status == "recording" || status == "processing" {
            sessionID = s
            voice = status == "recording" ? .recording : .processing
            startPolling()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        poller?.invalidate()
        deleteTimer?.invalidate()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if isPrivateField != privateMode { applyPrivacy() }
        // the host app cleared the field (e.g. message sent): drop our composition
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let cleared = before.isEmpty && (textDocumentProxy.documentContextAfterInput ?? "").isEmpty
        // the host app cleared the field, or the cursor moved away from what we were composing
        if converter.isComposing, cleared || (!before.isEmpty && !before.hasSuffix(shown)) {
            shown = ""
            converter.reset()
            candidates = []
            renderTopBar()
        }
    }

    // MARK: top bar (tools or conversion candidates)

    private func buildTopBar() {
        for (scroll, stack) in [(toolScroll, toolStack), (candidateScroll, candidateStack)] {
            scroll.showsHorizontalScrollIndicator = false
            stack.axis = .horizontal
            stack.spacing = 6
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(stack)
            scroll.translatesAutoresizingMaskIntoConstraints = false
            topBar.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: topBar.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            ])
        }
        engineChip.addAction(UIAction { [weak self] _ in self?.switchEngine() }, for: .touchUpInside)
        engineChip.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.modelActions() ?? [])
        }])
        toolStack.addArrangedSubview(engineChip)
        let ask = chip("💬 質問")
        ask.addAction(UIAction { [weak self] _ in self?.beginVoice(kind: "2") }, for: .touchUpInside)
        let edit = chip("✏️ 声で修正")
        edit.addAction(UIAction { [weak self] _ in self?.beginVoice(kind: "1") }, for: .touchUpInside)
        let addWord = chip("📖 辞書に追加")
        addWord.addAction(UIAction { [weak self] _ in self?.addSelectionToDictionary() }, for: .touchUpInside)
        toolStack.addArrangedSubview(ask)
        toolStack.addArrangedSubview(edit)
        toolStack.addArrangedSubview(addWord)
        let sep = UIView()
        sep.backgroundColor = .separator
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 20).isActive = true
        toolStack.addArrangedSubview(sep)
        rebuildModeChips()
    }

    /// Moves to the next AI that is ready: built-in, Gemini, Claude.
    private func switchEngine() {
        guard let next = Engine.next else {
            flash("ほかのAIはまだ使えません。Koeアプリの「AI」で準備できます")
            return
        }
        Engine.select(next.selectedModel)
        haptic.impactOccurred()
        renderTopBar()
    }

    /// Long press on the AI button: pick an exact model among the AIs that are ready.
    private func modelActions() -> [UIAction] {
        let current = Engine.current.selectedModel
        return Engine.models.filter { Engine.engine(of: $0.id).isReady }.map { m in
            UIAction(title: m.label, state: m.id == current ? .on : .off) { [weak self] _ in
                Engine.select(m.id)
                self?.renderTopBar()
            }
        }
    }

    /// Mode chips (built-in + the user's custom modes). Rebuilt when the keyboard appears.
    private func rebuildModeChips() {
        modeButtons.values.forEach { $0.removeFromSuperview() }
        modeButtons = [:]
        for mode in Mode.allCases {
            let b = chip(mode.isCustom ? "⭐️ " + mode.label : mode.label)
            b.addAction(UIAction { [weak self] _ in Store.currentMode = mode; self?.renderTopBar() }, for: .touchUpInside)
            modeButtons[mode] = b
            toolStack.addArrangedSubview(b)
        }
    }

    private var candidateButtons: [UIButton] = []
    private let pendingLabel = UILabel()
    private var letterKeys: [(button: UIButton, char: String)] = []
    private weak var shiftKey: KeyButton?
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private func renderTopBar() {
        let composing = converter.isComposing
        toolScroll.isHidden = composing
        candidateScroll.isHidden = !composing
        if composing {
            if candidateButtons.isEmpty {
                pendingLabel.textColor = .secondaryLabel
                candidateStack.addArrangedSubview(pendingLabel)
                for i in 0..<12 {
                    let b = UIButton(type: .system)
                    b.setTitleColor(.label, for: .normal)
                    b.titleLabel?.font = .systemFont(ofSize: 18, weight: i == 0 ? .semibold : .regular)
                    b.contentEdgeInsets = UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
                    b.addAction(UIAction { [weak self] _ in
                        guard let self, i < self.candidates.count else { return }
                        self.pick(self.candidates[i])
                    }, for: .touchUpInside)
                    candidateButtons.append(b)
                    candidateStack.addArrangedSubview(b)
                }
            }
            let list = Array(candidates.prefix(candidateButtons.count))
            pendingLabel.text = converter.display
            pendingLabel.isHidden = !list.isEmpty
            for (i, b) in candidateButtons.enumerated() {
                if i < list.count {
                    UIView.performWithoutAnimation {
                        b.setTitle(list[i].text, for: .normal)
                        b.layoutIfNeeded()
                    }
                    b.isHidden = false
                } else {
                    b.isHidden = true
                }
            }
            candidateScroll.contentOffset = .zero
        } else {
            UIView.performWithoutAnimation {
                engineChip.setTitle(Engine.current.chipTitle, for: .normal)
                engineChip.layoutIfNeeded()
            }
            let current = Store.currentMode
            for (mode, b) in modeButtons {
                let on = mode.rawValue == current.rawValue
                b.backgroundColor = on ? .systemBlue : specialColor.withAlphaComponent(0.5)
                b.setTitleColor(on ? .white : .label, for: .normal)
            }
        }
    }

    // MARK: keys

    private func rows() -> [[String]] {
        func chars(_ s: String) -> [String] { s.map(String.init) }
        switch layer {
        case .japanese:
            return [chars("qwertyuiop"),
                    chars("asdfghjkl") + ["ー"],
                    ["、"] + chars("zxcvbnm") + ["。", "⌫"],
                    ["🌐", "123", "⇆", "ABC", "🎤", "空白", "改行"]]
        case .flick:
            return [["123", "あ", "か", "さ", "⌫"],
                    ["ABC", "た", "な", "は", "空白"],
                    ["ローマ字", "ま", "や", "ら", "🎤"],
                    ["🌐", "゛゜小", "わ", "、。", "改行"]]
        case .english:
            let c = { (s: String) in chars(self.shifted ? s.uppercased() : s) }
            return [c("qwertyuiop"), c("asdfghjkl"),
                    ["⇧"] + c("zxcvbnm") + ["⌫"],
                    ["🌐", "123", "あ", "🎤", "space", "改行"]]
        case .symbols:
            return [chars("1234567890"),
                    ["-", "/", ":", ";", "(", ")", "¥", "&", "@", "\""],
                    [".", ",", "?", "!", "'", "「", "」", "〜", "⌫"],
                    ["🌐", lettersLayer == .english ? "ABC" : "あ", "🎤", "空白", "改行"]]
        }
    }

    private static let specialKeys: Set<String> = ["🌐", "123", "ABC", "あ", "改行", "⇧", "⌫", "⇆", "ローマ字", "゛゜小", "、。"]

    /// Flick table: center, left, up, right, down.
    private static let flickTable: [String: [String]] = [
        "あ": ["あ", "い", "う", "え", "お"], "か": ["か", "き", "く", "け", "こ"],
        "さ": ["さ", "し", "す", "せ", "そ"], "た": ["た", "ち", "つ", "て", "と"],
        "な": ["な", "に", "ぬ", "ね", "の"], "は": ["は", "ひ", "ふ", "へ", "ほ"],
        "ま": ["ま", "み", "む", "め", "も"], "や": ["や", "「", "ゆ", "」", "よ"],
        "ら": ["ら", "り", "る", "れ", "ろ"], "わ": ["わ", "を", "ん", "ー", ""],
        "、。": ["、", "。", "？", "！", "…"],
    ]

    /// ゛゜小 cycles the last kana through these forms.
    private static let modifierCycles: [[Character]] = {
        var c: [[Character]] = [["う", "ぅ", "ゔ"], ["つ", "っ", "づ"], ["は", "ば", "ぱ"], ["ひ", "び", "ぴ"],
                                ["ふ", "ぶ", "ぷ"], ["へ", "べ", "ぺ"], ["ほ", "ぼ", "ぽ"]]
        for pair in ["かが", "きぎ", "くぐ", "けげ", "こご", "さざ", "しじ", "すず", "せぜ", "そぞ",
                     "ただ", "ちぢ", "てで", "とど", "あぁ", "いぃ", "えぇ", "おぉ", "やゃ", "ゆゅ", "よょ", "わゎ"] {
            c.append(Array(pair))
        }
        return c
    }()

    private func buildFlickKeys() {
        for row in rows() {
            let stack = UIStackView()
            stack.axis = .horizontal
            stack.spacing = 6
            stack.distribution = .fillEqually
            for label in row {
                if let table = Self.flickTable[label] {
                    let k = FlickKeyButton(type: .custom)
                    k.setTitle(label == "、。" ? "、。?!" : label, for: .normal)
                    k.setTitleColor(.label, for: .normal)
                    k.titleLabel?.font = .systemFont(ofSize: label == "、。" ? 17 : 22)
                    k.baseColor = label == "、。" ? specialColor : keyColor
                    k.backgroundColor = k.baseColor
                    k.pressedColor = pressedColor
                    k.choices = table
                    k.onBegin = { [weak self] in
                        UIDevice.current.playInputClick()
                        self?.haptic.impactOccurred(intensity: 0.6)
                        self?.haptic.prepare()
                    }
                    k.onFlick = { [weak self] ch in if !ch.isEmpty { self?.typeKana(ch) } }
                    stack.addArrangedSubview(k)
                } else {
                    let b = makeKey(label)
                    if label == "🌐" && !needsInputModeSwitchKey { b.alpha = 0; b.isUserInteractionEnabled = false }
                    stack.addArrangedSubview(b)
                }
            }
            keyArea.addArrangedSubview(stack)
        }
    }

    private func buildKeys() {
        keyArea.arrangedSubviews.forEach { $0.removeFromSuperview() }
        letterKeys = []
        if layer == .flick { buildFlickKeys(); return }
        for row in rows() {
            let stack = UIStackView()
            stack.axis = .horizontal
            stack.spacing = 5
            var unit: UIView?
            for label in row {
                let b = makeKey(label)
                stack.addArrangedSubview(b)
                if layer == .english, label.count == 1, label.first!.isLetter { letterKeys.append((button: b as UIButton, char: label.lowercased())) }
                if label == "⇧" { shiftKey = b }
                if label == "🌐" { b.isHidden = !needsInputModeSwitchKey }
                switch label {
                case "空白", "space":
                    b.setContentHuggingPriority(.defaultLow, for: .horizontal)
                case _ where Self.specialKeys.contains(label) || label == "🎤":
                    let w: CGFloat = label == "改行" ? 1.9 : (label == "🎤" ? 1.6 : 1.35)
                    if let u = unit { b.widthAnchor.constraint(equalTo: u.widthAnchor, multiplier: w).isActive = true }
                    else { b.widthAnchor.constraint(equalToConstant: 34 * w).isActive = true }
                default:
                    if let u = unit { b.widthAnchor.constraint(equalTo: u.widthAnchor).isActive = true } else { unit = b }
                }
            }
            if layer == .english, row.first?.lowercased() == "a" {
                stack.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
                stack.isLayoutMarginsRelativeArrangement = true
            }
            keyArea.addArrangedSubview(stack)
        }
    }

    private func makeKey(_ label: String) -> KeyButton {
        let b = KeyButton(type: .custom)
        b.setTitle(label, for: .normal)
        b.setTitleColor(.label, for: .normal)
        let special = Self.specialKeys.contains(label)
        b.titleLabel?.font = .systemFont(ofSize: label.count == 1 && !special ? 22 : 15)
        var base: UIColor = special ? specialColor : keyColor
        if label == "🎤" { base = .systemBlue; b.setTitleColor(.white, for: .normal) }
        if label == "⇧" && shifted { base = keyColor }
        b.baseColor = base
        b.backgroundColor = base
        let pressed = pressedColor
        b.addAction(UIAction { [weak self, weak b] _ in
            if label != "🎤" { b?.backgroundColor = pressed }
            UIDevice.current.playInputClick()
            self?.haptic.impactOccurred(intensity: 0.6)
            self?.haptic.prepare()
        }, for: .touchDown)
        b.addAction(UIAction { [weak b] _ in b?.backgroundColor = b?.baseColor }, for: [.touchUpInside, .touchUpOutside, .touchCancel])

        if label == "空白" || label == "space" {
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(spaceHeld(_:)))
            hold.minimumPressDuration = 0.45
            b.addGestureRecognizer(hold)
            let drag = UIPanGestureRecognizer(target: self, action: #selector(spaceDragged(_:)))
            drag.cancelsTouchesInView = false
            b.addGestureRecognizer(drag)
            hold.require(toFail: drag)
        }

        switch label {
        case "🌐":
            b.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        case "⌫":
            b.addAction(UIAction { [weak self] _ in self?.startDeleting() }, for: .touchDown)
            b.addAction(UIAction { [weak self] _ in self?.deleteTimer?.invalidate() }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        default:
            // characters fire on touch-down so typing feels instant
            let onRelease: Set<String> = ["🎤", "123", "ABC", "あ", "⇧", "空白", "space", "⇆", "ローマ字"]
            b.addAction(UIAction { [weak self, weak b] _ in
                self?.tap(b?.currentTitle ?? label)
            }, for: onRelease.contains(label) ? .touchUpInside : .touchDown)
        }
        return b
    }

    /// Updates letter titles in place instead of rebuilding every key.
    private func setShift(_ on: Bool) {
        shifted = on
        UIView.performWithoutAnimation {
            for (b, c) in letterKeys { b.setTitle(on ? c.uppercased() : c, for: .normal) }
        }
        if let s = shiftKey {
            s.baseColor = on ? keyColor : specialColor
            s.backgroundColor = s.baseColor
        }
    }

    private func tap(_ key: String) {
        switch key {
        case "123":
            if layer != .symbols { lettersLayer = layer }
            layer = .symbols; buildKeys()
        case "ABC": commitRaw(); layer = .english; lettersLayer = .english; buildKeys()
        case "あ": layer = kanaLayer; lettersLayer = kanaLayer; buildKeys()
        case "⇆": commitRaw(); kanaLayer = .flick; layer = .flick; lettersLayer = .flick; buildKeys()
        case "ローマ字": commitRaw(); kanaLayer = .japanese; layer = .japanese; lettersLayer = .japanese; buildKeys()
        case "゛゜小": cycleModifier()
        case "⇧": setShift(!shifted)
        case "🎤": beginVoice(kind: "0")
        case "空白", "space": space()
        case "改行": returnKey()
        default: type(key)
        }
    }

    private func type(_ s: String) {
        if layer == .japanese || layer == .flick {
            switch s {
            case "、", "。": converter.composing.insertAtCursorPosition(s, inputStyle: .direct)
            case "ー": converter.composing.insertAtCursorPosition("-", inputStyle: .roman2kana)
            default: converter.composing.insertAtCursorPosition(s, inputStyle: .roman2kana)
            }
            updateComposition()
        } else {
            commitRaw()
            textDocumentProxy.insertText(s)
            if shifted && layer == .english { setShift(false) }
        }
    }

    private func typeKana(_ s: String) {
        if "「」？！…".contains(s) && !converter.isComposing {
            textDocumentProxy.insertText(s); return
        }
        converter.composing.insertAtCursorPosition(s, inputStyle: .direct)
        updateComposition()
    }

    private func cycleModifier() {
        guard converter.isComposing, let last = converter.display.last,
              let cycle = Self.modifierCycles.first(where: { $0.contains(last) }),
              let i = cycle.firstIndex(of: last) else { return }
        let next = cycle[(i + 1) % cycle.count]
        converter.composing.deleteBackwardFromCursorPosition(count: 1)
        converter.composing.insertAtCursorPosition(String(next), inputStyle: .direct)
        updateComposition()
    }

    private var holdToTalk = false

    /// Hold the space bar to talk, release to finish (when the Koe app is already listening in the background).
    @objc private func spaceHeld(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            guard voice == .idle else { return }
            holdToTalk = Store.appIsWarm
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            beginVoice(kind: "0")
        case .ended, .cancelled:
            if holdToTalk, voice == .recording {
                send("stop|\(sessionID)")
                voice = .processing
            }
            holdToTalk = false
        default: break
        }
    }

    private var spaceDragging = false
    private var dragAnchor: CGFloat = 0

    /// Slide along the space bar to move the cursor, like the stock keyboard.
    @objc private func spaceDragged(_ g: UIPanGestureRecognizer) {
        let x = g.translation(in: g.view).x
        switch g.state {
        case .began:
            spaceDragging = true
            dragAnchor = 0
            commitRaw()
        case .changed:
            let step: CGFloat = 9
            let n = Int((x - dragAnchor) / step)
            if n != 0 {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: n)
                dragAnchor += CGFloat(n) * step
                UISelectionFeedbackGenerator().selectionChanged()
            }
        default:
            DispatchQueue.main.async { self.spaceDragging = false }
        }
    }

    private func space() {
        guard !spaceDragging else { return }
        if converter.isComposing {
            if let first = candidates.first { pick(first) } else { commitRaw() }
        } else {
            textDocumentProxy.insertText(" ")
        }
    }

    private func returnKey() {
        if converter.isComposing { commitRaw() } else { textDocumentProxy.insertText("\n") }
    }

    private func startDeleting() {
        deleteOnce()
        deleteTimer?.invalidate()
        deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { _ in self?.deleteOnce() }
        }
    }

    private func deleteOnce() {
        if converter.isComposing {
            converter.composing.deleteBackwardFromCursorPosition(count: 1)
            if converter.isComposing { updateComposition() } else { clearMarked(); converter.reset(); candidates = []; renderTopBar() }
        } else {
            textDocumentProxy.deleteBackward()
        }
    }

    // MARK: composition

    private func updateComposition() {
        replaceShown(with: converter.display)
        renderTopBar()
        converter.requestCandidates { [weak self] list in
            self?.candidates = list
            self?.renderTopBar()
        }
    }

    private func pick(_ c: Candidate) {
        commitText(c.text)
        converter.commit(c)
        candidates = []
        if converter.isComposing { updateComposition() } else { renderTopBar() }
    }

    /// Commits the kana as typed, without conversion.
    private func commitRaw() {
        guard converter.isComposing else { return }
        commitText(converter.display)
        converter.reset()
        candidates = []
        renderTopBar()
    }

    private func commitText(_ text: String) {
        replaceShown(with: text)
        shown = ""
    }

    private func clearMarked() {
        replaceShown(with: "")
    }

    /// Changes the composition text in the document by deleting and inserting only what differs.
    private func replaceShown(with text: String) {
        let common = zip(shown, text).prefix { $0 == $1 }.count
        for _ in 0..<(shown.count - common) { textDocumentProxy.deleteBackward() }
        let add = String(text.dropFirst(common))
        if !add.isEmpty { textDocumentProxy.insertText(add) }
        shown = text
    }

    // MARK: voice overlay

    private func buildOverlay() {
        overlay.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.12, alpha: 0.98) : UIColor(white: 0.94, alpha: 0.98) }
        overlay.isHidden = true

        statusLabel.font = .systemFont(ofSize: 16)
        statusLabel.textColor = .label
        statusLabel.numberOfLines = 4
        statusLabel.textAlignment = .center
        statusLabel.lineBreakMode = .byTruncatingHead

        doneButton.setTitle("完了", for: .normal)
        doneButton.titleLabel?.font = .boldSystemFont(ofSize: 18)
        doneButton.setTitleColor(.white, for: .normal)
        doneButton.backgroundColor = .systemRed
        doneButton.layer.cornerRadius = 40
        doneButton.widthAnchor.constraint(equalToConstant: 80).isActive = true
        doneButton.heightAnchor.constraint(equalToConstant: 80).isActive = true
        doneButton.addAction(UIAction { [weak self] _ in
            guard let self, self.voice == .recording else { return }
            self.send("stop|\(self.sessionID)")
            self.voice = .processing
        }, for: .touchUpInside)

        cancelButton.setTitle("やめる", for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 15)
        cancelButton.addAction(UIAction { [weak self] _ in self?.cancelVoice() }, for: .touchUpInside)

        answerView.isEditable = false
        answerView.font = .systemFont(ofSize: 16)
        answerView.backgroundColor = keyColor
        answerView.layer.cornerRadius = 8
        answerView.isHidden = true
        let insert = UIButton(type: .system)
        insert.setTitle("入力する", for: .normal)
        insert.setTitleColor(.white, for: .normal)
        insert.backgroundColor = .systemBlue
        insert.layer.cornerRadius = 8
        insert.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.textDocumentProxy.insertText(self.answer)
            Store.d.set(self.answer, forKey: Store.lastResult)
            self.closeOverlay()
        }, for: .touchUpInside)
        let close = UIButton(type: .system)
        close.setTitle("閉じる", for: .normal)
        close.backgroundColor = specialColor
        close.setTitleColor(.label, for: .normal)
        close.layer.cornerRadius = 8
        close.addAction(UIAction { [weak self] _ in self?.closeOverlay() }, for: .touchUpInside)
        answerButtons.addArrangedSubview(close)
        answerButtons.addArrangedSubview(insert)
        answerButtons.spacing = 8
        answerButtons.distribution = .fillEqually
        answerButtons.isHidden = true
        answerButtons.heightAnchor.constraint(equalToConstant: 40).isActive = true

        // privacy warning: personal info found, nothing was sent
        func piiButton(_ title: String, primary: Bool, _ action: @escaping () -> Void) -> UIButton {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 15, weight: primary ? .semibold : .regular)
            b.setTitleColor(primary ? .white : .label, for: .normal)
            b.backgroundColor = primary ? .systemBlue : specialColor
            b.layer.cornerRadius = 8
            b.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return b
        }
        piiButtons.addArrangedSubview(piiButton("やめる", primary: false) { [weak self] in self?.resolvePII(.cancel) })
        piiButtons.addArrangedSubview(piiButton("それでも送る", primary: false) { [weak self] in self?.resolvePII(.send) })
        piiButtons.addArrangedSubview(piiButton("AIなしで入力", primary: true) { [weak self] in self?.resolvePII(.insertRaw) })
        piiButtons.spacing = 8
        piiButtons.distribution = .fillEqually
        piiButtons.isHidden = true
        piiButtons.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let stack = UIStackView(arrangedSubviews: [statusLabel, doneButton, cancelButton, answerView, answerButtons, piiButtons])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: overlay.bottomAnchor, constant: -8),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            answerView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            answerView.heightAnchor.constraint(equalToConstant: 180),
            answerButtons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            piiButtons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func renderVoice() {
        guard isViewLoaded else { return }
        let showingAnswer = !answerView.isHidden
        overlay.isHidden = voice == .idle && !showingAnswer
        doneButton.isHidden = showingAnswer || voice == .idle
        cancelButton.isHidden = showingAnswer || voice == .idle
        statusLabel.isHidden = showingAnswer
        switch voice {
        case .idle: break
        case .recording:
            doneButton.isEnabled = true
            doneButton.backgroundColor = .systemRed
            doneButton.setTitle("完了", for: .normal)
            statusLabel.text = kind == "1" ? "修正したい内容を話してください" : kind == "2" ? "AIへの質問を話してください" : "聞き取り中…（\(Store.currentMode.label)）"
        case .processing:
            doneButton.isEnabled = false
            doneButton.backgroundColor = .systemGray
            doneButton.setTitle("…", for: .normal)
            statusLabel.text = kind == "2" ? "AIが考えています…" : "AIが整えています…"
        }
    }

    private func beginVoice(kind: String) {
        if privateMode {
            flash("個人情報の入力欄では、音声入力とAIは使えません")
            return
        }
        guard hasFullAccess else {
            flash("設定 → 一般 → キーボード → Koe で「フルアクセスを許可」をオンにしてください")
            return
        }
        if kind == "1", (Store.d.string(forKey: Store.lastResult) ?? "").isEmpty {
            flash("声で修正できる文章がまだありません")
            return
        }
        commitRaw()
        sessionID = UUID().uuidString
        self.kind = kind
        if kind == "2" {
            let proxy = textDocumentProxy
            let context = (proxy.selectedText?.isEmpty == false ? proxy.selectedText : proxy.documentContextBeforeInput) ?? ""
            Store.d.set(String(context.suffix(1500)), forKey: Store.askContext)
        }
        let mode = Store.currentMode
        Store.d.set("", forKey: Store.partial)
        if Store.appIsWarm {
            send("start|\(sessionID)|\(mode.rawValue)|\(kind)")
        } else {
            var c = URLComponents(string: "koe://record")!
            c.queryItems = [.init(name: "id", value: sessionID), .init(name: "mode", value: mode.rawValue), .init(name: "edit", value: kind)]
            openURL(c.url!)
        }
        voice = .recording
        startPolling()
    }

    private func cancelVoice() {
        if voice != .idle { send("cancel|\(sessionID)") }
        poller?.invalidate()
        voice = .idle
    }

    private func closeOverlay() {
        answerView.isHidden = true
        answerButtons.isHidden = true
        voice = .idle
        renderVoice()
    }

    private func flash(_ message: String) {
        statusLabel.text = message
        statusLabel.isHidden = false
        overlay.isHidden = false
        doneButton.isHidden = true
        cancelButton.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.voice == .idle, self.answerView.isHidden else { return }
            self.overlay.isHidden = true
        }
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
        switch Store.d.string(forKey: Store.status) ?? "" {
        case "recording":
            let partial = Store.d.string(forKey: Store.partial) ?? ""
            if !partial.isEmpty { statusLabel.text = partial }
        case "processing":
            if voice != .processing { voice = .processing }
        case "done":
            poller?.invalidate()
            let text = Store.d.string(forKey: Store.result) ?? ""
            Store.d.set("idle", forKey: Store.status)
            if kind == "2" {
                answer = text
                answerView.text = text
                answerView.isHidden = false
                answerButtons.isHidden = false
                voice = .idle
                return
            }
            if kind == "1" { removeLastInserted() }
            textDocumentProxy.insertText(text)
            Store.d.set(text, forKey: Store.lastResult)
            voice = .idle
            if let notice = Store.d.string(forKey: Store.notice) {
                Store.d.removeObject(forKey: Store.notice)
                flash(notice)
            }
        case "pii":
            guard !showingPII else { return }
            showingPII = true
            let reason = Store.d.string(forKey: Store.piiReason) ?? "個人情報"
            statusLabel.text = "⚠️ \(reason)が含まれているようなので、AIには送っていません。"
            statusLabel.isHidden = false
            overlay.isHidden = false
            doneButton.isHidden = true
            cancelButton.isHidden = true
            piiButtons.isHidden = false
        case "error":
            poller?.invalidate()
            voice = .idle
            flash(Store.d.string(forKey: Store.errorMessage) ?? "エラーが起きました")
            Store.d.set("idle", forKey: Store.status)
        default: break
        }
    }

    private enum PIIChoice { case cancel, send, insertRaw }

    private func resolvePII(_ choice: PIIChoice) {
        showingPII = false
        piiButtons.isHidden = true
        switch choice {
        case .cancel:
            send("cancel|\(sessionID)")
            poller?.invalidate()
            voice = .idle
        case .send:
            send("force|\(sessionID)")
            voice = .processing
            startPolling()
        case .insertRaw:
            let raw = Store.d.string(forKey: Store.result) ?? ""
            send("cancel|\(sessionID)")
            poller?.invalidate()
            if kind != "2" && kind != "1" { textDocumentProxy.insertText(raw) }
            voice = .idle
        }
    }

    /// Adds the selected word (a name, a term) to My Dictionary so voice input and AI spell it right.
    private func addSelectionToDictionary() {
        guard !privateMode else { return }
        let word = (textDocumentProxy.selectedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, word.count <= 30, !word.contains("\n") else {
            flash("辞書に入れたい言葉を選択してから押してください")
            return
        }
        var words = (Store.d.string(forKey: Store.dictionary) ?? "").split(separator: "\n").map(String.init)
        if words.contains(word) { flash("「\(word)」はもう辞書にあります"); return }
        words.append(word)
        Store.d.set(words.joined(separator: "\n"), forKey: Store.dictionary)
        flash("「\(word)」を辞書に追加しました")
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
        flash("Koeアプリを開いて🎤をもう一度押してください")
    }

    private func chip(_ title: String) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.setTitleColor(.label, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 14)
        b.contentEdgeInsets = UIEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        b.backgroundColor = specialColor.withAlphaComponent(0.5)
        b.layer.cornerRadius = 14
        return b
    }
}


/// A key whose shadow uses a cached path, so the GPU doesn't recompute it from the alpha mask every frame.
class KeyButton: UIButton {
    var baseColor: UIColor?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 6
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowRadius = 0
        isExclusiveTouch = false
    }

    required init?(coder: NSCoder) { fatalError() }

    private var shadowBounds = CGRect.zero
    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != shadowBounds {
            shadowBounds = bounds
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 6).cgPath
        }
    }
}


/// A 12-key flick key: tap for the center kana, flick left / up / right / down for the others.
/// A small bubble above the key shows which kana will be typed.
final class FlickKeyButton: KeyButton {
    var choices: [String] = []
    var pressedColor: UIColor?
    var onBegin: (() -> Void)?
    var onFlick: ((String) -> Void)?
    private var start = CGPoint.zero
    private var index = 0
    private let bubble = UILabel()

    private func direction(_ p: CGPoint) -> Int {
        let dx = p.x - start.x, dy = p.y - start.y
        guard hypot(dx, dy) > 18 else { return 0 }
        if abs(dx) > abs(dy) { return dx < 0 ? 1 : 3 }
        return dy < 0 ? 2 : 4
    }

    private func showBubble() {
        let text = index < choices.count ? choices[index] : ""
        guard index != 0, !text.isEmpty else { bubble.removeFromSuperview(); return }
        bubble.text = text
        bubble.font = .systemFont(ofSize: 26, weight: .medium)
        bubble.textAlignment = .center
        bubble.backgroundColor = .systemBlue
        bubble.textColor = .white
        bubble.layer.cornerRadius = 8
        bubble.layer.masksToBounds = true
        let w = max(bounds.width, 44)
        bubble.frame = CGRect(x: (bounds.width - w) / 2, y: -bounds.height - 4, width: w, height: bounds.height)
        if bubble.superview == nil { addSubview(bubble) }
        clipsToBounds = false
        superview?.superview?.clipsToBounds = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = touches.first?.location(in: self) ?? .zero
        index = 0
        backgroundColor = pressedColor
        onBegin?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let p = touches.first?.location(in: self) else { return }
        let d = direction(p)
        if d != index { index = d; showBubble() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        backgroundColor = baseColor
        bubble.removeFromSuperview()
        if index < choices.count { onFlick?(choices[index]) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        backgroundColor = baseColor
        bubble.removeFromSuperview()
    }
}
