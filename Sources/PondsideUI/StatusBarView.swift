import AppKit
import PondsideCore
import SheetMusicLayoutApple

/// The single always-on line of help and state at the bottom of the window:
/// compile indicator, the 2–3 most relevant actions, zoom and toolchain.
@MainActor
final class StatusBarView: NSView {
    private let dot = NSView()
    private let errorControls = NSStackView()
    private let previousErrorButton = NSButton()
    private let nextErrorButton = NSButton()
    var onPreviousError: () -> Void = {}
    var onNextError: () -> Void = {}
    private lazy var errorsCollapsed = errorControls.widthAnchor.constraint(equalToConstant: 0)
    private let statusLabel = StatusBarView.label(Theme.secondaryText)
    private let hintsLabel = StatusBarView.label(Theme.secondaryText.withAlphaComponent(0.8))
    private let rightLabel = StatusBarView.label(Theme.secondaryText)
    private var flashTask: Task<Void, Never>?
    private var baseStatus = ""
    private var rightText = ""
    private var inputText = ""
    private var engravingTask: Task<Void, Never>?
    private var isEngraving = false
    /// Background work besides engraving ("Rendering the mix..."), listed
    /// after the engraving status.
    private var activities: [String] = []
    /// Whether the dot pulses: engraving or any activity.
    private var isBusy = false
    /// Dots of each "..." drawn at full strength; 3 when not animating.
    private var ellipsisPhase = 3
    /// Shown while an agent works, next to what it is doing: cancels it.
    private let stopButton = NSButton()
    var onStopAgent: () -> Void = {}
    /// Collapses the button while hidden, so the hints don't leave a gap for it.
    private lazy var stopCollapsed = stopButton.widthAnchor.constraint(equalToConstant: 0)
    /// Pondside's own update, when there is one (`Updater`).
    private let updateBadge = UpdateBadge(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Theme.chrome.cgColor
        // A hard edge: nothing the bar holds may draw above or below it,
        // however long or multi-line the text it is given.
        clipsToBounds = true
        layer?.masksToBounds = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.toolTip = "Engraving status — clean, compiling, or errors — and, while it pulses, work running in the background."

        hintsLabel.lineBreakMode = .byTruncatingTail
        hintsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
        statusLabel.lineBreakMode = .byTruncatingTail

        let separator = NSBox()
        separator.boxType = .custom
        separator.borderWidth = 0
        separator.fillColor = Theme.separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        // HIG: a small, plain control beside the status it acts on, labelled in words.
        stopButton.title = "Stop Agent"
        stopButton.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: nil)
        stopButton.imagePosition = .imageLeading
        stopButton.isBordered = false
        stopButton.font = Theme.secondaryFont
        stopButton.contentTintColor = Theme.text
        stopButton.attributedTitle = NSAttributedString(string: "Stop Agent", attributes: [.font: Theme.secondaryFont, .foregroundColor: Theme.text])
        stopButton.toolTip = "Cancel the agent's work (⌘⌥.). What it already changed stays; ␣ e z undoes it."
        stopButton.setAccessibilityLabel("Stop the agent")
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        stopButton.isHidden = true
        stopCollapsed.isActive = true
        stopButton.refusesFirstResponder = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Plain, labelled actions beside the compile indicator, like Stop Agent.
        errorControls.orientation = .horizontal
        errorControls.spacing = 8
        errorControls.translatesAutoresizingMaskIntoConstraints = false
        for (button, title, symbol, action) in [
            (previousErrorButton, "Previous Error", "chevron.up", #selector(previousErrorClicked)),
            (nextErrorButton, "Next Error", "chevron.down", #selector(nextErrorClicked)),
        ] {
            button.title = title
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.isBordered = false
            button.font = Theme.secondaryFont
            button.contentTintColor = Theme.error
            button.attributedTitle = NSAttributedString(string: title,
                attributes: [.font: Theme.secondaryFont, .foregroundColor: Theme.text])
            button.setAccessibilityLabel(title)
            button.target = self
            button.action = action
            button.refusesFirstResponder = true
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            errorControls.addArrangedSubview(button)
        }
        previousErrorButton.toolTip = "Jump to the previous LilyPond error, including other score files (⇧⌘'). Wraps at the beginning."
        nextErrorButton.toolTip = "Jump to the next LilyPond error, including other score files (⌘'). Wraps at the end."
        previousErrorButton.isHidden = true
        nextErrorButton.isHidden = true
        errorControls.isHidden = true
        errorsCollapsed.isActive = true

        for v in [separator, dot, errorControls, statusLabel, stopButton, hintsLabel, updateBadge, rightLabel] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),

            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),

            errorControls.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            errorControls.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: errorControls.trailingAnchor, constant: 8),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.55),

            stopButton.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: 10),
            stopButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            hintsLabel.leadingAnchor.constraint(equalTo: stopButton.trailingAnchor, constant: 18),
            hintsLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            hintsLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateBadge.leadingAnchor, constant: -12),

            updateBadge.trailingAnchor.constraint(equalTo: rightLabel.leadingAnchor, constant: -14),
            updateBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            rightLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rightLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // Every line stays within the bar's height, and the right-hand
        // readout gives way before it can push past the leading edge.
        for v in [statusLabel, hintsLabel, rightLabel, errorControls, stopButton] as [NSView] {
            v.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 1).isActive = true
            v.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor).isActive = true
        }
        updateBadge.leadingAnchor.constraint(greaterThanOrEqualTo: stopButton.trailingAnchor, constant: 18).isActive = true
        rightLabel.setContentCompressionResistancePriority(.defaultLow + 2, for: .horizontal)
        rightLabel.lineBreakMode = .byTruncatingHead
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows or hides Stop Agent; no motion, it just appears (HIG: frequent, passive).
    func setAgentWorking(_ working: Bool) {
        guard stopButton.isHidden == working else { return }
        stopButton.isHidden = !working
        stopCollapsed.isActive = !working
    }

    func setErrorNavigationVisible(_ visible: Bool) {
        guard errorControls.isHidden == visible else { return }
        errorsCollapsed.isActive = false
        previousErrorButton.isHidden = !visible
        nextErrorButton.isHidden = !visible
        errorControls.isHidden = !visible
        errorsCollapsed.isActive = !visible
    }

    @objc private func previousErrorClicked() { onPreviousError() }
    @objc private func nextErrorClicked() { onNextError() }

    @objc private func stopClicked() { onStopAgent() }

    private static func label(_ color: NSColor) -> NSTextField {
        let l = StatusLine(labelWithString: "")
        l.font = Theme.secondaryFont
        l.textColor = color
        l.usesSingleLineMode = true
        l.maximumNumberOfLines = 1
        l.cell?.wraps = false
        l.cell?.isScrollable = false
        l.cell?.truncatesLastVisibleLine = true
        l.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    /// `stale`: the pages are the last session's engraving, from the cache.
    func set(status: CompileStatus, detail: String?, zoom: CGFloat, toolchain: String, note: String?, stale: Bool = false) {
        let color: NSColor
        switch status {
        case .idle: baseStatus = "Ready"; color = Theme.secondaryText
        case .noLilyPond: baseStatus = "LilyPond not found — run the Pondside installer, or brew install lilypond"; color = Theme.warning
        case .compiling: baseStatus = stale ? "Engraving fresh..." : "Engraving..."; color = Theme.accent
        case .clean(let ms): baseStatus = "Clean · \(ms) ms"; color = Theme.accent.withAlphaComponent(0.55)
        case .errors(let n): baseStatus = "\(n) error\(n == 1 ? "" : "s")" + (detail.map { " — \($0)" } ?? ""); color = Theme.error
        case .failed(let why): baseStatus = why; color = Theme.error
        }
        dot.layer?.backgroundColor = color.cgColor
        dot.setAccessibilityLabel(baseStatus)
        isEngraving = status == .compiling
        setBusy(isEngraving || !activities.isEmpty)
        renderStatus()
        statusLabel.toolTip = detail
        var right = "\(Int((zoom * 100).rounded()))%   \(toolchain)"
        if let note { right = note + "   " + right }
        rightText = right
        renderRight()
        rightLabel.toolTip = "Zoom: ⌘= / ⌘- / ⌘0 fit width. Toolchain: the LilyPond this score compiles with."
    }

    /// Background work besides engraving, each ending in "...": the
    /// mockup and mix renders, an agent finishing a patch.
    func setActivities(_ list: [String]) {
        guard list != activities else { return }
        activities = list
        setBusy(isEngraving || !activities.isEmpty)
        renderStatus()
    }

    /// While anything works the one dot pulses and every ellipsis fills in,
    /// as an indeterminate progress indicator (HIG Loading). Most renders
    /// take a few hundred milliseconds and come keystroke after keystroke,
    /// so the motion starts only once work runs past 300 ms (HIG Motion:
    /// little motion for frequent events); Reduce Motion keeps both still.
    private func setBusy(_ on: Bool) {
        guard on != isBusy else { return }
        isBusy = on
        engravingTask?.cancel()
        engravingTask = nil
        dot.layer?.removeAnimation(forKey: "pondside.engraving")
        ellipsisPhase = 3
        guard on, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        engravingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.3
            pulse.duration = 0.6
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.dot.layer?.add(pulse, forKey: "pondside.engraving")
            var phase = 0
            while !Task.isCancelled {
                self.ellipsisPhase = phase
                self.renderStatus()
                phase = (phase + 1) % 4
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    /// The status, then each activity. Every "..." keeps all three dots and
    /// only dims the ones not yet reached, so the width never changes.
    private func renderStatus() {
        guard flashTask == nil else { return }
        let items = [baseStatus] + activities
        let font = Theme.secondaryFont
        let text = NSMutableAttributedString()
        for (i, item) in items.enumerated() {
            if i > 0 { text.append(NSAttributedString(string: "   ", attributes: [.font: font])) }
            let animated = isBusy && item.hasSuffix("...")
            text.append(NSAttributedString(string: animated ? String(item.dropLast(3)) : item,
                                           attributes: [.font: font, .foregroundColor: Theme.secondaryText]))
            guard animated else { continue }
            for d in 0..<3 {
                let color = d < ellipsisPhase ? Theme.secondaryText : Theme.secondaryText.withAlphaComponent(0.25)
                text.append(NSAttributedString(string: ".", attributes: [.font: font, .foregroundColor: color]))
            }
        }
        statusLabel.attributedStringValue = text
    }

    /// Note-input state: the armed duration and any half-typed input.
    func setInput(armed: String?, buffer: String, completion: String? = nil) {
        var parts: [String] = []
        if let armed { parts.append("Next: \(armed)") }
        if !buffer.isEmpty { parts.append(buffer + "▏" + (completion.map { "\($0)  ⇥" } ?? "")) }
        inputText = parts.joined(separator: "   ")
        renderRight()
    }

    private var keyTarget = ""

    /// Where typed keys go: score, source, or SuperCollider.
    func setKeyTarget(_ target: String) {
        keyTarget = target
        renderRight()
    }

    private func renderRight() {
        var parts = [String]()
        if !keyTarget.isEmpty { parts.append("Keys → \(keyTarget)") }
        if keyTarget != "SuperCollider", !inputText.isEmpty { parts.append(inputText) }
        parts.append(rightText)
        rightLabel.stringValue = parts.joined(separator: "      ")
    }

    private var hints: [Hint] = []
    private var chordShowing = false
    private var keyLayer: (title: String, hints: [Hint])?
    private var tip: (keys: String, text: String)?
    private var tipTask: Task<Void, Never>?

    /// A tip from the previous editor must not hide the new editor's hints.
    func clearTeachingTip() {
        tipTask?.cancel()
        tip = nil
        renderHints()
    }

    private static var keyAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedSystemFont(ofSize: Theme.secondarySize, weight: .semibold), .foregroundColor: Theme.accent]
    }

    /// The contextual hints: each key in the accent colour, then what it does.
    func setHints(_ hints: [Hint]) {
        self.hints = hints
        renderHints()
    }

    /// While ⇧ is held in the score: the whole ⇧ keyLayer, in place of the hints.
    func showLayer(_ title: String, _ hints: [Hint]) {
        keyLayer = (title, hints)
        renderHints()
    }

    func endLayer() {
        guard keyLayer != nil else { return }
        keyLayer = nil
        renderHints()
    }

    /// A key just worth learning ("next time press ⇧C"): shown in place of
    /// the hints for a few seconds, the key highlighted.
    func teach(keys: String, _ text: String) {
        tip = (keys, text)
        renderHints()
        tipTask?.cancel()
        tipTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self else { return }
            self.tip = nil
            self.renderHints()
        }
    }

    private func renderHints() {
        guard !chordShowing else { return }
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: Theme.secondaryFont, .foregroundColor: Theme.secondaryText.withAlphaComponent(0.85)]
        let s = NSMutableAttributedString()
        if let tip {
            s.append(NSAttributedString(string: "Next time  ", attributes: [.font: Theme.secondaryFont, .foregroundColor: Theme.text]))
            s.append(NSAttributedString(string: tip.keys, attributes: Self.keyAttrs))
            s.append(NSAttributedString(string: "  " + tip.text, attributes: [.font: Theme.secondaryFont, .foregroundColor: Theme.text]))
            hintsLabel.attributedStringValue = s
            return
        }
        let list: [Hint]
        if let keyLayer {
            s.append(NSAttributedString(string: keyLayer.title + "   ", attributes: Self.keyAttrs))
            list = keyLayer.hints
        } else {
            list = hints
        }
        for (i, h) in list.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: keyLayer == nil ? "   ·   " : "    ", attributes: labelAttrs)) }
            s.append(NSAttributedString(string: h.keys, attributes: Self.keyAttrs))
            if !h.label.isEmpty { s.append(Self.withMusic(" " + h.label, attributes: labelAttrs)) }
        }
        // A note glyph must not make the line taller than the text's.
        if Self.bravura != nil {
            let font = Theme.secondaryFont
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            style.minimumLineHeight = ceil(font.ascender - font.descender + font.leading)
            style.maximumLineHeight = style.minimumLineHeight
            s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
        }
        hintsLabel.attributedStringValue = s
    }

    /// SMuFL's metronome note (stem up) for a 1/`denominator` step, from a
    /// whole to a 128th, after a thin space (the glyph has no side bearing);
    /// nil for other values, or without Bravura (it is
    /// registered on macOS 15 and later), so no box stands in for it.
    static func noteValue(denominator: Int) -> String? {
        guard Self.bravura != nil else { return nil }
        let points: [Int: UInt32] = [1: 0xECA2, 2: 0xECA3, 4: 0xECA5, 8: 0xECA7, 16: 0xECA9, 32: 0xECAB, 64: 0xECAD, 128: 0xECAF]
        return points[denominator].flatMap(Unicode.Scalar.init).map { "\u{2009}" + String(Character($0)) }
    }

    private static let bravura: NSFont? = {
        guard #available(macOS 15, *), BravuraFont.register else { return nil }
        // A metronome note fills about a staff's height: a little larger
        // than the text so its head matches a lowercase letter.
        return NSFont(name: "Bravura", size: Theme.secondarySize * 1.5)
    }()

    /// `text` in `attributes`, with SMuFL's private-use characters in Bravura.
    static func withMusic(_ text: String, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text, attributes: attributes)
        sparkles(in: s, attributes: attributes)
        guard let bravura else { return s }
        let ns = text as NSString
        var i = 0
        while i < ns.length {
            let r = ns.rangeOfComposedCharacterSequence(at: i)
            if let scalar = ns.substring(with: r).unicodeScalars.first, (0xE000...0xF8FF).contains(scalar.value) {
                s.addAttribute(.font, value: bravura, range: r)
            }
            i = r.upperBound
        }
        return s
    }

    /// ✨ in a hint draws as the SF sparkles in Pondside's accent, at the
    /// text's size, in place of the colour emoji.
    private static func sparkles(in s: NSMutableAttributedString, attributes: [NSAttributedString.Key: Any]) {
        let font = attributes[.font] as? NSFont ?? Theme.secondaryFont
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.accent]))
        guard let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "sparkles")?.withSymbolConfiguration(config)
        else { return }
        while case let r = (s.string as NSString).range(of: "✨"), r.location != NSNotFound {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: font.descender + 1, width: image.size.width, height: image.size.height)
            let a = NSMutableAttributedString(attachment: attachment)
            a.addAttributes(attributes, range: NSRange(location: 0, length: a.length))
            s.replaceCharacters(in: r, with: a)
        }
    }

    /// The chord hint bar: what was typed, and every key that can follow
    /// with its meaning. Learning is a side effect of use.
    func showChord(typed: String, continuations: [Keymap.Continuation]) {
        chordShowing = true
        let keyAttrs = Self.keyAttrs
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: Theme.secondaryFont, .foregroundColor: Theme.text]
        let groupAttrs: [NSAttributedString.Key: Any] = [.font: Theme.secondaryFont, .foregroundColor: Theme.secondaryText]
        let s = NSMutableAttributedString(string: typed + "   ", attributes: keyAttrs)
        for c in continuations {
            s.append(NSAttributedString(string: c.key == " " ? "␣" : String(c.key), attributes: keyAttrs))
            s.append(NSAttributedString(string: " " + (c.command == nil ? c.label + "…" : c.label) + "    ",
                                        attributes: c.command == nil ? groupAttrs : labelAttrs))
        }
        hintsLabel.attributedStringValue = s
    }

    func endChord() {
        chordShowing = false
        renderHints()
    }

    /// Shows a transient message in place of the status for a few seconds.
    func flash(_ message: String) {
        flashTask?.cancel()
        statusLabel.stringValue = message
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.flashTask = nil
            self.renderStatus()
        }
    }
}

/// A status-bar label that can only ever hold one line: line breaks, tabs
/// and other separators in whatever it is given (a LilyPond message, an
/// agent's reply, a hint) become spaces before they reach the cell.
@MainActor
private final class StatusLine: NSTextField {
    override var stringValue: String {
        get { super.stringValue }
        set { super.stringValue = Self.flatten(newValue) }
    }

    override var attributedStringValue: NSAttributedString {
        get { super.attributedStringValue }
        set {
            guard newValue.string.contains(where: Self.breaks) else {
                super.attributedStringValue = newValue
                return
            }
            let flat = NSMutableAttributedString(attributedString: newValue)
            let text = flat.string as NSString
            var i = text.length - 1
            while i >= 0 {
                let r = text.rangeOfComposedCharacterSequence(at: i)
                if Self.breaks(Character(text.substring(with: r))) {
                    flat.replaceCharacters(in: r, with: " ")
                }
                i = r.location - 1
            }
            super.attributedStringValue = flat
        }
    }

    private static func breaks(_ c: Character) -> Bool {
        c.isNewline || c == "\t"
    }

    private static func flatten(_ s: String) -> String {
        guard s.contains(where: breaks) else { return s }
        return String(s.map { breaks($0) ? " " : $0 })
    }
}
