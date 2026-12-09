import AppKit
import UniformTypeIdentifiers
import AVFoundation
import PondsideCore
import PondsideEngrave
import PondsideTiming
import PondsideBridge
import PondsideLexicon

/// One window: source and score side by side, a one-line status bar, and
/// bidirectional point-and-click between them. The score is an editor too:
/// keyboard note input turns into minimal text edits on the same undo stack.
@MainActor
final class DocumentWindowController: NSWindowController, NSWindowDelegate {
    let score: ScoreDocument
    private let editor = SourceEditorView(frame: .zero)
    private let canvas = ScoreCanvasView(frame: .zero)
    private let canvasScroll = NSScrollView()
    private let firstEngraving = EngravingPlaceholderView()
    private var editFeedback: EditRejectionFeedback?
    private var settingsPanel: EngravingSettingsPanel?
    var scoreSetupPanel: ScoreSetupPanel?
    private var player: AVAudioPlayer?
    /// The playback head: the audio's place in the score, ticked while the
    /// mockup or mix plays.
    private var playheadTimer: Timer?
    /// The score pane's transport (play/pause, stop, the time stamp).
    private let transport = TransportView()
    private var playbackSource: TransportView.Source = .mockup
    /// Paused: the player keeps its place and the head stays on the page.
    private var playbackPaused = false
    /// Where the selection starts, for the transport's stamp when not playing.
    private var selectionMoment: LensFraction?
    /// Transient navigation only; selecting different music returns to its onset.
    private var gridMoment: LensFraction?
    private var gridSelectionFile: URL?
    private var gridSelectionRanges: [Range<Int>] = []
    private var gridDenominator = 8
    private var optionGridHeld = false
    private var playheadTrack: PlayheadTrack?
    private var playheadStart: Double = 0
    private var playheadSystem: (page: Int, top: Double, bottom: Double)?
    /// The cue whose handler the patch pane last scrolled to while
    /// following the mix (`followPatchCue`).
    private var playheadPatchCue: String?
    private let editorPane = NSView()
    private let compilerOutput = CompilerOutputView(frame: .zero)
    private let cueInspector = CueInspectorView(frame: .zero)
    private lazy var lexiconBrowser: LexiconBrowserPane = {
        let pane = LexiconBrowserPane(frame: .zero)
        pane.model.project = score.url.deletingLastPathComponent()
        pane.model.onInsert = { [weak self] entry in self?.insertGraphic(entry) }
        return pane
    }()
    private var panes: PaneHost!
    private var firstResponderObservation: NSKeyValueObservation?
    private lazy var agentLogView = AgentLogView()
    /// The SuperCollider pane, once something has shown it.
    private var scPane: SuperColliderPane?
    private var help: HelpOverlay!
    private var chord = ChordRecognizer()
    /// The unattended agent finishing a patch migration, while it runs.
    private var agentHandle: AgentRun.Handle?
    /// Derive activity text from live work, rather than retaining the last
    /// progress message after a patch, graphics request or refactor ends.
    private var agentNote: String? {
        if agentWorking, let p = agentProgress {
            return p.total > 0 ? "\(p.label): \(p.fixed)/\(p.total) · \(p.doing)..." : "\(p.label) · \(p.doing)..."
        }
        return agentRender == nil ? nil : "Engraving the change..."
    }
    /// Meter probes still running (`MeterProbe`), shown as a status activity.
    private var meterProbes = 0
    /// The latest meter request: an older probe never applies its edit.
    private var meterRequest = 0
    /// The texts before and after the last `applyStructural` that changed
    /// anything, for a caller that registers its undo later.
    private var lastStructuralCommit: (expected: [URL: String], replacements: [URL: String])?
    /// An agent undo is checking the project before it restores files.
    private var agentUndoRunning = false
    private var agentProgress: AgentProgress?
    private let requestPopover = AgentRequestPopover()
    private var graphicsContextSnapshot: GraphicsContextCapture?
    private var graphicsContextTask: Task<JSONValue, Never>?
    private(set) var graphicsContextBuilds = 0

    private var generalAgentSheet: GeneralAgentSheet?
    private var deploymentRunning = false
    private var deploymentSheet: PerformanceDeploymentSheet?
    /// The agent conversation for requests from the lens, kept between them.
    private var requestSession: AgentSession?
    private var requestRunning = false
    /// The last request of each agent, so a follow-up from an answer goes
    /// to the same agent with the same context.
    private var lastGraphicsRequest: (agent: AgentRun, context: JSONValue, target: AgentRun.RequestTarget)?
    private var lastPatchRequest: (agent: AgentRun, patch: URL, context: JSONValue, general: Bool)?
    private var answerPanel: AnswerPanel?
    /// The pause after typing in the patch before the mix renders again.
    private var patchMixDebounce: Task<Void, Never>?
    /// Requests made while an agent worked, oldest first: each runs when the
    /// one before it is done, with the selection it was asked about.
    private var queuedRequests: [(label: String, run: () -> Void)] = []
    private var requestIdle: Task<Void, Never>?
    /// The patch agent's conversation (DESIGN.md §8): its own process and
    /// tools, so the score's agent stays lean. Its memory is the patch doc,
    /// so losing this conversation loses little.
    private var patchSession: AgentSession?
    private var patchIdle: Task<Void, Never>?
    /// Whether a legend page filled the view at the last scroll.
    private var legendWasInView = false
    private var coverWasInView = false
    /// The front matter the cover check last read (the hint bar reads it often).
    private var coverCheckedText: String?
    /// After a request changed the score, the work badge and the pulsing dot
    /// stay until an engraving that started after the agent's last write has
    /// finished, so the user sees the change land, not the old pages.
    private var agentRender: (written: Date, done: () -> Void)?
    private var agentRenderTimeout: Task<Void, Never>?
    /// The score's files as they were before the agent's last request, and
    /// the files it actually changed, as it left them.
    private var agentUndo: [URL: String]?
    private var agentAfter: [URL: String] = [:]
    /// The files the agent changed, so their external reloads don't add
    /// their own undo step (the whole request is one ⌘Z).
    private var agentChanged: Set<URL> = []
    private var agentWritesInFlight: Set<URL> = []
    /// The request's original engraving, marked range and diagnostics. Every
    /// MCP edit's check compares against this same baseline, so a multi-edit
    /// request cannot mistake an earlier partial edit for a clean result.
    private struct AgentBaseline {
        var pages: [EngravedPage]
        var section: GraphicSection
        var diagnostics: Set<String>
        /// The engraving before the latest one of changed source, and the
        /// source that latest one engraved: whether the agent's last edit
        /// changed the page at all.
        var previousPages: [EngravedPage]
        var engravedTexts: [String?]
    }
    private var agentBaseline: AgentBaseline? { didSet { graphicVerification = nil } }
    /// The scope check against `agentBaseline` for one engraving, built in
    /// the background: an agent polling `app.documents` while the person
    /// types must not compare every page on the main thread.
    private var graphicVerification: (generation: Int, engraved: Bool, task: Task<JSONValue?, Never>)?
    /// The single undo action that puts the agent's change back; it follows
    /// the active file so ⌘Z works from whichever file is showing.
    private final class AgentUndoCookie: @unchecked Sendable {
        weak var controller: DocumentWindowController?
        init(_ controller: DocumentWindowController) { self.controller = controller }
    }
    private var agentUndoCookie: AgentUndoCookie?
    private weak var agentUndoManager: UndoManager?
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private let statusBar = StatusBarView(frame: .zero)

    private var noteInput = NoteInput()
    private var unmeteredStart: Int?
    private var unmeteredOriginal = LensTime.common
    private var structureTask: Task<Void, Never>?
    private var structureSheet: StructuralMigrationSheet?

    private func finishUnmeteredBar() {
        guard unmeteredStart != nil, let last = targets().events.max(),
              let measure = StructuralEditing.measure(in: tree, at: tree.events[last].range.lowerBound),
              let block = LensBlockFinder.block(in: tree, at: tree.events[last].range.lowerBound) else { return }
        let oldEnd = measure.invocation.upperBound
        var next = StructuralEditing.measures(in: tree).first {
            $0.invocation.lowerBound >= oldEnd && block.range.contains($0.invocation.lowerBound)
        }
        if next == nil {
            do {
                guard applyStructural(try StructuralEditing.appendMeasure(after: measure.name, time: unmeteredOriginal, files: structuralFiles, root: score.root.url.path, validatingContract: !score.contractAudited), name: "Finish Unmetered Bar") else { return }
                // The structural definitions may have shifted the active root.
                if let current = StructuralEditing.measures(in: tree).first(where: { $0.name == measure.name }) {
                    next = StructuralEditing.measures(in: tree).first { $0.invocation.lowerBound >= current.invocation.upperBound }
                }
            } catch { structuralError(error); return }
        }
        guard let next, let first = tree.events.indices.first(where: { next.body.contains(tree.events[$0].range.lowerBound) }) else { return }
        unmeteredStart = first
        enteringNotes = StructuralEditing.emptyEntryFillers(in: tree, at: first) != nil
        selectEvents([first])
        statusBar.flash("Unmetered entry · next measure")
    }

    private var timelessCache: (keys: [ObjectIdentifier], names: Set<String>, musicFree: Set<String>)?

    /// The score's commands that take no time (`TimelessCommands`), cached
    /// until a file is reparsed.
    private var timelessCommands: Set<String> { commandTiming.names }

    /// The score's functions that take no music argument
    /// (`TimelessCommands.musicFree`): bars using them are still checked.
    private var musicFreeCommands: Set<String> { commandTiming.musicFree }

    private var commandTiming: (names: Set<String>, musicFree: Set<String>) {
        let keys = score.files.map { ObjectIdentifier($0.tree.root) }
        if let cache = timelessCache, cache.keys == keys { return (cache.names, cache.musicFree) }
        let trees = score.files.map(\.tree)
        let names = TimelessCommands.names(in: trees), musicFree = TimelessCommands.musicFree(in: trees)
        timelessCache = (keys, names, musicFree)
        return (names, musicFree)
    }

    private func toggleUnmetered() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.toggleUnmetered() }; return }
        synchronizeScoreSource()
        if unmeteredStart != nil {
            unmeteredStart = nil
        } else {
            guard StructuralEditing.isManaged(score.root.tree), let event = targets().events.first,
                  let measure = StructuralEditing.measure(in: tree, at: tree.events[event].range.lowerBound),
                  let meter = StructuralEditing.time(in: score.root.tree, name: measure.name),
                  let first = tree.events.indices.first(where: { measure.body.contains(tree.events[$0].range.lowerBound) }) else {
                statusBar.flash("Select a shared measure before enabling unmetered input")
                return
            }
            guard !StructuralEditing.needsInterpreter(in: tree, body: measure.body, timeless: timelessCommands) else {
                rejectEdit("Unmetered entry needs explicit durations here · edit generated timing in Source")
                return
            }
            unmeteredStart = first
            if StructuralEditing.emptyEntryFillers(in: tree, at: first) != nil { enteringNotes = true }
            unmeteredOriginal = meter
        }
        showLens(closesOnRender: false)
        statusBar.flash(unmeteredStart == nil ? "Metered entry" : "Unmetered entry · | finishes the bar · ⌥U exits")
    }

    /// A click on empty staff space: the event to insert after, and the
    /// octave of the clicked staff position, until the next note is typed.
    private struct MouseInsertion { var event: Int; var octave: Int }
    private var mouseInsertion: MouseInsertion?
    private var lens: (any NotationLensSession)?
    private var cachedLens: (source: SyntaxNode, structure: SyntaxNode, window: LensScoreWindow)?
    private let lensModelWorker = LensModelWorker()
    private var lensPreparation: Task<Void, Never>?
    private var lensPreparationRevision = 0
    private var lensSelectionAnchor: Int?
    private var pendingLensSteps: [Int] = []
    private var preparingLensNavigation = false
    private var navigationFollowTask: Task<Void, Never>?

    private func lensContent() -> LensScoreWindow? {
        if let draft = inputProvisional { return draft.value.lens }
        let selection = selectionUTF8()
        let targetSelection = targets()
        let selected = targetSelection.events + targetSelection.notes.compactMap { tree.notes[$0].event }
        if var cached = cachedLens, cached.source === tree.root, cached.structure === score.root.tree.root,
           let target = selected.first ?? tree.eventIndex(at: selection.lowerBound),
           cached.window.select(target: target, selected: selected, selection: selection, tree: tree) {
            cachedLens = cached
            return cached.window
        }
        return nil
    }

    /// Freeze cheap CST references here; all full-file indexing and timeline/XML
    /// construction belongs to the worker, never the presentation path.
    private func prepareLens(unavailable: ((DocumentWindowController) -> Void)? = nil, _ completion: @escaping (DocumentWindowController) -> Void) {
        lensPreparation?.cancel()
        lensPreparationRevision += 1
        let revision = lensPreparationRevision
        let source = tree
        let structure = score.root.tree
        let file = activeFile.url
        let selection = selectionUTF8()
        let ranges = selectionRangesUTF8()
        let target = targets()
        let selected = target.events + target.notes.compactMap { source.notes[$0].event }
        let modelWorker = lensModelWorker
        let worker = Task.detached(priority: .userInitiated) {
            await modelWorker.prepare(tree: source, selection: selection, structure: structure, selectedEvents: selected)
        }
        lensPreparation = Task { @MainActor [weak self] in
            let content = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.lensPreparationRevision == revision else { return }
            self.lensPreparation = nil
            guard self.activeFile.url == file, self.tree.root === source.root,
                  self.score.root.tree.root === structure.root,
                  self.selectionRangesUTF8() == ranges else {
                self.cancelLensNavigation()
                return
            }
            guard let content else { unavailable?(self); return }
            self.cachedLens = (source.root, structure.root, content)
            completion(self)
        }
    }

    private func followNavigationAfterPause() {
        navigationFollowTask?.cancel()
        navigationFollowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.editor.textView.scrollRangeToVisible(self.editor.textView.selectedRange())
            self.refreshHighlight(reveal: true)
            AppRPC.shared.publish("selection.changed", self.rpcSelection)
        }
    }

    private var lensClosesOnRender = false
    private var lensAwaitingGeneration = 0
    private var lensWasExplicit = false
    /// The last selection the page could show, canvas coordinates: a note
    /// typed since the engraving has no glyphs yet, so the lens keeps
    /// pointing at the one it follows.
    private var lastPageAnchor: NSRect?
    /// A lens that closes by itself stays at least this long after it last
    /// changed, so it never flickers past; ⎋ still closes it at once.
    private static let lensMinimumOpen: TimeInterval = 1.5
    private var lensChangedAt = Date.distantPast
    private var lensCloseTask: Task<Void, Never>?
    private var applyingScoreEdit = false
    private var applyingStructuralEdit = false
    /// Set while the score drives the editor, so the editor's selection
    /// callback does not scroll the score the user is looking at.
    private var scoreIsDriving = false
    private var pendingConflict: (file: SourceFile, disk: String)?
    /// The file shown in the source pane; score edits apply to it.
    private(set) var activeFile: SourceFile
    private let fileMenu = NSPopUpButton(frame: .zero, pullsDown: false)

    var lightsOut: Bool {
        get { canvas.lightsOut }
        set { canvas.lightsOut = newValue }
    }
    /// While playing, each new system glides to the middle of the view (⌥⌘F).
    var followsPlayback = true

    func flash(_ message: String) { statusBar.flash(message) }

    // MARK: Hearing selected notes

    /// The score's `[audio] soundfont`, read once (pondside.toml).
    private lazy var auditionSoundFont: URL? = (try? ProjectConfig.find(from: score.url))?.soundFont
    /// What was last selected: the file and each pitched event's start and
    /// MIDI pitches, so only a newly selected note or a changed pitch sounds.
    private var auditioned: (file: URL, pitches: [Int: [Int]])?

    func prepareNoteAudition() { NoteAudition.shared.prepare(soundFont: auditionSoundFont) }

    private func auditionSelection(_ selected: (events: [Int], notes: [Int])) {
        guard NoteAudition.shared.isEnabled, selected.events.count <= 64 else { auditioned = nil; return }
        var pitches: [Int: [Int]] = [:]
        if selected.events.isEmpty {
            for n in selected.notes { pitches[tree.notes[n].spelledRange.lowerBound] = [NoteAudition.midi(tree.notes[n].absolute)] }
        } else {
            for e in selected.events where tree.events[e].isPitched {
                pitches[tree.events[e].range.lowerBound] = tree.events[e].notes.map { NoteAudition.midi(tree.notes[$0].absolute) }
            }
        }
        defer { auditioned = (activeFile.url, pitches) }
        if let last = auditioned, last.file != activeFile.url { return }
        let fresh = pitches.filter { auditioned?.pitches[$0.key] != $0.value }
        // One newly selected note or chord (a click, ←→, ⇧→, a new pitch).
        if fresh.count == 1, let notes = fresh.first?.value {
            NoteAudition.shared.play(notes, soundFont: auditionSoundFont)
        }
    }

    init(document: ScoreDocument) {
        self.score = document
        // Start where the music is: the root, unless it only includes parts.
        self.activeFile = document.root.hasNotes ? document.root : (document.files.first { $0.hasNotes } ?? document.root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.background
        window.title = document.url.lastPathComponent
        window.representedURL = document.url
        window.minSize = NSSize(width: 640, height: 400)
        _ = window.setFrameAutosaveName("Pondside.\(document.url.path)")
        super.init(window: window)
        window.delegate = self
        buildLayout()
        wire()
        installKeyMonitor()
        showFile(activeFile)
        score.delegate = self
        score.open()
        updateStatus()
        DispatchQueue.main.async { [weak self] in self?.offerToRestoreConvertedSettings() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.offerPatchMigration() }
        _ = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))   // found in the background, for the lens
        if !window.setFrameUsingName(window.frameAutosaveName) { window.center() }
        NotificationCenter.default.addObserver(self, selector: #selector(appWillTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(undoHistoryChanged(_:)),
                                               name: .NSUndoManagerDidUndoChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(undoHistoryChanged(_:)),
                                               name: .NSUndoManagerDidRedoChange, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        guard let content = window?.contentView else { return }

        canvasScroll.documentView = canvas
        canvasScroll.hasVerticalScroller = true
        canvasScroll.hasHorizontalScroller = true
        canvasScroll.autohidesScrollers = true
        canvasScroll.drawsBackground = true
        canvasScroll.backgroundColor = Theme.background
        canvasScroll.allowsMagnification = false
        canvasScroll.contentView.postsBoundsChangedNotifications = true
        // Scrolling a legend page into view offers ␣ f a in the hints.
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: canvasScroll.contentView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = self.canvas.legendInView, cover = self.canvas.coverInView
                if now != self.legendWasInView || cover != self.coverWasInView {
                    self.legendWasInView = now; self.coverWasInView = cover; self.updateHints()
                }
            }
        }
        // The empty pane's "engraving" animation floats over the clip view.
        canvasScroll.addSubview(firstEngraving)
        // The transport floats over the score, top right until dragged.
        canvasScroll.addSubview(transport)
        transport.onPlayPause = { [weak self] in self?.transportPlayPause() }
        transport.onStop = { [weak self] in self?.stopPlayback() }
        transport.onSource = { [weak self] in self?.switchPlaybackSource($0) }
        transport.onSeek = { [weak self] in self?.seekPlayback(to: $0) }
        canvas.onAnchorMoment = { [weak self] m in
            self?.selectionMoment = m
            self?.updateTransportPosition()
        }
        refreshTransportHints()

        // The source pane: a one-line file bar over the editor.
        let fileBar = NSView()
        fileBar.wantsLayer = true
        fileBar.layer?.backgroundColor = Theme.chrome.cgColor
        fileMenu.translatesAutoresizingMaskIntoConstraints = false
        fileMenu.isBordered = false
        fileMenu.font = Theme.secondaryFont
        fileMenu.target = self
        fileMenu.action = #selector(fileMenuChanged(_:))
        fileMenu.toolTip = "The file shown in the source pane — ⌘⇧] next, ⌘⇧[ previous. Clicking a note in the score opens its file."
        for v in [fileBar, editor] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            editorPane.addSubview(v)
        }
        fileBar.addSubview(fileMenu)
        NSLayoutConstraint.activate([
            fileBar.topAnchor.constraint(equalTo: editorPane.topAnchor),
            fileBar.leadingAnchor.constraint(equalTo: editorPane.leadingAnchor),
            fileBar.trailingAnchor.constraint(equalTo: editorPane.trailingAnchor),
            fileBar.heightAnchor.constraint(equalToConstant: 28),
            fileMenu.leadingAnchor.constraint(equalTo: fileBar.leadingAnchor, constant: 10),
            fileMenu.centerYAnchor.constraint(equalTo: fileBar.centerYAnchor),
            fileMenu.trailingAnchor.constraint(lessThanOrEqualTo: fileBar.trailingAnchor, constant: -10),
            editor.topAnchor.constraint(equalTo: fileBar.bottomAnchor),
            editor.leadingAnchor.constraint(equalTo: editorPane.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: editorPane.trailingAnchor),
            editor.bottomAnchor.constraint(equalTo: editorPane.bottomAnchor),
        ])

        // The overlay first: panes built now register their controls with it.
        help = HelpOverlay(window: window!)
        // Panes are frames, content is cargo (DESIGN.md, M3).
        panes = PaneHost(layout: Self.savedLayout()) { [unowned self] content in self.makeContent(content) }
        let split = panes.split
        split.translatesAutoresizingMaskIntoConstraints = false
        help.register(fileMenu, "go.file")
        help.register(statusBar, "help.context")
        help.registerReveal(transport.mockupControl, "view.play")
        help.registerReveal(transport.mixControl, "view.playMix")

        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusBar.onNextError = { [weak self] in self?.run("go.error") }
        statusBar.onPreviousError = { [weak self] in self?.run("go.previousError") }
        statusBar.onStopAgent = { [weak self] in self?.stopAgent() }
        content.addSubview(split)
        content.addSubview(statusBar)
        // The pane collapse buttons sit in the title bar strip, over no content.
        let collapseBar = panes.collapseBar
        collapseBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(collapseBar)
        panes.focusedPane = { [unowned self] in self.panes.paneIndex(containing: self.window?.firstResponder as? NSView) }
        panes.onCollapseChange = { [unowned self] l in self.applyCollapse(l) }
        firstResponderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.panes.collapseBar.refresh()
                self.statusBar.clearTeachingTip()
                self.shiftChanged(isDown: false)
                self.optionGridHeld = false
                self.updateHints()
            }
        }

        // Content starts below the transparent title bar, so neither code
        // nor music ever sits under the traffic lights.
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            split.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 26),
            collapseBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            collapseBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            collapseBar.topAnchor.constraint(equalTo: content.topAnchor),
            collapseBar.bottomAnchor.constraint(equalTo: split.topAnchor),
        ])
        content.layoutSubtreeIfNeeded()
        panes.applyFractions()
    }

    private func wire() {
        compilerOutput.onOpenSource = { [weak self] location in self?.openDiagnosticSource(location) }
        canvas.delegate = self
        canvas.onCopyNotation = { [weak self] in _ = self?.copyNotation() }
        canvas.onCutNotation = { [weak self] in self?.cutNotation() }
        canvas.onPasteNotation = { [weak self] in self?.pasteNotation() }
        canvas.onZoomChange = { [weak self] _ in self?.updateStatus() }
        canvas.legendValues = { [weak self] in
            let fm = FrontMatter(self?.frontMatterFile?.text ?? "")
            return (fm.legendLayout ?? .init(), fm.legendItems.map(\.example))
        }
        canvas.onLegendStatus = { [weak self] in self?.statusBar.flash($0) }
        canvas.onLegendCommit = { [weak self] in self?.commitLegend($0) }
        // Show where keys go: a focus ring on the score (the one place glow
        // is allowed) and a word in the status line.
        canvasScroll.wantsLayer = true
        canvas.onFocusChange = { [weak self] focused in
            guard let self else { return }
            self.canvasScroll.layer?.borderWidth = focused ? 2 : 0
            self.canvasScroll.layer?.borderColor = Theme.accent.withAlphaComponent(0.7).cgColor
            self.updateHints()
        }
        editor.onUserEdit = { [weak self] text in
            guard let self, !self.applyingStructuralEdit else { return }
            self.score.userEdited(self.activeFile, text: text, prepared: self.preparedScoreTree)
            AppRPC.shared.publish("score.changed", ["path": .string(self.activeFile.url.path), "by": "app"])
            self.rebuildEngravingMap(preservingMapping: self.applyingScoreEdit)
            if !self.applyingScoreEdit, !self.activeFile.undoManager.isUndoing, !self.activeFile.undoManager.isRedoing {
                self.closeLens()
            }
        }
        editor.onSelectionChange = { [weak self] range in
            self?.editorSelectionChanged(range)
        }
        editor.askAgent = {
            Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
                .map { "score agent (\($0.harness.title))" } ?? "the score agent"
        }
        editor.onAsk = { [weak self] request, file, ranges, text in
            self?.runSourceSelectionRequest(request, file: file, ranges: ranges, text: text)
        }
    }

    // MARK: Selection model
    //
    // The source editor's text selections are the transient selection model.
    // Score operations act on the union of these ranges, excluding the gaps. Highlights are
    // derived from it, through the engraving map while the canvas still
    // shows the previous engraving.

    private var tree: SyntaxTree { activeFile.tree }

    // MARK: Files

    /// Shows `file` in the source pane. Selection, highlight and score
    /// edits all follow the visible file.
    private func showFile(_ file: SourceFile) {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.showFile(file) }; return }
        lensSelectionAnchor = nil
        cachedLens = nil
        closeLens()
        lastPageAnchor = nil
        activeFile = file
        editor.show(file.url, text: file.text, undoManager: file.undoManager)
        moveAgentUndo(to: file.undoManager)
        rebuildFileMenu()
        rebuildEngravingMap()
        showDiagnostics()
        refreshHighlight(reveal: false)
        updateStatus()
    }

    private func rebuildFileMenu() {
        fileMenu.removeAllItems()
        for (i, f) in score.files.enumerated() {
            var title = f.displayName
            if i == 0 { title += "  (root)" }
            if !f.hasNotes { title += "  — no notes" }
            fileMenu.addItem(withTitle: title)
            fileMenu.lastItem?.representedObject = f.url
        }
        if let i = score.files.firstIndex(where: { $0 === activeFile }) { fileMenu.selectItem(at: i) }
    }

    @objc private func fileMenuChanged(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem
        guard score.files.indices.contains(i) else { return }
        showFile(score.files[i])
    }

    @objc func nextFile(_ sender: Any?) { stepFile(1) }
    @objc func previousFile(_ sender: Any?) { stepFile(-1) }

    private func stepFile(_ step: Int) {
        let files = score.files
        guard let i = files.firstIndex(where: { $0 === activeFile }), files.count > 1 else { return }
        showFile(files[(i + step + files.count) % files.count])
        statusBar.flash("Editing \(activeFile.displayName)")
    }

    /// The selection as UTF-8 offsets into the current text.
    private func selectionUTF8() -> Range<Int> {
        let r = editor.textView.selectedRange()
        let text = editor.text
        let a = OffsetConversion.utf8(fromUTF16: r.location, in: text)
        let b = OffsetConversion.utf8(fromUTF16: r.location + r.length, in: text)
        return a..<max(a, b)
    }

    // MARK: Notation Lens

    /// `navigating`: ←→ in the lens moved the selection. The lens keeps its
    /// kind: an explicit one stays until ⎋, any other closes once the
    /// stepping stops (and any render it waits for has landed).
    private func showLens(closesOnRender: Bool, navigating: Bool = false) {
        if preparingLensNavigation { cancelLensNavigation() }
        let awaitingGeneration = score.renderGeneration + 1
        guard let content = lensContent() else {
            prepareLens(unavailable: { $0.showPreparedLens(closesOnRender: closesOnRender, navigating: navigating, awaitingGeneration: awaitingGeneration) }) {
                $0.showPreparedLens(closesOnRender: closesOnRender, navigating: navigating, awaitingGeneration: awaitingGeneration)
            }
            return
        }
        lensPreparation?.cancel()
        showPreparedLens(content, closesOnRender: closesOnRender, navigating: navigating, awaitingGeneration: awaitingGeneration)
    }

    private func showPreparedLens(_ prepared: LensScoreWindow? = nil, closesOnRender: Bool, navigating: Bool, awaitingGeneration: Int) {
        let selection = selectionUTF8()
        guard var content = prepared ?? lensContent() else {
            lensLog.debug("no lens for selection \(selection.lowerBound)..<\(selection.upperBound)")
            if closesOnRender {
                if !lensWasExplicit { closeLens() }
            } else {
                statusBar.flash("Put the caret in a note, or ⌥drag to mark a graphics range")
            }
            return
        }
        if lens == nil {
            guard #available(macOS 15, *) else {
                lensLog.debug("needs macOS 15")
                if !closesOnRender { statusBar.flash("Notation Lens needs macOS 15") }
                return
            }
            let session = NotationLensController()
            session.onEscape = { [weak self] in self?.escapeNotationLens(event: NSApp.currentEvent) ?? false }
            session.onFailure = { [weak self] message in
                self?.statusBar.flash(message)
            }
            session.onClose = { [weak self] in
                if self?.lensNoteTask != nil { self?.lensNoteDismissed = true }
                self?.lensPreparation?.cancel()
                self?.lensPreparation = nil
                self?.cancelLensNavigation()
                self?.lensCloseTask?.cancel()
                self?.lensClosesOnRender = false
                self?.lensWasExplicit = false
                if self?.hasPendingNoteInput == true { self?.inputLensDismissed = true }
            }
            lens = session
        }
        guard let lens else { return }
        markExpressions(&content)
        let modes = lensModeAvailability(notationTarget: true)
        lens.unmetered = unmeteredStart != nil
        lens.enteringNotes = enteringNotes || mouseInsertion != nil
        let inputTree = inputProvisional?.value.tree ?? tree
        let inputEvent = inputProvisional?.value.lens.targetEvent ?? targets().events.max()
        var armedDuration = noteInput.armedDuration ?? inputEvent.map {
            inputTree.string(inputTree.events[$0].range) == "s1*0" ? .quarter : inputTree.events[$0].effectiveDuration
        } ?? .quarter
        if let targetIndex = content.events.firstIndex(where: { $0.isTarget }),
           let tuplet = content.tuplets.first(where: { $0.start <= targetIndex && targetIndex <= $0.end }) {
            armedDuration = DurationValue(log: armedDuration.log, dots: armedDuration.dots,
                factorNumerator: armedDuration.factorNumerator * tuplet.normalNotes,
                factorDenominator: armedDuration.factorDenominator * tuplet.actualNotes)
        }
        lens.armedDuration = armedDuration.text
        lens.armedAccidental = noteInput.armedAccidental
        let displayedFile = activeFile.url
        let displayedTree = inputProvisional?.value.tree ?? tree
        let displayedHistory = inputHistory
        let displayedVersion = inputProvisional?.sequence ?? inputCommittedCount
        lens.onSelectEvent = { [weak self] index, extend, toggle in
            guard let self else { return }
            if self.hasPendingNoteInput, displayedTree.events.indices.contains(index) {
                let offset = displayedTree.events[index].range.lowerBound
                let history = displayedHistory ?? self.inputHistory
                self.afterNoteInput { [weak self] in
                    guard let self else { return }
                    var mapped = offset
                    for (version, change) in history?.changes ?? [] where version > displayedVersion && change.file == displayedFile.path {
                        mapped = change.edits.mapOffset(mapped)
                    }
                    self.selectLensEvent(at: mapped, in: self.tree.text, file: displayedFile, extending: extend, toggling: toggle)
                }
                return
            }
            guard self.activeFile.url == displayedFile, self.tree.root === displayedTree.root,
                  self.tree.events.indices.contains(index) else {
                self.showLens(closesOnRender: false, navigating: true)
                return
            }
            self.enteringNotes = self.tree.string(self.tree.events[index].range) == "s1*0"
            self.mouseInsertion = nil
            let anchor = extend ? (self.lensSelectionAnchor ?? self.targets().events.first ?? index) : index
            self.lensSelectionAnchor = anchor
            if toggle { self.toggleSelection(self.tree.events[index].range) }
            else { self.selectEvents([min(anchor, index), max(anchor, index)]) }
            self.showLens(closesOnRender: false, navigating: true)
            self.window?.makeFirstResponder(self.canvas)
        }
        lens.onSelectSlur = { [weak self] index, phrasing in
            guard let self else { return }
            guard !self.hasPendingNoteInput, self.activeFile.url == displayedFile, self.tree.root === displayedTree.root,
                  self.tree.events.indices.contains(index) else {
                self.showLens(closesOnRender: false, navigating: true)
                return
            }
            let editor = ScoreEditor(self.tree)
            guard let mark = self.tree.events[index].postEvents.lazy
                .compactMap({ editor.slurMark(at: $0.lowerBound) })
                .first(where: { $0.opens && $0.phrasing == phrasing }) else { return }
            self.mouseInsertion = nil
            self.selectSlur(mark)
            self.window?.makeFirstResponder(self.canvas)
        }
        lens.onSelectMark = { [weak self] index, kind, toggle in
            guard let self else { return }
            guard !self.hasPendingNoteInput, self.activeFile.url == displayedFile, self.tree.root === displayedTree.root,
                  self.tree.events.indices.contains(index) else {
                self.showLens(closesOnRender: false, navigating: true)
                return
            }
            let editor = ScoreEditor(self.tree)
            guard let mark = self.tree.events[index].postEvents.lazy
                .compactMap({ editor.mark(at: $0.lowerBound) })
                .first(where: { kind.matches($0.kind) }) else { return }
            self.mouseInsertion = nil
            self.selectMark(mark.range, event: mark.event, name: mark.name, toggling: toggle && mark.kind == .dynamic)
            self.window?.makeFirstResponder(self.canvas)
        }
        lens.available = modes.available
        lens.unavailable = modes.unavailable
        lens.onSwitch = { [weak self] m in self?.openLens(m) }
        let wasExplicit = lensWasExplicit && !lensClosesOnRender
        let explicit = navigating ? wasExplicit : (!closesOnRender || wasExplicit)
        let shown = lens.present(lens: content, fileLabel: activeFile.displayName, anchor: lensAnchor(), explicit: explicit)
        lensLog.debug("present \(shown ? "shown" : "failed"), bars \(content.bars.lowerBound)-\(content.bars.upperBound), edit: \(closesOnRender)")
        guard shown else {
            if !closesOnRender { statusBar.flash("Notation Lens is unavailable for this passage") }
            return
        }
        lensChangedAt = Date()
        if navigating {
            guard !wasExplicit else { return }
            // Nothing to wait for unless an edit's render is still due.
            if !lensClosesOnRender { lensAwaitingGeneration = score.completedRenderGeneration }
            lensWasExplicit = false
            lensClosesOnRender = true
            scheduleLensClose(after: Self.lensMinimumOpen)
            return
        }
        // An explicit lens stays until ⎋, even across edits made in it.
        if closesOnRender, !lensClosesOnRender, lensWasExplicit { return }
        lensWasExplicit = !closesOnRender
        lensClosesOnRender = closesOnRender
        lensAwaitingGeneration = awaitingGeneration
        if closesOnRender { scheduleLensClose(after: Self.lensMinimumOpen) }
    }

    /// Where the lens points: the selection's staff when the page shows it,
    /// else the note it follows; nil keeps an open lens where it is. A
    /// first opening with neither points at the top of the score pane.
    private func lensAnchor() -> LensAnchor? {
        let visible = canvas.visibleRect
        if let rect = canvas.graphicSectionAnchor, visible.intersects(rect) {
            return LensAnchor(rect: rect, view: canvas)
        }
        // A collection being moved: its anchor line's system, so the lens
        // sits beside the line rather than over it.
        if selectedCollection() != nil, let rect = canvas.collectionAnchorRect, visible.intersects(rect) {
            return LensAnchor(rect: rect, view: canvas)
        }
        if let rect = canvas.selectionAnchor ?? lastPageAnchor, visible.intersects(rect) {
            return LensAnchor(rect: rect, view: canvas)
        }
        if lens?.isOpen == true { return nil }
        if !visible.isEmpty {
            return LensAnchor(rect: NSRect(x: visible.midX, y: visible.minY, width: 1, height: 1), view: canvas)
        }
        guard let content = window?.contentView else { return nil }
        return LensAnchor(rect: NSRect(x: content.bounds.midX, y: content.bounds.maxY - 40, width: 1, height: 1), view: content)
    }

    /// ←→ while the lens is open: the next or previous event of the lens's
    /// voice, the lens following.
    private func stepLens(_ step: Int) {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.stepLens(step) }; return }
        pendingLensSteps.append(step)
        guard !preparingLensNavigation else { return }
        advanceLensNavigation()
    }

    private func advanceLensNavigation() {
        guard let step = pendingLensSteps.first else { return }
        synchronizeScoreSource()
        let inserting = enteringNotes || mouseInsertion != nil
        guard let content = lensContent() else {
            preparingLensNavigation = true
            prepareLens(unavailable: { $0.cancelLensNavigation() }) {
                $0.preparingLensNavigation = false
                $0.advanceLensNavigation()
            }
            return
        }
        let next = content.neighbor(step, inserting: inserting)
        if next == nil {
            // The cached strip may end before the voice does. Recenter only
            // at its edge, then keep reusing the new strip during navigation.
            cachedLens = nil
            preparingLensNavigation = true
            prepareLens(unavailable: { $0.cancelLensNavigation() }) { controller in
                controller.preparingLensNavigation = false
                guard let fresh = controller.lensContent(), fresh.neighbor(step, inserting: inserting) != nil else {
                    controller.cancelLensNavigation()
                    NSSound.beep()
                    return
                }
                controller.advanceLensNavigation()
            }
            return
        }
        guard let next else { NSSound.beep(); return }
        enteringNotes = false
        mouseInsertion = nil
        pendingLensSteps.removeFirst()
        lensSelectionAnchor = next
        setSelection(utf8: tree.events[next].range, scroll: false, refresh: false)
        followNavigationAfterPause()
        showLens(closesOnRender: false, navigating: true)
        advanceLensNavigation()
    }

    private func cancelLensNavigation() {
        pendingLensSteps.removeAll()
        preparingLensNavigation = false
    }

    /// First Escape leaves note selection for cursor entry; the next dismisses.
    /// This touches only presentation and selection, never source or engraving.
    private var lastLensEscapeTime: TimeInterval?

    @discardableResult
    func escapeNotationLens(event: NSEvent? = nil) -> Bool {
        guard lens?.isOpen == true else {
            guard lensPreparation != nil else { return false }
            closeLens()
            return true
        }
        // AppKit's popover delegate and the window monitor can see the same
        // Escape. It must advance exactly one stage for that physical event.
        if let event {
            if lastLensEscapeTime == event.timestamp { return true }
            lastLensEscapeTime = event.timestamp
        }
        // ⎋ places an expression being typed; the lens stays this time.
        if noteInput.expression != nil { placeExpression(); return true }
        noteInput.cancelPendingInput()
        chord.cancel()
        statusBar.endChord()
        guard !enteringNotes, mouseInsertion == nil, let content = lensContent() else {
            closeLens()
            return true
        }
        let displayed = inputProvisional?.value.tree ?? tree
        let anchor = content.selected.max() ?? content.targetEvent
        guard displayed.events.indices.contains(anchor) else { closeLens(); return true }
        enteringNotes = true
        lensWasExplicit = true
        lensClosesOnRender = false
        lensCloseTask?.cancel()
        lensCloseTask = nil
        let offset = displayed.events[anchor].range.lowerBound
        if var proposal = inputProvisional {
            pointInputCursor(&proposal.value, at: anchor)
            inputProvisional = proposal
            if inputReady?.sequence == proposal.sequence { inputReady = proposal }
            inputAnchor = anchor
            inputDraftSelection = NoteSelection(file: activeFile.url, range: offset..<offset, entering: true)
        } else {
            setSelection(utf8: offset..<offset, scroll: false)
        }
        updateInputStatus()
        window?.makeFirstResponder(canvas)
        return true
    }

    private func closeLens(animated: Bool = false, _ why: StaticString = #function) {
        if lensNoteTask != nil { lensNoteDismissed = true }
        lensPreparation?.cancel()
        lensPreparation = nil
        lensPreparationRevision += 1
        cancelLensNavigation()
        if hasPendingNoteInput { inputLensDismissed = true }
        if lens?.isOpen == true { lensLog.debug("close (\(why)), animated: \(animated)") }
        lensCloseTask?.cancel()
        lensCloseTask = nil
        lens?.dismiss(animated: animated)
        lensClosesOnRender = false
    }

    /// An edit's lens has done its job once a render newer than the edit
    /// lands and it has been up for the minimum time; it fades out over the
    /// page's cross-fade.
    private func closeLensIfRendered() {
        guard lensClosesOnRender, lens?.isOpen == true, noteInput.expression == nil,
              score.completedRenderGeneration >= lensAwaitingGeneration else { return }
        let remaining = Self.lensMinimumOpen - Date().timeIntervalSince(lensChangedAt)
        guard remaining <= 0 else {
            scheduleLensClose(after: remaining)
            return
        }
        closeLens(animated: true)
    }

    private func scheduleLensClose(after delay: TimeInterval) {
        lensCloseTask?.cancel()
        lensCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.closeLensIfRendered()
        }
    }

    /// Exact source ranges, including discontiguous selections.
    private func selectionRangesUTF8() -> [Range<Int>] {
        editor.textView.selectedRanges.map { value in
            let r = value.rangeValue
            let a = OffsetConversion.utf8(fromUTF16: r.location, in: editor.text)
            let b = OffsetConversion.utf8(fromUTF16: NSMaxRange(r), in: editor.text)
            return a..<max(a, b)
        }
    }

    private func targets() -> (events: [Int], notes: [Int]) {
        // The grid cursor (⌥←→) stands for a moment, not for notes.
        if gridMoment != nil { return ([], []) }
        let selected = SourceSelection(ranges: selectionRangesUTF8()).targets(in: tree)
        return (selected.events, selected.notes)
    }

    private var deferringSelectionFeedback = false

    private func setSelection(utf8 range: Range<Int>, scroll: Bool = true, refresh: Bool = true) {
        if !refresh, gridSelectionFile != activeFile.url || gridSelectionRanges != [range] {
            gridMoment = nil
            gridSelectionFile = activeFile.url
            gridSelectionRanges = [range]
        }
        let text = editor.text
        let a = OffsetConversion.utf16(fromUTF8: range.lowerBound, in: text)
        let b = OffsetConversion.utf16(fromUTF8: range.upperBound, in: text)
        scoreIsDriving = true
        deferringSelectionFeedback = !refresh
        editor.select(NSRange(location: a, length: b - a), scroll: scroll)
        deferringSelectionFeedback = false
        scoreIsDriving = false
        if refresh { refreshHighlight(reveal: scroll) }
    }

    private func setSelections(_ ranges: [Range<Int>], scroll: Bool = true, refresh: Bool = true) {
        let selection = SourceSelection(ranges: ranges)
        if !refresh, gridSelectionFile != activeFile.url || gridSelectionRanges != selection.ranges {
            gridMoment = nil
            gridSelectionFile = activeFile.url
            gridSelectionRanges = selection.ranges
        }
        let text = editor.text
        scoreIsDriving = true
        deferringSelectionFeedback = !refresh
        editor.textView.selectedRanges = selection.ranges.map { r in
            let a = OffsetConversion.utf16(fromUTF8: r.lowerBound, in: text)
            let b = OffsetConversion.utf16(fromUTF8: r.upperBound, in: text)
            return NSValue(range: NSRange(location: a, length: b - a))
        }
        deferringSelectionFeedback = false
        scoreIsDriving = false
        if scroll { editor.textView.scrollRangeToVisible(editor.textView.selectedRange()) }
        if refresh {
            refreshHighlight(reveal: scroll)
            AppRPC.shared.publish("selection.changed", rpcSelection)
        }
    }

    private func toggleSelection(_ range: Range<Int>) {
        let current = SourceSelection(ranges: selectionRangesUTF8())
        setSelections(current.toggling(range, in: tree).ranges)
    }

    private func selectEvents(_ indices: [Int], scroll: Bool = true, refresh: Bool = true) {
        guard let first = indices.min(), let last = indices.max() else { return }
        setSelection(utf8: tree.events[first].range.lowerBound..<tree.events[last].range.upperBound, scroll: scroll, refresh: refresh)
    }

    private var engraving: EngravingMap?
    /// Linked positions of the current pages with their UTF-16 offsets in
    /// the engraved text, sorted by offset.
    private var linkOffsets: [(offset: Int, position: SourcePosition)] = []

    private var sourcePresentationTask: Task<Void, Never>?
    private var syntaxPresentationTask: Task<Void, Never>?
    private var sourcePresentationRevision = 0

    /// Cache the engraved snapshot, so typing does not repeatedly parse old source.
    private var engravedCueCache: [URL: (text: String, tree: SyntaxTree, appearances: [Range<Int>: CueStaves.Appearance])] = [:]

    private var currentCueCache: [URL: (text: String, root: String, appearances: Set<CueStaves.Appearance>)] = [:]

    private func reconcileCueFeedback() {
        var visible = Set<CueStaves.Appearance>()
        for file in score.files {
            if currentCueCache[file.url]?.text != file.text || currentCueCache[file.url]?.root != score.root.text {
                let appearances = file.text.contains("\\ecue") ? Set(CueStaves.appearances(in: file.tree, root: score.root.tree).values) : []
                currentCueCache[file.url] = (file.text, score.root.text, appearances)
            }
            let current = currentCueCache[file.url]?.appearances ?? []
            visible.formUnion(current)
            guard let old = file.engravedText, old.contains("\\ecue") else {
                canvas.setRemovedCues([], path: file.url.path)
                continue
            }
            if engravedCueCache[file.url]?.text != old {
                let parsed = SyntaxTree(old)
                engravedCueCache[file.url] = (old, parsed, CueStaves.appearances(in: parsed, root: score.root.tree))
            }
            guard let cached = engravedCueCache[file.url] else { continue }
            let oldCues = cached.tree.cues
            let source = SourceText(old)
            var removed = Set<SourcePosition>()
            let currentCommands = Set(file.tree.cues.map { file.tree.string($0.command) })
            // A cue relabelled by an insertion before it keeps its ink.
            let currentPlaces = Set(current.map(\.place))
            for cue in oldCues {
                if let appearance = cached.appearances[cue.command] {
                    if current.contains(appearance) || currentPlaces.contains(appearance.place) { continue }
                } else if currentCommands.contains(cached.tree.string(cue.command)) {
                    continue
                }
                let start = OffsetConversion.utf16(fromUTF8: cue.command.lowerBound, in: old)
                let end = OffsetConversion.utf16(fromUTF8: cue.command.upperBound, in: old)
                for position in file.linkedPositions {
                    if let offset = source.index(of: position).map({ source.utf16Offset(of: $0) }), offset >= start, offset < end {
                        removed.insert(position)
                    }
                }
            }
            canvas.setRemovedCues(removed, path: file.url.path)
        }
        canvas.setVisibleCueAnnotations(visible)
    }

    private func rebuildEngravingMap(preservingMapping: Bool = false) {
        sourcePresentationTask?.cancel()
        syntaxPresentationTask?.cancel()
        sourcePresentationRevision += 1
        let revision = sourcePresentationRevision
        let source = tree
        let file = activeFile.url
        let engraved = activeFile.engravedText
        let positions = activeFile.linkedPositions
        if !preservingMapping { engraving = nil; linkOffsets = [] }
        let worker = Task.detached(priority: .userInitiated) {
            SourcePresentation.prepare(tree: source, engraved: engraved, positions: positions)
        }
        sourcePresentationTask = Task { @MainActor [weak self] in
            let prepared = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.sourcePresentationRevision == revision,
                  self.activeFile.url == file, self.tree.root === source.root else { return }
            self.sourcePresentationTask = nil
            self.engraving = prepared.map
            self.linkOffsets = prepared.links.map { (offset: $0.offset, position: $0.position) }
            // TextKit decoration is independent of the notation's response.
            // Coalesce it while keys arrive rather than restyling the file on
            // every intermediate source revision.
            self.syntaxPresentationTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, self.sourcePresentationRevision == revision else { return }
                self.reconcileCueFeedback()
                self.refreshHighlight(reveal: false)
                self.editor.showSyntax(prepared.syntax.map { run in
                    let color: NSColor
                    switch run.kind {
                    case .command: color = Theme.syntaxCommand
                    case .comment: color = Theme.syntaxComment
                    case .string: color = Theme.syntaxString
                    case .number: color = Theme.syntaxNumber
                    case .scheme: color = Theme.syntaxScheme
                    case .punctuation: color = Theme.syntaxPunctuation
                    }
                    return (NSRange(location: run.range.lowerBound, length: run.range.count), color)
                })
            }
        }
    }

    private func refreshHighlight(reveal: Bool) {
        mouseInsertion = nil
        let gridRanges = selectionRangesUTF8()
        if gridSelectionFile != activeFile.url || gridSelectionRanges != gridRanges {
            gridMoment = nil
            gridSelectionFile = activeFile.url
            gridSelectionRanges = gridRanges
        }
        defer {
            updateCollectionAnchor(reveal: reveal)
            scheduleEmptyCollectionCheck()
        }
        let selected = targets()
        hasSelection = !selected.events.isEmpty || !selected.notes.isEmpty || !selectedCues().isEmpty
        // The grid cursor is a selection: meters, bars and breaks go to its bar.
        if gridMoment != nil { hasSelection = true }
        // A selected time signature (in a shared bar's definition, say)
        // holds no event, yet ⌫ deletes it.
        if !hasSelection, selectedTimeSignature() != nil || selectedTempo() != nil { hasSelection = true }
        auditionSelection(selected)
        guard let map = engraving else {
            highlighted = []
            canvas.highlight([], path: activeFile.url.path, reveal: false)
            updateHints()
            return
        }
        let text = editor.text
        var r = selectionUTF8()
        if r.isEmpty, gridMoment == nil {
            // A caret inside an event highlights that event.
            if let e = tree.eventIndex(at: r.lowerBound), tree.events[e].range.upperBound > r.lowerBound {
                r = tree.events[e].range
            }
        }
        // A graphic's command is navigation, not a shape selection: no
        // outline on the page (the source pane shows the command).
        if isGraphicCommandSelection(r, in: text) {
            hasSelection = false
            highlighted = []
            canvas.highlight([], path: activeFile.url.path, reveal: false)
            updateHints()
            return
        }
        var positions = Set<SourcePosition>()
        let ranges = selectionRangesUTF8().count > 1 ? selectionRangesUTF8() : [r]
        for r in ranges where !r.isEmpty {
            let a = map.engravedOffset(forCurrent: OffsetConversion.utf16(fromUTF8: r.lowerBound, in: text))
            let b = map.engravedOffset(forCurrent: OffsetConversion.utf16(fromUTF8: r.upperBound, in: text))
            for l in linkOffsets where l.offset >= a && l.offset < max(b, a + 1) { positions.insert(l.position) }
        }
        highlighted = positions
        canvas.highlight(positions, path: activeFile.url.path, reveal: reveal)
        if let anchor = canvas.selectionAnchor { lastPageAnchor = anchor }
        updateHints()
    }

    private var hasSelection = false
    /// The overflowing systems last announced (page and first glyph).
    private var announcedOverflows: [String] = []
    /// The engraved positions currently highlighted (the selection's glyphs).
    private var highlighted = Set<SourcePosition>()

    /// The engraved link positions of a UTF-8 range of the active file, as
    /// it is now (read before an edit changes it).
    private func engravedPositions(_ r: Range<Int>) -> Set<SourcePosition> {
        guard let map = engraving, !r.isEmpty else { return [] }
        let text = editor.text
        let a = map.engravedOffset(forCurrent: OffsetConversion.utf16(fromUTF8: r.lowerBound, in: text))
        let b = map.engravedOffset(forCurrent: OffsetConversion.utf16(fromUTF8: r.upperBound, in: text))
        return Set(linkOffsets.filter { $0.offset >= a && $0.offset < max(b, a + 1) }.map(\.position))
    }

    /// What an edit takes out of the text, as engraved positions: those
    /// glyphs leave the page at once.
    private func removedPositions(_ edit: ScoreEdit) -> Set<SourcePosition> {
        edit.edits.filter { !$0.range.isEmpty }.reduce(into: Set<SourcePosition>()) { $0.formUnion(engravedPositions($1.range)) }
    }

    /// The earliest of the selection's engraved positions (where it starts on the page).
    private func firstHighlighted() -> SourcePosition? {
        highlighted.min { ($0.line, $0.character) < ($1.line, $1.character) }
    }

    /// Whether this source selection is a graphic's `\start…` command (the
    /// cursor for source navigation), which never draws a shape outline.
    private func isGraphicCommandSelection(_ range: Range<Int>, in text: String) -> Bool {
        guard let command = ScoreGraphic.commandRange(at: range.lowerBound, in: text),
              range.lowerBound >= command.lowerBound, range.upperBound <= command.upperBound else { return false }
        return String(decoding: Array(text.utf8)[command], as: UTF8.self).hasPrefix("\\start")
    }

    /// The current-text UTF-8 offset of a point-and-click link.
    private func currentOffset(of link: PointAndClickLocation) -> Int? {
        currentOffset(ofPosition: link.position)
    }

    private func currentOffset(ofPosition position: SourcePosition) -> Int? {
        guard let map = engraving, let engraved = map.engravedOffset(of: position) else { return nil }
        let current16 = map.currentOffset(forEngraved: engraved)
        return OffsetConversion.utf8(fromUTF16: current16, in: editor.text)
    }

    /// The current-text UTF-8 offset of a link in `file`, which need not be
    /// the active file (whose map is the only one kept).
    private func currentOffset(of link: PointAndClickLocation, in file: SourceFile) -> Int? {
        if file === activeFile { return currentOffset(of: link) }
        guard let engraved = file.engravedText else { return nil }
        let text = file.text
        let map = EngravingMap(engraved: engraved, current: text)
        guard let offset = map.engravedOffset(of: link.position) else { return nil }
        return OffsetConversion.utf8(fromUTF16: map.currentOffset(forEngraved: offset), in: text)
    }

    private func editorSelectionChanged(_ range: NSRange) {
        guard !deferringSelectionFeedback, !applyingScoreEdit else { return }
        AppRPC.shared.publish("selection.changed", rpcSelection)
        guard !scoreIsDriving else { return }
        refreshHighlight(reveal: true)
        lensSelectionAnchor = targets().events.first
        if !applyingScoreEdit, lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
    }

    // MARK: Applying score edits

    private var preparedScoreTree: SyntaxTree?

    /// Applies a score edit as one undoable change, then selects its result.
    private func apply(_ edit: ScoreEdit?, collection: Bool = false, prepared: LensNotePreparation.Proposal? = nil) {
        guard var edit, !edit.isEmpty else { NSSound.beep(); return }
        let proposed: SyntaxTree
        if let prepared {
            edit = prepared.edit
            proposed = prepared.tree
        } else {
            // An edit inside an evaluated layout voice keeps its anchors in step.
            if tree.text.contains("\\pondsideLayout") {
                let edited = SyntaxTree(edit.edits.apply(to: tree.text))
                let anchors = StructuralEditing.layoutAnchorEdits(before: tree, after: edited, root: score.root.tree)
                if !anchors.isEmpty, (edit.edits + anchors).normalized.isNonOverlapping {
                    let moved = StructuralEditing.layoutAnchorEditsInAfter(before: tree, after: edited, root: score.root.tree)
                    edit = ScoreEdit(name: edit.name, edits: edit.edits + anchors,
                                     selectionAnchors: edit.selectionAnchors.map { moved.mapOffset($0) })
                }
            }
            // A collection is zero-length music: it never grows the unmetered
            // bar, so its edits apply directly, as in metered entry.
            if unmeteredStart != nil, !collection, !selectionInCollection {
                enqueueUnmeteredEdit(edit)
                return
            }
            proposed = structuralFile(activeFile).parse(edit.edits.apply(to: tree.text))
            if StructuralEditing.isManaged(score.root.tree) {
                do {
                    try StructuralEditing.verifyContentEdit(in: activeFile.url.path, before: tree,
                        proposed: proposed, root: score.root.tree, timeless: timelessCommands, musicFree: musicFreeCommands)
                } catch let overflow as StructuralEditing.Overflow {
                    showLens(closesOnRender: false)
                    lens?.showFeedback("Doesn’t fit in \(overflow.meter.beats)/\(overflow.meter.beatType) · ⌥U for unmetered entry")
                    return
                } catch { structuralError(error); return }
            }
        }
        editFeedback?.dismiss()
        editFeedback = nil
        let old = editor.text
        let oldBytes = Array(old.utf8)
        let newBytes = edit.edits.apply(to: oldBytes)
        // One replacement spanning the edits: the file result is identical,
        // and the text view gets a single undo step.
        let lo = edit.edits.map(\.range.lowerBound).min()!
        let hi = edit.edits.map(\.range.upperBound).max()!
        let newHi = hi + newBytes.count - oldBytes.count
        let replacement = String(decoding: newBytes[lo..<newHi], as: UTF8.self)
        let a = OffsetConversion.utf16(fromUTF8: lo, in: old)
        let b = OffsetConversion.utf16(fromUTF8: hi, in: old)
        let wasDiscontiguous = selectionRangesUTF8().count > 1
        let selectedMembers = targets().notes.map { edit.edits.mapOffset(tree.notes[$0].name.lowerBound) }
        let beforeSelection = NoteSelection(file: activeFile.url, range: selectionUTF8(), entering: enteringNotes, ranges: selectionRangesUTF8())
        let beforeSources = Dictionary(uniqueKeysWithValues: score.files.map { ($0.url, $0.text) })
        let manager = activeFile.undoManager
        // Score commands own their source and selection snapshots. Ordinary
        // typing in Source continues to use TextKit's native undo actions.
        editor.textView.breakUndoCoalescing()
        manager.disableUndoRegistration()
        applyingScoreEdit = true
        preparedScoreTree = proposed
        for change in edit.edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            let start = OffsetConversion.utf16(fromUTF8: change.range.lowerBound, in: old)
            let end = OffsetConversion.utf16(fromUTF8: change.range.upperBound, in: old)
            engraving?.recordReplacement(in: start..<end, newLength: change.replacement.utf16.count)
        }
        editor.replace(NSRange(location: a, length: b - a), with: replacement, actionName: edit.name)
        preparedScoreTree = nil
        applyingScoreEdit = false
        manager.enableUndoRegistration()
        editor.textView.breakUndoCoalescing()

        // The document re-parsed synchronously; select what the edit produced.
        let new = tree
        let selected = edit.selectionAnchors.compactMap { anchor in
            new.events.firstIndex { $0.range.lowerBound == anchor } ?? new.eventIndex(at: anchor)
        }
        if selected.isEmpty {
            setSelection(utf8: lo..<lo, scroll: false, refresh: prepared == nil)
        } else if wasDiscontiguous {
            let members = selectedMembers.compactMap { offset in new.notes.first { $0.name.lowerBound == offset } }
            let memberEvents = Set(members.compactMap(\.event))
            setSelections(selected.filter { !memberEvents.contains($0) }.map { new.events[$0].range } + members.map(\.spelledRange), scroll: prepared == nil, refresh: prepared == nil)
        } else {
            selectEvents(selected, scroll: prepared == nil, refresh: prepared == nil)
        }
        if prepared != nil { followNavigationAfterPause() }
        let afterSelection = NoteSelection(file: activeFile.url, range: selectionUTF8(), entering: enteringNotes, ranges: selectionRangesUTF8())
        registerNoteUndo(expected: beforeSources, replacements: [activeFile.url: tree.text], before: beforeSelection, after: afterSelection,
                         manager: manager, name: edit.name, token: NoteUndoToken())
        if let prepared { cachedLens = (tree.root, score.root.tree.root, prepared.lens) }
        if !lensNoteDismissed || lensNoteTask == nil { showLens(closesOnRender: true) }
    }

    private func synchronizeScoreSource() {
        // TextKit may deliver its undo notification before the deferred
        // model refresh. Score commands must use the visible text.
        if editor.text != activeFile.text { editor.onUserEdit?(editor.text) }
    }

    @discardableResult
    private func copyNotation() -> Bool {
        synchronizeScoreSource()
        let cues = selectedCues()
        if !cues.isEmpty {
            guard let clip = CueClipboard.copy(cues, in: tree, root: score.root.tree) else {
                statusBar.flash("Select cues in one voice to copy")
                return false
            }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(clip.text, forType: .string) else {
                statusBar.flash("Could not access the clipboard")
                return false
            }
            statusBar.flash("Cues copied · select music and ⌘V puts them there")
            return true
        }
        if let tempo = selectedTempo() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tree.string(tempo), forType: .string)
            statusBar.flash("Tempo copied · select a note and ⌘V puts it there")
            return true
        }
        // A collection (or some of its notes) copies as a collection.
        let clip = selectedCollection().map { c in
            ScoreEditor.collectionClipboard(c, in: tree, notes: Set(targets().events).isSubset(of: c.events) && !targets().events.isEmpty
                                            ? targets().events.flatMap { tree.events[$0].notes } : nil)
        }
        guard let text = clip ?? NotationClipboard.copy(tree: tree, events: targets().events) else {
            statusBar.flash("Select notes or rests in one voice to copy")
            return false
        }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            statusBar.flash("Could not access the clipboard")
            return false
        }
        statusBar.flash("Notation copied")
        return true
    }

    private func cutNotation() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.cutNotation() }; return }
        synchronizeScoreSource()
        let cues = selectedCues()
        let tempo = selectedTempo()
        guard copyNotation() else { return }
        if !cues.isEmpty { deleteCues(cues, cutting: true); return }
        enteringNotes = false
        // The ghost: what was cut leaves the page at once, as ⌫ does.
        let gone = highlighted, path = activeFile.url.path, before = activeFile.text
        if let tempo {
            apply(ScoreEditor(tree).removeTempo(at: tempo.lowerBound), collection: true)
        } else {
            apply(ScoreEditor(tree).delete(events: targets().events))
        }
        if activeFile.text != before {
            canvas.provisionalDelete(gone, path: path)
            refreshHighlight(reveal: false)
        }
    }

    private func pasteNotation() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.pasteNotation() }; return }
        synchronizeScoreSource()
        if let text = NSPasteboard.general.string(forType: .string), let clip = CueClipboard.read(text) {
            pasteCues(clip)
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string),
              let anchor = targets().events.max() else {
            statusBar.flash("Select where to paste notation")
            return
        }
        // A tempo mark goes before the selected note, replacing one there.
        if let tempo = ScoreEditor.tempoCommand(in: text) {
            guard let first = targets().events.min() else { NSSound.beep(); return }
            enteringNotes = false
            let ghostAt = firstHighlighted(), path = activeFile.url.path, before = activeFile.text
            apply(ScoreEditor(tree).insertCommand(tempo, before: first, name: "Paste Tempo"), collection: true)
            if activeFile.text != before, let ghostAt {
                canvas.provisionalBadge([ghostAt], path: path, text: String(tempo.dropFirst("\\tempo ".count)))
            }
            return
        }
        if SyntaxTree(text).collections.count == 1 {
            guard let edit = ScoreEditor(tree).pasteCollection(text, after: anchor, step: noteInput.armedDuration ?? .quarter,
                                                               root: score.root.tree, parse: structuralFile(activeFile).parse) else {
                statusBar.flash("No room for the collection there")
                NSSound.beep()
                return
            }
            enteringNotes = false
            ensureCollectionsKit()
            apply(edit)
            return
        }
        let edit: ScoreEdit?
        do {
            edit = try unmeteredStart == nil
                ? StructuralEditing.pasteNotation(text, after: anchor, in: tree, root: score.root.tree,
                    timeless: timelessCommands, parsing: structuralFile(activeFile).parse)
                : ScoreEditor(tree).pasteNotation(text, after: anchor, parsing: structuralFile(activeFile).parse)
        } catch let overflow as StructuralEditing.Overflow {
            showLens(closesOnRender: false)
            lens?.showFeedback("Doesn’t fit in \(overflow.meter.beats)/\(overflow.meter.beatType) · ⌥U for unmetered entry")
            return
        } catch { structuralError(error); return }
        guard let edit else {
            statusBar.flash("The clipboard does not contain supported LilyPond notation")
            return
        }
        enteringNotes = false
        let engraved = isEngraved(anchor)
        let anchorPositions = engraved ? highlighted : []
        let anchorDiatonic = engraved ? tree.events[anchor].notes.first.map { tree.notes[$0].absolute.diatonicIndex } : nil
        let anchorMeasure = StructuralEditing.measure(in: tree, at: tree.events[anchor].range.lowerBound)?.name
        let before = activeFile.text
        apply(edit)
        // The ghost: the pasted notes after the anchor, chained, until LilyPond answers.
        guard activeFile.text != before, anchorDiatonic != nil else { return }
        guard targets().events.allSatisfy({ StructuralEditing.measure(in: tree, at: tree.events[$0].range.lowerBound)?.name == anchorMeasure }) else { return }
        var first = true
        for e in targets().events.sorted() {
            guard let n = tree.events[e].notes.first else { continue }
            canvas.provisionalInsert(after: first ? anchorPositions : [], path: activeFile.url.path,
                                     anchorDiatonic: first ? anchorDiatonic : nil, diatonic: tree.notes[n].absolute.diatonicIndex)
            first = false
        }
    }

    private func repeatSelection() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.repeatSelection() }; return }
        synchronizeScoreSource()
        let events = targets().events
        guard let anchor = events.max() else {
            statusBar.flash("Select notes to repeat")
            return
        }
        let next = unmeteredStart == nil ? StructuralEditing.nextMeasureForEntry(after: anchor, in: tree, root: score.root.tree, timeless: timelessCommands,
                                                                                         musicFree: musicFreeCommands) : nil
        guard let edit = ScoreEditor(tree).repeatNotation(events: events, insertionAt: next?.body.lowerBound, parsing: structuralFile(activeFile).parse) else {
            statusBar.flash("Select notes or rests in one voice to repeat")
            NSSound.beep()
            return
        }
        enteringNotes = false
        apply(edit)
    }

    // MARK: Collections (DESIGN.md §13)

    /// The collection the selection means: its notes, or its (empty) command.
    private func selectedCollection() -> ScoreCollection? {
        ScoreEditor(tree).selectedCollection(events: targets().events, offset: selectionUTF8().lowerBound)
    }

    /// Whether the selection is in (or is) a collection.
    private var selectionInCollection: Bool {
        if tree.collection(at: selectionUTF8().lowerBound) != nil { return true }
        return targets().events.contains { tree.collection(containingEvent: $0) != nil }
    }

    /// `k`: an empty collection at the selection's start on the collections staff, selected so a–g fill it.
    private func insertCollection() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.insertCollection() }; return }
        synchronizeScoreSource()
        let r = selectionUTF8()
        // At a collection: the next one starts where this one's engraving
        // ends, not at its moment (where the two would print on top of each other).
        if gridMoment == nil, mouseInsertion == nil,
           let current = selectedCollection() ?? targets().events.max().flatMap({ tree.collection(containingEvent: $0) }) {
            insertCollection(following: current)
            return
        }
        // Music selected: a collection at its start, on the score's
        // collections staff (⌥⇧↑↓ then moves it to another).
        if gridMoment != nil {
            let offset = targets().events.min().map { tree.events[$0].range.lowerBound } ?? r.lowerBound
            guard insertCollection(atOffset: offset) else {
                statusBar.flash("No place for a collection at the cursor in this voice")
                NSSound.beep()
                return
            }
            return
        }
        if mouseInsertion == nil, let first = targets().events.min(), insertCollection(atOffset: tree.events[first].range.lowerBound) { return }
        let anchor = mouseInsertion.flatMap { tree.events.indices.contains($0.event) ? $0.event : nil }
            ?? targets().events.max()
            ?? tree.events.lastIndex { $0.range.upperBound <= r.lowerBound && $0.acceptsNoteEntry }
        guard let anchor, let edit = ScoreEditor(tree).insertCollection(after: anchor, parse: structuralFile(activeFile).parse) else {
            statusBar.flash("Select a note or click the staff where the collection starts")
            NSSound.beep()
            return
        }
        mouseInsertion = nil
        ensureCollectionsKit()
        apply(edit, collection: true)
        if let at = edit.selectionAnchors.first, let made = tree.collection(at: at) {
            setSelection(utf8: made.command)
            watchEmptyCollection(made)
        }
        enteringNotes = true
        updateInputStatus()
        statusBar.flash("Collection: type a–g · = - for sharp and flat · ⌥←→ moves it · ⎋ ends")
    }

    /// An empty collection at the grid cursor or source offset, on the staff the
    /// score keeps its collections on (`CollectionStaves.collectionStaff`),
    /// else on the event's own; selected for entry with the lens open.
    /// False when neither can take one (the caller falls back).
    private func insertCollection(atOffset offset: Int) -> Bool {
        let files = score.files
        guard let file = files.firstIndex(where: { $0 === activeFile }) else { return false }
        let parsers = files.map { structuralFile($0) }
        let trees = parsers.map(\.tree)
        let detected = CollectionStaves.collectionStaff(trees: trees)
        guard let target = detected ?? CollectionStaves.voices(trees: trees).first(where: { $0.file == file && $0.value.contains(offset) }),
              let made = CollectionStaves.insertEmpty(at: offset, file: file, into: target, trees: trees,
                                                      moment: gridMoment, parse: { parsers[$0].parse($1) }) else { return false }
        ensureCollectionsKit()
        let changes = made.edits.map { StructuralEditing.Change(file: files[$0.key].url.path, edits: $0.value) }
        // The file it changes first: its undo is that file's, which ⌘Z reaches.
        let destination = files[made.anchor.file]
        if destination !== activeFile { showFile(destination) }
        guard applyStructural(changes, name: "Insert Collection") else { return true }
        if let inserted = tree.collection(at: made.anchor.offset) {
            setSelection(utf8: inserted.command)
            watchEmptyCollection(inserted)
        }
        enteringNotes = true
        updateInputStatus()
        statusBar.flash("Collection on \\\(made.staffName)\(made.snapped ? " where the note there ends" : "")"
                        + " · type a–g · ⌥⇧↑↓ another staff · ⎋ ends")
        return true
    }

    private func insertCollection(following current: ScoreCollection) {
        let step = noteInput.armedDuration ?? .quarter
        let measured = engravedSpan(of: current)
        guard let (edit, snapped) = ScoreEditor(tree).insertCollection(following: current,
                                                                      later: measured ?? LensFraction(step.wholeNotes.0, step.wholeNotes.1),
                                                                      root: score.root.tree,
                                                                      parse: structuralFile(activeFile).parse) else {
            statusBar.flash("No room for another collection later in this voice")
            NSSound.beep()
            return
        }
        ensureCollectionsKit()
        apply(edit, collection: true)
        if let at = edit.selectionAnchors.first, let made = tree.collection(at: at) {
            setSelection(utf8: made.command)
            watchEmptyCollection(made)
        }
        enteringNotes = true
        updateInputStatus()
        statusBar.flash(snapped ? "Collection where the note there ends · type a–g · ⎋ ends"
                        : measured == nil ? "Collection the input duration later (nothing engraved to measure) · type a–g · ⎋ ends"
                        : "Collection after the last one · type a–g · ⌥←→ moves it · ⎋ ends")
    }

    private var engravedTrees: [String: (text: String, tree: SyntaxTree)] = [:]

    /// The score's files as last engraved (what the pages' links point
    /// into), the root first; nil before every file has been engraved.
    private func engravedFileTrees() -> [SyntaxTree]? {
        var trees: [SyntaxTree] = []
        for f in score.files {
            guard let text = f.engravedText else { return nil }
            let key = f.url.path
            if let cached = engravedTrees[key], cached.text == text {
                trees.append(cached.tree)
            } else {
                let parsed = structuralFile(f).parse(text)
                engravedTrees[key] = (text, parsed)
                trees.append(parsed)
            }
        }
        return trees
    }

    /// A link's path to its index in `score.files`, memoized.
    private func engravedFileIndex() -> (String) -> Int? {
        let files = score.files
        let score = score
        var indices: [String: Int?] = [:]
        return { path in
            if let known = indices[path] { return known }
            let found = score.file(for: path).flatMap { f in files.firstIndex { $0 === f } }
            indices[path] = found
            return found
        }
    }

    /// Moments to x on the current engraving, for the anchor line.
    private var momentMap: MomentMap?

    /// The dashed line where the selected collection is anchored, at its
    /// moment in the current text drawn on the latest engraving: a move
    /// shows at once, before the engraving that prints it.
    private let selectionMomentWorker = SelectionMomentWorker()
    private var selectionMomentTask: Task<Void, Never>?
    private var selectionMomentRevision = 0

    /// `reveal`: scroll the line into view. Only a selection the user just
    /// made does; a refresh (a file switch, an engraving) never moves the page.
    private func updateCollectionAnchor(reveal: Bool = false) {
        selectionMomentTask?.cancel()
        selectionMomentRevision += 1
        let revision = selectionMomentRevision
        let files = score.files
        guard let file = files.firstIndex(where: { $0 === activeFile }) else {
            canvas.setCollectionAnchor(nil, reveal: false)
            return
        }
        if let gridMoment { displaySelectionMoment(gridMoment, reveal: reveal); return }
        let collection = selectedCollection()
        let event = targets().events.min()
        if collection == nil, let moment = momentMap?.moment(file: file, positions: highlighted) {
            displaySelectionMoment(moment, reveal: reveal)
            return
        }
        guard collection != nil || event != nil else { displaySelectionMoment(nil, reveal: reveal); return }
        let trees = files.map(\.tree)
        let worker = selectionMomentWorker
        selectionMomentTask = Task { @MainActor [weak self] in
            let moment = await worker.moment(trees: trees, file: file, event: event, collection: collection?.command.lowerBound)
            guard !Task.isCancelled, let self, self.selectionMomentRevision == revision,
                  self.score.files.map({ ObjectIdentifier($0.tree.root) }) == trees.map({ ObjectIdentifier($0.root) }) else { return }
            self.selectionMomentTask = nil
            self.displaySelectionMoment(moment, reveal: reveal)
        }
    }

    private func displaySelectionMoment(_ moment: LensFraction?, reveal: Bool) {
        let moment = gridMoment ?? moment
        selectionMoment = moment
        updateTransportPosition()
        canvas.setCollectionAnchor(moment.flatMap { momentMap?.position(at: $0) }, reveal: reveal)
        updateHints()
    }

    /// Bars, beats and seconds of the latest timing log, for the line's stamp.
    private var clock: ScoreClock?

    private var momentMapGeneration = 0

    /// Builds the moment map for the pages just shown, off the main thread
    /// (it parses every engraved file and reads every system), so the
    /// first collection selected after an engraving shows its line at once.
    private func prepareMomentMap() {
        // The last engraving's map stays in use until this one is ready: the
        // line never blinks out while the new map is built.
        momentMapGeneration += 1
        let generation = momentMapGeneration
        var inputs: [(file: StructuralEditing.File, text: String)] = []
        for f in score.files {
            guard let text = f.engravedText else { return }
            inputs.append((structuralFile(f), text))
        }
        let pages = score.pages
        let log = score.timingLog
        let paths = score.files.map(\.url.path)
        let folder = score.url.deletingLastPathComponent()
        Task.detached(priority: .userInitiated) { [weak self] in
            let trees = inputs.map { $0.file.parse($0.text) }
            var known: [String: Int?] = [:]
            let map = MomentMap(trees: trees, pages: pages, fileIndex: { path in
                if let k = known[path] { return k }
                // As `ScoreDocument.file(for:)`: some paths are relative to the root's folder.
                let full = path.hasPrefix("/") ? path : folder.appendingPathComponent(path).path
                let found = paths.firstIndex { PathMatching.same(path, $0) || PathMatching.same(full, $0) }
                known[path] = found
                return found
            })
            let clock = log.map { ScoreClock(log: $0) }
            // The skips, which LilyPond leaves off the page, placed on it.
            let skips = SkipMarkers.markers(pages: pages, trees: trees, map: map, fileIndex: { known[$0] ?? nil })
            await MainActor.run { [weak self] in
                guard let self, self.momentMapGeneration == generation else { return }
                self.momentMap = map
                self.clock = clock
                self.canvas.momentMap = map
                if self.canvas.pages.count == skips.count {
                    self.canvas.setSkipMarkers(skips)
                    // Selecting a skip outlines its marker, as any engraved
                    // element: its position joins the file's links.
                    if self.score.addSkipLinks(skips.joined().compactMap(\.link)) {
                        self.rebuildEngravingMap(preservingMapping: true)
                    }
                }
                self.updateCollectionAnchor()
                self.refreshTransportHints()
            }
        }
    }

    /// How long after `collection` the first note column clear of its
    /// engraving comes (nil when the engraving can't say: none yet, or the
    /// collection runs off its system's end).
    private func engravedSpan(of collection: ScoreCollection) -> LensFraction? {
        let files = score.files
        var currentMoments = VoiceMoments(trees: files.map(\.tree))
        guard let file = files.firstIndex(where: { $0 === activeFile }), let engravedActive = activeFile.engravedText,
              let moment = currentMoments.moment(file: file, offset: collection.command.lowerBound)
        else { return nil }
        guard let trees = engravedFileTrees() else { return nil }
        // The collection's command in the engraved text (if it was engraved).
        let current = tree.text
        let utf16 = current.utf16.distance(from: current.startIndex,
                                           to: current.utf8.index(current.startIndex, offsetBy: collection.command.lowerBound))
        let engravedUTF16 = EngravingMap(engraved: engravedActive, current: current).engravedOffset(forCurrent: utf16)
        var offset: Int?
        if engravedUTF16 <= engravedActive.utf16.count {
            let index = engravedActive.utf16.index(engravedActive.startIndex, offsetBy: engravedUTF16)
            offset = engravedActive.utf8.distance(from: engravedActive.startIndex, to: index)
        }
        return CollectionFollow.span(ofCollectionAt: offset, moment: moment, file: file, trees: trees, pages: score.pages,
                                     fileIndex: engravedFileIndex(),
                                     noteCount: collection.notes.count,
                                     accidentals: collection.notes.filter { tree.notes[$0].absolute.alteration != 0 }.count)
    }

    /// ⌥←/⌥→: move by the input duration. r: a copy at the first note
    /// column clear of this one's engraving (the input duration later when
    /// nothing can be measured).
    private func shiftCollection(forward: Bool, copy: Bool) {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.shiftCollection(forward: forward, copy: copy) }; return }
        synchronizeScoreSource()
        guard let collection = selectedCollection() else {
            statusBar.flash("Select a collection (its notes) to \(copy ? "repeat" : "move") it")
            NSSound.beep()
            return
        }
        let step = noteInput.armedDuration ?? .quarter
        let measured = copy ? engravedSpan(of: collection) : nil
        guard let (edit, snapped) = ScoreEditor(tree).shiftCollection(collection,
                                                                     by: measured ?? LensFraction(step.wholeNotes.0, step.wholeNotes.1),
                                                                     forward: forward, copy: copy,
                                                                     root: score.root.tree, parse: structuralFile(activeFile).parse) else {
            statusBar.flash(forward ? "No room for the collection later in this voice" : "No room for the collection earlier in this voice")
            NSSound.beep()
            return
        }
        let wasEmpty = collection.events.isEmpty
        enteringNotes = false
        apply(edit)
        // An empty one has no note to select: keep its command selected (and
        // watched), or it would count as clicked away from.
        if wasEmpty, let at = edit.selectionAnchors.first, let made = tree.collection(at: at) {
            setSelection(utf8: made.command, scroll: false)
            if !copy { watchEmptyCollection(made) }
        }
        if snapped { statusBar.flash("That moment is inside a note: the collection goes where the note ends") }
    }

    // MARK: Empty collections

    /// A collection `k` made that has no notes yet: removed once the
    /// selection leaves it still empty (clicked away from, or ⎋ then an
    /// arrow), so abandoned ones never pile up in the source.
    private var emptyCollection: (url: URL, offset: Int)?
    private var emptyCheckScheduled = false

    private func watchEmptyCollection(_ collection: ScoreCollection) {
        guard collection.events.isEmpty else { return }
        emptyCollection = (activeFile.url, collection.command.lowerBound)
    }

    /// After the selection changes: on the next turn of the run loop, so a
    /// command that passes through other selections on its way (an insert,
    /// a move to another staff) has finished first.
    private func scheduleEmptyCollectionCheck(after delay: Double = 0) {
        guard emptyCollection != nil, !emptyCheckScheduled else { return }
        emptyCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.emptyCheckScheduled = false
            self.removeAbandonedEmptyCollection()
        }
    }

    private func removeAbandonedEmptyCollection() {
        guard let watched = emptyCollection else { return }
        guard !hasPendingNoteInput, !applyingScoreEdit, !applyingStructuralEdit else { scheduleEmptyCollectionCheck(after: 0.1); return }
        guard let file = score.files.first(where: { $0.url == watched.url }),
              let collection = file.tree.collection(at: watched.offset),
              collection.command.lowerBound == watched.offset, collection.events.isEmpty else {
            emptyCollection = nil   // filled, undone or edited away
            return
        }
        if file === activeFile, selectedCollection()?.command.lowerBound == watched.offset { return }   // still on it
        emptyCollection = nil
        guard let edit = ScoreEditor(file.tree).deleteCollection(collection, parse: structuralFile(file).parse) else { return }
        // Its own undo step; the selection the user just made stays.
        let keep = selectionUTF8()
        let same = file === activeFile
        let entering = enteringNotes
        guard applyStructural([StructuralEditing.Change(file: file.url.path, edits: edit.edits)],
                              name: "Remove Empty Collection") else { return }
        let range = same ? edit.edits.mapOffset(keep.lowerBound)..<max(edit.edits.mapOffset(keep.lowerBound), edit.edits.mapOffset(keep.upperBound)) : keep
        setSelection(utf8: range, scroll: false)
        enteringNotes = entering
    }

    /// ⌥⇧↑/⌥⇧↓: to the staff above or below, at the same moment.
    private func moveCollectionToStaff(_ direction: Int) {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.moveCollectionToStaff(direction) }; return }
        synchronizeScoreSource()
        guard let collection = selectedCollection(),
              let fileIndex = score.files.firstIndex(where: { $0 === activeFile }) else {
            statusBar.flash("Select a collection (its notes) to move it to another staff")
            NSSound.beep()
            return
        }
        let files = score.files
        let parsers = files.map { structuralFile($0) }
        guard let move = CollectionStaves.move(collectionAt: collection.command.lowerBound, file: fileIndex, direction: direction,
                                               trees: parsers.map(\.tree), parse: { parsers[$0].parse($1) }) else {
            statusBar.flash(direction < 0 ? "No staff above to move the collection to" : "No staff below to move the collection to")
            NSSound.beep()
            return
        }
        let changes = move.edits.map { StructuralEditing.Change(file: files[$0.key].url.path, edits: $0.value) }
        // Typing into it: keep typing on the new staff.
        let entering = enteringNotes
        enteringNotes = false
        // Show the staff it goes to first: the undo is registered with the
        // visible file's history, the one ⌘Z reaches.
        let target = files[move.anchor.file]
        if target !== activeFile { showFile(target) }
        guard applyStructural(changes, name: "Move Collection") else { return }
        if let made = tree.collection(at: move.anchor.offset) {
            if made.events.isEmpty {
                setSelection(utf8: made.command)
                if emptyCollection != nil { watchEmptyCollection(made) }
            }
            else if entering, let last = made.events.last { selectEvents([last]) }
            else { selectEvents(made.events) }
        }
        if entering {
            enteringNotes = true
            updateInputStatus()
        }
        if lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
        statusBar.flash("Collection moved to \\\(move.staffName)" + (move.snapped ? " (where the note there ends)" : ""))
    }

    private func deleteCollection(_ collection: ScoreCollection) {
        apply(ScoreEditor(tree).deleteCollection(collection, parse: structuralFile(activeFile).parse))
    }

    /// `\collection` is defined by Pondside's kit, written into lexicon.ily.
    private func ensureCollectionsKit() {
        let dir = score.url.deletingLastPathComponent()
        let include = dir.appendingPathComponent("lexicon.ily")
        let current = (try? String(contentsOf: include, encoding: .utf8)) ?? ""
        let root = score.root.text
        // An older lexicon.ily included the kit from the app; rewrite it.
        guard !current.contains("%% ---- pondside-collections.ily") || current.contains("\\include \"/")
                || !root.contains("\\include \"lexicon.ily\"") else { return }
        do {
            let lex = Lexicon.load(Lexicon.standardScopes(project: dir))
            let used = Set(score.files.flatMap { LexiconUse.find(in: $0.text).map(\.id) })
            try Data(lex.includeFile(for: used).utf8).write(to: include, options: .atomic)
            if !root.contains("\\include \"lexicon.ily\"") {
                let withInclude = GraphicEdit.withLexiconInclude(root)
                applyText(EngravingSettingsDocument.span(from: Array(root.utf8), to: Array(withInclude.utf8)), to: score.root,
                          name: "Include the Lexicon")
            }
        } catch {
            statusBar.flash("Could not write lexicon.ily: \(error)")
        }
    }

    // MARK: Keyboard note input

    private func keyInput(for event: NSEvent) -> KeyInput? {
        let flags = event.modifierFlags
        let shift = flags.contains(.shift), option = flags.contains(.option)
        let command = flags.contains(.command), control = flags.contains(.control)
        func k(_ key: KeyInput.Key) -> KeyInput {
            KeyInput(key, shift: shift, option: option, command: command, control: control)
        }
        switch event.specialKey {
        case .upArrow?: return k(.up)
        case .downArrow?: return k(.down)
        case .leftArrow?: return k(.left)
        case .rightArrow?: return k(.right)
        case .delete?, .deleteForward?, .backspace?: return k(.delete)
        case .carriageReturn?, .enter?, .newline?: return k(.enter)
        case .tab?: return k(.tab)
        default: break
        }
        if event.keyCode == 53 { return k(.escape) }
        // Use the typed character (layout-aware), keeping shift for symbols.
        guard var c = event.characters?.first else { return nil }
        // Caps Lock alone must not turn note letters into the ⇧ layer.
        if flags.contains(.capsLock), !shift, c.isLetter { c = Character(c.lowercased()) }
        return KeyInput(.character(c), shift: false, option: false, command: command, control: control)
    }

    private func handleScoreKey(_ event: NSEvent) -> Bool {
        synchronizeScoreSource()
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .option, event.keyCode == 32 {
            toggleUnmetered()
            return true
        }
        if unmeteredStart != nil, event.characters == "|" {
            finishUnmeteredBar()
            return true
        }
        guard let input = keyInput(for: event) else { return false }
        let actions = noteInput.handle(input, now: event.timestamp)
        if actions.isEmpty { return false }
        for action in actions {
            if let id = Self.command(teaching: action) { _ = KeyTeacher.shared.noteUsed(id, byKey: true) }
            perform(action)
        }
        if actions.contains(where: { Self.command(teaching: $0) != nil }) { updateHints() }
        return true
    }

    /// The catalog command a score key carried out, so using the key counts
    /// towards knowing it (`KeyLearning`). `.run` counts in `run(_:byKey:)`.
    private static func command(teaching action: InputAction) -> CommandID? {
        switch action {
        case .mark(let id): return id
        case .insertNote: return "add.note"
        case .insertRest: return "add.rest"
        case .setDuration: return "edit.duration"
        case .toggleDot: return "edit.dot"
        case .toggleAccidental: return "add.armAccidental"
        case .move: return "edit.up"
        case .delete: return "edit.delete"
        case .toggleSlur: return "add.slur"
        case .hairpin: return "add.crescendo"
        case .invert: return "edit.invert"
        case .insertCollection: return "add.collection"
        case .insertCue: return "add.cue"
        case .toggleBreath: return "add.breath"
        case .shiftCollection: return "edit.collectionLater"
        case .moveCollectionToStaff: return "edit.collectionStaffUp"
        case .select: return "go.next"
        case .addExpression: return "add.dynamic"
        case .togglePostEvent(let t): return t == "~" ? "add.tie" : (t == "[" || t == "]") ? "add.beam" : nil
        default: return nil
        }
    }

    @MainActor private final class InputHistory {
        var changes: [(Int, StructuralEditing.Change)] = []
    }
    private struct NoteSelection {
        var file: URL
        var range: Range<Int>
        var entering: Bool
        var ranges: [Range<Int>]? = nil
    }
    @MainActor private final class NoteUndoToken { var valid = true }
    private var inputUndoTokens: [(sequence: Int, token: NoteUndoToken)] = []
    private var inputDraftSelection: NoteSelection?
    private var inputPreparationBarriers: [() -> Void] = []

    private struct InputProposal {
        var sequence: Int
        var value: UnmeteredInputTransaction.Proposal
    }
    private var pendingNotes: [(UnmeteredInputPlan.Request, String)] = []
    private var inputLensDismissed = false
    private var inputTask: Task<Void, Never>?
    private var inputCommitTask: Task<Void, Never>?
    // Injectable persistence boundary; draft preparation never waits for it.
    var inputWriter: @Sendable (UnmeteredInputTransaction.Prepared) throws -> Void = { try UnmeteredInputTransaction.write($0) }
    private var inputAnchor: Int?
    private var inputDraftFiles: [StructuralEditing.File] = []
    private var inputBase: UnmeteredInputTransaction.Snapshot?
    private var inputPreparedCount = 0
    private var inputCommittedCount = 0
    private var inputReady: InputProposal?
    private var inputProvisional: InputProposal?
    private var inputHistory: InputHistory?
    private var inputWriteFailed = false
    private var inputBarriers: [() -> Void] = []
    var hasPendingNoteInput: Bool { lensNoteTask != nil || inputTask != nil || inputCommitTask != nil || !pendingNotes.isEmpty }

    func flushPendingNoteInput() async {
        while hasPendingNoteInput {
            if let task = lensNoteTask { await task.value }
            if let task = inputTask { await task.value }
            if let task = inputCommitTask { await task.value }
        }
    }

    private func selectLensEvent(at oldOffset: Int, in oldText: String, file: URL, extending: Bool, toggling: Bool) {
        guard activeFile.url == file else { return }
        let map = EngravingMap(engraved: oldText, current: tree.text)
        let oldUTF16 = OffsetConversion.utf16(fromUTF8: oldOffset, in: oldText)
        let offset = OffsetConversion.utf8(fromUTF16: map.currentOffset(forEngraved: oldUTF16), in: tree.text)
        guard let index = tree.eventIndex(at: offset) else { return }
        enteringNotes = tree.string(tree.events[index].range) == "s1*0"
        mouseInsertion = nil
        let anchor = extending ? (lensSelectionAnchor ?? targets().events.first ?? index) : index
        lensSelectionAnchor = anchor
        if toggling { toggleSelection(tree.events[index].range) }
        else { selectEvents([min(anchor, index), max(anchor, index)]) }
        showLens(closesOnRender: false, navigating: true)
        window?.makeFirstResponder(canvas)
    }

    private func afterNoteInput(_ action: @escaping () -> Void) {
        if hasPendingNoteInput { inputBarriers.append(action) } else { action() }
    }

    private func beginInputDraft(anchor override: Int? = nil) -> Bool {
        inputLensDismissed = false
        if inputBase == nil {
            guard let anchor = override ?? targets().events.max(), tree.events.indices.contains(anchor) else { return false }
            inputAnchor = anchor
            inputBase = score.inputSnapshot()
            inputDraftFiles = inputBase!.files
            inputHistory = InputHistory()
            inputDraftSelection = NoteSelection(file: activeFile.url, range: selectionUTF8(), entering: enteringNotes, ranges: selectionRangesUTF8())
            inputWriteFailed = false
            editor.textView.isEditable = false
        }
        return true
    }

    private func enqueueUnmeteredEdit(_ edit: ScoreEdit) {
        guard beginInputDraft() else { return }
        pendingNotes.append((.content(edit, discontiguous: selectionRangesUTF8().count > 1), ""))
        startInputPreparation()
    }

    private func enqueueUnmeteredNote(step: Int?) {
        guard beginInputDraft() else { return }
        guard let anchor = inputAnchor,
              let draftTree = inputDraftFiles.first(where: { $0.id == activeFile.url.path })?.tree,
              draftTree.events.indices.contains(anchor) else { return }
        let event = draftTree.events[anchor]
        let replacingFiller = enteringNotes && StructuralEditing.emptyEntryFillers(in: draftTree, at: anchor) != nil
        let duration = noteInput.armedDuration ?? (replacingFiller || draftTree.string(event.range) == "s1*0" ? .quarter : event.effectiveDuration)
        let request = UnmeteredInputPlan.Request.insert(step: step, duration: duration,
            octave: mouseInsertion?.octave, accidental: noteInput.armedAccidental, replacingEmptyMeasure: replacingFiller)
        let spelling = step.map { Pitch(step: $0, alteration: noteInput.armedAccidental ?? 0, octave: mouseInsertion?.octave ?? 1).description } ?? "r"
        pendingNotes.append((request, spelling + duration.text))
        enteringNotes = true
        if step != nil { noteInput.clearAccidental() }
        startInputPreparation()
    }

    private func pointInputCursor(_ proposal: inout UnmeteredInputTransaction.Proposal, at anchor: Int) {
        let offset = proposal.tree.events[anchor].range.lowerBound
        proposal.plan.selection = offset
        proposal.plan.selectionRange = offset..<offset
        proposal.lens.targetEvent = anchor
        proposal.lens.selected = [anchor]
        for index in proposal.lens.events.indices {
            proposal.lens.events[index].isTarget = proposal.lens.events[index].sourceEvent == anchor
        }
    }

    /// Every keystroke gets a new proposed CST and real lens model. This
    /// task never waits for file writes or LilyPond, even during a slow commit.
    private func startInputPreparation() {
        guard inputTask == nil, !inputWriteFailed, inputPreparedCount < pendingNotes.count else { return }
        inputTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inputTask = nil
                let actions = self.inputPreparationBarriers
                self.inputPreparationBarriers = []
                for action in actions { action() }
                self.startInputPreparation()
                self.finishInputIfIdle()
            }
            while self.inputPreparedCount < self.pendingNotes.count, !Task.isCancelled, !self.inputWriteFailed {
                let request = self.pendingNotes[self.inputPreparedCount].0
                let files = self.inputDraftFiles
                let previousSelection = self.inputDraftSelection
                let active = self.activeFile.url.path, root = self.score.root.url.path
                guard let anchor = self.inputAnchor else { break }
                do {
                    var value = try await Task.detached(priority: .userInitiated) {
                        try UnmeteredInputTransaction.propose(request, files: files, root: root, active: active, anchor: anchor)
                    }.value
                    guard !Task.isCancelled, !self.inputWriteFailed else { break }
                    if self.enteringNotes, let last = value.lens.selected.max() { self.pointInputCursor(&value, at: last) }
                    self.inputPreparedCount += 1
                    let newSelection = NoteSelection(file: self.activeFile.url, range: value.plan.selectionRange, entering: self.enteringNotes, ranges: value.plan.selectionRanges)
                    if case .restore = request { /* inverse was registered synchronously by NSUndoManager */ }
                    else if let previousSelection {
                        let before = Dictionary(uniqueKeysWithValues: files.map { (URL(fileURLWithPath: $0.id), $0.tree.text) })
                        let after = Dictionary(uniqueKeysWithValues: value.plan.files.compactMap { file -> (URL, String)? in
                            let url = URL(fileURLWithPath: file.id)
                            return before[url] == file.tree.text ? nil : (url, file.tree.text)
                        })
                        let token = NoteUndoToken()
                        self.inputUndoTokens.append((self.inputPreparedCount, token))
                        self.registerNoteUndo(expected: before, replacements: after, before: previousSelection, after: newSelection,
                                              manager: self.activeFile.undoManager, name: value.plan.name, token: token)
                    }
                    self.inputDraftSelection = newSelection
                    self.inputDraftFiles = value.plan.files
                    self.inputAnchor = value.tree.eventIndex(at: value.plan.selection)
                    for change in value.plan.changes { self.inputHistory?.changes.append((self.inputPreparedCount, change)) }
                    let proposal = InputProposal(sequence: self.inputPreparedCount, value: value)
                    self.inputProvisional = proposal
                    self.inputReady = proposal
                    if !self.inputLensDismissed { self.showLens(closesOnRender: false) }
                    self.startInputCommit()
                } catch {
                    self.keepInputRecovery()
                    for entry in self.inputUndoTokens where entry.sequence > self.inputPreparedCount { entry.token.valid = false }
                    self.pendingNotes = Array(self.pendingNotes.prefix(self.inputPreparedCount))
                    self.statusBar.flash("Note input draft could not be prepared: \(error). Queued notes were kept in Pondside/Recovery.")
                    break
                }
            }
        }
    }

    /// Disk catches up independently, coalescing only persistence. The
    /// lens keeps the newest proposed CST while an older revision is saved.
    private func startInputCommit() {
        guard inputCommitTask == nil, inputReady != nil else { return }
        inputCommitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inputCommitTask = nil; self.finishInputIfIdle() }
            while self.inputReady != nil, !self.inputWriteFailed {
                try? await Task.sleep(for: .milliseconds(40))
                guard let ready = self.inputReady, let snapshot = self.inputBase else { break }
                self.inputReady = nil
                do {
                    let (prepared, next) = await Task.detached(priority: .userInitiated) {
                        let prepared = UnmeteredInputTransaction.preparingCommit(ready.value.plan, snapshot: snapshot)
                        return (prepared, UnmeteredInputTransaction.committedSnapshot(prepared))
                    }.value
                    self.score.willWriteInput(prepared)
                    let writer = self.inputWriter
                    try await Task.detached(priority: .userInitiated) { try writer(prepared) }.value
                    self.score.adoptInput(prepared)
                    self.inputBase = next
                    self.inputCommittedCount = ready.sequence
                    self.applyingStructuralEdit = true
                    for (url, text) in prepared.replacements { self.editor.mergeExternal(text, into: url, registeringUndo: false) }
                    self.applyingStructuralEdit = false
                    self.rebuildEngravingMap()
                    self.setSelections(prepared.plan.selectionRanges ?? [prepared.plan.selectionRange], scroll: false)
                    AppRPC.shared.publish("score.changed", ["path": .string(self.activeFile.url.path), "by": .string("app")])
                } catch {
                    self.keepInputRecovery()
                    self.inputWriteFailed = true
                    self.inputTask?.cancel()
                    self.inputReady = nil
                    self.statusBar.flash("Note input could not be saved: \(error). The proposed source was kept in Pondside/Recovery.")
                    break
                }
            }
        }
    }

    private func keepInputRecovery() {
        for draft in inputDraftFiles {
            if let file = score.files.first(where: { $0.url.path == draft.id }) { score.stashRecovery(draft.tree.text, for: file, label: "note-input") }
        }
        score.stashRecovery("\\version \"2.26.0\"\n\\absolute { " + pendingNotes.map(\.1).joined(separator: " ") + " }\n", for: activeFile, label: "queued-notes")
    }

    private func finishInputIfIdle() {
        guard inputTask == nil, inputCommitTask == nil else { return }
        guard inputWriteFailed || (inputReady == nil && inputCommittedCount == pendingNotes.count) else { return }
        if inputWriteFailed {
            for entry in inputUndoTokens where entry.sequence > inputCommittedCount { entry.token.valid = false }
        }
        inputUndoTokens = []
        inputDraftSelection = nil
        if !inputWriteFailed, let final = inputProvisional {
            if selectionRangesUTF8() != (final.value.plan.selectionRanges ?? [final.value.plan.selectionRange]) { setSelections(final.value.plan.selectionRanges ?? [final.value.plan.selectionRange], scroll: false) }
            cachedLens = (tree.root, score.root.tree.root, final.value.lens)
        }
        inputBase = nil
        inputAnchor = nil
        inputDraftFiles = []
        inputReady = nil
        inputProvisional = nil
        pendingNotes = []
        inputPreparedCount = 0
        inputCommittedCount = 0
        inputHistory = nil
        inputWriteFailed = false
        editor.textView.isEditable = true
        if !inputLensDismissed { showLens(closesOnRender: false) }
        let actions = inputBarriers
        inputBarriers = []
        for action in actions { action() }
    }

    private var breakEditTask: Task<Void, Never>?
    private var pendingBreak: (measure: String, kind: StructuralEditing.BreakKind)?
    private var breakProgressBaseline: [String: StructuralEditing.BreakKind]?
    private var breakAwaitingGeneration: Int?
    private var enteringNotes = false

    private let lensNoteWorker = LensNotePreparation()
    private var lensNoteTask: Task<Void, Never>?
    private var queuedLensActions: [InputAction] = []
    private var lensNoteDismissed = false

    private func prepareLensNote(_ action: InputAction) {
        let source = tree
        let structure = score.root.tree
        let file = structuralFile(activeFile)
        let ranges = selectionRangesUTF8()
        let trees = score.files.map(\.tree)
        let worker = lensNoteWorker
        lensNoteDismissed = false
        let task = Task.detached(priority: .userInitiated) {
            try await worker.prepare(action, file: file, structure: structure, files: trees, ranges: ranges)
        }
        lensNoteTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.lensNoteTask = nil
                    while self.lensNoteTask == nil, !self.queuedLensActions.isEmpty {
                        self.perform(self.queuedLensActions.removeFirst())
                    }
                    if !self.hasPendingNoteInput {
                        let actions = self.inputBarriers
                        self.inputBarriers = []
                        for action in actions { action() }
                    }
                }
            }
            do {
                let prepared = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                guard !Task.isCancelled, let self else { return }
                guard self.activeFile.url.path == file.id,
                      self.tree.root === source.root, self.score.root.tree.root === structure.root else {
                    self.queuedLensActions.removeAll()
                    return
                }
                let shifted = self.highlighted
                self.apply(prepared.edit, prepared: prepared)
                if case .move(let move) = action {
                    switch move {
                    case .step(let n): self.canvas.provisionalShift(shifted, path: file.id, halfSpaces: n)
                    case .octave(let n): self.canvas.provisionalShift(shifted, path: file.id, halfSpaces: n * 7)
                    case .chromatic: break
                    }
                }
                self.updateInputStatus(refreshLens: false)
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, let self else { return }
                if let overflow = error as? StructuralEditing.Overflow {
                    self.lens?.showFeedback("Doesn’t fit in \(overflow.meter.beats)/\(overflow.meter.beatType) · ⌥U for unmetered entry")
                } else { self.lens?.showRejection(String(describing: error)) }
            }
        }
    }

    private func perform(_ action: InputAction) {
        if lensNoteTask != nil { queuedLensActions.append(action); return }
        if !hasPendingNoteInput, lens?.isOpen == true, !enteringNotes, mouseInsertion == nil,
           unmeteredStart == nil || selectionInCollection {
            switch action {
            case .move, .setDuration, .toggleDot, .toggleAccidental:
                let selected = targets()
                if !selected.events.isEmpty || !selected.notes.isEmpty {
                    if case .toggleAccidental = action { noteInput.clearAccidental() }
                    prepareLensNote(action)
                    return
                }
            default: break
            }
        }
        // Collection edits bypass the unmetered draft: let it land first.
        if hasPendingNoteInput, unmeteredStart == nil || selectionInCollection {
            afterNoteInput { [weak self] in self?.perform(action) }
            return
        }
        // A single-note draft remains editable while its source commit is in
        // flight. Resolve each intention on the worker's newest CST, never
        // against the older committed offsets or behind a persistence barrier.
        if hasPendingNoteInput, unmeteredStart != nil, !enteringNotes,
           inputProvisional?.value.lens.selected.count == 1 {
            switch action {
            case .move, .setDuration, .toggleDot, .toggleAccidental, .delete, .togglePostEvent, .toggleSlur:
                if case .toggleAccidental = action { noteInput.clearAccidental() }
                inputLensDismissed = false
                pendingNotes.append((.action(action), ""))
                startInputPreparation()
                return
            default: break
            }
        }
        if hasPendingNoteInput {
            switch action {
            case .insertNote, .insertRest, .buffer: break
            case .setDuration where enteringNotes: break
            case .toggleDot where enteringNotes: break
            case .toggleAccidental where enteringNotes: break
            default:
                afterNoteInput { [weak self] in self?.perform(action) }
                return
            }
        }
        let scoreEditor = ScoreEditor(tree)
        let (events, notes) = targets()
        switch action {
        case .move(let move):
            let moved = events.allSatisfy { isEngraved($0) } ? highlighted : []
            let edit = scoreEditor.move(events: events, extraNotes: notes, by: move)
            apply(edit)
            // Instant feedback: a ghost at the new staff position until
            // LilyPond's engraving lands (M4, provisional rendering).
            if edit != nil {
                switch move {
                case .step(let n): canvas.provisionalShift(moved, path: activeFile.url.path, halfSpaces: n)
                case .octave(let n): canvas.provisionalShift(moved, path: activeFile.url.path, halfSpaces: 7 * n)
                case .chromatic: break
                }
            }
        case .setDuration(let d):
            // At a clicked insertion point the duration is for the note to
            // come, not the anchor already selected.
            if enteringNotes || mouseInsertion != nil {
                noteInput.arm(d)
                updateInputStatus()
            } else if !events.isEmpty {
                applyShowingDuration(scoreEditor.setDuration(events: events, to: d))
            }
            updateInputStatus()
        case .toggleDot:
            if enteringNotes || mouseInsertion != nil {
                updateInputStatus()
            } else if !events.isEmpty {
                applyShowingDuration(scoreEditor.toggleDot(events: events))
            }
            updateInputStatus()
        case .toggleAccidental(let alteration):
            let pitchedSelection = !notes.isEmpty || events.contains { !tree.events[$0].notes.isEmpty }
            if enteringNotes || mouseInsertion != nil || !pitchedSelection {
                if !events.isEmpty { enteringNotes = true }
                updateInputStatus()
            } else {
                noteInput.clearAccidental()
                apply(scoreEditor.toggleAccidental(alteration, events: events, extraNotes: notes, structure: score.root.tree))
                updateInputStatus()
            }
        case .insertNote(let step):
            enteringNotes = true
            insert(step: step)
        case .insertRest:
            // A selected collection: r repeats it at the first column clear of it.
            if mouseInsertion == nil, selectedCollection() != nil {
                shiftCollection(forward: true, copy: true)
                return
            }
            // With a stretch selected (not a single entry anchor or a clicked
            // insertion point), r repeats the stretch instead of adding a rest.
            if mouseInsertion == nil, Set(events).count > 1 {
                repeatSelection()
                return
            }
            enteringNotes = true
            insert(step: nil)
        case .delete:
            // At a clicked insertion point, Backspace cancels the point; it
            // does not delete the anchor the user did not choose.
            if mouseInsertion != nil {
                mouseInsertion = nil
                updateInputStatus()
                statusBar.flash("Insertion point cleared")
                return
            }
            if !selectedCues().isEmpty {
                deleteCues(selectedCues())
                return
            }
            if let mark = selectedSlurMark() {
                let gone = highlighted
                let edit = scoreEditor.removeSlur(at: mark.range.lowerBound)
                apply(edit)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            if let time = selectedTimeSignature() {
                removeTimeSignature(at: time)
                return
            }
            if let command = selectedMusicCommand() {
                let gone = highlighted
                let edit = scoreEditor.removeMusicCommand(at: command.lowerBound)
                // A key, clef or breath mark takes no time.
                apply(edit, collection: true)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            if let graphic = selectedGraphic() {
                let gone = highlighted
                let edit = scoreEditor.removeGraphic(at: graphic.lowerBound)
                // A graphic's start and stop take no time.
                apply(edit, collection: true)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            if let tempo = selectedTempo() {
                let gone = highlighted
                let edit = scoreEditor.removeTempo(at: tempo.lowerBound)
                // A tempo takes no time: it never grows an unmetered bar.
                apply(edit, collection: true)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            let dynamics = selectedDynamics()
            if dynamics.count > 1, dynamics.count == selectionRangesUTF8().count {
                let gone = highlighted
                let edit = scoreEditor.removeDynamics(at: dynamics.map { $0.range.lowerBound })
                apply(edit)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            if let mark = selectedMark() {
                let gone = highlighted
                let edit = scoreEditor.removeMark(at: mark.range.lowerBound)
                apply(edit)
                if edit != nil {
                    canvas.provisionalDelete(gone, path: activeFile.url.path)
                    refreshHighlight(reveal: false)
                }
                return
            }
            if let collection = selectedCollection(), Set(events) == Set(collection.events) {
                deleteCollection(collection)
                return
            }
            let gone = events.allSatisfy { isEngraved($0) } ? highlighted : []
            let edit = scoreEditor.delete(events: events)
            apply(edit)
            if edit != nil {
                canvas.provisionalDelete(gone, path: activeFile.url.path)
                refreshHighlight(reveal: false)
            }
        case .invert:
            // In a collection, i inverts the whole collection.
            let collection = selectedCollection()
            guard let edit = scoreEditor.invert(events: collection?.events ?? events, extraNotes: collection == nil ? notes : []) else {
                statusBar.flash("Select two or more notes to invert")
                NSSound.beep()
                return
            }
            enteringNotes = false
            apply(edit)
        case .insertCollection:
            insertCollection()
        case .insertCue:
            addCue()
        case .toggleBreath:
            guard let last = events.max() else { NSSound.beep(); return }
            enteringNotes = false
            let edit = scoreEditor.toggleBreath(after: last)
            let at = engravedPositions(tree.events[last].range), gone = edit.map(removedPositions) ?? []
            let path = activeFile.url.path, before = activeFile.text
            // A breath takes no time: it never grows an unmetered bar.
            apply(edit, collection: true)
            if activeFile.text != before {
                canvas.provisionalHide(gone, path: path)
                if gone.isEmpty, edit?.name.hasPrefix("Add") == true {
                    canvas.provisionalMark(at, path: path, ghost: NotationMark.breathGhost)
                } else {
                    canvas.provisionalMark(at, path: path, ghost: nil)
                }
            }
        case .shiftCollection(let direction):
            shiftCollection(forward: direction > 0, copy: false)
        case .moveCollectionToStaff(let direction):
            moveCollectionToStaff(direction)
        case .toggleSlur:
            let pitched = events.filter { !tree.events[$0].notes.isEmpty }
            apply(scoreEditor.toggleSpan(open: "(", close: ")", events: pitched, name: "Slur"))
        case .togglePostEvent(let text):
            if expressionShown { expressionPlaced = true }
            let eligible = events.filter { tree.events[$0].acceptsNoteEntry }
            let edit = scoreEditor.togglePostEvent(text, events: eligible)
            let notes = eligible.map { engravedPositions(tree.events[$0].range) }
            let gone = edit.map(removedPositions) ?? []
            let path = activeFile.url.path, before = activeFile.text
            apply(edit)
            if activeFile.text != before, let ghost = MarkGhost.forPostEvent(text) {
                canvas.provisionalHide(gone, path: path)
                // Added where nothing was taken out; a toggle off just hides it.
                if gone.isEmpty { for positions in notes { canvas.provisionalMark(positions, path: path, ghost: ghost) } }
            }
        case .addExpression(let text, let each):
            if expressionOpenedLens {
                // The lens the expression opened closes once the page shows it.
                lensWasExplicit = false
                lensClosesOnRender = false
            }
            expressionPlaced = true
            let eligible = events.filter { tree.events[$0].acceptsNoteEntry }.sorted()
            apply(scoreEditor.setExpression(text, events: each ? eligible : Array(eligible.prefix(1))))
        case .hairpin(let crescendo):
            apply(scoreEditor.toggleSpan(open: crescendo ? "\\<" : "\\>", close: "\\!", events: events,
                                         name: crescendo ? "Crescendo" : "Decrescendo"))
        case .select(let step, let extend):
            if lens?.isOpen == true, !extend { stepLens(step); return }
            if step < 0, !extend, enteringNotes || mouseInsertion != nil {
                enteringNotes = false
                mouseInsertion = nil
                showLens(closesOnRender: false, navigating: true)
                return
            }
            enteringNotes = false
            moveSelection(by: step, extend: extend)
        case .clearSelection:
            enteringNotes = false
            if mouseInsertion != nil {
                mouseInsertion = nil
                noteInput.arm(nil)
                updateInputStatus()
                statusBar.flash("Insertion point cleared")
                return
            }
            // ⎋ with nothing selected disarms (ends mouse entry).
            if !hasSelection, noteInput.armedDuration != nil {
                noteInput.arm(nil)
                updateInputStatus()
                return
            }
            let r = selectionUTF8()
            let end = tree.eventIndex(at: r.upperBound).map { tree.events[$0].range.upperBound } ?? r.upperBound
            setSelection(utf8: end..<end, scroll: false)
        case .editSource:
            window?.makeFirstResponder(editor.textView)
        case .togglePageBreak:
            toggleStructuralBreak(before: events.min(), kind: .page)
        case .toggleSystemBreak:
            toggleStructuralBreak(before: targets().events.min())
        case .mark(let id):
            if let mark = NotationMarks.mark(id) { applyMark(mark) }
        case .run(let id):
            run(id, byKey: true)
        case .buffer:
            updateInputStatus()
        }
    }

    /// A mark key: the next variant of its family on the selection, and the
    /// status line says what the key does if pressed again.
    private func applyMark(_ mark: NotationMark) {
        let events = targets().events
        guard let result = ScoreEditor(tree).cycle(mark, events: events) else {
            statusBar.flash(mark.onRests ? "Select a note or rest first" : "Select one or more notes first")
            NSSound.beep()
            return
        }
        // The ghost: positions read before the edit changes the text.
        var marked = Set(events).filter { tree.events[$0].isPitched || (mark.onRests && tree.events[$0].acceptsNoteEntry) }.sorted()
        if mark.kind == .caesura { marked = Array(marked.suffix(1)) }
        let notes = marked.map { engravedPositions(tree.events[$0].range) }
        let logs = marked.map { tree.events[$0].effectiveDuration.log }
        let gone = removedPositions(result.edit)
        let path = activeFile.url.path, before = activeFile.text
        // A caesura takes no time: it never grows an unmetered bar.
        apply(result.edit, collection: mark.kind == .caesura)
        if activeFile.text != before {
            canvas.provisionalHide(gone, path: path)
            for (log, positions) in zip(logs, notes) {
                // A notehead's ghost follows the note value (hollow on long
                // notes), and the normal head stands in when the family ends.
                let ghost = mark.kind == .notehead
                    ? mark.ghost(result.variant, durationLog: log)
                    : result.variant.flatMap { mark.ghost($0) }
                canvas.provisionalMark(positions, path: path, ghost: ghost)
            }
        }
        let key = ScoreKeys.label(mark.key)
        let names = mark.variants.map(\.name)
        if let v = result.variant {
            let next = v + 1 < names.count ? names[v + 1].lowercased() : "remove"
            statusBar.flash("\(names[v]) · \(key) again: \(next)")
        } else {
            statusBar.flash("\(result.edit.name) · \(key) adds it again")
        }
    }

    private func insert(step: Int?) {
        if unmeteredStart != nil, mouseInsertion != nil || !selectionInCollection { enqueueUnmeteredNote(step: step); return }
        let r = selectionUTF8()
        // The first note typed into an empty collection (k makes one).
        if mouseInsertion == nil, let collection = tree.collection(at: r.lowerBound), collection.events.isEmpty,
           r.upperBound <= collection.command.upperBound {
            guard let step else {
                statusBar.flash("A collection holds pitches only: type a–g")
                NSSound.beep()
                return
            }
            enteringNotes = true
            apply(ScoreEditor(tree).insertIntoEmptyCollection(collection, step: step, accidental: noteInput.armedAccidental,
                                                             parse: structuralFile(activeFile).parse))
            noteInput.clearAccidental()
            updateInputStatus()
            return
        }
        let mouse = mouseInsertion.flatMap { tree.events.indices.contains($0.event) ? $0 : nil }
        // After the clicked insertion point or the selected event, or after
        // the event just before the caret.
        let anchor = mouse?.event
            ?? targets().events.max()
            ?? tree.events.lastIndex { $0.range.upperBound <= r.lowerBound && $0.acceptsNoteEntry }
        guard let anchor, tree.events[anchor].acceptsNoteEntry else {
            statusBar.flash("Select a note or click empty staff space to insert after (or type it in the source)")
            NSSound.beep()
            return
        }
        // Only an anchor the canvas already shows can place the ghost; a note
        // inserted since the last engraving chains from the previous ghost.
        let engraved = isEngraved(anchor)
        let anchorPositions = engraved ? highlighted : []
        let anchorDiatonic = engraved ? tree.events[anchor].notes.first.map { tree.notes[$0].absolute.diatonicIndex } : nil
        let emptyMeasureAnchor = tree.events[anchor].kind == .spacer && tree.string(tree.events[anchor].range) == "s1*0"
        let entryDuration = noteInput.armedDuration ?? (emptyMeasureAnchor ? DurationValue.quarter : nil)
        let next = unmeteredStart == nil && tree.collection(containingEvent: anchor) == nil
            ? StructuralEditing.nextMeasureForEntry(after: anchor, in: tree, root: score.root.tree, timeless: timelessCommands,
                                                                                         musicFree: musicFreeCommands) : nil
        let edit = ScoreEditor(tree).insert(step: step, after: anchor, duration: entryDuration,
                                            octave: step != nil ? mouse?.octave : nil, accidental: noteInput.armedAccidental,
                                            insertionAt: next?.body.lowerBound)
        if let next, let first = tree.events.indices.first(where: { next.body.contains(tree.events[$0].range.lowerBound) }) {
            selectEvents([first])
        }
        let before = activeFile.text
        apply(edit)
        guard edit != nil, activeFile.text != before else { return }
        mouseInsertion = nil
        if step != nil { noteInput.clearAccidental(); updateInputStatus() }
        // Instant feedback while LilyPond engraves: a ghost of the new note.
        if next == nil, step != nil, let e = targets().events.first, let n = tree.events[e].notes.first {
            canvas.provisionalInsert(after: anchorPositions, path: activeFile.url.path,
                                     anchorDiatonic: anchorDiatonic, diatonic: tree.notes[n].absolute.diatonicIndex)
        }
    }

    /// Whether the event already existed at the last engraving (its start
    /// maps exactly), so the glyphs at its position on the canvas are its
    /// own. A note inserted since starts inside the changed span: it isn't.
    private func isEngraved(_ event: Int) -> Bool {
        guard let map = engraving else { return false }
        let start = OffsetConversion.utf16(fromUTF8: tree.events[event].range.lowerBound, in: editor.text)
        return map.currentOffset(forEngraved: map.engravedOffset(forCurrent: start)) == start
    }

    /// Applies a duration change and badges the notes with their new value
    /// until the engraving shows it.
    private func applyShowingDuration(_ edit: ScoreEdit?) {
        let changed = targets().events.allSatisfy { isEngraved($0) } ? highlighted : []
        apply(edit)
        guard edit != nil, let e = targets().events.first else { return }
        canvas.provisionalBadge(changed, path: activeFile.url.path, text: tree.events[e].effectiveDuration.text)
    }

    private func moveSelection(by step: Int, extend: Bool) {
        let all = tree.events.indices.filter { tree.events[$0].kind != .lyric }
        guard !all.isEmpty else { return }
        let current = targets().events
        let r = selectionUTF8()
        let events = tree.events
        let next: Int
        if step > 0 {
            if let c = current.max() {
                next = all.first { $0 > c } ?? all.last!
            } else {
                next = all.first { events[$0].range.lowerBound >= r.lowerBound } ?? all.last!
            }
        } else {
            if let c = current.min() {
                next = all.last { $0 < c } ?? all.first!
            } else {
                next = all.last { events[$0].range.upperBound <= r.lowerBound } ?? all.first!
            }
        }
        if extend, let lo = current.min(), let hi = current.max() {
            selectEvents([min(lo, next), max(hi, next)])
        } else {
            selectEvents([next])
        }
        // ⇧←/→ widens the selection the score shows; the open lens shows
        // the same passage, not the note it was opened on.
        if lens?.isOpen == true {
            showLens(closesOnRender: false, navigating: true)
        }
    }

    private func updateInputStatus(refreshLens: Bool = true) {
        updateExpressionEntry()
        let accidental = noteInput.armedAccidental.map { $0 == 2 ? "♯ next" : ($0 == -2 ? "♭ next" : "♮ next") }
        statusBar.setInput(armed: [noteInput.armedDuration?.text, accidental].compactMap { $0 }.joined(separator: " "), buffer: noteInput.bufferText,
                           completion: noteInput.completion)
        updateHints()
        if refreshLens, lens?.isOpen == true || expressionShown { showLens(closesOnRender: false, navigating: true) }
        if noteInput.expression == nil { expressionShown = false }
    }

    /// Whether the lens is showing an expression typed after `\`.
    private var expressionShown = false
    private var expressionOpenedLens = false
    private var expressionPlaced = false

    /// `\` with music selected: the lens opens and shows the expression as
    /// it is typed, on the note it goes to, and the entry line above it.
    private func updateExpressionEntry() {
        guard let typed = noteInput.expression else {
            if expressionShown { lens?.expressionEntry = nil }
            // An expression that placed nothing closes the lens it opened;
            // a placed one leaves it to close on the render.
            if expressionShown, expressionOpenedLens, !expressionPlaced { closeLens() }
            expressionOpenedLens = false
            expressionPlaced = false
            return
        }
        guard !targets().events.isEmpty else { return }
        if !expressionShown, lens?.isOpen != true {
            showLens(closesOnRender: false)
            expressionOpenedLens = lens?.isOpen == true
        }
        expressionShown = true
        lens?.expressionEntry = LensExpressionEntry(typed: typed, completion: noteInput.completion)
    }

    /// The lens's dynamics with the expression being typed and selected marks highlighted.
    private func markExpressions(_ content: inout LensScoreWindow) {
        for mark in selectedDynamics() {
            for i in content.dynamics.indices where content.events[content.dynamics[i].event].sourceEvent == mark.event {
                content.dynamics[i].isSelected = true
            }
        }
        guard let typed = noteInput.expression, !typed.isEmpty, let first = targets().events.min(),
              let index = content.events.firstIndex(where: { $0.sourceEvent == first }) else { return }
        let elements = Expression.parse(typed + (noteInput.completion ?? ""))
        guard !elements.isEmpty else { return }
        content.dynamics.removeAll { $0.event == index }
        content.dynamics.append(LensDynamic(event: index, text: Expression.display(elements), elements: elements, isPreview: true))
    }

    // MARK: Status

    private func updateStatus() {
        let lily = score.installation.map { "LilyPond \($0.version)" } ?? "LilyPond —"
        var note: String?
        if let declared = score.declaredVersion, let v = score.installation?.version, declared != v {
            note = "Score declares \(declared); compiling with \(v)"
        }
        if let f = score.unlinkedFiles.first {
            // Never fail silently: say which music can't be clicked, and why.
            note = "\(f.displayName) has notes but no point-and-click links"
        }
        statusBar.setActivities(score.activities + (meterProbes > 0 ? ["Measuring bar..."] : []) + (agentNote.map { [$0] } ?? []))
        statusBar.setAgentWorking(agentWorking)
        statusBar.setErrorNavigationVisible(commandContext.hasErrors)
        statusBar.set(status: score.status, detail: firstErrorText(), zoom: canvas.zoom, toolchain: lily, note: note,
                      stale: score.showingCachedRender)
        firstEngraving.setActive(canvas.pages.isEmpty && score.status == .compiling)
        updateHints()
    }

    private func firstErrorText() -> String? {
        guard let d = score.files.lazy.flatMap({ $0.diagnostics }).first(where: { $0.severity == .error || $0.severity == .fatal }) else { return nil }
        if let line = d.line { return "line \(line): \(d.message)" }
        return d.message
    }

    /// The hint bar: only what the selection's keys do here, the keys the
    /// user hasn't learnt yet first (ScoreHints, KeyLearning).
    private func updateHints() {
        let scFocused = scPane.map { window?.firstResponder === $0.editor } == true
        statusBar.setKeyTarget(scFocused ? "SuperCollider" : window?.firstResponder === canvas ? "score" : "source")
        if scFocused {
            var hints = [Hint("⌃I", "indent", "sc.reindent"), Hint("⌘/", "comment", "sc.toggleComment")]
            if !isShowing(.lilypond) {
                hints.append(Hint("click cue in score", "show handler"))
            }
            statusBar.setHints(hints + [
                Hint("⌘↩", "evaluate selection / block", "sc.evaluate"),
                Hint("⇧↩", "evaluate line", "sc.evaluateLine"),
                Hint("⌘D", "help", "sc.help"),
                Hint("⎋", "complete", "sc.complete"),
            ])
            return
        }
        if optionGridHeld, window?.firstResponder === canvas, !canvas.legendArranging, !noteInput.isBuffering {
            // The cursor's step as a note value (StatusBarView draws it in Bravura).
            let note = StatusBarView.noteValue(denominator: gridDenominator).map { $0 + " " } ?? ""
            var gridHints = [Hint("⌥↑ ↓", "\(note)1/\(gridDenominator) step")]
            if canvas.collectionAnchor != nil { gridHints.append(Hint("⌥←┆→", "")) }
            statusBar.setHints(gridHints)
            return
        }
        var hints: [Hint]
        let learning = KeyTeacher.shared.learning
        if canvas.legendArranging {
            hints = [Hint("drag", "edges, gaps and examples"), Hint("⌥", "all examples"), Hint("⌘", "no snapping"), Hint("⎋", "done")]
            statusBar.setHints(hints)
            return
        }
        if canvas.graphicSectionSelection != nil {
            hints = [Hint("⌘L", "describe the marked section", "view.lens"), Hint("⌥drag", "another range"), Hint("⎋", "clears")]
        } else if noteInput.expression != nil {
            hints = [Hint("⇥", "completes"), Hint("⏎", "places it"), Hint("␣", "another word")]
        } else if hasSelection, window?.firstResponder !== canvas {
            hints = [Hint("click the score", "for note keys"), Hint("⌘J", "next pane", "pane.focusNext")]
        } else {
            hints = ScoreHints.hints(for: hintSelection, learning: learning)
            if hasSelection, !learning.isLearned(Self.shiftLayerID) { hints.append(Hint("hold ⇧", "more")) }
        }
        if hasSelection, canvas.collectionAnchor != nil, window?.firstResponder === canvas {
            hints.insert(Hint("⌥←┆→", ""), at: 0)
        }
        if case .errors = score.status { hints.insert(Hint("Next Error", "in the status bar jumps to the source"), at: 0) }
        if let text = frontMatterFile?.text, text != coverCheckedText {
            coverCheckedText = text
            canvas.coverPage = FrontMatter(text).sections.contains(.cover) ? 0 : nil
        } else if frontMatterFile == nil { canvas.coverPage = nil; coverCheckedText = nil }
        if canvas.legendArranging {
            // Icons for what each part of the legend does under a drag.
            hints = [Hint("✥", "table"), Hint("⇹", "column edge"), Hint("↕", "row gap"),
                     Hint("⇤⇥", "crop example"), Hint("⤡", "scale · ⌥ all"), Hint("⌘", "no snap"), Hint("⎋", "done", "file.arrangeLegend")]
        } else if canvas.legendInView || activeFile.url.lastPathComponent == FrontMatter.fileName {
            hints.insert(Hint("␣ f a", "✥ drag the legend", "file.arrangeLegend"), at: 0)
        }
        if !canvas.legendArranging, canvas.coverInView {
            hints.insert(Hint("␣ f c", "✨ cover image", "file.coverImage"), at: 0)
        }
        statusBar.setHints(hints + [Hint("⌘/", "all actions", "help.context")])
    }

    /// Counts towards the ⇧ layer being known: it was held to look.
    static let shiftLayerID: CommandID = "help.shiftLayer"

    /// What kind of thing is selected, for the hint bar.
    private var hintSelection: ScoreHints.Selection {
        if mouseInsertion != nil || noteInput.armedDuration != nil || enteringNotes { return .entering }
        guard hasSelection else { return .none }
        if !selectedCues().isEmpty { return .cue }
        if selectedCollection() != nil { return .collection }
        if selectedSlurMark() != nil || selectedMark() != nil || selectedTempo() != nil || selectedTimeSignature() != nil
            || selectedMusicCommand() != nil || selectedGraphic() != nil { return .mark }
        let events = Set(targets().events)
        if events.count > 1 { return .notes }
        if let e = events.first, tree.events.indices.contains(e), !tree.events[e].isPitched { return .rest }
        return .note
    }

    private var shiftLayerTask: Task<Void, Never>?

    /// ⇧ held alone in the score for a moment: the hint bar shows the ⇧ layer.
    private func shiftChanged(isDown: Bool) {
        shiftLayerTask?.cancel()
        guard isDown, window?.firstResponder === canvas, !noteInput.isBuffering else {
            statusBar.endLayer()
            return
        }
        shiftLayerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            _ = KeyTeacher.shared.noteUsed(Self.shiftLayerID, byKey: true)
            self.statusBar.showLayer("⇧ +", ScoreHints.shiftLayer(CommandCenter.shared.keymap))
        }
    }

    private func showDiagnostics() {
        let text = editor.text
        let source = SourceText(activeFile.compiledText ?? text)
        let map = EngravingMap(engraved: activeFile.compiledText ?? text, current: text)
        let current = SourceText(text)
        let ranges: [(NSRange, NSColor)] = activeFile.diagnostics.compactMap { d in
            guard let p = d.position(in: source), let i = source.index(of: p) else { return nil }
            let loc = map.currentOffset(forEngraved: source.utf16Offset(of: i))
            let start = current.index(utf16Offset: loc)
            let end = LilyLexing.tokenRange(in: current.string, at: start).upperBound
            let color = d.severity == .warning ? Theme.warning : Theme.error
            return (NSRange(location: loc, length: max(1, current.utf16Offset(of: end) - loc)), color)
        }
        editor.showDiagnostics(ranges)
    }

    // MARK: Actions (reached via the responder chain from menus)

    @objc func zoomIn(_ sender: Any?) { canvas.setZoom(canvas.zoom * 1.2) }
    @objc func zoomOut(_ sender: Any?) { canvas.setZoom(canvas.zoom / 1.2) }
    @objc func zoomToFitWidth(_ sender: Any?) { canvas.fitWidth() }
    @objc func actualSize(_ sender: Any?) { canvas.setZoom(1) }

    @objc func switchPane(_ sender: Any?) { run("pane.focusNext") }

    static let exportDirectoryKey = "Pondside.lastExportDirectory"

    /// Where the export panels open: the folder of the last export from any
    /// score (an app setting, never written into the project), else the
    /// score's folder.
    private var exportDirectory: URL {
        if let path = UserDefaults.standard.string(forKey: Self.exportDirectoryKey) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return score.url.deletingLastPathComponent()
    }

    private static func rememberExportDirectory(of destination: URL) {
        UserDefaults.standard.set(destination.deletingLastPathComponent().path, forKey: exportDirectoryKey)
    }

    @objc func exportPDF(_ sender: Any?) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = score.url.deletingPathExtension().lastPathComponent + ".pdf"
        panel.directoryURL = exportDirectory
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let dest = panel.url else { return }
            Self.rememberExportDirectory(of: dest)
            Task { @MainActor in await self.runExport(to: dest) }
        }
    }

    private func runExport(to dest: URL) async {
        statusBar.flash("Exporting PDF…")
        do {
            try await score.exportPDF(to: dest)
            statusBar.flash("Exported \(dest.lastPathComponent) — no local paths embedded")
        } catch {
            let alert = NSAlert(error: error)
            if let window { _ = await alert.beginSheetModal(for: window) }
        }
    }

    /// Saves the mockup, or with `electronics` the mix, as `format`.
    private func exportAudio(electronics: Bool, as format: AudioExport.Format) {
        guard let window else { return }
        guard let source = electronics ? mixURL : mockupURL else {
            if !electronics {
                statusBar.flash(score.isRenderingMockup ? "The mockup is still rendering: export it when it is ready"
                                                        : "No mockup yet: it renders after each engraving (MuseScore or fluidsynth needed)")
            } else if score.patchURL == nil {
                statusBar.flash("No mix yet: the score has no Pondside patch (open the SuperCollider pane to start one)")
            } else {
                statusBar.flash("No mix yet" + (score.mixProblem.map { ": \($0)" } ?? ": it renders after each mockup (SuperCollider needed)"))
            }
            NSSound.beep()
            return
        }
        if format == .mp3, AudioExport.findMP3Encoder() == nil {
            statusBar.flash("MP3 export needs LAME or ffmpeg: brew install lame")
            NSSound.beep()
            return
        }
        let name = score.url.deletingPathExtension().lastPathComponent + (electronics ? " (with electronics)" : " (mockup)")
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .mp3 ? .mp3 : .wav]
        panel.nameFieldStringValue = name + "." + format.fileExtension
        panel.directoryURL = exportDirectory
        let stale = electronics ? score.mixProblem
            : score.isRenderingMockup ? "the newest is still rendering" : nil
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let dest = panel.url else { return }
            Self.rememberExportDirectory(of: dest)
            Task { @MainActor in
                self.statusBar.flash("Exporting \(dest.lastPathComponent)…")
                do {
                    try await AudioExport.export(source, to: dest, format: format)
                    self.statusBar.flash("Exported \(dest.lastPathComponent)"
                        + (stale.map { " — from the last \(electronics ? "mix" : "mockup") that rendered (\($0))" } ?? ""))
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't export \(dest.lastPathComponent)"
                    alert.informativeText = "\(error)"
                    _ = await alert.beginSheetModal(for: window)
                }
            }
        }
    }

    // MARK: Score annotations

    static let collectionIndexesKey = "Pondside.showCollectionIndexes"
    static let cueTimesKey = "Pondside.showCueTimes"

    /// Both settings are the app's, like Lights Out: every open score follows.
    private func toggleAnnotation(_ key: String, shown: String, hidden: String) {
        let on = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(on, forKey: key)
        for case let controller as DocumentWindowController in NSApp.windows.map(\.windowController) {
            controller.refreshScoreAnnotations()
        }
        statusBar.flash(on ? shown : hidden)
    }

    /// The labels over this engraving, from the latest timing (the
    /// mockup's once it has rendered, so cue times match the audio).
    func refreshScoreAnnotations() {
        let defaults = UserDefaults.standard
        let indexes = defaults.bool(forKey: Self.collectionIndexesKey), times = defaults.bool(forKey: Self.cueTimesKey)
        guard let log = score.timingLog, indexes || times else {
            canvas.setScoreAnnotations(collections: [], cueTimes: [])
            return
        }
        let pages = canvas.pages.map(\.page)
        canvas.setScoreAnnotations(collections: indexes ? ScoreAnnotations.collections(log: log, pages: pages) : [],
                                   cueTimes: times ? ScoreAnnotations.cueTimes(log: log, pages: pages) : [])
    }

    @objc func revealInFinder(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([score.url])
    }

    // MARK: NSWindowDelegate

    /// Agents started for this window don't outlive Pondside.
    @objc private func appWillTerminate(_ notification: Notification) {
        agentHandle?.stop()
        requestSession?.close()
        patchSession?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard flushSuperCollider() else { return false }
        guard hasPendingNoteInput else { return true }
        Task { @MainActor [weak self] in
            await self?.flushPendingNoteInput()
            sender.performClose(nil)
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        structureTask?.cancel()
        graphicsContextTask?.cancel()
        navigationFollowTask?.cancel()
        breakEditTask?.cancel()
        canvas.clearBreakFeedback()
        player?.stop()
        player = nil
        stopPlayhead()
        agentHandle?.stop()
        requestIdle?.cancel()
        requestSession?.close()
        patchIdle?.cancel()
        patchSession?.close()
        closeLens()
        flushSuperCollider()
        NotificationCenter.default.removeObserver(self)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        saveLayout()
        score.files.forEach { $0.undoManager.removeAllActions(withTarget: self) }
        score.close()
        (NSApp.delegate as? PondsideAppDelegate)?.windowDidClose(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        score.revalidate()
        prepareNoteAudition()
    }

    /// ⌘Z from either pane undoes the visible file's edits, score and text alike.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        activeFile.undoManager
    }

    @objc private func undoHistoryChanged(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager,
              manager === activeFile.undoManager else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let text = self.editor.text
            guard !self.hasPendingNoteInput else { return }
            let fromSource = self.window?.firstResponder === self.editor.textView
            if text != self.activeFile.text {
                self.applyingScoreEdit = true
                self.editor.onUserEdit?(text)
                self.applyingScoreEdit = false
            }
            self.refreshHighlight(reveal: false)
            if fromSource, self.lens?.isOpen != true {
                self.closeLens()
            } else {
                self.showLens(closesOnRender: true)
            }
        }
    }
}

extension DocumentWindowController: ScoreCanvasDelegate {
    func canvas(_ canvas: ScoreCanvasView, didClick link: PointAndClickLocation?,
                at page: Int?, point: Point?, extending: Bool, toggling: Bool) {
        enteringNotes = false
        if hasPendingNoteInput {
            afterNoteInput { [weak self] in self?.canvas(canvas, didClick: link, at: page, point: point, extending: extending, toggling: toggling) }
            return
        }
        // A normal click is always note-oriented. A graphic's command link is
        // ignored here; the note under the click (or the nearest one) wins.
        if let link, !isGraphicLink(link) {
            guard let file = score.file(for: link.path) else {
                refreshHighlight(reveal: false)
                statusBar.flash("That object comes from \((link.path as NSString).lastPathComponent), outside this score's files")
                return
            }
            let toggling = toggling && file === activeFile
            // Resolved before switching files: the new file's map is rebuilt
            // off the main thread, and without it the click selects nothing.
            let offset = currentOffset(of: link, in: file)
            if file !== activeFile {
                showFile(file)
                statusBar.flash("Editing \(file.displayName)")
            }
            // Nothing to select: undo the outline the canvas drew at the click.
            guard let offset else { refreshHighlight(reveal: false); return }
            // LilyPond links a slur to its `(`, a time signature to its
            // `\time`, an articulation, dynamic or hairpin to its own
            // post-event: the click selects that, and ⌫ deletes it.
            if !extending, file === activeFile {
                let scoreEditor = ScoreEditor(tree)
                if let cue = tree.cue(at: offset) {
                    if toggling { toggleSelection(cue.command) }
                    else { selectCue(cue, name: "Cue \(cue.label) selected") }
                    revealHandler(of: cue, clicked: link)
                    return
                }
                if let mark = scoreEditor.slurMark(at: offset) {
                    selectSlur(mark)
                    window?.makeFirstResponder(canvas)
                    return
                }
                if let tempo = scoreEditor.tempoMark(at: offset) {
                    selectTempo(tempo)
                    window?.makeFirstResponder(canvas)
                    return
                }
                if let time = scoreEditor.timeSignature(at: offset) {
                    selectMark(time, event: nil, name: "Time signature")
                    window?.makeFirstResponder(canvas)
                    return
                }
                // A key signature or breath mark links to its command.
                if let command = scoreEditor.musicCommand(at: offset) {
                    selectMark(command.range, event: nil, name: command.name)
                    window?.makeFirstResponder(canvas)
                    return
                }
                if let mark = scoreEditor.mark(at: offset) {
                    selectMark(mark.range, event: mark.event, name: mark.name, toggling: toggling && mark.kind == .dynamic,
                               editsText: mark.kind == .dynamic || mark.kind == .text)
                    window?.makeFirstResponder(canvas)
                    return
                }
            }
            // A chord member selects just that note, so ↑↓ move it alone.
            var range: Range<Int>
            if let n = tree.noteIndex(startingAt: offset), let e = tree.notes[n].event, tree.events[e].kind == .chord {
                range = tree.notes[n].spelledRange
            } else if let e = tree.eventIndex(at: offset) {
                range = tree.events[e].range
            } else {
                refreshHighlight(reveal: false)
                return
            }
            if extending && !toggling {
                let current = selectionUTF8()
                range = min(current.lowerBound, range.lowerBound)..<max(current.upperBound, range.upperBound)
            }
            if toggling { toggleSelection(range) } else { setSelection(utf8: range) }
            lensSelectionAnchor = targets().events.first
            if lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
            window?.makeFirstResponder(canvas)
            return
        }
        guard let page, let point, canvas.pages.indices.contains(page) else {
            perform(.clearSelection)
            return
        }
        noteClick(at: point, page: page)
    }

    func canvas(_ canvas: ScoreCanvasView, isGraphicLink link: PointAndClickLocation) -> Bool {
        isGraphicLink(link)
    }

    func canvas(_ canvas: ScoreCanvasView, hitsByOutline link: PointAndClickLocation) -> Bool {
        guard PathMatching.same(link.path, activeFile.url.path), let offset = currentOffset(of: link) else { return false }
        return ScoreEditor(tree).slurMark(at: offset) != nil
    }

    // MARK: Slurs

    /// The slur the selection is: exactly one of its marks (`(`, `\(`, or
    /// their `)`), as a click on the slur or the source selects it.
    private func selectedSlurMark() -> ScoreEditor.SlurMark? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let mark = ScoreEditor(tree).slurMark(at: r.lowerBound), mark.range == r else { return nil }
        return mark
    }

    /// Selects a slur by its mark; the page and the lens outline the slur,
    /// and Delete removes both its ends.
    private func selectSlur(_ mark: ScoreEditor.SlurMark) {
        enteringNotes = false
        setSelection(utf8: mark.range)
        lensSelectionAnchor = mark.event
        if lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
        statusBar.flash(mark.phrasing ? "Phrasing slur selected · ⌫ deletes it" : "Slur selected · ⌫ deletes it")
    }

    /// Dynamic marks selected by their exact source ranges.
    private func selectedDynamics() -> [ScoreEditor.Mark] {
        let editor = ScoreEditor(tree)
        return selectionRangesUTF8().compactMap { range in
            guard !range.isEmpty, let mark = editor.mark(at: range.lowerBound),
                  mark.range == range, mark.kind == .dynamic else { return nil }
            return mark
        }
    }

    /// A single mark selected by its exact source range.
    private func selectedMark() -> ScoreEditor.Mark? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let mark = ScoreEditor(tree).mark(at: r.lowerBound), mark.range == r else { return nil }
        return mark
    }

    /// The tempo mark (`\tempo …`) the selection is, exactly.
    private func selectedTempo() -> Range<Int>? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let tempo = ScoreEditor(tree).tempoMark(at: r.lowerBound), tempo == r else { return nil }
        return tempo
    }

    private func selectTempo(_ range: Range<Int>) {
        enteringNotes = false
        setSelection(utf8: range)
        let hidden = ScoreEditor(tree).isTempoHidden(range)
        statusBar.flash(hidden ? "Hidden tempo selected · ⌥H shows it · ⌫ deletes it"
                               : "Tempo selected · ⌫ deletes it · ⌥H hides it · ⌘C copies it")
    }

    /// ⌥H on a selected tempo: hides the printed mark (it still sets the
    /// tempo), or shows it again; the mark stays selected.
    private func toggleTempoHidden(_ range: Range<Int>) {
        guard let (edit, selection) = ScoreEditor(tree).toggleTempoHidden(at: range.lowerBound) else { NSSound.beep(); return }
        apply(edit, collection: true)
        setSelection(utf8: selection)
        statusBar.flash(edit.name == "Hide Tempo" ? "Tempo hidden · it still plays · ⌥H shows it" : "Tempo shown")
    }

    /// The time signature (`\time n/d`) the selection is, exactly.
    private func selectedTimeSignature() -> Range<Int>? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let time = ScoreEditor(tree).timeSignature(at: r.lowerBound), time == r else { return nil }
        return time
    }

    /// The key signature, clef or breath mark the selection is, exactly.
    private func selectedMusicCommand() -> Range<Int>? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let command = ScoreEditor(tree).musicCommand(at: r.lowerBound), command.range == r else { return nil }
        return command.range
    }

    /// The graphic the selection is: exactly its start command and arguments.
    private func selectedGraphic() -> Range<Int>? {
        guard selectionRangesUTF8().count == 1 else { return nil }
        let r = selectionUTF8()
        guard !r.isEmpty, let graphic = ScoreEditor(tree).graphic(at: r.lowerBound), graphic.start == r else { return nil }
        return graphic.start
    }

    /// Selects one mark by its source; the page outlines its grob.
    private func selectMark(_ range: Range<Int>, event: Int?, name: String, toggling: Bool = false, editsText: Bool = false) {
        enteringNotes = false
        if toggling { toggleSelection(range) } else { setSelection(utf8: range) }
        if let event { lensSelectionAnchor = event }
        if lens?.isOpen == true, event != nil { showLens(closesOnRender: false, navigating: true) }
        if toggling {
            let count = selectedDynamics().count
            statusBar.flash(count == 0 ? "Dynamic deselected" : "\(count) dynamic\(count == 1 ? "" : "s") selected · ⌫ deletes")
        } else {
            statusBar.flash("\(name) selected · ⌫ deletes it\(editsText ? " · double-click edits its words" : "")")
        }
    }

    func canvas(_ canvas: ScoreCanvasView, didDoubleClick link: PointAndClickLocation) {
        if hasPendingNoteInput {
            afterNoteInput { [weak self] in self?.canvas(canvas, didDoubleClick: link) }
            return
        }
        guard !isGraphicLink(link), let file = score.file(for: link.path), file === activeFile,
              let offset = currentOffset(of: link), let mark = ScoreEditor(tree).mark(at: offset),
              mark.kind == .dynamic || mark.kind == .text else { return }
        editMarkText(mark)
    }

    func canvas(_ canvas: ScoreCanvasView, didClickGraphic link: PointAndClickLocation) {
        guard isGraphicLink(link) else { return }
        guard let file = score.file(for: link.path) else {
            statusBar.flash("That object comes from \((link.path as NSString).lastPathComponent), outside this score's files")
            return
        }
        if file !== activeFile { showFile(file) }
        guard let offset = currentOffset(of: link),
              let command = ScoreGraphic.commandRange(at: offset, in: editor.text) else { return }
        // The graphic itself is selected (its start with its arguments),
        // so ⌫ deletes it with its stop; the source shows it, and ⇧E
        // edits it there.
        if let graphic = ScoreEditor(tree).graphic(at: command.lowerBound) {
            enteringNotes = false
            setSelection(utf8: graphic.start)
            window?.makeFirstResponder(canvas)
            updateHints()
            statusBar.flash("Graphic selected · ⌫ deletes it · ⇧E edits its source · ⌥drag marks a range to change")
            return
        }
        setSelection(utf8: command)
        window?.makeFirstResponder(editor.textView)
        statusBar.flash("Source for this graphic — ⌥drag across the staff to mark a range to change")
    }

    /// A click on a graphic or empty staff space: choose the event to insert
    /// after and the octave of the clicked staff position. Typing a–g then
    /// inserts at that point.
    private func noteClick(at point: Point, page index: Int) {
        guard canvas.pages.indices.contains(index) else { return }
        let page = canvas.pages[index].page
        guard let staff = nearestStaff(to: point, in: page) else {
            statusBar.flash("Click on or near a staff to place notes")
            return
        }
        // Find the file that owns this staff's notes: the active one first,
        // then the score's other files (a staff can be in another file).
        var chosen: (file: SourceFile, anchors: [MouseEntry.Anchor])?
        for file in [activeFile] + score.files.filter({ $0 !== activeFile }) {
            let text = file.text
            let map: EngravingMap
            if file === activeFile, let current = engraving {
                map = current
            } else if let engraved = file.engravedText {
                map = EngravingMap(engraved: engraved, current: text)
            } else {
                continue
            }
            let fileTree = file === activeFile ? tree : SyntaxTree(text)
            let anchors = MouseEntry.anchors(on: staff, page: page, tree: fileTree,
                                             linkedFrom: { PathMatching.same($0, file.url.path) },
                                             offset: { position in
                guard let engraved = map.engravedOffset(of: position) else { return nil }
                return OffsetConversion.utf8(fromUTF16: map.currentOffset(forEngraved: engraved), in: text)
            })
            if !anchors.isEmpty { chosen = (file, anchors); break }
        }
        guard let chosen else {
            statusBar.flash("This staff has no notes to take a pitch from")
            return
        }
        if chosen.file !== activeFile { showFile(chosen.file) }
        let anchors = chosen.anchors
        switch MouseEntry.target(click: point, staff: staff, anchors: anchors) {
        case .success(let target):
            selectEvents([target.after])
            mouseInsertion = MouseInsertion(event: target.after, octave: target.octave)
            window?.makeFirstResponder(canvas)
            updateHints()
            statusBar.flash("Type a–g to insert after the selected note · octave from the click · ⎋ cancels")
        case .failure(.nothingBefore):
            mouseInsertion = nil
            statusBar.flash("Click after a note on this staff to insert here")
        case .failure(.uncalibrated):
            // Rests or a rhythmic staff give a position but no pitch to
            // calibrate from: still insert after the event before the click.
            if let before = anchors.filter({ $0.bounds.minX <= point.x })
                .max(by: { $0.bounds.minX < $1.bounds.minX }) {
                selectEvents([before.ref])
                mouseInsertion = MouseInsertion(event: before.ref, octave: 0)
                window?.makeFirstResponder(canvas)
                updateHints()
                statusBar.flash("Type a–g to insert after the selected event · ⎋ cancels")
            } else {
                mouseInsertion = nil
                statusBar.flash("Click after a note or rest on this staff to insert here")
            }
        }
    }

    private func nearestStaff(to point: Point, in page: EngravedPage) -> Staff? {
        if let staff = page.staff(at: point) { return staff }
        let systems = EngravedPage.systems(of: page.staves)
        func distance(_ band: ClosedRange<Double>) -> Double {
            band.contains(point.y) ? 0 : min(abs(point.y - band.lowerBound), abs(point.y - band.upperBound))
        }
        guard let band = systems.min(by: { distance($0) < distance($1) }) else { return nil }
        let inBand = page.staves.filter { $0.top <= band.upperBound + 0.5 && $0.bottom >= band.lowerBound - 0.5 }
        let staffs = inBand.isEmpty ? page.staves : inBand
        guard let staff = staffs.min(by: {
            abs(($0.top + $0.bottom) / 2 - point.y) < abs(($1.top + $1.bottom) / 2 - point.y)
        }) else { return nil }
        return staff.band(ledgerSpaces: 8).contains(point) ? staff : nil
    }

    private func isGraphicLink(_ link: PointAndClickLocation) -> Bool {
        guard let point = linkPoint(link),
              let index = SourceText(point.text).index(of: point.position) else { return false }
        let offset = point.text.utf8.distance(from: point.text.startIndex, to: index)
        guard let command = ScoreGraphic.commandRange(at: offset, in: point.text) else { return false }
        return String(decoding: Array(point.text.utf8)[command], as: UTF8.self).hasPrefix("\\start")
    }

    func canvas(_ canvas: ScoreCanvasView, didSelect links: [PointAndClickLocation]) {
        // A rectangle edits one file: the one most of its links come from.
        var counts: [ObjectIdentifier: (SourceFile, Int)] = [:]
        for l in links {
            guard let f = score.file(for: l.path) else { continue }
            counts[ObjectIdentifier(f), default: (f, 0)].1 += 1
        }
        guard let target = counts.values.max(by: { $0.1 < $1.1 })?.0 else { return }
        if target !== activeFile { showFile(target) }
        let offsets = links.filter { target.matches(path: $0.path) }.compactMap { currentOffset(of: $0) }
        let events = Set(offsets.compactMap { tree.eventIndex(at: $0) })
        guard !events.isEmpty else { return }
        // A rectangle selects the contiguous source span it covers.
        selectEvents(Array(events))
        window?.makeFirstResponder(canvas)
    }

    func canvas(_ canvas: ScoreCanvasView, didSelectGraphicSection section: GraphicSection?) {
        guard let section else {
            updateHints()
            return
        }
        // Put the caret on the music at the section's leading edge, so the
        // request's score_context describes that staff and graphic; the
        // section itself carries the range the agent may change.
        let start = section.link ?? sectionAnchor(section.from)?.link
        if let start {
            if let file = score.file(for: start.path), file !== activeFile { showFile(file) }
            if let offset = currentOffset(of: start) { setSelection(utf8: offset..<offset) }
        }
        updateHints()
        showRequest(fromLens: false)
    }

    /// The linked music nearest one end of a marked section, on its system.
    private func sectionAnchor(_ end: GraphicSection.Endpoint)
        -> (x: Double, link: PointAndClickLocation)? {
        guard canvas.pages.indices.contains(end.page) else { return nil }
        let page = canvas.pages[end.page].page
        let space = end.staff.space
        let reach = (end.system.lowerBound - 4 * space)...(end.system.upperBound + 4 * space)
        let anchors = page.graphics.compactMap { g -> (x: Double, link: PointAndClickLocation)? in
            guard let link = g.link, reach.contains(g.bounds.midY) else { return nil }
            return (g.bounds.midX, link)
        }
        // Prefer the selected staff before comparing horizontal distance.
        let onStaff = page.graphics.compactMap { g -> (x: Double, link: PointAndClickLocation)? in
            guard let link = g.link, end.staff.band().contains(Point(g.bounds.midX, g.bounds.midY)) else { return nil }
            return (g.bounds.midX, link)
        }
        return (onStaff.isEmpty ? anchors : onStaff).min { abs($0.x - end.pageX) < abs($1.x - end.pageX) }
    }

    func canvas(_ canvas: ScoreCanvasView, handleKey event: NSEvent) -> Bool {
        if canvas.legendArranging, event.keyCode == 53 {      // ⎋ ends arranging
            arrangeLegend(false)
            return true
        }
        return handleScoreKey(event)
    }

}

extension DocumentWindowController: ScoreDocumentDelegate {
    func document(_ document: ScoreDocument, didReloadFromDisk file: SourceFile) {
        // An agent's write is part of its one request, undone with ⌘Z as a
        // whole; adopting it must not add a second step to this file.
        let fromAgent = requestRunning || agentChanged.contains(file.url)
        editor.mergeExternal(file.text, into: file.url, registeringUndo: !fromAgent)
        if requestRunning { agentWritesInFlight.insert(file.url) }
        agentChanged.remove(file.url)
        AppRPC.shared.publish("score.changed", ["path": .string(file.url.path), "by": "disk"])
        rebuildEngravingMap()
        refreshHighlight(reveal: false)
        lensSelectionAnchor = targets().events.first
        if lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
        statusBar.flash("Reloaded \(file.displayName) — it changed on disk")
    }

    func document(_ document: ScoreDocument, hasConflictIn file: SourceFile, diskText: String) {
        guard let window, pendingConflict == nil else {
            pendingConflict = (file, diskText)
            return
        }
        pendingConflict = (file, diskText)
        let alert = NSAlert()
        alert.messageText = "\(file.displayName) changed on disk while you were typing"
        alert.informativeText = "Another program edited the file. Whichever version you don't keep is saved to ~/Library/Application Support/Pondside/Recovery, so nothing is lost."
        alert.addButton(withTitle: "Use the File on Disk")
        alert.addButton(withTitle: "Keep My Edits")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, let pending = self.pendingConflict else { return }
            self.pendingConflict = nil
            self.score.resolveConflict(in: pending.file, keepMine: response == .alertSecondButtonReturn, diskText: pending.disk)
        }
    }

    func documentStatusDidChange(_ document: ScoreDocument) {
        updateStatus()
        refreshEngravingSettings()
        // A compile that produced no pages never reaches documentDidEngrave.
        if case .failed = document.status {
            canvas.clearBreakFeedback()
            breakAwaitingGeneration = nil
            checkAgentRender()
        }
    }

    func documentFilesDidChange(_ document: ScoreDocument) {
        if !document.files.contains(where: { $0 === activeFile }) {
            showFile(document.root)
        } else {
            rebuildFileMenu()
        }
    }

    func documentDidUpdatePlayback(_ document: ScoreDocument) {
        cueInspector.show(score.cueSheet, scoreFolder: score.url.deletingLastPathComponent())
        refreshScoreAnnotations()
        // Cue times (and the notes the head follows) are this compile's now.
        if player?.isPlaying == true {
            rebuildPlayheadTrack()
            tickPlayhead()
        }
    }

    /// Systems running into the margin, said once when they change: with
    /// automatic line breaks off LilyPond can't move a bar, and no spacing
    /// setting narrows a line already at its notes' minimum distances.
    private func announceOverflows(_ overflows: [SystemOverflow]) {
        let key = overflows.map { "\($0.page):\($0.first?.description ?? "")" }
        defer { announcedOverflows = key }
        guard !overflows.isEmpty, key != announcedOverflows, let o = overflows.first else { return }
        let page = canvas.pages.indices.contains(o.page) ? canvas.pages[o.page].page : nil
        let ordinal = page.map { p in p.systems.filter { $0.upperBound < o.band.lowerBound }.count + 1 }
        let which = ordinal.map { "System \($0) on page \(o.page + 1)" } ?? "A system on page \(o.page + 1)"
        let more = overflows.count > 1 ? " (and \(overflows.count - 1) more)" : ""
        statusBar.flash(String(format: "%@ runs %.1f mm into the margin%@ — line breaks are yours: move a bar or narrow it",
                               which, o.amountMM, more))
    }
    func documentDidLoadCachedRender(_ document: ScoreDocument) {
        canvas.setPages(score.pages)
        refreshScoreAnnotations()
        prepareMomentMap()
        canvas.fitWidth()
        rebuildEngravingMap()
        refreshHighlight(reveal: false)
        updateStatus()
    }

    func documentDidEngrave(_ document: ScoreDocument) {
        let first = canvas.pages.isEmpty
        // An engraving of new source during a request: keep the one before
        // it, so the edit's reply can say whether the page changed at all.
        let texts = score.files.map(\.engravedText)
        if agentBaseline != nil, agentBaseline?.engravedTexts != texts {
            agentBaseline?.previousPages = canvas.pages.map(\.page)
            agentBaseline?.engravedTexts = texts
        }
        canvas.setPages(score.pages)
        refreshScoreAnnotations()
        prepareMomentMap()
        canvas.setOverflows(score.overflows)
        announceOverflows(score.overflows)
        if let generation = breakAwaitingGeneration, score.completedRenderGeneration >= generation {
            canvas.clearBreakFeedback()
            breakAwaitingGeneration = nil
            breakProgressBaseline = nil
        }
        if first { canvas.fitWidth() }
        compilerOutput.show(score.lastLog)
        let summary = rpcSummaryTask()
        Task { AppRPC.shared.publish("compile.finished", await summary.value) }
        cueInspector.show(score.cueSheet, scoreFolder: score.url.deletingLastPathComponent())
        rebuildEngravingMap()
        refreshHighlight(reveal: false)
        showDiagnostics()
        updateStatus()
        checkAgentRender()
        closeLensIfRendered()
        if lensWasExplicit, lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
        refreshEngravingSettings()
        refreshScoreSetup()
        // A new engraving has new pages: keep the playing head on them.
        if player?.isPlaying == true {
            rebuildPlayheadTrack()
            tickPlayhead()
        }
    }
}

// MARK: - Commands, chords, palette and panes (M3)

/// A reference cell for palette providers, which recompute their rows on
/// each keystroke and must hand the chosen one back.
@MainActor
private final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

extension DocumentWindowController: CommandResponder, NSMenuItemValidation {
    @objc func performCommand(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.commandID else { return }
        // A menu's key equivalent is the command's own key; a click is not.
        run(id, byKey: NSApp.currentEvent?.type == .keyDown)
    }

    /// Only Revert to Checkpoint… greys out: without a working git there
    /// are no checkpoints, and an enabled item would promise a safety net
    /// that isn't there. The tool tip says why.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.commandID == "view.collectionIndexes" { item.state = UserDefaults.standard.bool(forKey: Self.collectionIndexesKey) ? .on : .off }
        if item.commandID == "view.cueTimes" { item.state = UserDefaults.standard.bool(forKey: Self.cueTimesKey) ? .on : .off }
        guard item.commandID == "file.revert", let spec = CommandCenter.shared.spec("file.revert") else { return true }
        let kept = ScoreDocument.checkpointGit != nil
        item.toolTip = kept ? CommandCenter.shared.tip(for: spec) : Self.noCheckpointsMessage
        return kept
    }

    static let noCheckpointsMessage = "No checkpoints are being kept: they need git. "
        + "Install Apple's Command Line Tools (xcode-select --install in Terminal), then restart Pondside."

    var commandContext: CommandContext {
        let responder = window?.firstResponder
        let focus: CommandContext.Focus = responder === canvas ? .score : responder === editor.textView ? .source
            : scPane.map { responder === $0.editor } == true ? .supercollider : .other
        var errors = false
        if case .errors = score.status { errors = true }
        return CommandContext(focus: focus, hasSelection: hasSelection, durationArmed: noteInput.armedDuration != nil,
                              hasErrors: errors, fileCount: score.files.count, agentWorking: agentWorking,
                              checkpointsKept: ScoreDocument.checkpointGit != nil)
    }

    /// Runs a catalog command. Menus, chords, the palette and score keys all
    /// end here; `byKey`: run by its own key, which counts towards knowing
    /// it. Any other way earns a tip naming the key (`KeyTeacher`).
    func run(_ id: CommandID, byKey: Bool = false) {
        if hasPendingNoteInput, id != "edit.undo", id != "edit.redo" { afterNoteInput { [weak self] in self?.run(id, byKey: byKey) }; return }
        let center = CommandCenter.shared
        if let spec = center.spec(id), !spec.isAvailable(in: commandContext) {
            statusBar.flash(Self.unavailableMessage(spec))
            NSSound.beep()
            return
        }
        guard structureTask == nil else { statusBar.flash("Finish or cancel score preparation first"); return }
        center.palette.noteUsed(id)
        if let tip = KeyTeacher.shared.noteUsed(id, byKey: byKey) { statusBar.teach(keys: tip.keys, tip.text) }
        let selected = targets().events
        let pitched = selected.filter { tree.events[$0].isPitched }
        let editor = ScoreEditor(tree)
        switch id.rawValue {
        case "file.exportPDF": exportPDF(nil)
        case "file.exportMockup": exportAudio(electronics: false, as: .wav)
        case "view.collectionIndexes": toggleAnnotation(Self.collectionIndexesKey, shown: "Collection indexes shown: ec[i] is ~ec[i] in the patch", hidden: "Collection indexes hidden")
        case "view.cueTimes": toggleAnnotation(Self.cueTimesKey, shown: "Cue times shown, as in the mockup", hidden: "Cue times hidden")
        case "file.exportMockupMP3": exportAudio(electronics: false, as: .mp3)
        case "file.exportMixWAV": exportAudio(electronics: true, as: .wav)
        case "file.exportMixMP3": exportAudio(electronics: true, as: .mp3)
        case "file.reveal": revealInFinder(nil)
        case "file.migratePatch": offerPatchMigration(asked: true)
        case "file.migrateScore": runScoreMigration()
        case "file.close": window?.performClose(nil)
        case "file.revert": showCheckpointPicker()

        case "go.file": showFilePicker()
        case "go.line": showLinePicker()
        case "go.nextFile": nextFile(nil)
        case "go.previousFile": previousFile(nil)
        case "go.error": goToError()
        case "go.previousError": goToError(backwards: true)
        case "go.cue": showCuePicker()
        case "go.first":
            if let i = tree.events.firstIndex(where: { $0.acceptsNoteEntry }) { selectEvents([i]) }
        case "go.last":
            if let i = tree.events.lastIndex(where: { $0.acceptsNoteEntry }) { selectEvents([i]) }
        case "go.next": perform(.select(step: 1, extend: false))
        case "go.previous": perform(.select(step: -1, extend: false))

        case "edit.unmetered": toggleUnmetered()
        case "add.armAccidental": statusBar.flash("= sharp · - flat · 0 natural · toggle selection or arm next note")
        case "add.barline": finishUnmeteredBar()
        case "add.bar": addBars(1, events: selected)
        case "add.bars": showBarCountPicker(events: selected)
        case "edit.deleteBar": deleteBars(events: selected)
        case "add.systemBreak": toggleStructuralBreak(before: selected.min())
        case "add.slur": perform(.toggleSlur)
        case "add.beam": apply(editor.toggleSpan(open: "[", close: "]", events: pitched, name: "Beam"))
        case "add.fanBeam": apply(editor.fanBeam(.accelerando, events: selected))
        case "add.fanBeamBack": apply(editor.fanBeam(.ritardando, events: selected))
        case "edit.hide":
            if let tempo = selectedTempo() { toggleTempoHidden(tempo) } else { apply(editor.toggleHidden(events: selected)) }
        case "add.crescendo": apply(editor.toggleSpan(open: "\\<", close: "\\!", events: selected, name: "Crescendo"))
        case "add.decrescendo": apply(editor.toggleSpan(open: "\\>", close: "\\!", events: selected, name: "Decrescendo"))
        case "add.tie": apply(editor.togglePostEvent("~", events: pitched))
        case _ where NotationMarks.mark(id) != nil: applyMark(NotationMarks.mark(id)!)
        case "add.box": insertGraphic(id: "aleatoric-box", ghost: .box)
        case "add.arrow": insertGraphic(id: "arrow", ghost: .arrow)
        case "add.timeField": showTimeFieldPicker()
        case "add.syncLine":
            // A bar line takes no time: it never grows an unmetered bar.
            if let first = selected.min() {
                let edit = editor.toggleSyncLine(before: first)
                let at = engravedPositions(tree.events[first].range), gone = edit.map(removedPositions) ?? []
                let path = activeFile.url.path, before = activeFile.text
                apply(edit, collection: true)
                if activeFile.text != before {
                    if gone.isEmpty { canvas.provisionalSpan(from: at, to: at, path: path, kind: .syncLine) }
                    else { canvas.provisionalHide(gone, path: path) }
                }
            }
        case "add.dynamic": showDynamicPicker(events: selected)
        case "add.tuplet": showTupletPicker(events: selected)
        case "add.clef": showClefPicker(events: selected)
        case "add.time": showTimePicker(events: selected)
        case "add.key": showKeyPicker(events: selected)
        case "add.tempo": showTempoPicker(events: selected)
        case "add.text": showTextPicker(events: selected)
        case "add.cue": addCue()
        case "add.note": statusBar.flash("Type a–g with the score focused: the note goes after the selection")
        case "add.rest": insert(step: nil)
        case "add.repeat": repeatSelection()
        case "add.collection": insertCollection()
        case "edit.collectionLater": shiftCollection(forward: true, copy: false)
        case "edit.collectionEarlier": shiftCollection(forward: false, copy: false)
        case "edit.collectionStaffUp": moveCollectionToStaff(-1)
        case "edit.collectionStaffDown": moveCollectionToStaff(1)
        case "edit.invert": perform(.invert)

        case "add.pageBreak": toggleStructuralBreak(before: selected.min(), kind: .page)
        case "edit.copy": NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "edit.cut": NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
        case "edit.paste": NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
        case "edit.undo":
            if breakEditTask != nil { cancelPendingBreak() } else { requestNoteHistory(redo: false) }
        case "edit.redo": requestNoteHistory(redo: true)
        case "edit.delete": perform(.delete)
        case "edit.source": perform(.editSource)
        case "edit.find":
            let item = NSMenuItem()
            item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
            window?.makeFirstResponder(self.editor.textView)
            self.editor.textView.performFindPanelAction(item)
        case "edit.selectAll": NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
        case "edit.up": perform(.move(.step(1)))
        case "edit.down": perform(.move(.step(-1)))
        case "edit.duration": statusBar.flash("Type 1 2 4 8 16 32 (11 for a breve) in the score: it changes the selection, or arms the next note")
        case "edit.dot": perform(.toggleDot)
        case "edit.disarm":
            noteInput.arm(nil)
            updateInputStatus()

        case "file.engravingSettings": showEngravingSettings()
        case "file.scoreSetup": showScoreSetup()
        case "file.arrangeLegend": arrangeLegend(!canvas.legendArranging)
        case "file.coverImage": showGeneralAgentRequest(coverImage: true)
        case "file.lilypond": showLilyPondPicker()
        case "view.play": togglePlayback()
        case "view.playMix": togglePlayback(electronics: true)
        case "view.lens":
            inputLensDismissed = false
            if canvas.graphicSectionSelection != nil { showRequest(fromLens: false) }
            else {
                let selected = targets().events
                if !selected.isEmpty, selected.allSatisfy({ tree.string(tree.events[$0].range) == "s1*0" }) { enteringNotes = true }
                showLens(closesOnRender: false)
            }
        case "view.zoomIn": zoomIn(nil)
        case "view.zoomOut": zoomOut(nil)
        case "view.actualSize": actualSize(nil)
        case "view.fitWidth": zoomToFitWidth(nil)
        case "view.fullScreen": window?.toggleFullScreen(nil)
        case "view.agentLog": toggleAgentLog()
        case "view.clearOutput":
            guard let index = panes.paneIndex(containing: window?.firstResponder as? NSView),
                  panes.layout.contents.indices.contains(index) else { return }
            switch panes.layout.contents[index] {
            case .compilerOutput:
                compilerOutput.clear()
                statusBar.flash("LilyPond log cleared")
            case .terminal:
                (panes.view(for: .terminal) as? TerminalPane)?.clear()
                statusBar.flash("Terminal cleared")
            default: break
            }

        case "pane.focusNext":
            syncFocusedPane()
            var l = panes.layout
            l.focusNext()
            focusPane(l.focused)
        case "pane.collapse":
            syncFocusedPane()
            var l = panes.layout
            guard l.contents.count > 1 else {
                statusBar.flash("Only one pane: nothing to collapse")
                return
            }
            l.toggleCollapse()
            applyCollapse(l)
        case "pane.cycleNext": cyclePane(forward: true)
        case "pane.cyclePrevious": cyclePane(forward: false)
        case "workspace.save": saveWorkspace()
        case "workspace.open": showWorkspacePicker()

        case "sc.deploy": deployPatch()
        case "sc.evaluate": scPane?.evaluate(line: false)
        case "sc.evaluateLine": scPane?.evaluate(line: true)
        case "sc.help": scPane?.lookUpHelp()
        case "sc.complete": scPane?.editor.complete(nil)
        case "sc.reindent": scPane?.editor.reindent()
        case "sc.toggleComment": scPane?.editor.toggleComment()
        case "sc.stop":
            SCLangHost.shared.stopSound()
            statusBar.flash("Stopped all sound (CmdPeriod)")
        case "sc.boot":
            ensureSuperCollider()
            SCLangHost.shared.toggleServer()
        case "sc.openFile": showSuperColliderFilePicker()
        case "edit.undoAgent": undoAgentChange()
        case "edit.stopAgent": stopAgent()
        case "edit.newAgentConversation": newAgentConversation()
        case "edit.generalAgent": showGeneralAgentRequest()
        case "edit.patchRequest": showPatchRequest(fromLens: false)
        case "edit.newPatchConversation": newPatchConversation()
        case "sc.openInIDE": openInSuperColliderIDE()
        case "sc.clearPost": SCLangHost.shared.clearLog()
        case "sc.recompile":
            ensureSuperCollider()
            SCLangHost.shared.recompile()
        case "sc.restart":
            ensureSuperCollider()
            SCLangHost.shared.restart()

        case "help.palette": showCommandPalette(onlyAvailable: false, placeholder: "Type a command — two letters are usually enough")
        case "help.context": showCommandPalette(onlyAvailable: true, placeholder: "What can I do here?")
        case "help.keys": showCommandPalette(onlyAvailable: false, placeholder: "Every command and its keys")

        default:
            let raw = id.rawValue
            if raw.hasPrefix("pane.show."), let c = PaneContent(rawValue: String(raw.dropFirst("pane.show.".count))) {
                showInFocusedPane(c)
            } else if raw.hasPrefix("workspace.preset"), let n = Int(raw.dropFirst("workspace.preset".count)),
                      PaneLayout.presets.indices.contains(n - 1) {
                applyLayout(PaneLayout.presets[n - 1])
            } else {
                (NSApp.delegate as? PondsideAppDelegate)?.runAppCommand(id)
            }
        }
    }

    private static func unavailableMessage(_ spec: CommandSpec) -> String {
        switch spec.requires {
        case .selection: return "\(spec.title) needs a selection: click a note, or walk with ←→"
        case .errors: return "No errors: the score compiles cleanly"
        case .severalFiles: return "This score is a single file"
        case .scoreFocus: return "\(spec.title) works in the score: ⌘J to focus it"
        case .supercollider: return "\(spec.title) works in the SuperCollider pane: ⌃5 shows it"
        case .agentWorking: return "No agent is working"
        case .checkpoints: return Self.noCheckpointsMessage
        case .always: return spec.title
        }
    }

    // MARK: Leader chords

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.intercept(event) ?? false }
            return consumed ? nil : event
        }
        // A click away from an expression being typed places it, as ⏎ does,
        // on the music it was typed for, before the click moves the selection.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.noteInput.expression != nil else { return }
                self.placeExpression()
            }
            return event
        }
    }

    /// Places the expression typed after `\`: ⏎, ⎋ and a click away all do.
    private func placeExpression() {
        let actions = noteInput.commitExpression()
        for action in actions { perform(action) }
    }

    /// Window-wide keys: the leader (Space in the score, ⌥Space anywhere —
    /// ⌃Space belongs to macOS input-source switching),
    /// the keys of a chord in progress, and ⌥ for the key reveal.
    private func intercept(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .flagsChanged {
            help.optionChanged(isDown: flags == .option)
            shiftChanged(isDown: flags.subtracting([.capsLock, .numericPad, .function]) == .shift)
            optionGridHeld = flags.subtracting([.capsLock, .numericPad, .function]) == .option
            updateHints()
            return false
        }
        help.optionChanged(isDown: false)
        shiftChanged(isDown: false)
        optionGridHeld = flags.subtracting([.capsLock, .numericPad, .function]) == .option
        if optionGridHeld, window.firstResponder === canvas, !noteInput.isBuffering,
           !canvas.legendArranging, let key = event.specialKey {
            switch key {
            case .upArrow:
                gridDenominator = min(128, gridDenominator * 2)
            case .downArrow:
                gridDenominator = max(1, gridDenominator / 2)
            case .leftArrow, .rightArrow:
                guard let start = gridMoment ?? selectionMoment, let momentMap else { return false }
                let step = LensFraction(1, gridDenominator)
                let next = max(.zero, key == .rightArrow ? start + step : start - step)
                guard let position = momentMap.position(at: next) else { return true }
                // The cursor leaves the notes: none stays selected, so no
                // command reaches them instead of the cursor's moment. The
                // caret stays in the voice, at the selection's start.
                if gridMoment == nil {
                    let at = selectionUTF8().lowerBound
                    setSelection(utf8: at..<at, scroll: false, refresh: false)
                    gridMoment = next
                    refreshHighlight(reveal: false)
                }
                gridMoment = next
                selectionMoment = next
                canvas.setCollectionAnchor(position, reveal: true)
                updateTransportPosition()
            default: return false
            }
            updateHints()
            return true
        }
        if lensNoteTask != nil, event.charactersIgnoringModifiers?.lowercased() == "z", flags.contains(.command) {
            queuedLensActions.removeAll()
            lensNoteTask?.cancel()
            return true
        }
        if hasPendingNoteInput, event.charactersIgnoringModifiers?.lowercased() == "z", flags.contains(.command) {
            requestNoteHistory(redo: flags.contains(.shift))
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z", breakEditTask != nil {
            cancelPendingBreak()
            return true
        }
        if event.keyCode == 53 {
            editFeedback?.dismiss()
            editFeedback = nil
        }
        // ⎋ stops playback before it does anything else.
        if event.keyCode == 53, flags.subtracting([.numericPad, .function]).isEmpty, stopPlayback() { return true }
        // Then it closes a settings panel floating over the score.
        if event.keyCode == 53, flags.subtracting([.numericPad, .function]).isEmpty,
           window.attachedSheet == nil, SettingsPanels.closeFloating() { return true }
        if event.keyCode == 53, requestPopover.isOpen { requestPopover.close(); return true }
        // ⎋ while typing an expression places it (as ⏎ does), not the lens.
        if event.keyCode == 53, noteInput.expression != nil { placeExpression(); return true }
        if event.keyCode == 53, escapeNotationLens(event: event) { return true }
        if event.keyCode == 53, canvas.graphicSectionSelection != nil, !canvas.legendArranging {
            canvas.clearGraphicSection()
            statusBar.flash("Section cleared")
            return true
        }
        // ⇥ in the lens: the request line for this passage.
        if event.keyCode == 48, lens?.isOpen == true, !noteInput.isBuffering, flags.subtracting([.numericPad, .function]).isEmpty {
            closeLens()
            openLens(LensMode.notation.next(among: lensModes.available) ?? .graphics)
            return true
        }
        // Plain ←→ step through the lens's voice; with modifiers they keep
        // their usual meaning.
        if lens?.isOpen == true, event.type == .keyDown, !noteInput.isBuffering,
           flags.subtracting([.numericPad, .function]).isEmpty,
           let key = event.specialKey, key == .leftArrow || key == .rightArrow {
            stepLens(key == .rightArrow ? 1 : -1)
            return true
        }
        let keymap = CommandCenter.shared.keymap
        if chord.isActive {
            if event.keyCode == 53 {
                chord.cancel()
                statusBar.endChord()
                return true
            }
            guard let c = event.characters?.first else { return true }
            handle(chord.feed(c, keymap))
            return true
        }
        // ⌥ shortcuts (⌥C, ⌥B…) run window-wide: a text view would otherwise
        // take the key as a character to type (⌥C is "ç") before the menu sees it.
        if event.type == .keyDown, !flags.isDisjoint(with: .option),
           flags.subtracting([.option, .shift, .capsLock, .numericPad, .function]).isEmpty,
           let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 {
            var mods: KeyStroke.Modifiers = .option
            if flags.contains(.shift) { mods.insert(.shift) }
            let stroke = KeyStroke(key, mods)
            if let spec = keymap.specs.first(where: { $0.shortcut == stroke }) {
                run(spec.id)
                return true
            }
        }
        let isSpace = event.keyCode == 49
        let leader = isSpace && (flags == .option || (flags.isEmpty && window.firstResponder === canvas && !noteInput.isBuffering))
        guard leader else { return false }
        handle(chord.begin(keymap))
        return true
    }

    private func handle(_ outcome: ChordRecognizer.Outcome) {
        switch outcome {
        case .pending(let next):
            let typed = (["␣"] + (chord.typed ?? []).map { String($0) }).joined(separator: " ")
            statusBar.showChord(typed: typed, continuations: next)
        case .command(let id):
            statusBar.endChord()
            run(id)
        case .unbound(let keys):
            statusBar.endChord()
            statusBar.flash("\(keys) isn't bound. ⌘K finds any command")
            NSSound.beep()
        }
    }

    // MARK: Palette

    private func showCommandPalette(onlyAvailable: Bool, placeholder: String) {
        guard let window else { return }
        let context = commandContext
        let items = Box<[CommandPalette.Item]>([])
        let panel = PalettePanel(placeholder: placeholder, provider: { query in
            items.value = CommandCenter.shared.palette.items(for: query, in: context, onlyAvailable: onlyAvailable)
            return items.value.map {
                PaletteRow(title: $0.spec.title, detail: $0.spec.gloss, hint: $0.hint, enabled: $0.available, matched: $0.matched)
            }
        }, onChoose: { [weak self] i in
            guard items.value.indices.contains(i) else { return }
            self?.run(items.value[i].spec.id)
        })
        panel.present(over: window)
    }

    /// A palette over plain choices, fuzzy-matched by title.
    private func showPicker(placeholder: String, choices: [(title: String, detail: String?)], choose: @escaping (Int) -> Void) {
        guard let window else { return }
        let order = Box<[Int]>([])
        let panel = PalettePanel(placeholder: placeholder, provider: { query in
            let scored = choices.enumerated().compactMap { i, c -> (Int, FuzzyMatch.Result)? in
                FuzzyMatch.match(query, in: c.title).map { (i, $0) }
            }.sorted { $0.1.score > $1.1.score || ($0.1.score == $1.1.score && $0.0 < $1.0) }
            order.value = scored.map(\.0)
            return scored.map { PaletteRow(title: choices[$0.0].title, detail: choices[$0.0].detail, matched: $0.1.positions) }
        }, onChoose: { i in
            guard order.value.indices.contains(i) else { return }
            choose(order.value[i])
        })
        panel.present(over: window)
    }

    private func showLinePicker() {
        let target: NSTextView
        let name: String
        syncFocusedPane()
        if panes.layout.focusedContent == .supercollider, let scPane {
            target = scPane.editor
            name = scPane.fileURL.lastPathComponent
            scPane.editor.hideCompletion()
        } else {
            showInFocusedPane(.lilypond)
            target = editor.textView
            name = activeFile.url.lastPathComponent
        }
        let count = SourceText(target.string).lineCount
        showEntryPicker(placeholder: "Go to line · \(name) (1–\(count))", presets: [], custom: { text in
            guard let line = Int(text), line > 0, line <= count else { return nil }
            return String(line)
        }) { [weak self, weak target] text in
            guard let self, let target, let line = Int(text) else { return }
            let source = SourceText(target.string)
            guard let range = source.lineRange(line) else { NSSound.beep(); return }
            let selection = NSRange(location: source.utf16Offset(of: range.lowerBound), length: 0)
            self.window?.makeFirstResponder(target)
            target.setSelectedRange(selection)
            target.scrollRangeToVisible(selection)
        }
    }

    private func showFilePicker() {
        let rootDir = score.url.deletingLastPathComponent().path + "/"
        let files = score.files
        showPicker(placeholder: "Go to file", choices: files.map { f in
            let path = f.url.path.hasPrefix(rootDir) ? String(f.url.path.dropFirst(rootDir.count)) : f.url.path
            return (title: f.displayName, detail: (f.hasNotes ? path : path + " · no notes") as String?)
        }) { [weak self] i in
            guard let self, files.indices.contains(i) else { return }
            self.showFile(files[i])
        }
    }

    private func showCuePicker() {
        let cues = score.cueSheet?.cues ?? []
        guard !cues.isEmpty else {
            statusBar.flash("No cues in the score yet: \\ecue \"1\" on a note places one")
            return
        }
        showPicker(placeholder: "Go to cue", choices: cues.map { c in
            (title: "cue \(c.name)", detail: "bar \(c.position.measure) · \(CueInspectorView.timecode(c.seconds))" as String?)
        }) { [weak self] i in
            guard cues.indices.contains(i) else { return }
            self?.reveal(cues[i])
        }
    }

    /// Selects a cue's \ecue in the source, which highlights its note.
    private func reveal(_ cue: CueSheet.Cue) {
        guard let origin = cue.source else {
            statusBar.flash("cue \(cue.name) is generated (a Lexicon sound), so it has no line of its own")
            return
        }
        guard revealSource(path: origin.file, line: origin.line, character: origin.character) else {
            statusBar.flash("cue \(cue.name) is in \(origin.file), outside this score's files")
            return
        }
        statusBar.flash("cue \(cue.name) · bar \(cue.position.measure) · \(CueInspectorView.timecode(cue.seconds))")
    }

    /// Puts the caret at a source position (point-and-click coordinates),
    /// switching files if needed; the score highlights what is there.
    func revealSource(path: String, line: Int, character: Int) -> Bool {
        guard let file = score.file(for: path) else { return false }
        if file !== activeFile { showFile(file) }
        let text = editor.text
        guard let i = SourceText(text).index(of: SourcePosition(line: line, character: character)) else { return false }
        let offset = text.utf8.distance(from: text.startIndex, to: i)
        setSelection(utf8: offset..<offset)
        return true
    }

    /// The selection in point-and-click coordinates, for scripts.
    var rpcSelection: JSONValue {
        let text = editor.text
        let r = selectionUTF8()
        let source = SourceText(text)
        func position(_ o: Int) -> JSONValue {
            let p = source.position(of: text.utf8.index(text.utf8.startIndex, offsetBy: min(o, text.utf8.count)))
            return ["line": .number(Double(p.line)), "character": .number(Double(p.character))]
        }
        // Sliced in place: copying the file's bytes per range costs a frame on a large score.
        let utf8 = text.utf8
        func slice(_ r: Range<Int>) -> String {
            let lo = utf8.index(utf8.startIndex, offsetBy: min(r.lowerBound, utf8.count))
            let hi = utf8.index(utf8.startIndex, offsetBy: min(r.upperBound, utf8.count))
            return String(decoding: utf8[lo..<hi], as: UTF8.self)
        }
        let selected = slice(r)
        let ranges: [JSONValue] = selectionRangesUTF8().map { range in
            ["start": position(range.lowerBound), "end": position(range.upperBound), "text": .string(slice(range))]
        }
        return ["path": .string(activeFile.url.path), "start": position(r.lowerBound), "end": position(r.upperBound),
                "text": .string(selected), "ranges": .array(ranges),
                "cues": .array(selectedCues().map { .string($0.label) }),
                "events": .array(targets().events.map { .string(tree.string(tree.events[$0].range)) })]
    }

    private static let dynamics = ["ppp", "pp", "p", "mp", "mf", "f", "ff", "fff", "fp", "sf", "sfz", "rfz"]

    /// `score_context` for the selection (DESIGN.md §8): what the files say
    /// (ScoreContext), plus what only the engraving knows, the system the
    /// selection is on: its first and last events in this staff's music,
    /// and the first event of the next system.
    ///
    /// What is selected is taken here, on the main thread; the context is
    /// built from that snapshot in the background (on a large score it takes
    /// a fifth of a second or more: DESIGN.md §0, nothing on the way to a
    /// frame may hang).
    /// A marked section shares the graphics request's task, so the score's
    /// and the patch's tabs build it once between them.
    func rpcContextTask() -> Task<JSONValue, Never> {
        // A marked section starts at its own edge, wherever the caret is now.
        // The clicked graphic is the context when there is one; else the
        // music nearest the leading edge.
        if let snapshot = captureGraphicsContext() { return prepareGraphicsContext(snapshot) }
        let r = selectionUTF8()
        let text = editor.text
        let path = activeFile.url.path
        let start = SourceText(text).position(of: text.utf8.index(text.utf8.startIndex, offsetBy: min(r.lowerBound, text.utf8.count)))
        let files = score.files.map { (path: $0.url.path, text: $0 === activeFile ? text : $0.text) }
        let cues = score.cueSheet
        let root = (path: score.root.url.path, text: score.root.text)
        let selection = rpcSelection
        let system = systemOfSelection(text: text)
        return Task.detached(priority: .userInitiated) {
            let context = ScoreContext.describe(text: text, file: path, line: start.line, character: start.character,
                                                files: files, cues: cues, root: root)
            guard case var .object(o) = context else { return context }
            o["selection"] = selection
            if let system { o["system"] = system }
            return .object(o)
        }
    }

    /// Where a point-and-click link is in the current text, and which file.
    private struct LinkPoint {
        var file: SourceFile
        var text: String
        var position: SourcePosition
    }

    private func linkPoint(_ link: PointAndClickLocation) -> LinkPoint? {
        guard let file = score.file(for: link.path), let engraved = file.engravedText else { return nil }
        let text = file.text
        let map = EngravingMap(engraved: engraved, current: text)
        guard let engravedOffset = map.engravedOffset(of: link.position) else { return nil }
        let source = SourceText(text)
        let position = source.position(of: source.index(utf16Offset: map.currentOffset(forEngraved: engravedOffset)))
        return LinkPoint(file: file, text: text, position: position)
    }

    private struct MusicalHit {
        var bar: Int
        var moment: String
        var event: String?
        var source: JSONValue
    }

    private func musicalHit(for link: PointAndClickLocation) -> MusicalHit? {
        guard let point = linkPoint(link) else { return nil }
        let files = score.files.map { (path: $0.url.path, text: $0 === point.file ? point.text : $0.text) }
        let context = ScoreContext.describe(text: point.text, file: point.file.url.path,
                                            line: point.position.line, character: point.position.character,
                                            files: files, cues: score.cueSheet, includeGraphic: false)
        guard let bar = context["bar"]?.int, let moment = context["moment"]?.string else { return nil }
        return MusicalHit(bar: bar, moment: moment, event: context["event"]?["text"]?.string,
                          source: ["file": .string(point.file.url.path),
                                   "line": .number(Double(point.position.line)),
                                   "character": .number(Double(point.position.character))])
    }

    private func musicalJSON(_ hit: MusicalHit) -> JSONValue {
        var out: [String: JSONValue] = ["bar": .number(Double(hit.bar)), "moment": .string(hit.moment),
                                        "source": hit.source]
        if let event = hit.event { out["event"] = .string(event) }
        return .object(out)
    }

    /// The selection a graphics request gets for a marked section: the two
    /// edges (`from`/`to`), what each edge is in the music, the fraction of
    /// each broken piece, and every system's selected x range.
    private func sectionSelection(_ section: GraphicSection, timing: SectionTimeMap?,
                                  staffName: String?, resolvingMusic: Bool = true) -> JSONValue {
        let from = sectionEndpoint(section.from, timing: timing, staffName: staffName, resolvingMusic: resolvingMusic)
        let to = sectionEndpoint(section.to, timing: timing, staffName: staffName, resolvingMusic: resolvingMusic)
        let systems = section.systems.map { s -> JSONValue in
            let staffX = staffLineFraction(s.pageX, of: s.staff)
            var item: [String: JSONValue] = ["page": .number(Double(s.page + 1)),
                            "ordinal": .number(Double(s.ordinal + 1)),
                            "x": .array([.number(s.fraction.lowerBound), .number(s.fraction.upperBound)]),
                            "staff_x": .array([.number(staffX.lowerBound), .number(staffX.upperBound)]),
                            "page_x": .array([.number(s.pageX.lowerBound), .number(s.pageX.upperBound)]),
                            "spanner_x": .array([.number(s.piece.minX), .number(s.piece.maxX)])]
            if let moments = timing?.systemMoments(page: s.page, system: s.system) {
                item["moments"] = .array([.string(moments.first.description), .string(moments.last.description)])
            }
            return .object(item)
        }
        let y = section.staffSpaceRange
        var out: [String: JSONValue] = [
            "kind": .string("graphic-section"),
            "page": .number(Double(section.from.page + 1)),
            "x": .array([.number(section.from.fraction), .number(section.to.fraction)]),
            "y": .array([.number(y.lowerBound), .number(y.upperBound)]),
            "spanner_x": .array([.array([.number(section.from.piece.minX), .number(section.from.piece.maxX)]),
                                 .array([.number(section.to.piece.minX), .number(section.to.piece.maxX)])]),
            "from": .object(from),
            "to": .object(to),
            "systems": .array(systems),
            "units": .string("x is [from, to]: fractions of the broken piece's width at the start and end edges; page_x is the same edge in page coordinates; y is staff spaces above the middle line; from.at/to.at are the moment at each edge, interpolated from the engraved notes' x positions; systems lists each covered system's selected x range."),
        ]
        if let at = from["at"] { out["at"] = at }
        return .object(out)
    }

    /// The same page x range as fractions of the staff line, which is the
    /// coordinate a StaffSymbol.stencil uses.
    private func staffLineFraction(_ range: ClosedRange<Double>, of staff: Staff) -> ClosedRange<Double> {
        let width = staff.maxX - staff.minX
        guard width > 0 else { return 0...1 }
        let f = { (x: Double) in min(1, max(0, (x - staff.minX) / width)) }
        return f(range.lowerBound)...f(range.upperBound)
    }

    private func sectionEndpoint(_ end: GraphicSection.Endpoint, timing: SectionTimeMap?,
                                 staffName: String?, resolvingMusic: Bool = true) -> [String: JSONValue] {
        var out: [String: JSONValue] = [
            "page": .number(Double(end.page + 1)),
            "x": .number(end.fraction),
            "page_x": .number(end.pageX),
            "spanner_x": .array([.number(end.piece.minX), .number(end.piece.maxX)]),
        ]
        guard resolvingMusic else { return out }
        if let edge = timing?.edge(at: end, staffName: staffName) {
            var at: [String: JSONValue] = ["bar": .number(Double(edge.bar)), "moment": .string(edge.moment.description)]
            if let source = edge.source {
                at["source"] = ["file": .string(source.file), "line": .number(Double(source.line)),
                                "character": .number(Double(source.character))]
            }
            out["at"] = .object(at)
        } else if let anchor = sectionAnchor(end), let hit = musicalHit(for: anchor.link) {
            out["at"] = musicalJSON(hit)
        }
        return out
    }

    static func agentDiagnosticKey(_ diagnostic: Diagnostic, file: SourceFile) -> String {
        [diagnostic.severity.rawValue, file.url.standardizedFileURL.path, diagnostic.message].joined(separator: "\u{1f}")
    }

    var hasAgentBaseline: Bool { agentBaseline != nil }

    func agentDiagnosticIsNew(_ diagnostic: Diagnostic, file: SourceFile) -> Bool {
        guard let agentBaseline else { return false }
        return !agentBaseline.diagnostics.contains(Self.agentDiagnosticKey(diagnostic, file: file))
    }

    /// A deterministic visual scope check, not a model's claim about the
    /// image: vector elements inside and outside the original marked range.
    /// Compared off the main thread, once per engraving; nil without a
    /// request's baseline.
    func graphicVerificationTask() -> Task<JSONValue?, Never>? {
        guard let agentBaseline else { return nil }
        let generation = score.completedRenderGeneration
        let engraved: Bool
        if case .clean = score.status { engraved = true } else { engraved = false }
        if let known = graphicVerification, known.generation == generation, known.engraved == engraved { return known.task }
        let before = agentBaseline.pages, previous = agentBaseline.previousPages, section = agentBaseline.section
        let after = canvas.pages.map(\.page)
        let task = Task.detached(priority: .userInitiated) {
            Self.verificationJSON(GraphicVerification.compare(before: before, after: after, section: section),
                                  // Whether the latest edit changed the page anywhere.
                                  change: engraved ? GraphicVerification.pageChange(before: previous, after: after) : nil)
        }
        graphicVerification = (generation, engraved, task)
        return task
    }

    /// `document.pageImage`: pictures of what the canvas shows. The region
    /// (a page, a system of it, or else the request's or the current marked
    /// section) and each page's items inside it are taken on the main thread,
    /// which only filters prepared items; drawing and PNG encoding happen in
    /// the background, so the window and a lens being typed in never wait.
    func pageImageTask(page: Int?, system: Int?, dpi: Double) throws -> Task<JSONValue, Never> {
        let pages = canvas.pages.map(\.page)
        let crops: [PageImageRegion.Crop]
        if let page {
            crops = [try PageImageRegion.crop(page: page, system: system, pages: pages)]
        } else if let section = agentBaseline?.section ?? canvas.graphicSectionSelection {
            crops = Array(PageImageRegion.crops(section: section, pages: pages).prefix(4))
        } else {
            throw RPCSocketServer.MethodError("Nothing is marked: pass page (and system) to choose what to look at")
        }
        guard !crops.isEmpty else { throw RPCSocketServer.MethodError("The marked section isn't on the engraved pages") }
        let shots = crops.map { crop in
            (crop, canvas.pages[crop.page].snapshot(visible: crop.rect),
             PageImageRegion.scale(for: crop.rect, page: pages[crop.page], dpi: dpi, maxPixels: 2000))
        }
        let status: String
        switch score.status {
        case .clean: status = "current"
        case .compiling: status = "engraving: this is the engraving before the latest change"
        default: status = "the latest engraving failed or has errors: this is the last good one"
        }
        return Task.detached(priority: .userInitiated) {
            let images = shots.compactMap { crop, snapshot, scale -> JSONValue? in
                guard let png = snapshot.png(crop: crop.rect, scale: scale) else { return nil }
                return ["page": .number(Double(crop.page + 1)),
                        "system": crop.system.map { .number(Double($0 + 1)) } ?? .null,
                        "rect": .array([.number(crop.rect.x), .number(crop.rect.y),
                                        .number(crop.rect.width), .number(crop.rect.height)]),
                        "png": .string(Data(png).base64EncodedString())]
            }
            return ["engraving": .string(status), "images": .array(images)]
        }
    }

    nonisolated private static func verificationJSON(_ report: GraphicVerification.Report,
                                                     change: GraphicVerification.PageChange?) -> JSONValue? {
        // An override in the wrong context, or a value the drawing ignores,
        // engraves byte for byte the same, and repeating it with bigger
        // numbers changes nothing.
        let lastEdit: JSONValue = change.map { change in change.unchanged
            ? ["changed_page": false,
               "note": "The latest edit changed nothing on the page: the engraving is identical to the one before it. Bigger values will not help; find out why it has no effect (e.g. an \\override in the wrong context: a grob made by a Staff-level engraver needs Staff.Grob; a property the grob's stencil ignores; a later override or tweak that wins) before trying again, and do not report a change."]
            : ["changed_page": true, "added": .number(Double(change.added)), "removed": .number(Double(change.removed))]
        } ?? .null
        let systems = report.systems.map { s in
            JSONValue.object(["page": .number(Double(s.page + 1)), "ordinal": .number(Double(s.ordinal + 1)),
                              "before": .number(Double(s.before)), "after": .number(Double(s.after)),
                              "added": .number(Double(s.added)), "removed": .number(Double(s.removed)),
                              "changed": .number(Double(s.changed))])
        }
        return ["status": .string(report.status.rawValue), "ok": .bool(report.ok),
                "selected_changed": .bool(report.selectedChanged),
                "selected": ["before": .number(Double(report.selectedBefore)),
                             "after": .number(Double(report.selectedAfter)),
                             "added": .number(Double(report.selectedAdded)),
                             "removed": .number(Double(report.selectedRemoved)),
                             "changed": .number(Double(report.selectedChangedCount))],
                "outside_unchanged": .bool(report.outsideUnchanged),
                "outside": ["added": .number(Double(report.outsideAdded)),
                            "removed": .number(Double(report.outsideRemoved)),
                            "added_pages": .number(Double(report.outsideAddedPages)),
                            "removed_pages": .number(Double(report.outsideRemovedPages))],
                "crossing_changed": .number(Double(report.changedCrossing)),
                "systems": .array(systems),
                "last_edit": lastEdit,
                "method": .string("vector elements against the request's original engraving; source links ignored; boundary-crossing changes are inconclusive")]
    }

    private func systemOfSelection(text: String) -> JSONValue? {
        let links = canvas.linksOnSelectedSystem().filter { PathMatching.same($0.path, activeFile.url.path) }
        guard let anchor = targets().events.first,
              let block = LensBlockFinder.block(in: tree, at: tree.events[anchor].range.lowerBound) else { return nil }
        let staffEvents = Set(block.events)
        let onSystem = Set(links.compactMap { currentOffset(of: $0) }.compactMap { tree.eventIndex(at: $0) })
            .intersection(staffEvents).sorted()
        guard let first = onSystem.first, let last = onSystem.last else { return nil }
        func describe(_ e: Int) -> JSONValue {
            let p = SourceText(text).position(of: text.utf8.index(text.utf8.startIndex, offsetBy: tree.events[e].range.lowerBound))
            return ["text": .string(tree.string(tree.events[e].range)), "line": .number(Double(p.line)),
                    "character": .number(Double(p.character))]
        }
        var out: [String: JSONValue] = ["first": describe(first), "last": describe(last)]
        if let next = block.events.sorted().first(where: { $0 > last }) { out["next"] = describe(next) }
        return .object(out)
    }

    // MARK: Toolchains

    /// Every LilyPond found, the one in use marked; choosing one pins it in
    /// the project's pondside.toml (a file, like everything else).
    // MARK: Checkpoints

    /// Lists the shadow history's checkpoints; the chosen one replaces the
    /// score's files after a confirmation, as one undoable edit.
    private func showCheckpointPicker() {
        guard let history = score.history else { statusBar.flash(Self.noCheckpointsMessage); return }
        Task {
            await score.checkpointNow(message: "before reverting")
            let checkpoints = (try? await history.checkpoints()) ?? []
            // The newest is the state on disk now: nothing to revert to.
            let older = Array(checkpoints.dropFirst())
            guard !older.isEmpty else {
                statusBar.flash("No earlier checkpoints yet: Pondside makes one half a minute after you stop editing")
                return
            }
            let parse = DateFormatter()  // git's %ci: 2026-11-05 14:03:22 -0800
            parse.locale = Locale(identifier: "en_US_POSIX")
            parse.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
            let relative = RelativeDateTimeFormatter()
            let absolute = DateFormatter()
            absolute.dateStyle = .medium
            absolute.timeStyle = .short
            let choices = older.map { c -> (title: String, detail: String?) in
                guard let date = parse.date(from: c.date) else { return (c.date, c.message) }
                return (relative.localizedString(for: date, relativeTo: Date()), absolute.string(from: date) + " · " + c.message)
            }
            showPicker(placeholder: "Revert to checkpoint", choices: choices) { [weak self] i in
                guard let self, older.indices.contains(i) else { return }
                self.confirmRevert(to: older[i], label: choices[i].title, history: history)
            }
        }
    }

    private func confirmRevert(to checkpoint: ShadowHistory.Checkpoint, label: String, history: ShadowHistory) {
        Task {
            var replacements: [URL: String] = [:]
            for file in score.files {
                // A file that didn't exist then is left as it is.
                guard let text = try? await history.text(of: file.url, at: checkpoint.revision), text != file.text else { continue }
                replacements[file.url] = text
            }
            guard !replacements.isEmpty else {
                statusBar.flash("The score is already as it was \(label)")
                return
            }
            let names = score.files.filter { replacements[$0.url] != nil }.map(\.displayName)
            let alert = NSAlert()
            alert.messageText = "Revert to the checkpoint from \(label)?"
            alert.informativeText = "This replaces \(names.joined(separator: ", ")). "
                + "The current version was just checkpointed, and Undo brings it back."
            alert.addButton(withTitle: "Revert")
            alert.addButton(withTitle: "Cancel")
            guard let window else { return }
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.revert(to: replacements, label: label)
            }
        }
    }

    private func revert(to replacements: [URL: String], label: String) {
        let expected = Dictionary(uniqueKeysWithValues: score.files.filter { replacements[$0.url] != nil }.map { ($0.url, $0.text) })
        do {
            try commitStructuralTexts(expected: expected, replacements: replacements, manager: activeFile.undoManager,
                                      name: "Revert to Checkpoint", preservesContract: false)
            statusBar.flash("Reverted to the checkpoint from \(label)")
        } catch {
            statusBar.flash("Couldn't revert: \(error)")
        }
    }

    private func showLilyPondPicker() {
        Task {
            let installs = await ToolchainStore.shared.installs()
            guard !installs.isEmpty else {
                self.statusBar.flash("No LilyPond found — run the Pondside installer, or brew install lilypond")
                return
            }
            let current = self.score.installation
            let choices = installs.map { i -> (title: String, detail: String?) in
                let mark = i == current ? " — in use" : ""
                return ("LilyPond \(i.version)\(mark)", "\(i.origin.rawValue): \(i.resolvedPath)")
            }
            self.showPicker(placeholder: "LilyPond version for this score", choices: choices) { [weak self] index in
                guard let self else { return }
                let install = installs[index]
                let dir = (try? ProjectConfig.find(from: self.score.url))?.root ?? self.score.url.deletingLastPathComponent()
                let file = dir.appendingPathComponent(ProjectConfig.fileName)
                let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                do {
                    try ProjectConfig.settingLilyPond(version: "\(install.version)", in: old).write(to: file, atomically: true, encoding: .utf8)
                    self.score.use(install)
                    self.statusBar.flash("LilyPond \(install.version) for this score (\(file.lastPathComponent))")
                } catch {
                    self.statusBar.flash("Couldn't write \(file.path): \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: Audition

    /// The mockup, `renders/<name>.wav` (⌘⇧P plays it).
    private var mockupURL: URL? {
        let url = HandlerSync.Layout.mockup(score: score.url)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The score with its electronics (`pondside mix`), after each mockup.
    private var mixURL: URL? {
        let url = PatchRender.output(for: score.url)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Plays the mockup, or with `electronics` the mix, from the selection's
    /// bar; either command stops whatever is playing.
    private func togglePlayback(electronics: Bool = false) {
        let wanted: TransportView.Source = electronics ? .mix : .mockup
        if playbackPaused, player != nil, wanted == playbackSource { resumePlayback(); return }
        if stopPlayback() { return }
        startPlayback(wanted)
    }

    /// Starts `source` at `time` (seconds), else from the selection's bar.
    private func startPlayback(_ source: TransportView.Source, at time: Double? = nil) {
        let electronics = source == .mix
        playbackSource = source
        transport.setSource(source)
        let found = electronics ? mixURL : mockupURL
        guard let url = found else {
            if !electronics {
                statusBar.flash("No mockup yet: it renders after each engraving (MuseScore or fluidsynth needed)")
            } else if score.patchURL == nil {
                let scd = PatchMigration.patchURL(score: score.url)
                statusBar.flash(FileManager.default.fileExists(atPath: scd.path)
                    ? "\(scd.lastPathComponent) isn't a Pondside patch: move it aside and open the SuperCollider pane to start one"
                    : "No patch yet: open the SuperCollider pane to start \(scd.lastPathComponent)")
            } else {
                statusBar.flash("No mix yet" + (score.mixProblem.map { ": \($0)" } ?? ": it renders after each mockup (SuperCollider needed)"))
            }
            NSSound.beep()
            return
        }
        // An older mix still plays, but say why it isn't current.
        if electronics, let problem = score.mixProblem { statusBar.flash("Playing the last mix that rendered: \(problem)") }
        // Start at the selected bar, timed as the MIDI the mockup came from.
        let start = time ?? selectionStartSeconds() ?? 0
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.currentTime = min(start, max(0, p.duration - 0.1))
            guard p.play() else {
                statusBar.flash("Can't play \(url.lastPathComponent)")
                NSSound.beep()
                return
            }
            player = p
            playbackPaused = false
            transport.setState(.playing)
            startPlayhead(from: p.currentTime)
            if time != nil { return }
            statusBar.flash("Playing \(url.lastPathComponent) from \(String(format: "%.1f", p.currentTime)) s — ⎋ or \(electronics ? "⌘⌥P" : "⌘⇧P") stops")
        } catch {
            statusBar.flash("Can't play \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Where playback starts with nothing given: the bar of the selected
    /// notes, else the bar where the selection's dashed line stands (a cue,
    /// a collection, a click on the page), else nil (the beginning).
    private func selectionStartSeconds() -> Double? {
        guard let log = score.timingLog else { return nil }
        if let first = targets().events.first,
           let window = LensScoreBuilder.build(tree: tree, selection: tree.events[first].range, structure: score.root.tree),
           let target = window.target {
            let bar = window.bars.lowerBound + target.measureIndex
            if let row = log.rows.first(where: { $0.bar >= bar }) { return TempoMap(log).seconds(at: row.moment) }
        }
        guard let m = selectionMoment else { return nil }
        let moment = Rational(m.numerator, m.denominator)
        guard let at = log.rows.filter({ $0.moment <= moment }).max(by: { $0.moment < $1.moment }),
              let barStart = log.rows.filter({ $0.bar == at.bar }).map(\.moment).min() else { return nil }
        return TempoMap(log).seconds(at: min(barStart, moment))
    }

    /// Stops the mockup or the mix if one is playing (either play command
    /// again, or ⎋). False when nothing was playing.
    @discardableResult
    private func stopPlayback() -> Bool {
        guard let player, player.isPlaying || playbackPaused else { return false }
        player.stop()
        self.player = nil
        playbackPaused = false
        stopPlayhead()
        transport.setState(.stopped)
        updateTransportPosition()
        statusBar.flash("Stopped")
        return true
    }

    // MARK: Transport

    /// The play button: start the chosen recording, pause it, or resume.
    private func transportPlayPause() {
        if let player, player.isPlaying {
            player.pause()
            playbackPaused = true
            playheadTimer?.invalidate()
            playheadTimer = nil
            transport.setState(.paused)
            updateTransportPosition()
        } else if playbackPaused, player != nil {
            resumePlayback()
        } else {
            startPlayback(playbackSource)
        }
    }

    private func resumePlayback() {
        guard let player, player.play() else { return }
        playbackPaused = false
        transport.setState(.playing)
        startPlayheadTimer()
    }

    /// The other recording, at the same moment if one is playing or paused:
    /// the mockup and the mix share their timing.
    private func switchPlaybackSource(_ source: TransportView.Source) {
        guard source != playbackSource else { return }
        guard let player, player.isPlaying || playbackPaused else {
            playbackSource = source
            return
        }
        guard (source == .mix ? mixURL : mockupURL) != nil else {
            // Not rendered yet: keep playing what was, and say why.
            transport.setSource(playbackSource)
            statusBar.flash(source == .mix ? "No mix yet: it renders after each mockup (SuperCollider needed)"
                                           : "No mockup yet: it renders after each engraving")
            NSSound.beep()
            return
        }
        let at = player.currentTime, wasPaused = playbackPaused
        player.stop()
        self.player = nil
        playbackPaused = false
        stopPlayhead()
        startPlayback(source, at: at)
        if wasPaused, self.player?.isPlaying == true { transportPlayPause() }
    }

    /// A click on the timeline: there, while playing or paused.
    private func seekPlayback(to fraction: Double) {
        guard let player, player.isPlaying || playbackPaused, player.duration > 0 else {
            // Stopped: play from there (the timeline shows the piece by its timing).
            if let total = clock?.totalSeconds, total > 0 { startPlayback(playbackSource, at: min(max(0, fraction), 1) * total) }
            return
        }
        let t = min(max(0, fraction), 1) * player.duration
        player.currentTime = min(t, max(0, player.duration - 0.05))
        playheadStart = player.currentTime
        if playbackPaused {
            if let track = playheadTrack, let position = track.position(at: player.currentTime, from: playheadStart) {
                canvas.setPlayhead(position)
            }
            updateTransportPosition()
        } else {
            tickPlayhead()
        }
    }

    /// The stamp: the playing (or paused) head, else the selection's start.
    private func updateTransportPosition() {
        guard let clock else {
            transport.setPosition(nil, fraction: nil)
            return
        }
        if let player, player.isPlaying || playbackPaused {
            let t = player.currentTime
            transport.setPosition(clock.label(at: clock.moment(atSeconds: t)),
                                  fraction: player.duration > 0 ? t / player.duration : nil)
        } else if let m = selectionMoment {
            let total = clock.totalSeconds
            transport.setPosition(clock.label(at: m), fraction: total > 0 ? clock.seconds(at: m) / total : nil)
        } else {
            transport.setPosition(nil, fraction: nil)
        }
    }

    /// Hints from the keymap (shortcuts can be rebound) and which
    /// recordings exist yet.
    private func refreshTransportHints() {
        let specs = CommandCenter.shared.keymap.specs
        // The keymap's (rebindable) shortcut, else the catalog's default.
        func key(_ id: CommandID) -> String? {
            (specs.first { $0.id == id }?.shortcut ?? CommandCatalog.standard.first { $0.id == id }?.shortcut)?.description
        }
        transport.setHints(play: key("view.play"), playMix: key("view.playMix"), stop: "⎋")
        let mix: String? = mixURL != nil ? nil
            : score.patchURL == nil ? "no patch yet" : (score.mixProblem ?? "no mix yet (it renders after each mockup)")
        transport.setAvailable(mockup: mockupURL == nil ? "no mockup yet (it renders after each engraving)" : nil, mix: mix)
    }

    // MARK: Playback head

    /// The head follows the audio through the engraving on screen. `start`
    /// is where the player began (a bar the user picked): before that bar's
    /// first note the head waits on it rather than on the previous bar.
    private func startPlayhead(from start: Double) {
        stopPlayhead()
        playheadStart = start
        rebuildPlayheadTrack()
        startPlayheadTimer()
    }

    /// Ticks the head and the transport's stamp; without a track (no
    /// timing log yet) the stamp still follows the audio.
    private func startPlayheadTimer() {
        playheadTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickPlayhead() }
        }
        RunLoop.main.add(timer, forMode: .common)
        playheadTimer = timer
        tickPlayhead()
    }

    private func rebuildPlayheadTrack() {
        guard let log = score.timingLog else {
            playheadTrack = nil
            return
        }
        playheadTrack = PlayheadTrack(log: log, pages: canvas.pages.map(\.page))
    }

    private func tickPlayhead() {
        guard let player else {
            stopPlayhead()
            return
        }
        guard player.isPlaying else {
            stopPlayhead()
            // Played to the end.
            if !playbackPaused {
                self.player = nil
                transport.setState(.stopped)
                updateTransportPosition()
            }
            return
        }
        updateTransportPosition()
        followPatchCue(at: player.currentTime)
        guard let track = playheadTrack, !track.stops.isEmpty else { return }
        guard let position = track.position(at: player.currentTime, from: playheadStart) else {
            canvas.setPlayhead(nil)
            return
        }
        canvas.setPlayhead(position)
        // A new system: following, glide it to the middle of the view.
        // Between systems the head moves on its own, so the page never
        // creeps under the user, who can scroll freely meanwhile.
        let system = (page: position.page, top: position.top, bottom: position.bottom)
        let changed = playheadSystem.map {
            $0.page != system.page || abs($0.top - system.top) > 0.5
        } ?? true
        if changed {
            playheadSystem = system
            if followsPlayback { canvas.centerPlayheadSystem() }
        }
    }

    private func stopPlayhead() {
        playheadTimer?.invalidate()
        playheadTimer = nil
        playheadTrack = nil
        playheadSystem = nil
        playheadPatchCue = nil
        canvas.setPlayhead(nil)
    }

    /// Following the mix with the patch open: as the head passes each cue,
    /// the patch pane scrolls its handler to the top and flashes it. The
    /// caret stays where the user left it, and the pane keeps its file.
    private func followPatchCue(at seconds: Double) {
        guard followsPlayback, playbackSource == .mix, let scPane, isShowing(.supercollider),
              let cues = score.cueSheet?.cues else { return }
        // The last cue at or before the head (a cue sounds on its moment).
        guard let cue = cues.filter({ $0.seconds <= seconds + 0.02 }).max(by: { $0.seconds < $1.seconds }),
              cue.id != playheadPatchCue else { return }
        playheadPatchCue = cue.id
        let editor = scPane.editor
        guard let line = HandlerSync.handlerLine(id: cue.id, handler: cue.handler, in: editor.string) else { return }
        let source = SourceText(editor.string)
        guard let r = source.lineRange(line + 1) else { return }
        let start = source.utf16Offset(of: r.lowerBound)
        let range = NSRange(location: start, length: r.isEmpty ? 0 : source.utf16Offset(of: r.upperBound) - start)
        // Flash once the glide lands: the indicator scrolls on its own.
        glideToTop(range, in: editor) { [weak editor] in editor?.showFindIndicator(for: range) }
    }

    /// Glides `editor` so `range` is its first visible line (or as near as
    /// the end of the text allows), as the score glides to each system;
    /// `done` runs when it lands.
    private func glideToTop(_ range: NSRange, in editor: NSTextView, done: @escaping () -> Void) {
        guard let layout = editor.layoutManager, let container = editor.textContainer,
              let scrollView = editor.enclosingScrollView else {
            editor.scrollRangeToVisible(range)
            done()
            return
        }
        let clip = scrollView.contentView
        // The line fragment of the range's first character; past the last
        // character, the empty line after a final newline.
        let length = (editor.string as NSString).length
        let rect: NSRect
        if range.location < length {
            layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: range.location + 1))
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        } else {
            layout.ensureLayout(for: container)
            rect = layout.extraLineFragmentRect
        }
        let y = rect.minY + editor.textContainerOrigin.y - 4
        let maxY = max(0, editor.frame.height - clip.bounds.height)
        let origin = NSPoint(x: clip.bounds.origin.x, y: min(max(0, y), maxY))
        guard abs(origin.y - clip.bounds.minY) > 1, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            done()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(origin)
        }, completionHandler: {
            scrollView.reflectScrolledClipView(clip)
            done()
        })
    }

    // MARK: Engraving settings

    private var settingsDocument: EngravingSettingsDocument {
        EngravingSettingsDocument(root: score.root.text,
                                  others: score.files.dropFirst().map { (file: $0.displayName, text: $0.text) })
    }

    private func showEngravingSettings() {
        let panel = settingsPanel ?? {
            let panel = EngravingSettingsPanel()
            panel.model.onChange = { [weak panel, weak self] setting, value in
                // The control shows the new value this frame; the source edit
                // (and the engraving it starts) follows on the next turn.
                if let model = panel?.model {
                    var found = model.values[setting.id] ?? .init(value: value, inRoot: true, elsewhere: [])
                    found.value = value
                    model.values[setting.id] = found
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.applyText(self.settingsDocument.edits(setting: setting, to: value), to: self.score.root,
                                   name: setting.title)
                    self.refreshEngravingSettings()
                }
            }
            panel.model.onRestoreAll = { [weak self] in self?.restoreEngravingDefaults() }
            panel.model.onMigrateStructure = { [weak self] in self?.runScoreMigration() }
            panel.model.onShowSource = { [weak self] in
                guard let self else { return }
                if self.activeFile !== self.score.root { self.showFile(self.score.root) }
                self.window?.makeKeyAndOrderFront(nil)
                self.window?.makeFirstResponder(self.editor.textView)
            }
            if let frame = window?.frame, !panel.setFrameUsingName("Pondside.engravingSettings") {
                panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 24, y: frame.maxY - 64))
            }
            settingsPanel = panel
            return panel
        }()
        refreshEngravingSettings(force: true)
        panel.orderFront(nil)
    }

    private func refreshEngravingSettings(force: Bool = false) {
        guard let panel = settingsPanel, force || panel.isVisible else { return }
        panel.model.rootName = score.root.displayName
        panel.model.values = settingsDocument.values
        panel.model.migrationRunning = structureTask != nil
        // This is configuration status, not an audit on every render callback.
        var valid = StructuralEditing.isManaged(score.root.tree)
        if case .failed = score.status { valid = false }
        if case .errors = score.status { valid = false }
        panel.model.structuralStatus = valid ? "Shared timeline configured" : "Structural editing needs migration"
    }

    private func minimalSourceEdits(from old: String, to new: String) -> [TextEdit] {
        guard let difference = TextDiff.minimalReplacement(from: old, to: new) else { return [] }
        let lower = OffsetConversion.utf8(fromUTF16: difference.location, in: old)
        let upper = OffsetConversion.utf8(fromUTF16: difference.location + difference.length, in: old)
        return [TextEdit(lower..<upper, difference.replacement)]
    }

    private var structuralFiles: [StructuralEditing.File] {
        score.files.map { structuralFile($0) }
    }

    private func structuralFile(_ file: SourceFile) -> StructuralEditing.File {
        var languages: [String: PitchLanguage] = [:]
        for include in file.tree.includes {
            if let url = SourceGraph.resolve(include.path, from: file.url, root: score.url, exists: { FileManager.default.fileExists(atPath: $0.path) }),
               let included = score.file(for: url.path) {
                languages[include.path] = included.tree.finalLanguage
            }
        }
        return StructuralEditing.File(id: file.url.path, tree: file.tree, entryLanguage: file.entryLanguage, includedLanguages: languages)
    }

    private func structuralError(_ error: Error) {
        if structureTask != nil {
            let message = String(describing: error)
            structureSheet?.finish()
            score.structuralWorkFailed(message)
            compilerOutput.show(message)
            showMigrationFailure(message)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Pondside could not change the score structure"
        alert.informativeText = String(describing: error)
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private func rejectEdit(_ message: String) {
        statusBar.flash(message)
        editFeedback?.dismiss()
        if canvas.superview != nil, !canvas.visibleRect.isEmpty {
            let visible = canvas.visibleRect
            let anchor = canvas.editFeedbackAnchor ?? lastPageAnchor
                ?? NSRect(x: visible.midX, y: visible.minY + 60, width: 2, height: 24)
            editFeedback = EditRejectionFeedback(message: message, anchor: anchor, in: canvas)
        } else if editor.superview != nil, let window {
            var actual = NSRange()
            let screen = editor.textView.firstRect(forCharacterRange: editor.textView.selectedRange(), actualRange: &actual)
            let anchor = editor.textView.convert(window.convertFromScreen(screen), from: nil)
            editFeedback = EditRejectionFeedback(message: message, anchor: anchor, in: editor.textView)
        }
    }

    /// Both the command and its undo replace the project in one transaction.
    /// Buffer revisions and disk ownership are checked before any file changes.
    private func commitStructuralTexts(expected: [URL: String], replacements: [URL: String],
                                       manager: UndoManager, name: String, registeringUndo: Bool = true,
                                       preservesContract: Bool = true) throws {
        let breakEdit = name == "System Break" || name == "Page Break"
        if breakEdit {
            if breakProgressBaseline == nil {
                breakProgressBaseline = StructuralEditing.breakState(in: SyntaxTree(score.root.engravedText ?? score.root.text))
            }
            // Only an edit that will change the page waits on its engraving.
            let after = replacements[score.root.url].map { StructuralEditing.breakState(in: SyntaxTree($0)) }
            if after == nil || after == breakProgressBaseline { canvas.clearBreakFeedback() }
            else { canvas.showBreakFeedback(kind: name == "Page Break" ? .page : .system) }
        }
        do {
            // Built-in structural operations and their exact inverse edits
            // preserve the contract; disk revision checks still run below.
            try score.replaceProjectSources(expected: expected, replacements: replacements, preservesContract: preservesContract)
        }
        catch {
            if breakEdit { canvas.clearBreakFeedback() }
            throw error
        }
        if breakEdit {
            if StructuralEditing.breakState(in: score.root.tree) == breakProgressBaseline {
                canvas.clearBreakFeedback()
                breakAwaitingGeneration = nil
                breakProgressBaseline = nil
            } else { breakAwaitingGeneration = score.renderGeneration }
        }
        editFeedback?.dismiss()
        editFeedback = nil
        applyingStructuralEdit = true
        for (url, text) in replacements {
            editor.mergeExternal(text, into: url, registeringUndo: false)
            AppRPC.shared.publish("score.changed", ["path": .string(url.path), "by": .string("app")])
        }
        applyingStructuralEdit = false
        if registeringUndo { registerProjectUndo(expected: expected, replacements: replacements, manager: manager, name: name) }
        rebuildEngravingMap()
        refreshHighlight(reveal: false)
    }

    /// The same source may be visible in more than one project window.
    func checkAgentBuffers(_ params: JSONValue) throws {
        guard case .object(let raw)? = params["expected"] else { throw RPCSocketServer.MethodError("missing expected revisions") }
        var revisions: [URL: String] = [:]
        for (path, value) in raw {
            guard let revision = value.string else { throw RPCSocketServer.MethodError("expected revision must be a string") }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if let file = score.file(for: path), ContentHash(file.text).description != revision {
                throw RPCSocketServer.MethodError("\(file.displayName) has newer or unsaved text in an open Pondside window. Refresh the context and retry.")
            }
            revisions[url] = revision
        }
        try scPane?.checkExternalEdit(revisions)
    }

    /// Main-actor transaction: no typing can intervene between the buffer
    /// checks, the revision-checked disk commit and adopting the result.
    func applyAgentEdit(_ params: JSONValue) throws -> JSONValue {
        guard !hasPendingNoteInput, structureTask == nil else {
            throw RPCSocketServer.MethodError("The score has pending edits. Refresh the context and retry when they finish.")
        }
        guard case .object(let rawExpected)? = params["expected"], case .object(let rawReplacements)? = params["replacements"],
              !rawReplacements.isEmpty else { throw RPCSocketServer.MethodError("applyEdit needs expected revisions and replacements") }
        var expected: [URL: ContentHash] = [:]
        var before: [URL: String] = [:]
        var replacements: [URL: String] = [:]
        for (path, revision) in rawExpected {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let disk = try Data(contentsOf: url)
            let hash = ContentHash(bytes: disk)
            guard revision.string == hash.description else { throw RPCSocketServer.MethodError("\(url.lastPathComponent) changed on disk. Refresh the context and retry.") }
            if let file = score.file(for: url.path), ContentHash(file.text) != hash {
                throw RPCSocketServer.MethodError("\(file.displayName) has unsaved edits in Pondside. Nothing was written; retry after saving or resolving them.")
            }
            expected[url] = hash
            before[url] = String(decoding: disk, as: UTF8.self)
        }
        for (path, value) in rawReplacements {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard expected[url] != nil, let text = value.string else { throw RPCSocketServer.MethodError("Every replacement needs an expected revision") }
            let generatedPatch = url.lastPathComponent == SCLexiconInclude.fileName
                || (url.lastPathComponent == "pondside.scd" && url.deletingLastPathComponent().lastPathComponent == "dependencies")
            guard !generatedPatch, !(url.lastPathComponent == "lexicon.ily" && before[url]?.hasPrefix("% Generated by Pondside") == true) else {
                throw RPCSocketServer.MethodError("\(url.lastPathComponent) is generated by Pondside and cannot be edited by an agent")
            }
            replacements[url] = text
        }
        try scPane?.checkExternalEdit(expected.mapValues { $0.description })
        let isScore = replacements.keys.allSatisfy { score.file(for: $0.path) != nil }
        if isScore {
            try commitStructuralTexts(expected: before, replacements: replacements, manager: activeFile.undoManager,
                                      name: "Agent Edit", preservesContract: false)
        } else {
            let folder = score.url.deletingLastPathComponent().path + "/"
            guard replacements.keys.allSatisfy({ $0.pathExtension.lowercased() == "scd" && $0.path.hasPrefix(folder) }) else {
                throw RPCSocketServer.MethodError("Agent replacements must be score files or .scd files in this project")
            }
            try ProjectSourceTransaction.replace(expected: expected, replacements: replacements)
            scPane?.acceptExternalEdit(replacements)
            score.scheduleCheckpoint(after: .seconds(30))
        }
        return ["applied": true]
    }

    /// History waits only for CST preparation, never for a disk commit or
    /// engraving. Inverse registration stays synchronous within NSUndoManager.
    private func requestNoteHistory(redo: Bool) {
        if inputPreparedCount < pendingNotes.count {
            inputPreparationBarriers.append { [weak self] in self?.requestNoteHistory(redo: redo) }
            return
        }
        if redo { activeFile.undoManager.redo() } else { activeFile.undoManager.undo() }
    }

    private func registerNoteUndo(expected: [URL: String], replacements: [URL: String],
                                  before: NoteSelection, after: NoteSelection,
                                  manager: UndoManager, name: String, token: NoteUndoToken) {
        let ownsGroup = manager.groupingLevel == 0 && !manager.isUndoing && !manager.isRedoing
        if ownsGroup { manager.beginUndoGrouping() }
        defer { if ownsGroup { manager.endUndoGrouping() } }
        manager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                guard token.valid else { return }
                guard controller.activeFile.url == before.file,
                      let undoManager = controller.score.files.first(where: { $0.url == before.file })?.undoManager else { return }
                let files = controller.inputBase == nil ? controller.structuralFiles : controller.inputDraftFiles
                let current = Dictionary(uniqueKeysWithValues: files.map { (URL(fileURLWithPath: $0.id), $0.tree.text) })
                guard replacements.allSatisfy({ current[$0.key] == $0.value }),
                      let currentTree = files.first(where: { $0.id == before.file.path })?.tree,
                      let anchor = currentTree.eventIndex(at: after.range.lowerBound),
                      controller.beginInputDraft(anchor: anchor) else {
                    controller.statusBar.flash("The score changed since this note edit. Undo its later changes first.")
                    return
                }
                let restore = expected.filter { replacements[$0.key] != nil }
                let inverse = NoteUndoToken()
                controller.inputUndoTokens.append((controller.pendingNotes.count + 1, inverse))
                controller.registerNoteUndo(expected: current, replacements: restore, before: after, after: before,
                                            manager: undoManager, name: name, token: inverse)
                controller.enteringNotes = before.entering
                controller.mouseInsertion = nil
                controller.pendingNotes.append((.restore(texts: Dictionary(uniqueKeysWithValues: restore.map { ($0.key.path, $0.value) }),
                                                        selection: before.range, name: name, ranges: before.ranges), ""))
                controller.startInputPreparation()
            }
        }
        manager.setActionName(name)
    }

    private func registerProjectUndo(expected: [URL: String], replacements: [URL: String], manager: UndoManager, name: String) {
        let ownsGroup = manager.groupingLevel == 0 && !manager.isUndoing && !manager.isRedoing
        if ownsGroup { manager.beginUndoGrouping() }
        defer { if ownsGroup { manager.endUndoGrouping() } }
        let owner = score.files.first(where: { $0.undoManager === manager })?.url ?? activeFile.url
        // NSUndoManager does not retain its target. The controller lives for
        // the window's lifetime; a local Swift context would be deallocated.
        manager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                guard let undoManager = controller.score.files.first(where: { $0.url == owner })?.undoManager else { return }
                do {
                    let current = Dictionary(uniqueKeysWithValues: controller.score.files.map { ($0.url, $0.text) })
                    guard replacements.allSatisfy({ current[$0.key] == $0.value }) else {
                        throw StructuralEditing.Failure("A file changed since this structural edit. Undo its later changes first.")
                    }
                    let restore = expected.filter { replacements[$0.key] != nil }
                    try controller.commitStructuralTexts(expected: current, replacements: restore, manager: undoManager, name: name)
                } catch { controller.structuralError(error) }
            }
        }
        manager.setActionName(name)
    }

    @discardableResult
    private func applyStructural(_ changes: [StructuralEditing.Change], name: String,
                                 local: ScoreEdit? = nil, registeringUndo: Bool = true) -> Bool {
        do {
            let before = Dictionary(uniqueKeysWithValues: score.files.map { ($0.url, $0.text) })
            var after = before
            var selection = local?.selectionAnchors ?? [selectionUTF8().lowerBound]
            if let local { after[activeFile.url] = local.edits.apply(to: activeFile.text) }
            for change in changes {
                let url = URL(fileURLWithPath: change.file)
                guard let text = after[url], change.edits.isNonOverlapping else {
                    throw StructuralEditing.Failure("The structural edit contains overlapping changes or an unloaded dependency.")
                }
                after[url] = change.edits.apply(to: text)
                if url == activeFile.url { selection = selection.map { change.edits.mapOffset($0) } }
            }
            // A cue or mark added to an evaluated layout voice: its anchors follow.
            for (url, text) in after where before[url] != text && text.contains("\\pondsideLayout") {
                guard let old = before[url] else { continue }
                let anchors = StructuralEditing.layoutAnchorEditsInAfter(before: SyntaxTree(old), after: SyntaxTree(text), root: score.root.tree)
                guard !anchors.isEmpty else { continue }
                after[url] = anchors.apply(to: text)
                if url == activeFile.url { selection = selection.map { anchors.mapOffset($0) } }
            }
            let replacements = after.filter { before[$0.key] != $0.value }
            lastStructuralCommit = nil
            guard !replacements.isEmpty else { return true }
            try commitStructuralTexts(expected: before, replacements: replacements, manager: activeFile.undoManager, name: name,
                                      registeringUndo: registeringUndo)
            lastStructuralCommit = (before, replacements)
            let indices = selection.compactMap { tree.eventIndex(at: $0) }
            if !indices.isEmpty { selectEvents(indices) }
            statusBar.flash(name)
            return true
        } catch { structuralError(error); return false }
    }

    private func runScoreMigration(repairs: [(EngravingSetting, EngravingValue)] = []) {
        guard structureTask == nil, let window else { return }
        // A defaults/settings sheet may still be completing its dismissal.
        if window.attachedSheet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.runScoreMigration(repairs: repairs) }
            return
        }
        let files = structuralFiles
        let root = score.root.url.path
        let sheet = StructuralMigrationSheet()
        structureSheet = sheet
        sheet.onCancel = { [weak self] in self?.structureTask?.cancel() }
        sheet.begin(on: window)
        score.suspendForStructuralWork()
        closeLens()
        let ref = WeakRef(sheet)
        structureTask = Task { [weak self] in
            guard let self else { return }
            var render = false
            var failure: String?
            defer {
                sheet.finish()
                self.structureSheet = nil
                self.structureTask = nil
                self.score.resumeAfterStructuralWork(render: render)
                self.refreshEngravingSettings()
                if let failure { self.showMigrationFailure(failure) }
            }
            do {
                let installations = await ToolchainStore.shared.installs()
                let pinned = (try? ProjectConfig.find(from: self.score.url))?.lilypondVersion.flatMap { LilyPondVersion($0) }
                guard let lily = ToolchainDetector.select(from: installations, for: pinned ?? self.score.declaredVersion) else {
                    throw StructuralMigration.Failure(stage: .checking, message: "Install LilyPond or choose an installed version in File → LilyPond Version…, then retry Make Score Pondside-Ready…")
                }
                let plan = try await StructuralMigration.plan(files: files, root: root, installation: lily, repairs: repairs) { stage in
                    Task { @MainActor in ref.value?.update(stage.rawValue) }
                }
                try Task.checkCancellation()
                let current = Dictionary(uniqueKeysWithValues: self.score.files.map { ($0.url.path, $0.text) })
                guard current == plan.expected else {
                    throw StructuralMigration.Failure(stage: .ready, message: "The score changed during migration. Nothing was saved. Run Make Score Pondside-Ready… again to use the latest source.")
                }
                sheet.update("Saving the prepared score…")
                guard self.applyStructural(plan.changes, name: "Make Score Pondside-Ready") else { return }
                render = true
                self.statusBar.flash("Shared timeline ready · engraving the score")
            } catch is CancellationError {
                render = true
                self.statusBar.flash("Score preparation cancelled")
            } catch {
                let log = String(describing: error)
                failure = (error as? StructuralMigration.Failure)?.message ?? log
                self.score.structuralWorkFailed(log)
                self.compilerOutput.show(log)
            }
        }
        refreshEngravingSettings()
    }

    private func showMigrationFailure(_ message: String) {
        guard let window else { return }
        if window.attachedSheet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.showMigrationFailure(message) }
            return
        }
        let alert = NSAlert()
        alert.messageText = "Score preparation could not finish"
        let text = SourceMessageView()
        text.font = Theme.bodyFont
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.frame.size.width = 500
        text.textContainer?.containerSize = NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude)
        text.show(message + "\n\nAfter fixing the source, use File → Make Score Pondside-Ready… to try again.")
        if let container = text.textContainer { text.layoutManager?.ensureLayout(for: container) }
        let height = ceil(text.textContainer.flatMap { text.layoutManager?.usedRect(for: $0).height } ?? 160)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: min(280, max(60, height))))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = height > 280
        scroll.documentView = text
        text.frame.size.height = height
        alert.accessoryView = scroll
        text.onOpenSource = { [weak self, weak window, weak alert] location in
            guard let window, let alert else { return }
            window.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
            DispatchQueue.main.async { [weak self] in self?.openDiagnosticSource(location) }
        }
        alert.addButton(withTitle: "Show Compiler Output")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.showInFocusedPane(.compilerOutput) }
        }
    }

    private func openDiagnosticSource(_ location: SourceDiagnosticLink) {
        if ["sc", "scd"].contains(URL(fileURLWithPath: location.file).pathExtension) {
            let url = URL(fileURLWithPath: location.file, relativeTo: score.url.deletingLastPathComponent()).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else { statusBar.flash("Source file is unavailable: \(location.file)"); return }
            revealPane(.supercollider)
            guard let scPane else { return }
            if scPane.fileURL != url { scPane.open(url) }
            selectDiagnosticLocation(location, in: scPane.editor)
            return
        }
        guard let file = score.file(for: location.file) else {
            statusBar.flash("Source file is outside this score's loaded files: \(location.file)")
            return
        }
        revealPane(.lilypond)
        if activeFile !== file { showFile(file) }
        selectDiagnosticLocation(location, in: editor.textView)
    }

    private func selectDiagnosticLocation(_ location: SourceDiagnosticLink, in textView: NSTextView) {
        let source = SourceText(textView.string)
        guard let position = source.position(line: location.line, displayColumn: location.column ?? 1),
              let index = source.index(of: position) else { statusBar.flash("That source line no longer exists"); return }
        let range = NSRange(location: source.utf16Offset(of: index), length: 0)
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
    }

    private func restoreEngravingDefaults() { presentRestoreDefaults() }

    /// The same choices are offered from Settings and on first opening a
    /// score. Only converter repairs and coordinated structural editing are
    /// offered here; individual engraving preferences stay in Settings.
    private func presentRestoreDefaults() {
        guard let window = settingsPanel ?? window else { return }
        let alert = NSAlert()
        alert.messageText = "Restore defaults for this score?"
        alert.informativeText = "Restore automatic beaming and key-signature cancellation where conversion disabled them, and enable coordinated meter and break editing. Your other engraving settings are preserved. All changes can be undone together."
        alert.addButton(withTitle: "Restore Defaults")
        alert.addButton(withTitle: "Keep As Is")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let shared = NSButton(checkboxWithTitle: "Enable coordinated meter and break editing", target: nil, action: nil)
        shared.state = .on
        stack.addArrangedSubview(shared)
        let note = NSTextField(wrappingLabelWithString: "Score preparation runs separately with progress and checks the result with LilyPond before saving. Existing line/page breaks and spacing directives are preserved.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 440
        stack.addArrangedSubview(note)
        var choices: [(EngravingSetting, NSButton)] = []
        let repairs = ConvertedScoreCheck.restorationSettings(root: score.root.text, others: score.files.dropFirst().map { (file: $0.displayName, text: $0.text) })
        for setting in repairs {
            let button = NSButton(checkboxWithTitle: setting.title, target: nil, action: nil)
            button.state = .on
            choices.append((setting, button))
            stack.addArrangedSubview(button)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 440, height: stack.fittingSize.height)
        alert.accessoryView = stack
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let selected = choices.filter { $0.1.state == .on }.map { ($0.0, $0.0.defaultValue) }
            if shared.state == .on {
                self.runScoreMigration(repairs: selected)
            } else {
                let edits = self.settingsDocument.edits(for: selected)
                _ = self.applyStructural([.init(file: self.score.root.url.path, edits: edits)], name: "Restore Defaults")
                self.refreshEngravingSettings()
            }
        }
    }

    /// Applies `edits` to `file` as one undoable change in that file's
    /// history, showing it in the source pane while it happens.
    private func applyText(_ edits: [TextEdit], to file: SourceFile, name: String) {
        guard !edits.isEmpty else { return }
        if file !== activeFile, editor.hasView(for: file.url) {
            // Edit the file's own view in place: showing it and switching
            // back (re-laying out and recolouring both files) made every
            // settings toggle wait.
            let old = file.text
            let lo = edits.map(\.range.lowerBound).min()!
            let hi = edits.map(\.range.upperBound).max()!
            let newBytes = edits.apply(to: Array(old.utf8))
            let replacement = String(decoding: newBytes[lo..<(hi + newBytes.count - old.utf8.count)], as: UTF8.self)
            let a = OffsetConversion.utf16(fromUTF8: lo, in: old)
            let b = OffsetConversion.utf16(fromUTF8: hi, in: old)
            if let text = editor.replace(NSRange(location: a, length: b - a), with: replacement, actionName: name, in: file.url) {
                score.userEdited(file, text: text)
                AppRPC.shared.publish("score.changed", ["path": .string(file.url.path), "by": "app"])
                rebuildEngravingMap()
                return
            }
        }
        let previous = activeFile
        if file !== activeFile { showFile(file) }
        let old = editor.text
        let oldBytes = Array(old.utf8)
        let newBytes = edits.apply(to: oldBytes)
        let lo = edits.map(\.range.lowerBound).min()!
        let hi = edits.map(\.range.upperBound).max()!
        let newHi = hi + newBytes.count - oldBytes.count
        let replacement = String(decoding: newBytes[lo..<newHi], as: UTF8.self)
        let a = OffsetConversion.utf16(fromUTF8: lo, in: old)
        let b = OffsetConversion.utf16(fromUTF8: hi, in: old)
        applyingScoreEdit = true
        editor.replace(NSRange(location: a, length: b - a), with: replacement, actionName: name)
        applyingScoreEdit = false
        if previous !== file { showFile(previous) }
    }

    /// Once per score: offer selectable engraving defaults and the shared
    /// structural contract. Unsupported contracts are explained in the dialog.
    private func offerToRestoreConvertedSettings() {
        let key = "Pondside.scoreDefaultsChecked.v1"
        var checked = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        guard !checked.contains(score.url.path), let window else { return }
        let findings = ConvertedScoreCheck.findings(in: score.files.map { (file: $0.displayName, text: $0.text) })
        guard !findings.isEmpty || !StructuralEditing.isManaged(score.root.tree) else { return }
        checked.insert(score.url.path)
        UserDefaults.standard.set(Array(checked), forKey: key)

        presentRestoreDefaults()
    }

    /// A SuperCollider patch beside the score that doesn't follow Pondside's
    /// layout (PatchMigration): offered once per version of the file, or
    /// whenever the command asks. Pondside does what it can, then the
    /// chosen agent (Settings, ⌘,) finishes the marked lines unattended; without
    /// one, the dialog says how to finish them in the terminal.
    private func offerPatchMigration(asked: Bool = false) {
        // The defaults offer now applies to every imported score. Let that
        // sheet finish before presenting a second first-open migration.
        if window?.attachedSheet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.offerPatchMigration(asked: asked) }
            return
        }
        if let run = agentHandle {
            if asked { confirmStopAgent(run) }
            return
        }
        let scoreURL = score.url
        let configured = (try? ProjectConfig.find(from: scoreURL))?.handlers
        let preference = UserDefaults.standard.string(forKey: Self.agentKey)
        let model = Self.opencodeModel
        Task { [weak self] in
            let (found, available) = await Task.detached {
                (PatchMigration.candidate(score: scoreURL, configured: configured), AgentHarness.allCases.map { ($0, AgentRun.find($0)) })
            }.value
            guard let self, let window = self.window else { return }
            if window.attachedSheet != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.offerPatchMigration(asked: asked) }
                return
            }
            guard let c = found else {
                if asked { self.statusBar.flash("The SuperCollider patch is ready for Pondside") }
                return
            }
            let text = (try? String(contentsOf: c.source, encoding: .utf8)) ?? ""
            let key = "Pondside.patchMigrationDeclined"
            var declined = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
            let diagnosticVersion = text + c.findings.map { "\($0.file ?? ""):\($0.line ?? 0):\($0.message)" }.joined(separator: "\n")
            let version = diagnosticVersion.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }
            guard asked || declined[c.source.path] != version else { return }

            let syntax = c.findings.filter { $0.kind == .syntax }
            if let first = syntax.first {
                let alert = AgentDialog()
                alert.messageText = "Fix SuperCollider syntax first"
                alert.informativeText = syntax.prefix(6).map {
                    ($0.file ?? c.source.lastPathComponent) + ": " + $0.message
                }.joined(separator: "\n\n") + "\n\nFix the syntax, then check the patch again. Pondside's patch validation will still run after this is corrected."
                alert.addButton(withTitle: "Open Source")
                alert.addButton(withTitle: "Not Now")
                let file = first.file.map { URL(fileURLWithPath: $0, relativeTo: c.source.deletingLastPathComponent()).standardizedFileURL } ?? c.source
                let location = SourceDiagnosticLink.links(in: "\(file.path):\(first.line ?? 1): \(first.message)").first
                alert.beginSheetModal(for: window) { [weak self] response in
                    declined[c.source.path] = version
                    UserDefaults.standard.set(declined, forKey: key)
                    if response == .alertFirstButtonReturn, let location { self?.openDiagnosticSource(location) }
                }
                return
            }

            let auto = c.findings.filter(\.automatic), manual = c.findings.filter { !$0.automatic }
            let agentPicker = manual.isEmpty ? nil : RefactorAgentPicker(found: available, preference: preference, model: model)
            let canUseAgent = !manual.isEmpty && available.contains { $0.1 != nil }
            func list(_ fs: [PatchMigration.Finding]) -> String {
                fs.prefix(6).map { "• " + ($0.line.map { "line \($0): " } ?? "") + $0.message }.joined(separator: "\n")
                    + (fs.count > 6 ? "\n• … and \(fs.count - 6) more" : "")
            }
            let alert = AgentDialog()
            alert.messageText = "\(c.source.lastPathComponent) isn't fully a Pondside patch"
            var info = ""
            if !auto.isEmpty { info += "Pondside does this itself:\n" + list(auto) + "\n\n" }
            if !manual.isEmpty {
                info += "Needs an agent (each line gets a // pondside: comment):\n" + list(manual) + "\n\n"
                info += "Choose the agent for this refactor below, using its existing login and plan or credits. Pondside's editing tools preserve the patch contract. Choose No Agent to keep the marked work for later.\n\n"
            }
            info += c.source == c.target ? "The original is kept as \(c.target.deletingPathExtension().lastPathComponent).before-pondside.scd."
                : "The patch goes in \(c.target.lastPathComponent); \(c.source.lastPathComponent) stays as it is."
            alert.informativeText = info
            alert.accessoryView = agentPicker
            alert.addButton(withTitle: agentPicker?.selectedAgent.map { "Refactor with " + $0.harness.title } ?? "Refactor")
            if canUseAgent { alert.addButton(withTitle: "Refactor Only") }
            agentPicker?.onChange = { [weak alert] agent in
                alert?.buttons.first?.title = agent.map { "Refactor with " + $0.harness.title } ?? "Refactor"
                if canUseAgent { alert?.buttons[1].isEnabled = agent != nil }
            }
            if canUseAgent { alert.buttons[1].isEnabled = agentPicker?.selectedAgent != nil }
            alert.addButton(withTitle: "Not Now")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                let useAgent = agentPicker?.selectedAgent
                let withAgent = useAgent != nil && response == .alertFirstButtonReturn
                let refactor = response == .alertFirstButtonReturn || (canUseAgent && response == .alertSecondButtonReturn)
                guard refactor else {
                    declined[c.source.path] = version
                    UserDefaults.standard.set(declined, forKey: key)
                    return
                }
                let before = try? String(contentsOf: c.target, encoding: .utf8)
                let log = AgentLog.Run(kind: .refactor)
                log.log("start", "Refactor \(c.source.lastPathComponent) → \(c.target.lastPathComponent)"
                            + (withAgent ? " with \(useAgent?.harness.title ?? "the agent")" : ", Pondside's part only"),
                        detail: "score \(scoreURL.path)\nsource \(c.source.path)\ntarget \(c.target.path)\n\nautomatic:\n"
                            + auto.map { "line \($0.line.map(String.init) ?? "-"): \($0.message)" }.joined(separator: "\n")
                            + "\n\nfor the agent:\n" + manual.map { "line \($0.line.map(String.init) ?? "-"): \($0.message)" }.joined(separator: "\n"))
                do {
                    let (result, _, _) = try PatchMigration.write(score: scoreURL, source: c.source, target: c.target, sheet: self.score.cueSheet)
                    log.log("migrate", "Pondside wrote \(c.target.lastPathComponent): \(result.manual.count) lines marked for an agent")
                    self.score.renderMix()
                    self.scPane?.open(c.target)   // the patch now lives in patch/
                    if result.manual.isEmpty {
                        self.statusBar.flash("\(c.target.lastPathComponent) is a Pondside patch")
                    } else if withAgent, let a = useAgent {
                        self.runAgent(a, score: scoreURL, patch: c.target, before: before, log: log)
                    } else {
                        log.log("outcome", "\(result.manual.count) marked lines left; the agent command was copied")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.agentCommand, forType: .string)
                        self.statusBar.flash("\(c.target.lastPathComponent): \(result.manual.count) lines for an agent; \(Self.agentCommand) copied")
                    }
                } catch {
                    log.log("outcome", "Couldn't write \(c.target.lastPathComponent): \(error.localizedDescription)", level: .error)
                    self.statusBar.flash("Couldn't write \(c.target.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
    }

    static let agentKey = "Pondside.patchAgent"
    /// opencode's model (`provider/model`), chosen in Settings; absent: opencode's default.
    static let opencodeModelKey = "Pondside.opencodeModel"
    static var opencodeModel: String? { UserDefaults.standard.string(forKey: opencodeModelKey) }
    static let agentCommand = "/mcp__pondside__sc-patch-migration"

    private func runAgent(_ agent: AgentRun, score scoreURL: URL, patch: URL, before: String?, log: AgentLog.Run) {
        guard let pondside = Bundle.main.resourceURL?.appendingPathComponent("pondside").path,
              FileManager.default.isExecutableFile(atPath: pondside) else {
            log.log("refused", "The bundled pondside CLI is missing", level: .error)
            statusBar.flash("Pondside's command-line tool is missing from the app bundle")
            return
        }
        let handle = AgentRun.Handle()
        agentHandle = handle
        // n/total marked lines fixed (read from the patch), then what the
        // agent is doing (from its event stream).
        let total = PatchMigration.allMarks(patch: patch).count
        agentProgress = AgentProgress(label: "\(agent.harness.title) fixing \(patch.lastPathComponent)", total: total)
        showAgentProgress()
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.agentHandle === handle else { return }
                let left = PatchMigration.allMarks(patch: patch).count
                if let was = self.agentProgress?.fixed, max(0, total - left) != was {
                    log.log("progress", "\(max(0, total - left))/\(total) marked lines fixed")
                }
                self.agentProgress?.fixed = max(0, total - left)
                self.showAgentProgress()
            }
        }
        let started = Date()
        Task { [weak self] in
            let outcome: AgentRun.Outcome
            let prompt = AgentRun.migrationPrompt(score: scoreURL, patch: patch)
            log.log("prompt", "Migration prompt, \(prompt.count) characters, \(total) marked lines", detail: prompt, limit: AgentLog.promptLimit)
            do {
                outcome = try await agent.run(prompt: prompt, folder: scoreURL.deletingLastPathComponent(), pondside: pondside,
                                              handle: handle, log: log, role: .patch) { words in
                    Task { @MainActor in
                        guard let self, self.agentHandle === handle else { return }
                        self.agentProgress?.doing = words
                        self.showAgentProgress()
                    }
                }
            } catch {
                outcome = AgentRun.Outcome(summary: error.localizedDescription, failed: true, costUSD: nil)
            }
            poll.cancel()
            let left = PatchMigration.allMarks(patch: patch).count
            log.log("outcome", (outcome.failed ? "Failed: " : "") + (outcome.summary.split(separator: "\n").first.map(String.init) ?? "(no reply)")
                        + " · \(left) marked lines left" + String(format: " · %.0f s", log.elapsed)
                        + (outcome.costUSD.map { String(format: " · $%.3f", $0) } ?? ""),
                    level: outcome.failed ? .error : left > 0 ? .warning : .info, detail: outcome.summary)
            guard let self else { return }
            self.agentHandle = nil
            self.agentProgress = nil
            self.updateStatus()
            self.score.renderMix()
            defer { self.runNextQueuedRequest() }
            self.showAgentResult(agent, outcome, patch: patch, before: before, minutes: Date().timeIntervalSince(started) / 60)
        }
    }

    struct AgentProgress {
        var label: String
        var total: Int
        var fixed = 0
        var doing = "starting"
    }

    /// "Claude Code fixing score.scd: 3/7 · editing...", in the status bar;
    /// without a count for a request ("Claude Code: “taller” · editing...").
    private func showAgentProgress() {
        guard agentWorking, agentProgress != nil else { return }
        updateStatus()
    }

    private func showAgentResult(_ agent: AgentRun, _ outcome: AgentRun.Outcome, patch: URL, before: String?, minutes: Double) {
        let marks = PatchMigration.allMarks(patch: patch).count
        let alert = AgentDialog()
        alert.messageText = outcome.failed ? "\(agent.harness.title) didn't finish \(patch.lastPathComponent)"
            : marks == 0 ? "\(patch.lastPathComponent) is a Pondside patch" : "\(agent.harness.title) left \(marks) marked lines"
        var info = String(outcome.summary.prefix(1500))
        info += "\n\n" + String(format: "%.0f min", max(1, minutes.rounded()))
        if let cost = outcome.costUSD { info += String(format: " · $%.2f", cost) }
        if marks > 0 { info += " · the rest: \(Self.agentCommand) in the terminal (⌃4)" }
        info += ". The mix is rendering; ⌘⌥P plays it."
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Undo Refactor")
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            do {
                if let before { try Data(before.utf8).write(to: patch, options: .atomic) }
                else { try FileManager.default.removeItem(at: patch) }
                self.score.renderMix()
                self.statusBar.flash("\(patch.lastPathComponent) is back as it was")
            } catch {
                self.statusBar.flash("Couldn't restore \(patch.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    private func confirmStopAgent(_ handle: AgentRun.Handle) {
        guard let window else { return }
        let alert = AgentDialog()
        alert.messageText = "Stop the agent?"
        alert.informativeText = "It is still finishing the patch. What it has changed so far stays; Undo Refactor in the next dialog restores the patch."
        alert.addButton(withTitle: "Stop")
        alert.addButton(withTitle: "Keep Going")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { handle.stop() }
        }
    }

    // MARK: Requests

    /// The request line for the selection: a graphic's own lens, or the
    /// notation lens's other side (⇥ from the lens, ⇥ back).
    /// `coverImage`: File › Draw Cover Image… opens it on the cover's file
    /// with the request begun.
    private func showGeneralAgentRequest(coverImage: Bool = false) {
        guard let window, !requestRunning, agentHandle == nil else { return }
        let sheet = generalAgentSheet ?? GeneralAgentSheet()
        generalAgentSheet = sheet
        sheet.onSubmit = { [weak self] request, target, file in
            guard let self else { return }
            guard let agent = AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey), model: Self.opencodeModel) else {
                self.statusBar.flash("Choose an available agent in Settings (⌘,)")
                return
            }
            var fields: [String: JSONValue] = ["scope": "project", "score": .string(self.score.url.path),
                "files": .array(self.score.files.map { .string($0.url.path) })]
            if let file, let text = try? String(contentsOf: file, encoding: .utf8) {
                fields["requested_file"] = .string(file.path)
                fields["code"] = .string(text.components(separatedBy: "\n").prefix(400).enumerated().map { "\($0.offset + 1)| \($0.element)" }.joined(separator: "\n"))
            }
            switch target {
            case .score:
                self.runRequest(request, agent: agent, context: .object(fields), target: .project)
            case .patch:
                guard let patch = self.score.patchURL else { self.statusBar.flash("Open the SuperCollider pane to create the performance patch first"); return }
                fields["patch"] = .string(patch.path)
                fields["contract"] = .string(PatchContract.notice)
                self.runPatchRequest(request, agent: agent, patch: patch, context: .object(fields), general: true)
            case .both:
                // The score first (its engraving gives the patch new cue
                // times), then the patch, told what the score's agent did.
                guard let patch = self.score.patchURL else { self.statusBar.flash("Open the SuperCollider pane to create the performance patch first"); return }
                let scoreRequest = request + "\n\n(Make the LilyPond side of this request only. The patch's agent makes the SuperCollider side next; end your reply with what changed that the patch must follow: cue names, timing, collections.)"
                self.runRequest(scoreRequest, agent: agent, context: .object(fields), target: .project) { [weak self] scoreReply, scoreChanged in
                    guard let self else { return }
                    var patchFields = fields
                    patchFields["patch"] = .string(patch.path)
                    patchFields["contract"] = .string(PatchContract.notice)
                    patchFields["score_agent_reply"] = .string(scoreReply)
                    let patchRequest = request + "\n\n(The score's agent has already made the LilyPond side; its reply is score_agent_reply in the context. Make the SuperCollider side so the patch matches the score as it now is.)"
                    self.runPatchRequest(patchRequest, agent: agent, patch: patch, context: .object(patchFields), general: true, mergeUndo: scoreChanged)
                }
            }
        }
        if coverImage, frontMatterFile.map({ FrontMatter($0.text).sections.contains(.cover) }) != true {
            statusBar.flash("Turn on the cover page first: Score Setup (⌘⇧U) › Cover Page")
            return
        }
        sheet.present(on: window, root: score.url.deletingLastPathComponent(), scores: score.files.map(\.url),
            patches: SuperColliderPane.scdFiles(near: score.url), target: coverImage ? .score : window.firstResponder === scPane?.editor ? .patch : .score,
            file: coverImage ? frontMatterFile?.url : nil,
            request: coverImage ? "Draw a cover image on the cover page (front-matter.ily, %% ---- cover): " : "")
    }

    /// What a graphics request is about, taken on the main thread without
    /// diffing anything: the section, its point-and-click links with the
    /// engraved and current text of their files, and the score as it is.
    /// Where each link is in the current text (a diff of the whole file
    /// against its engraving) is worked out in the background by
    /// `resolve()` (DESIGN.md §0).
    private struct GraphicsContextCapture: @unchecked Sendable {
        struct Link: Equatable {
            var file: String
            var text: String
            var engraved: String
            var position: SourcePosition
        }
        var base: Link?
        var from: Link?
        var to: Link?
        var activeFile: String
        var activeText: String
        var caret: Int
        var files: [ScoreGraphic.File]
        var root: ScoreGraphic.File
        var cues: CueSheet?
        var section: GraphicSection
        var geometry: JSONValue
        var timing: TimingLog?
        var pages: [EngravedPage]
        var generation: Int

        /// Whether a request is anchored to the music (a link in the section).
        var anchored: Bool { section.link != nil || from != nil }

        func matches(_ other: Self) -> Bool {
            base == other.base && from == other.from && to == other.to && activeFile == other.activeFile
                && caret == other.caret && activeText == other.activeText && section == other.section
                && geometry == other.geometry && generation == other.generation && cues == other.cues
                && timing == other.timing && root.path == other.root.path && root.text == other.root.text
                && files.count == other.files.count
                && zip(files, other.files).allSatisfy { $0.path == $1.path && $0.text == $1.text }
        }

        func resolve() -> GraphicsRequestContext {
            func source(_ link: Link?) -> GraphicsRequestContext.Source? {
                guard let link else { return nil }
                let map = EngravingMap(engraved: link.engraved, current: link.text)
                guard let engravedOffset = map.engravedOffset(of: link.position) else { return nil }
                let text = SourceText(link.text)
                let position = text.position(of: text.index(utf16Offset: map.currentOffset(forEngraved: engravedOffset)))
                return .init(file: link.file, text: link.text, position: position)
            }
            let from = source(from)
            let to = source(to)
            let base = source(base) ?? from ?? {
                let text = SourceText(activeText)
                return .init(file: activeFile, text: activeText, position: text.position(of: activeText.utf8.index(
                    activeText.utf8.startIndex, offsetBy: min(caret, activeText.utf8.count))))
            }()
            return GraphicsRequestContext(source: base,
                files: files.map { (path: $0.path, text: $0.path == base.file ? base.text : $0.text) },
                root: root, cues: cues, section: section, geometry: geometry, timing: timing, pages: pages,
                from: from, to: to, generation: generation)
        }
    }

    private func captureGraphicsContext() -> GraphicsContextCapture? {
        guard let section = canvas.graphicSectionSelection else { return nil }
        func link(_ link: PointAndClickLocation?) -> GraphicsContextCapture.Link? {
            guard let link, let file = score.file(for: link.path), let engraved = file.engravedText else { return nil }
            return .init(file: file.url.path, text: file.text, engraved: engraved, position: link.position)
        }
        return GraphicsContextCapture(base: link(section.link), from: link(sectionAnchor(section.from)?.link),
            to: link(sectionAnchor(section.to)?.link), activeFile: activeFile.url.path, activeText: editor.text,
            caret: selectionUTF8().lowerBound, files: score.files.map { (path: $0.url.path, text: $0.text) },
            root: (path: score.root.url.path, text: score.root.text), cues: score.cueSheet,
            section: section, geometry: sectionSelection(section, timing: nil, staffName: nil, resolvingMusic: false),
            timing: score.timingLog, pages: canvas.pages.map(\.page), generation: score.completedRenderGeneration)
    }

    private func prepareGraphicsContext(_ snapshot: GraphicsContextCapture) -> Task<JSONValue, Never> {
        if let known = graphicsContextSnapshot, known.matches(snapshot), let task = graphicsContextTask, !task.isCancelled { return task }
        graphicsContextTask?.cancel()
        graphicsContextSnapshot = snapshot
        graphicsContextBuilds += 1
        let task = Task.detached(priority: .userInitiated) { snapshot.resolve().describe() }
        graphicsContextTask = task
        return task
    }

    private static func graphicsRequestDetail(_ context: JSONValue) -> String {
        context["graphic"] == nil && context["staff_drawings"] == nil
            ? "No drawing starts here. Ask for a new drawing, or for a notation change (barlines, spacing, clefs)."
                + "\nTry: a grainy swell over this bar · make the barlines wavy · wider spacing"
            : "The score's agent changes only the marked section."
                + "\nTry: taller · denser · thin out the bottom · a grainy swell over it"
    }

    private func showRequest(fromLens: Bool) {
        guard canvas.graphicSectionSelection != nil else {
            if hasNoteSelection { showNotesRequest() }
            else { statusBar.flash("Select notes, or ⌥drag across the staff to mark a graphics range") }
            return
        }
        closeLens()
        guard let anchor = lensAnchor(), let snapshot = captureGraphicsContext() else { return }
        let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
        requestPopover.placeholder = nil
        requestPopover.mode = .graphics
        configureLensModes(requestPopover)
        requestPopover.detail = "The score's agent edits the marked section."
            + "\nTry: taller · denser · a grainy swell · wavy barlines · wider spacing"
        requestPopover.onSubmit = { [weak self] request in
            guard let self else { return }
            guard let snapshot = self.captureGraphicsContext() else {
                self.statusBar.flash("Mark the section again before sending the request.")
                return
            }
            guard let agent = agent ?? AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey)) else {
                self.statusBar.flash("No agent: choose one in Settings (⌘,)")
                return
            }
            let task = self.prepareGraphicsContext(snapshot)
            self.statusBar.flash("Preparing request…")
            Task { @MainActor [weak self] in
                let context = await task.value
                guard let self, !task.isCancelled else { return }
                guard let current = self.captureGraphicsContext(), current.matches(snapshot) else {
                    self.statusBar.flash("The score or selection changed. Open the request again.")
                    return
                }
                let anchored = snapshot.anchored
                let target: AgentRun.RequestTarget = anchored && context["graphic"] != nil ? .existingGraphic : .emptySection
                self.runRequest(request, agent: agent, context: context, target: target)
            }
        }
        let turns = requestSession.map { $0.agent.harness == agent?.harness ? $0.turns : 0 } ?? 0
        let who = agent.map { $0.harness.title + (turns > 0 ? " (continuing, ␣ e n new)" : "") } ?? "the agent"
        requestPopover.present(title: "the marked section", agent: who, anchor: anchor.rect, in: anchor.view)
        // The editable field is visible before drawing dependencies or timing
        // are expanded. Reopening the same source/section reuses this task.
        let task = prepareGraphicsContext(snapshot)
        Task { @MainActor [weak self] in
            let context = await task.value
            guard let self, !task.isCancelled, self.requestPopover.isOpen, self.requestPopover.mode == .graphics,
                  let current = self.captureGraphicsContext(), current.matches(snapshot) else { return }
            self.requestPopover.updateDetail(Self.graphicsRequestDetail(context))
        }
    }

    /// Whether the selection is notes the score's agent can be asked about.
    private var hasNoteSelection: Bool {
        let t = targets()
        return !t.notes.isEmpty || t.events.contains { tree.string(tree.events[$0].range) != "s1*0" }
    }

    /// What a notes request is about, taken on the main thread; the context
    /// itself is built from it in the background.
    private struct NotesRequestSnapshot: @unchecked Sendable {
        var file: String
        var text: String
        var range: Range<Int>
        var ranges: [Range<Int>]
        var events: [String]
        var files: [(path: String, text: String)]
        var root: (path: String, text: String)
        var cues: CueSheet?
        var system: JSONValue?

        func matches(_ other: NotesRequestSnapshot) -> Bool {
            file == other.file && ranges == other.ranges && range == other.range && text == other.text
        }

        /// `score_context` at the selection's start, plus the selection itself:
        /// its two ends (bar and moment from the files) and its source.
        func describe() -> JSONValue {
            let source = SourceText(text)
            func position(_ o: Int) -> SourcePosition {
                source.position(of: text.utf8.index(text.utf8.startIndex, offsetBy: min(o, text.utf8.count)))
            }
            let start = position(range.lowerBound)
            let context = ScoreContext.describe(text: text, file: file, line: start.line, character: start.character,
                                                files: files, cues: cues, root: root, includeGraphic: false)
            guard case var .object(o) = context else { return context }
            func end(_ o: Int) -> JSONValue {
                let p = position(o)
                var out: [String: JSONValue] = ["file": .string(file), "line": .number(Double(p.line)),
                                                "character": .number(Double(p.character))]
                let here = p == start ? context
                    : ScoreContext.describe(text: text, file: file, line: p.line, character: p.character, includeGraphic: false)
                if let bar = here["bar"] { out["bar"] = bar }
                if let moment = here["moment"] { out["moment"] = moment }
                return .object(out)
            }
            // The last event's start, so `to` is on the last selected note.
            let last = range.isEmpty ? range.lowerBound : max(range.lowerBound, range.upperBound - 1)
            let tree = SyntaxTree(text)
            let lastStart = tree.eventIndex(at: last).map { tree.events[$0].range.lowerBound } ?? range.lowerBound
            let utf8 = Array(text.utf8)
            let selected = ranges.map { r in
                String(decoding: utf8[min(r.lowerBound, utf8.count)..<min(r.upperBound, utf8.count)], as: UTF8.self)
            }.joined(separator: "\n…\n")
            o["selection"] = [
                "kind": "notes",
                "ranges": .array(ranges.map { r in
                    ["from": end(r.lowerBound), "to": end(r.upperBound), "text": .string(tree.string(r))]
                }),
                "discontiguous": .bool(ranges.count > 1),
                "from": end(range.lowerBound),
                "to": end(lastStart),
                "events": .array(events.prefix(200).map(JSONValue.string)),
                "count": .number(Double(events.count)),
                "text": .string(selected.count > 4000 ? String(selected.prefix(4000)) + " …" : selected),
            ]
            o["hint"] = ranges.count > 1 ? "Only the explicit selection ranges are targets; notes in the gaps are unselected." : nil
            if let system { o["system"] = system }
            return .object(o)
        }
    }

    private func captureNotesRequest() -> NotesRequestSnapshot? {
        guard hasNoteSelection else { return nil }
        let t = targets()
        let text = editor.text
        let ranges = selectionRangesUTF8()
        var range = (ranges.first?.lowerBound ?? 0)..<(ranges.last?.upperBound ?? 0)
        // A caret on a note means that note.
        if range.isEmpty, let e = t.events.first { range = tree.events[e].range }
        let selectedRanges = (t.events.map { tree.events[$0].range } + t.notes.map { tree.notes[$0].spelledRange }).sorted { $0.lowerBound < $1.lowerBound }
        let events = selectedRanges.map { tree.string($0) }
        let path = activeFile.url.path
        return NotesRequestSnapshot(file: path, text: text, range: range, ranges: selectionRangesUTF8().count > 1 ? selectionRangesUTF8() : [range], events: events,
            files: score.files.map { (path: $0.url.path, text: $0.url.path == path ? text : $0.text) },
            root: (path: score.root.url.path, text: score.root.url.path == path ? text : score.root.text),
            cues: score.cueSheet, system: systemOfSelection(text: text))
    }

    /// The score's agent's request line for the selected notes: a notation
    /// change ("staccato", "up an octave", "slur these") made by LilyPond's
    /// rules, or a drawing over them.
    private func showNotesRequest() {
        closeLens()
        guard let anchor = lensAnchor(), let snapshot = captureNotesRequest() else { return }
        let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
        let count = snapshot.events.count
        let what = count == 1 ? "the selected note" : "the \(count) selected notes"
        requestPopover.placeholder = "Describe a change to these notes… e.g. staccato, up an octave, slur them"
        requestPopover.mode = .graphics
        configureLensModes(requestPopover)
        requestPopover.detail = "The score's agent changes only \(what)."
            + "\nTry: staccato · a slur over these · up an octave · accent the first of each beat"
        // Built in the background; the field takes the keyboard at once.
        let task = Task.detached(priority: .userInitiated) { snapshot.describe() }
        requestPopover.onSubmit = { [weak self] request in
            guard let self else { return }
            guard let current = self.captureNotesRequest(), current.matches(snapshot) else {
                self.statusBar.flash("The score or selection changed. Open the request again.")
                return
            }
            guard let agent = agent ?? AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey)) else {
                self.statusBar.flash("No agent: choose one in Settings (⌘,)")
                return
            }
            self.statusBar.flash("Preparing request…")
            Task { @MainActor [weak self] in
                let context = await task.value
                guard let self else { return }
                guard let now = self.captureNotesRequest(), now.matches(snapshot) else {
                    self.statusBar.flash("The score or selection changed. Open the request again.")
                    return
                }
                self.runRequest(request, agent: agent, context: context, target: .notes)
            }
        }
        let turns = requestSession.map { $0.agent.harness == agent?.harness ? $0.turns : 0 } ?? 0
        let who = agent.map { $0.harness.title + (turns > 0 ? " (continuing, ␣ e n new)" : "") } ?? "the agent"
        requestPopover.present(title: what, agent: who, anchor: anchor.rect, in: anchor.view)
    }

    /// The request line for the patch agent: a change to the SuperCollider
    /// patch at the selection's point in the score (its cue).
    private func showPatchRequest(fromLens: Bool) {
        guard let anchor = lensAnchor() else { return }
        guard let patch = score.patchURL else {
            statusBar.flash("This score has no Pondside patch: File › Make Patch Pondside-Ready… (␣ f m)")
            return
        }
        let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
        // The context (the cue at the point, its handler, timing) takes a
        // fifth of a second or more on a real score: the popover
        // opens at once with what the selection alone says, and the cue and
        // time fill in when the background build lands (DESIGN.md §0).
        guard let task = patchContextTask(cue: nil) else { return }
        let key = patchContextKey
        let selectedLabels = selectedCues().map(\.label)
        let name = patch.lastPathComponent
        func title(cue: String?) -> String {
            selectedLabels.count > 1 ? "\(selectedLabels.count) cues in \(name)" : cue.map { "cue \($0) in \(name)" } ?? name
        }
        let examples = "\nTry: more reverb here · a grain cloud on this chord, denser over 20 s · fade the delay out by cue 14"
        func detail(_ context: JSONValue) -> String {
            if selectedLabels.count > 1 {
                return "The patch agent changes the handlers for cues " + selectedLabels.joined(separator: ", ") + "."
            }
            let cue = context["cue"]?["name"]?.string
            let at = context["point"]?["seconds"]?.number.map { String(format: " at %.2f s", $0) } ?? ""
            let after = context["cue"]?["point_after_cue"]?.number.map { $0 > PatchContext.waitThreshold ? String(format: ", %.2f s after it", $0) : "" } ?? ""
            return "The patch agent changes \(name)" + (cue.map { " in cue \($0)'s handler" } ?? "") + at + after + "." + examples
        }
        requestPopover.mode = .patch
        configureLensModes(requestPopover)
        requestPopover.detail = selectedLabels.count > 1 ? detail(.null)
            : "The patch agent changes \(name) at this point (finding its cue and time…)." + examples
        requestPopover.placeholder = "Describe the electronics here… e.g. more reverb, a grain cloud on this chord"
        requestPopover.onSubmit = { [weak self] request in
            guard let self else { return }
            guard let agent = agent ?? AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey)) else {
                self.statusBar.flash("No agent: choose one in Settings (⌘,)")
                return
            }
            // The opening's context while the score and selection are as
            // they were; else a fresh one, still off the main thread.
            guard let sending = self.patchContextKey == key ? task : self.patchContextTask(cue: nil) else { return }
            self.statusBar.flash("Preparing request…")
            Task { @MainActor [weak self] in
                let context = await sending.value
                self?.runPatchRequest(request, agent: agent, patch: patch, context: context)
            }
        }
        let turns = patchSession.map { $0.agent.harness == agent?.harness ? $0.turns : 0 } ?? 0
        let who = agent.map { "patch agent (\($0.harness.title)" + (turns > 0 ? ", continuing, ␣ e N new" : "") + ")" } ?? "the patch agent"
        requestPopover.present(title: title(cue: selectedCueLabel), agent: who, anchor: anchor.rect, in: anchor.view)
        Task { @MainActor [weak self] in
            let context = await task.value
            guard let self, self.requestPopover.isOpen, self.requestPopover.mode == .patch, self.patchContextKey == key else { return }
            self.requestPopover.updateDetail(detail(context))
            self.requestPopover.updateTitle(title(cue: context["cue"]?["name"]?.string))
        }
    }

    /// What a patch context was built from: the files, the selection and
    /// the engraving it was read against.
    private struct PatchContextKey: Equatable {
        var file: String
        var text: String
        var ranges: [Range<Int>]
        var section: GraphicSection?
        var generation: Int
    }

    private var patchContextKey: PatchContextKey {
        PatchContextKey(file: activeFile.url.path, text: editor.text, ranges: selectionRangesUTF8(),
                        section: canvas.graphicSectionSelection, generation: score.completedRenderGeneration)
    }

    /// The selected cue's label when the selection is exactly a cue.
    private var selectedCueLabel: String? {
        let r = selectionUTF8()
        return tree.cue(at: r.lowerBound).flatMap { $0.command == r ? $0.label : nil }
    }

    /// The lenses the selection offers: the Notation Lens when it is in
    /// notes, the patch agent when there is a patch, the score's agent always.
    private var lensModes: (available: Set<LensMode>, unavailable: [LensMode: String]) {
        lensModeAvailability()
    }

    private func lensModeAvailability(notationTarget: Bool = false) -> (available: Set<LensMode>, unavailable: [LensMode: String]) {
        var available: Set<LensMode> = []
        var unavailable: [LensMode: String] = [:]
        if canvas.graphicSectionSelection != nil || hasNoteSelection { available.insert(.graphics) }
        else { unavailable[.graphics] = "Select notes, or ⌥drag across the staff to mark a graphics range" }
        if notationTarget || inputProvisional != nil || LensScoreBuilder.hasTarget(tree: tree, selection: selectionUTF8()) { available.insert(.notation) }
        else { unavailable[.notation] = "No notes here to show (a graphic, or a part the lens can't draw)" }
        if score.patchURL != nil { available.insert(.patch) }
        else { unavailable[.patch] = "This score has no Pondside patch yet: File › Make Patch Pondside-Ready… (␣ f m)" }
        return (available, unavailable)
    }

    private func configureLensModes(_ popover: AgentRequestPopover) {
        let modes = lensModes
        popover.available = modes.available
        popover.unavailable = modes.unavailable
        popover.onSwitch = { [weak self] m in self?.openLens(m) }
    }

    /// Opens the lens for `mode` at the selection (the bar, ⇥).
    private func openLens(_ mode: LensMode) {
        switch mode {
        case .notation: showLens(closesOnRender: false)
        case .graphics: showRequest(fromLens: true)
        case .patch: showPatchRequest(fromLens: true)
        }
    }

    /// `patch_context` at the selection (DESIGN.md §8): the cue there, its
    /// handler, what it touches, the collections, the patch doc. Read off
    /// the main thread from what is selected now (DESIGN.md §0); nil when
    /// the score has no Pondside patch.
    func patchContextTask(cue: String?) -> Task<JSONValue, Never>? {
        guard let patch = score.patchURL else { return nil }
        let context = rpcContextTask()
        let log = score.timingLog
        let sheet = score.cueSheet
        let scoreURL = score.url
        let selectedCue = selectedCueLabel
        let selected = cue == nil ? selectedCues().map(\.label) : []
        let selection = selected.count > 1 ? rpcSelection : nil
        var texts: [String: String] = [:]
        for file in score.files where texts[file.url.path] == nil {
            texts[file.url.path] = file === activeFile ? editor.text : file.text
        }
        return Task.detached(priority: .userInitiated) {
            let here = await context.value
            // The clicked part of a large drawing has its own time; else when the
            // engraving plays what is written there (the source-counted moment
            // and bar drift from LilyPond's, and point at the wrong cue).
            let sounding: TimingLog.Row? = {
                guard let log, let path = here["file"]?.string, let line = here["line"]?.int,
                      let text = texts[path] else { return nil }
                return ScoreContext.sounding(in: log, text: text, file: path, line: line, character: here["character"]?.int ?? 0)
            }()
            let at = here["selection"]?["at"]
            let moment = at?["moment"]?.string.flatMap(Rational.init(parsing:)) ?? sounding?.moment
                ?? here["moment"]?.string.flatMap(Rational.init(parsing:))
            let bar = at?["bar"]?.int ?? sounding?.bar ?? here["bar"]?.int
            let seconds = moment.flatMap { m in log.map { TempoMap($0).seconds(at: m) } }
            // A selected cue is the point exactly: its own handler, not the one before.
            let point = PatchContext.Point(bar: bar, moment: moment, cue: cue ?? selectedCue, seconds: seconds)
            let collections = log.map(PatchContext.collections(in:)) ?? []
            let lexicon = SCLexicon.load(project: scoreURL.deletingLastPathComponent())
            var result = PatchContext.describe(score: scoreURL, patch: patch, sheet: sheet, at: point,
                                               collections: collections, scoreContext: here, lexicon: lexicon)
            if let selection, case var .object(object) = result {
                object["selected_cues"] = .array(selected.map { label in
                    PatchContext.describe(score: scoreURL, patch: patch, sheet: sheet, at: PatchContext.Point(cue: label),
                                          collections: collections, scoreContext: here, lexicon: lexicon)
                })
                object["selection"] = selection
                object["selection_instruction"] = "The request targets every cue in selected_cues. Intervening cues are unselected."
                result = .object(object)
            }
            return result
        }
    }

    /// The patch's files: what a patch request may change and ⌘Z restores.
    nonisolated private static func patchFiles(_ patch: URL, also extra: URL? = nil) -> [URL: String] {
        var out: [URL: String] = [:]
        for url in [patch] + PatchMigration.dependencies(of: patch) + [PatchDoc.url(patch: patch)] + (extra.map { [$0] } ?? []) {
            if let t = try? String(contentsOf: url, encoding: .utf8) { out[url.standardizedFileURL] = t }
        }
        return out
    }

    /// The patch agent carries out a request in the background; the mix
    /// re-renders when it is done, and ⌘Z puts the patch back.
    /// `mergeUndo`: this request follows the score's agent in an Ask Agent
    /// “Both” request, so one ⌘Z restores the score and the patch together.
    private func runPatchRequest(_ request: String, agent: AgentRun, patch: URL, context: JSONValue, general: Bool = false, mergeUndo: Bool = false) {
        var agent = agent
        agent.model = agent.harness == .opencode ? Self.opencodeModel : nil
        let log = AgentLog.Run(kind: .patch)
        log.log("request", "“\(request)” · patch agent (\(agent.harness.title)\(agent.model.map { ", \($0)" } ?? "")) · \(patch.lastPathComponent)",
                detail: "score \(score.url.path)\npatch \(patch.path)\nagent \(agent.executable)")
        guard agentHandle == nil, !requestRunning else {
            // One request at a time per score (the two agents never edit at
            // once): this one waits its turn, with the context it was asked in.
            log.log("queued", "Another agent is still working: waiting its turn", level: .info)
            queueAgentRequest(request) { [weak self] in
                self?.runPatchRequest(request, agent: agent, patch: patch, context: context, general: general, mergeUndo: mergeUndo)
            }
            return
        }
        guard let pondside = Bundle.main.resourceURL?.appendingPathComponent("pondside").path,
              FileManager.default.isExecutableFile(atPath: pondside) else {
            log.log("refused", "The bundled pondside CLI is missing", level: .error)
            statusBar.flash("Pondside's command-line tool is missing from the app bundle")
            return
        }
        if let s = patchSession, s.agent.harness != agent.harness || s.agent.executable != agent.executable || s.agent.model != agent.model {
            s.reset()
            patchSession = nil
        }
        lastPatchRequest = (agent, patch, context, general)
        let session = patchSession ?? AgentSession(agent: agent, folder: score.url.deletingLastPathComponent(), pondside: pondside, role: .patch)
        patchSession = session
        patchIdle?.cancel()
        let requested = context["requested_file"]?.string.map { URL(fileURLWithPath: $0) }
        let scoreBefore = Dictionary(score.files.map { ($0.url.standardizedFileURL, $0.text) }, uniquingKeysWith: { a, _ in a })
        requestRunning = true
        canvas.beginWork(label: "Patch agent working…")
        let short = request.count > 28 ? String(request.prefix(27)) + "…" : request
        agentProgress = AgentProgress(label: "Patch: “\(short)”", total: 0)
        showAgentProgress()
        let contextText = context.jsonString(pretty: true)
        let prompt = AgentRun.patchPrompt(request: request, context: contextText, score: score.url, patch: patch,
                                          followUp: session.turns > 0, general: general)
        log.log("context", "Cue \(context["cue"]?["name"]?.string ?? "none") · \(context["cue"]?["touches"]?.array?.count ?? 0) items it touches",
                detail: contextText)
        log.log("prompt", "\(session.turns > 0 ? "Follow-up" : "First") request, \(prompt.count) characters", detail: prompt, limit: AgentLog.promptLimit)
        Task { [weak self] in
            // What ⌘Z restores, read off the main thread before the agent starts.
            let snapshot = await Task.detached(priority: .userInitiated) { Self.patchFiles(patch, also: requested) }.value
            let outcome = await session.send(prompt, log: log) { words in
                Task { @MainActor in
                    guard let self, self.patchSession === session, self.requestRunning else { return }
                    self.agentProgress?.doing = words
                    self.showAgentProgress()
                }
            }
            // The files as the agent left them, read off the main thread.
            let (now, strays) = await Task.detached(priority: .userInitiated) {
                (Self.patchFiles(patch, also: requested),
                 scoreBefore.filter { url, text in (try? String(contentsOf: url, encoding: .utf8)) != text }.keys)
            }.value
            guard let self else { return }
            self.requestRunning = false
            self.agentProgress = nil
            self.patchIdle = Task { [weak session] in
                try? await Task.sleep(for: .seconds(30 * 60))
                if !Task.isCancelled { session?.close() }
            }
            let changed = Set(now.keys.filter { now[$0] != snapshot[$0] && snapshot[$0] != nil })
            // The score is the other agent's: say so if this one touched it.
            if !strays.isEmpty {
                log.log("files", "The patch agent changed score files too: " + strays.map(\.lastPathComponent).sorted().joined(separator: ", "), level: .warning)
            }
            if !changed.isEmpty {
                let before = snapshot.filter { changed.contains($0.key) }
                let after = now.filter { changed.contains($0.key) }
                if mergeUndo, let earlier = self.agentUndo {
                    self.agentUndo = earlier.merging(before) { first, _ in first }
                    self.agentAfter = self.agentAfter.merging(after) { _, latest in latest }
                } else {
                    self.agentUndo = before
                    self.agentAfter = after
                }
                self.registerAgentUndo(on: self.activeFile.undoManager)
            }
            let line = outcome.summary.split(separator: "\n").first.map(String.init) ?? ""
            let cost = outcome.costUSD.map { String(format: "   $%.2f", $0) } ?? ""
            log.log("files", changed.isEmpty ? "No patch file changed" : "Changed " + changed.map(\.lastPathComponent).sorted().joined(separator: ", "),
                    level: changed.isEmpty && !outcome.failed ? .warning : .info)
            log.log("outcome", (outcome.failed ? "Failed: " : "") + (line.isEmpty ? "(no reply)" : line)
                        + String(format: " · %.1f s", log.elapsed) + (outcome.costUSD.map { String(format: " · $%.3f", $0) } ?? ""),
                    level: outcome.failed ? .error : .info, detail: outcome.summary)
            self.canvas.endWork()
            self.updateStatus()
            // Agents don't render the mix (patch_check runs the code in sclang only): render it now.
            if !changed.isEmpty { self.score.renderMix() }
            if outcome.providerProblem {
                self.showProviderProblem(agent, outcome.summary, changed: !changed.isEmpty)
                self.dropQueuedRequests(because: "the agent's provider had a problem")
                return
            }
            self.statusBar.flash(outcome.failed
                ? "The patch agent didn't finish: \(line.isEmpty ? "no reply" : line)" + (changed.isEmpty ? "" : "   ⌘Z undo") + "   ⌘⌥A log"
                : line + cost + (changed.isEmpty ? "" : "   ⌘Z undo   ⌘⌥P play the mix"))
            self.runNextQueuedRequest()
        }
    }

    /// A request from the chip beside lines selected in the SuperCollider
    /// pane: the patch agent changes those lines (and others only as the
    /// request needs), with the code around them as context.
    private func runSelectionPatchRequest(_ request: String, file: URL, range: NSRange, text: String) {
        guard let patch = score.patchURL else {
            statusBar.flash("This score has no Pondside patch: File › Make Patch Pondside-Ready… (␣ f m)")
            return
        }
        guard let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
                ?? AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey), model: Self.opencodeModel) else {
            statusBar.flash("No agent: choose one in Settings (⌘,)")
            return
        }
        let lines = SCCodeView.lines(of: range, in: text)
        let all = text.components(separatedBy: "\n")
        func numbered(_ r: ClosedRange<Int>) -> String {
            let r = max(1, r.lowerBound)...min(all.count, max(1, r.upperBound))
            return r.map { "\($0)| \(all[$0 - 1])" }.joined(separator: "\n")
        }
        let fields: [String: JSONValue] = [
            "scope": "selection",
            "score": .string(score.url.path),
            "patch": .string(patch.path),
            "requested_file": .string(file.path),
            "lines": .string("\(lines.lowerBound)-\(lines.upperBound)"),
            "selected_code": .string(numbered(lines)),
            "around": .string(numbered((lines.lowerBound - 20)...(lines.upperBound + 20))),
            "contract": .string(PatchContract.notice),
        ]
        runPatchRequest(request, agent: agent, patch: patch, context: .object(fields), general: true)
    }

    private func runSourceSelectionRequest(_ request: String, file: URL, ranges: [NSRange], text: String) {
        let diagnostics = (try? JSONValue.from(score.files.first { $0.url == file }?.diagnostics ?? [])) ?? .array([])
        guard let context = SourceSelectionContext.make(score: score.url, file: file, text: text, ranges: ranges,
                                                        diagnostics: diagnostics) else { return }
        score.flushPendingSaves()
        // Contract auditing may refuse a save. Never let the agent address
        // unsaved editor offsets against a different file on disk.
        guard score.files.allSatisfy({ (try? String(contentsOf: $0.url, encoding: .utf8)) == $0.text }),
              (try? String(contentsOf: file, encoding: .utf8)) == text else {
            statusBar.flash("Save the source changes before asking the agent; see the source diagnostics")
            return
        }
        guard let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
                ?? AgentRun.choose(preference: UserDefaults.standard.string(forKey: Self.agentKey), model: Self.opencodeModel) else {
            statusBar.flash("No agent: choose one in Settings (⌘,)")
            return
        }
        runRequest(request, agent: agent, context: context, target: .sourceSelection)
    }

    /// ␣ e N: the patch agent's next request starts a new conversation (the
    /// patch doc keeps what it knew).
    private func newPatchConversation() {
        AgentLog.Run(kind: .patch).log("reset", "New conversation: the next patch request starts a new session")
        patchSession?.reset()
        patchSession = nil
        statusBar.flash("The patch agent's next request starts a new conversation; its notes are in the patch doc")
    }

    /// The installed agent for `preference`, found once in the background
    /// (it asks the login shell for its PATH) and remembered.
    private static var agentCache: [String: AgentRun?] = [:]
    static func agent(_ preference: String?) -> AgentRun? {
        let key = preference ?? "auto"
        if let known = agentCache[key] { return known }
        Task.detached {
            let found = AgentRun.choose(preference: preference)
            await MainActor.run { agentCache[key] = .some(found) }
        }
        return nil
    }

    /// The agent carries out a request about the selection in the
    /// background; the status bar shows what it is doing, and ␣ e z undoes
    /// its change.
    /// `then`: runs with the agent's reply, and whether it changed files,
    /// once it finished without a failure and the score shows its change
    /// (Ask Agent's “Both”).
    private func runRequest(_ request: String, agent: AgentRun, context: JSONValue,
                            target: AgentRun.RequestTarget, then follow: ((String, Bool) -> Void)? = nil) {
        var agent = agent
        agent.model = agent.harness == .opencode ? Self.opencodeModel : nil
        let log = AgentLog.Run(kind: .graphics)
        log.log("request", "“\(request)” · \(agent.harness.title)\(agent.model.map { " (\($0))" } ?? "") · \(score.url.lastPathComponent)",
                detail: "score \(score.url.path)\nagent \(agent.executable)\ntarget \(target.rawValue)")
        guard agentHandle == nil, !requestRunning else {
            log.log("queued", "Another agent is still working: waiting its turn", level: .info)
            queueAgentRequest(request) { [weak self] in
                self?.runRequest(request, agent: agent, context: context, target: target, then: follow)
            }
            return
        }
        guard let pondside = Bundle.main.resourceURL?.appendingPathComponent("pondside").path,
              FileManager.default.isExecutableFile(atPath: pondside) else {
            log.log("refused", "The bundled pondside CLI is missing (\(Bundle.main.resourceURL?.path ?? "?"))", level: .error)
            statusBar.flash("Pondside's command-line tool is missing from the app bundle")
            return
        }
        // One conversation per window, kept between requests (the agent
        // compacts it when it grows long); a new one when the agent or
        // opencode's model changed in Settings, or on ␣ e n.
        if let s = requestSession, s.agent.harness != agent.harness || s.agent.executable != agent.executable
            || s.agent.model != agent.model {
            s.reset()
            requestSession = nil
        }
        lastGraphicsRequest = (agent, context, target)
        let session = requestSession ?? AgentSession(agent: agent, folder: score.url.deletingLastPathComponent(), pondside: pondside)
        requestSession = session
        requestIdle?.cancel()
        let snapshot = Dictionary(score.files.map { ($0.url, $0.text) }, uniquingKeysWith: { a, _ in a })
        if target != .sourceSelection, let section = canvas.graphicSectionSelection {
            let diagnostics = Set(score.files.flatMap { file in
                file.diagnostics.map { Self.agentDiagnosticKey($0, file: file) }
            })
            let pages = canvas.pages.map(\.page)
            agentBaseline = AgentBaseline(pages: pages, section: section, diagnostics: diagnostics,
                                          previousPages: pages, engravedTexts: score.files.map(\.engravedText))
        } else {
            agentBaseline = nil
        }
        finishAgentRender()
        requestRunning = true
        canvas.beginWork(label: "\(agent.harness.title) working…")
        let short = request.count > 28 ? String(request.prefix(27)) + "…" : request
        agentProgress = AgentProgress(label: "\(agent.harness.title): “\(short)”", total: 0)
        showAgentProgress()
        let contextText = context.jsonString(pretty: true)
        let prompt = AgentRun.graphicsPrompt(request: request, context: contextText, score: score.url,
                                             followUp: session.turns > 0, target: target)
        let graphic = context["graphic"]
        let selection = context["selection"]
        if let selection {
            log.log("selection", target == .notes ? "Selected notes" : "Marked graphics section", detail: selection.jsonString(pretty: true))
        }
        let contextNote = target == .notes
            ? "Notes selected: " + (selection?["count"]?.number.map { "\(Int($0)) events" } ?? "the selection")
              + (selection?["from"]?["bar"]?.int.map { " from bar \($0)" } ?? "")
            : graphic == nil
            ? "Section marked; no drawing at its start: the agent gets the range and staff"
            : "Section: " + (graphic?["command"]?.string ?? graphic?["entry"]?.string ?? "a graphic")
              + (graphic?["drawing"] == nil ? "" : " with its drawing code")
              + (selection?["x"]?.array.map { x in
                  " · selection x " + x.compactMap(\.number).map { String(format: "%.2f", $0) }.joined(separator: "–") }
                 ?? "")
        log.log("context", contextNote, level: .info, detail: contextText, limit: AgentLog.promptLimit)
        log.log("prompt", "\(session.turns > 0 ? "Follow-up" : "First") request, \(prompt.count) characters"
                    + (session.turns > 0 ? " (turn \(session.turns + 1))" : ""), detail: prompt, limit: AgentLog.promptLimit)
        Task { [weak self] in
            let outcome = await session.send(prompt, log: log) { words in
                Task { @MainActor in
                    guard let self, self.requestSession === session, self.requestRunning else { return }
                    self.agentProgress?.doing = words
                    self.showAgentProgress()
                }
            }
            guard let scoreFiles = self.map({ Set($0.score.files.map { $0.url.standardizedFileURL }) }) else { return }
            // What the agent changed, read off the main thread.
            let disk = await Task.detached(priority: .userInitiated) { () -> (changed: Set<URL>, after: [URL: String], written: Date?) in
                var changed = Set<URL>()
                var after: [URL: String] = [:]
                for (url, text) in snapshot {
                    let now = try? String(contentsOf: url, encoding: .utf8)
                    guard now != text else { continue }
                    changed.insert(url)
                    if let now { after[url] = now }
                }
                let written = changed.filter { scoreFiles.contains($0.standardizedFileURL) }
                    .compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }.max()
                return (changed, after, written)
            }.value
            guard let self else { return }
            self.requestRunning = false
            self.agentProgress = nil
            // An idle conversation's process ends after a while; the next request resumes it.
            self.requestIdle = Task { [weak session] in
                try? await Task.sleep(for: .seconds(30 * 60))
                if !Task.isCancelled { session?.close() }
            }
            let changedFiles = disk.changed
            let changed = !changedFiles.isEmpty
            if changed {
                self.agentUndo = snapshot
                self.agentAfter = disk.after
                self.agentChanged = changedFiles.subtracting(self.agentWritesInFlight)
                self.registerAgentUndo(on: self.activeFile.undoManager)
            }
            self.agentWritesInFlight.removeAll()
            let line = outcome.summary.split(separator: "\n").first.map(String.init) ?? ""
            let cost = outcome.costUSD.map { String(format: "   $%.2f", $0) } ?? ""
            log.log("files", changed ? "Changed " + changedFiles.map(\.lastPathComponent).sorted().joined(separator: ", ") : "No file changed",
                    level: changed || outcome.failed ? .info : .warning)
            log.log("outcome", (outcome.failed ? "Failed: " : "") + (line.isEmpty ? "(no reply)" : line)
                        + String(format: " · %.1f s", log.elapsed) + (outcome.costUSD.map { String(format: " · $%.3f", $0) } ?? ""),
                    level: outcome.failed ? .error : .info, detail: outcome.summary)
            // The reply shows once the score shows the change.
            let report: () -> Void = { [weak self] in
                guard let self else { return }
                self.agentBaseline = nil
                if outcome.providerProblem {
                    self.showProviderProblem(agent, outcome.summary, changed: changed)
                    self.dropQueuedRequests(because: "the agent's provider had a problem")
                    return
                }
                defer { if follow == nil || outcome.failed { self.runNextQueuedRequest() } }
                if let follow, !outcome.failed { follow(outcome.summary, changed) }
                // A run that edited the score and then failed (a dropped
                // connection on its last reply) still changed the music.
                self.statusBar.flash(outcome.failed
                    ? "\(agent.harness.title) didn't finish: \(line.isEmpty ? "no reply" : line)" + (changed ? "   it changed files: ⌘Z undo" : "") + "   ⌘⌥A log"
                    : line + cost + (changed ? "   ⌘Z undo" : ""))
            }
            if let written = disk.written {
                log.log("render", "Waiting for the app to engrave the change")
                self.awaitAgentRender(written: written, log: log, then: report)
            } else {
                self.canvas.endWork()
                self.updateStatus()
                report()
            }
        }
    }

    private func awaitAgentRender(written: Date, log: AgentLog.Run, then done: @escaping () -> Void) {
        agentRender = (written, { [weak self] in
            if let self { log.log("render", String(format: "Engraved · %.1f s", log.elapsed), detail: "\(self.score.status)") }
            done()
        })
        updateStatus()
        // The watcher polls; don't wait for its next tick.
        score.revalidate()
        agentRenderTimeout?.cancel()
        agentRenderTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, let wait = self.agentRender else { return }
            // Nothing picked the change up: engrave it now.
            if (self.score.compileStarted ?? .distantPast) < wait.written, self.score.status != .compiling {
                self.score.engrave()
            }
            try? await Task.sleep(for: .seconds(115))
            guard !Task.isCancelled else { return }
            log.log("render", "No engraving of the change within 2 minutes", level: .warning)
            self.finishAgentRender()
        }
        checkAgentRender()
    }

    /// Ends the wait once the pages on screen come from the agent's files.
    private func checkAgentRender() {
        guard let wait = agentRender, let started = score.compileStarted,
              started >= wait.written, score.status != .compiling else { return }
        finishAgentRender()
    }

    private func finishAgentRender() {
        guard let wait = agentRender else { return }
        agentRender = nil
        agentRenderTimeout?.cancel()
        agentRenderTimeout = nil
        canvas.endWork()
        updateStatus()
        wait.done()
    }

    /// ␣ e n: the next request starts a new conversation.
    private func newAgentConversation() {
        AgentLog.Run(kind: .graphics).log("reset", "New conversation: the next request starts a new session")
        requestSession?.reset()
        requestSession = nil
        statusBar.flash("The next request starts a new conversation")
    }

    /// One undo step for the agent's whole request, on the active file's
    /// stack, so ⌘Z works like any other edit even when the agent changed
    /// another file. Switching files moves it along.
    private func registerAgentUndo(on manager: UndoManager) {
        guard agentUndo != nil else { return }
        if let old = agentUndoCookie { agentUndoManager?.removeAllActions(withTarget: old) }
        let cookie = AgentUndoCookie(self)
        agentUndoCookie = cookie
        agentUndoManager = manager
        manager.registerUndo(withTarget: cookie) { cookie in
            MainActor.assumeIsolated { cookie.controller?.undoAgentChange(fromUndoManager: true) }
        }
        manager.setActionName("Agent Change")
    }

    private func moveAgentUndo(to manager: UndoManager) {
        guard agentUndo != nil, agentUndoManager !== manager else { return }
        registerAgentUndo(on: manager)
    }

    /// Puts back the files the agent's last request changed. Files changed
    /// since (by the user or another program) are left alone.
    /// The project check before restoring (two graph reads and the contract
    /// audit, a few hundred ms) runs off the main thread; the restore then
    /// happens only if neither buffers nor disk changed meanwhile.
    private func undoAgentChange(fromUndoManager: Bool = false) {
        guard !agentUndoRunning else { return }
        guard let snapshot = agentUndo else { statusBar.flash("No agent change to undo"); return }
        let after = agentAfter
        var kept = 0
        var replacements: [URL: String] = [:]
        var revisions: [URL: ContentHash] = [:]
        var buffers: [URL: String] = [:]
        for (url, text) in snapshot where after[url] != nil {
            let current = try? String(contentsOf: url, encoding: .utf8)
            guard current != text else { continue }
            if let current, let expected = after[url], current != expected {
                kept += 1
                continue
            }
            if let buffer = score.file(for: url.path), buffer.text != current {
                kept += 1
                continue
            }
            guard let current else { kept += 1; continue }
            replacements[url] = text
            revisions[url] = ContentHash(current)
            buffers[url] = current
        }
        let removing = snapshot[score.root.url].map { !StructuralEditing.isManaged(SyntaxTree($0)) } ?? false
        let root = score.root.url
        let pending = replacements
        agentUndoRunning = true
        Task { [weak self] in
            let problem = await Task.detached(priority: .userInitiated) { () -> String? in
                do { try ScoreContract.validateEdits(pending, root: root, allowingContractRemoval: removing); return nil }
                catch { return String(describing: error) }
            }.value
            guard let self else { return }
            self.agentUndoRunning = false
            do {
                if let problem { throw StructuralEditing.Failure(problem) }
                guard self.agentUndo == snapshot,
                      buffers.allSatisfy({ url, text in self.score.file(for: url.path).map { $0.text == text } ?? true }) else {
                    throw StructuralEditing.Failure("The score changed while undoing the agent's change. Try again.")
                }
                // Checks the disk revisions itself.
                try ProjectSourceTransaction.replace(expected: revisions, replacements: replacements)
            } catch {
                self.structuralError(error)
                return
            }
            self.finishAgentUndo(restored: replacements, kept: kept, fromUndoManager: fromUndoManager)
        }
    }

    private func finishAgentUndo(restored replacements: [URL: String], kept: Int, fromUndoManager: Bool) {
        let restored = replacements.count
        let restoredURLs = Set(replacements.keys)
        // The reloads these writes cause are part of this undo, not new edits.
        agentChanged = restoredURLs
        if !fromUndoManager, let cookie = agentUndoCookie {
            agentUndoManager?.removeAllActions(withTarget: cookie)
        }
        agentUndoCookie = nil
        agentUndoManager = nil
        agentUndo = nil
        agentAfter = [:]
        AgentLog.Run(kind: .graphics, id: "user").log("undo",
            "Undid the agent's last change: \(restored) file\(restored == 1 ? "" : "s") restored"
            + (kept > 0 ? ", \(kept) changed since and kept" : ""))
        statusBar.flash(restored == 0
            ? (kept > 0 ? "The agent's files changed since; left as they are" : "Nothing to undo")
            : "Undid the agent's change (\(restored) file\(restored == 1 ? "" : "s")"
              + (kept > 0 ? "; \(kept) changed since, kept" : "") + ")")
    }

    /// The Lexicon pane's "Insert over Selection": the graphic from the
    /// first selected event to the last, its include wired into the root.
    private func insertGraphic(_ entry: LexiconEntry) { insertGraphic(id: entry.id) }

    private func insertGraphic(id: String, params: String = "()", ghost: ScoreCanvasView.SpanGhost? = nil) {
        let events = targets().events
        guard let first = events.min(), let last = events.max(), last > first else {
            statusBar.flash("Select the notes or skips the graphic should span (at least two)")
            NSSound.beep()
            return
        }
        let text = editor.text
        // The ghost: drawn at once from the notes' glyphs, before the edit.
        let ghostFrom = engravedPositions(tree.events[first].range), ghostTo = engravedPositions(tree.events[last].range)
        let ghostPath = activeFile.url.path
        let start = ScoreContext.lineAndCharacter(of: tree.events[first].range.lowerBound, in: text)
        let stop = ScoreContext.lineAndCharacter(of: tree.events[last].range.lowerBound, in: text)
        do {
            let new = try GraphicEdit.insert(into: text, id: id, params: params, start: start, stop: stop)
            applyText(EngravingSettingsDocument.span(from: Array(text.utf8), to: Array(new.utf8)), to: activeFile,
                      name: "Insert \(id)")
            if let ghost { canvas.provisionalSpan(from: ghostFrom, to: ghostTo, path: ghostPath, kind: ghost) }
            let lex = Lexicon.load(Lexicon.standardScopes(project: score.url.deletingLastPathComponent()))
            let used = Set(score.files.flatMap { LexiconUse.find(in: $0.text).map(\.id) })
            try Data(lex.includeFile(for: used).utf8).write(to: score.url.deletingLastPathComponent().appendingPathComponent("lexicon.ily"), options: .atomic)
            let root = score.root.text
            if !root.contains("\\include \"lexicon.ily\"") {
                let withInclude = GraphicEdit.withLexiconInclude(root)
                applyText(EngravingSettingsDocument.span(from: Array(root.utf8), to: Array(withInclude.utf8)), to: score.root,
                          name: "Include the Lexicon")
            }
            statusBar.flash("Inserted \(id); its params are in the source")
        } catch {
            statusBar.flash("\(error)")
            NSSound.beep()
        }
    }

    // MARK: Add… pickers

    /// A picker of presets that also takes what was typed, when `custom`
    /// can make a value of it ("7/8", "4 = 96", any words).
    private func showEntryPicker(placeholder: String, presets: [(title: String, value: String, detail: String?)],
                                 text: String = "",
                                 custom: @escaping (String) -> String?, choose: @escaping (String) -> Void) {
        guard let window else { return }
        let values = Box<[String]>([])
        let panel = PalettePanel(placeholder: placeholder, provider: { query in
            var rows: [PaletteRow] = []
            var chosen: [String] = []
            let typed = query.trimmingCharacters(in: .whitespaces)
            if !typed.isEmpty, let value = custom(typed), !presets.contains(where: { $0.value == value }) {
                rows.append(PaletteRow(title: "Use “\(typed)”", detail: value, matched: []))
                chosen.append(value)
            }
            let scored = presets.enumerated().compactMap { i, p -> (index: Int, score: Int, positions: [Int])? in
                if typed.isEmpty { return (i, 0, []) }
                return FuzzyMatch.match(typed, in: p.title).map { (i, $0.score, $0.positions) }
            }.sorted { $0.score > $1.score || ($0.score == $1.score && $0.index < $1.index) }
            for (i, _, positions) in scored {
                rows.append(PaletteRow(title: presets[i].title, detail: presets[i].detail, matched: positions))
                chosen.append(presets[i].value)
            }
            values.value = chosen
            return rows
        }, onChoose: { i in
            guard values.value.indices.contains(i) else { return }
            choose(values.value[i])
        })
        panel.present(over: window, text: text)
    }

    /// A picker's first row when `keyword` stands before the selection:
    /// choosing it (an empty value) deletes that command. A clef links to
    /// nothing LilyPond prints, so this is how one is deleted.
    private func removalPreset(_ keyword: String, events: [Int], title: String, detail: String) -> [(String, String, String?)] {
        guard let first = events.min(), ScoreEditor(tree).commandStanding(keyword, before: first) != nil else { return [] }
        return [(title, "", detail)]
    }

    private func removeCommand(_ keyword: String, events: [Int]) {
        guard let first = events.min(), let edit = ScoreEditor(tree).removeCommand(keyword, before: first) else {
            NSSound.beep()
            return
        }
        // It takes no time: it never shrinks an unmetered bar.
        apply(edit, collection: true)
    }

    private func applyCommand(_ command: String, events: [Int], name: String) {
        guard let first = events.min(), let edit = ScoreEditor(tree).insertCommand(command, before: first, name: name) else {
            NSSound.beep()
            return
        }
        apply(edit)
    }

    private func showTupletPicker(events: [Int]) {
        let presets: [(String, String, String?)] = [
            ("Triplet", "3/2", "3 in the time of 2"), ("Quintuplet", "5/4", "5 in the time of 4"),
            ("Sextuplet", "6/4", "6 in the time of 4"), ("Septuplet", "7/8", "7 in the time of 8"),
            ("Septuplet in 4", "7/4", "7 in the time of 4"), ("Duplet", "2/3", "2 in the time of 3"),
            ("Quadruplet", "4/3", "4 in the time of 3"),
        ]
        showEntryPicker(placeholder: "Tuplet — or type a ratio, e.g. 9/8", presets: presets.map { ($0.0, $0.1, $0.2) },
                        custom: Self.ratio) { [weak self] value in
            guard let self else { return }
            let parts = value.split(separator: "/").compactMap { Int($0) }
            guard parts.count == 2, let edit = ScoreEditor(self.tree).wrapTuplet(events: events, numerator: parts[0], denominator: parts[1]) else {
                self.statusBar.flash("A tuplet needs a selection inside one { } block")
                NSSound.beep()
                return
            }
            self.apply(edit)
        }
    }

    private static func ratio(_ text: String) -> String? {
        let parts = text.replacingOccurrences(of: ":", with: "/").split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a > 0, b > 0, a < 100, b < 100 else { return nil }
        return "\(a)/\(b)"
    }

    private func showClefPicker(events: [Int]) {
        let clefs: [(String, String)] = [
            ("treble", "Treble"), ("bass", "Bass"), ("alto", "Alto"), ("tenor", "Tenor"),
            ("treble_8", "Treble 8vb (tenor voice, guitar)"), ("treble^8", "Treble 8va (piccolo)"),
            ("bass_8", "Bass 8vb (double bass)"), ("soprano", "Soprano"), ("mezzosoprano", "Mezzo-soprano"),
            ("baritone", "Baritone"), ("percussion", "Percussion"),
        ]
        let removal = removalPreset("\\clef", events: events, title: "No Clef Change", detail: "Delete the clef before the selection")
        showEntryPicker(placeholder: "Clef", presets: removal + clefs.map { ($0.1, $0.0, "\\clef \($0.0)") },
                        custom: { LensClef.named($0) != nil ? $0 : nil }) { [weak self] name in
            if name.isEmpty { self?.removeCommand("\\clef", events: events); return }
            let spelled = name.contains("_") || name.contains("^") ? "\"\(name)\"" : name
            self?.applyCommand("\\clef \(spelled)", events: events, name: "Clef")
        }
    }

    private func cancelPendingBreak() {
        breakEditTask?.cancel()
        breakEditTask = nil
        pendingBreak = nil
        breakAwaitingGeneration = nil
        breakProgressBaseline = nil
        canvas.clearBreakFeedback()
    }

    /// A break before the grid cursor's bar, else before `event`'s.
    private func toggleStructuralBreak(before event: Int?, kind: StructuralEditing.BreakKind = .system) {
        guard event != nil || gridBar != nil else { return }
        guard StructuralEditing.isManaged(score.root.tree) else {
            structuralError(StructuralEditing.Failure("Enable shared measures and breaks in File → Make Score Pondside-Ready… before editing system breaks from the score."))
            return
        }
        guard let name = structuralBar(event: event) else {
            structuralError(StructuralEditing.Failure("This event is outside a shared measure. Restore Defaults can check the project's structural source."))
            return
        }
        if breakEditTask != nil {
            if pendingBreak?.measure == name, pendingBreak?.kind == kind { cancelPendingBreak() }
            return
        }
        pendingBreak = (name, kind)
        let removing = StructuralEditing.breakBefore(name, in: score.root.tree) == kind
        let revision = Dictionary(uniqueKeysWithValues: score.files.map { ($0.url, $0.text) })
        // Back to what the page already shows (a second ↩ taking the first
        // back): nothing will change on it, so the progress stops now, not
        // when the source edit and engraving are done.
        if let baseline = breakProgressBaseline,
           StructuralEditing.breakStateAfterToggle(before: name, kind: kind, in: score.root.tree) == baseline {
            canvas.clearBreakFeedback()
        } else {
            canvas.showBreakFeedback(kind: kind, removing: removing)
        }
        breakEditTask = Task { @MainActor [weak self] in
            // Let the render server display the indicator before validation,
            // filesystem transactions, and the new engraving begin.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self else { return }
            defer { self.breakEditTask = nil; self.pendingBreak = nil }
            guard revision == Dictionary(uniqueKeysWithValues: self.score.files.map { ($0.url, $0.text) }) else {
                self.canvas.clearBreakFeedback()
                return
            }
            do {
                let changes = try StructuralEditing.toggleBreak(before: name, files: self.structuralFiles,
                    root: self.score.root.url.path, kind: kind, validatingContract: !self.score.contractAudited)
                if !self.applyStructural(changes, name: kind == .page ? "Page Break" : "System Break") {
                    self.canvas.clearBreakFeedback()
                }
            } catch {
                self.canvas.clearBreakFeedback()
                self.structuralError(error)
            }
        }
    }

    /// A shorter bar with function-generated music needs LilyPond's measure
    /// (`MeterProbe`, about 0.4 s). If what the source shows already fits,
    /// the edit lands at once and the probe confirms it or takes it back;
    /// otherwise it lands when the probe says it fits.
    /// The shared bar the grid cursor (⌥←→) stands in: it may be past every
    /// note, in a bar with none. Nil when the cursor isn't out.
    private var gridBar: String? {
        gridMoment.flatMap { StructuralEditing.measureName(at: $0, in: score.root.tree) }
    }

    /// The bar a structural command (meter, bar, break) acts on: the grid
    /// cursor's, else the bar of `event`.
    private func structuralBar(event: Int?) -> String? {
        gridBar ?? event.flatMap { StructuralEditing.measure(in: tree, at: tree.events[$0].range.lowerBound)?.name }
    }

    private func changeStructuralMeter(_ meter: String, events: [Int]) {
        guard gridBar != nil || !events.isEmpty else { return }
        guard StructuralEditing.isManaged(score.root.tree), let name = structuralBar(event: events.min()) else {
            structuralError(StructuralEditing.Failure("Enable shared measures in File → Make Score Pondside-Ready… before changing meters from the score."))
            return
        }
        let numbers = meter.split(separator: "/").compactMap { Int($0) }
        guard numbers.count == 2 else { return }
        let files = structuralFiles
        let root = score.root.url.path
        let plan: StructuralEditing.MeterPlan
        do {
            plan = try StructuralEditing.planMeterChange(LensTime(beats: numbers[0], beatType: numbers[1]), measure: name,
                files: files, root: root, validatingContract: !score.contractAudited, splittingBars: true)
        } catch let overflow as StructuralEditing.Overflow {
            let file = URL(fileURLWithPath: overflow.file).lastPathComponent
            rejectEdit("\(meter) would put a barline inside a note in \(file)")
            return
        } catch { rejectEdit(String(describing: error)); return }
        runMeterPlan(plan, files: files, root: root, name: "Time Signature")
    }

    /// Deletes the time signature the selection is. With shared measures the
    /// bars it began return to the meter before it (their definitions say
    /// so); otherwise its `\time` leaves the music.
    private func removeTimeSignature(at range: Range<Int>) {
        guard StructuralEditing.isManaged(score.root.tree), activeFile === score.root,
              let measure = StructuralEditing.definition(in: tree, containing: range.lowerBound) else {
            let gone = highlighted
            let edit = ScoreEditor(tree).removeTimeSignature(at: range.lowerBound)
            apply(edit)
            if edit != nil {
                canvas.provisionalDelete(gone, path: activeFile.url.path)
                refreshHighlight(reveal: false)
            }
            return
        }
        let files = structuralFiles
        let root = score.root.url.path
        let plan: StructuralEditing.MeterPlan
        do {
            plan = try StructuralEditing.planMeterRemoval(measure: measure, files: files, root: root,
                                                          validatingContract: !score.contractAudited)
        } catch let overflow as StructuralEditing.Overflow {
            let file = URL(fileURLWithPath: overflow.file).lastPathComponent
            rejectEdit("\(overflow.meter.beats)/\(overflow.meter.beatType) is too short for the music in \(file)")
            return
        } catch { rejectEdit(String(describing: error)); return }
        runMeterPlan(plan, files: files, root: root, name: "Delete Time Signature")
    }

    /// Applies a meter plan; one that shortens function-generated bars is
    /// first measured by LilyPond (`MeterProbe`).
    private func runMeterPlan(_ plan: StructuralEditing.MeterPlan, files: [StructuralEditing.File], root: String, name: String) {
        meterRequest += 1
        let request = meterRequest
        showMeterGhosts(plan)
        showMeterInLens(plan)
        guard !plan.unverified.isEmpty else {
            if !applyStructural(plan.changes, name: name) { canvas.clearProvisionalTimeSignatures() }
            refreshLensAfterMeter()
            return
        }
        let snapshot = projectTexts
        let manager = activeFile.undoManager
        // An optimistic edit enters the history only once the probe accepts
        // it, so one it refuses leaves neither an Undo nor a Redo behind.
        let applied = plan.knownFits && applyStructural(plan.changes, name: name, registeringUndo: false)
        if plan.knownFits { refreshLensAfterMeter() }
        if plan.knownFits && !applied { canvas.clearProvisionalTimeSignatures(); return }
        let commit = applied ? lastStructuralCommit : nil
        meterProbes += 1
        updateStatus()
        let installation = score.installation
        Task { [weak self] in
            let verdict = await MeterProbe.verify(plan, files: files, root: root, installation: installation)
            guard let self else { return }
            self.meterProbes -= 1
            self.updateStatus()
            let latest = request == self.meterRequest
            switch verdict {
            case .fits:
                if let commit { self.registerMeterUndo(commit, manager: manager, name: name); return }
                // Superseded by a newer request (its ghosts stand) or edit.
                guard !applied, latest else { return }
                let landed = self.projectTexts == snapshot && self.applyStructural(plan.changes, name: name)
                self.refreshLensAfterMeter()
                guard landed else {
                    self.canvas.clearProvisionalTimeSignatures()
                    return
                }
            case .overflow:
                if let commit { self.revertMeter(plan, commit: commit, manager: manager, name: name) }
                if latest {
                    self.canvas.clearProvisionalTimeSignatures()
                    self.refreshLensAfterMeter()
                }
                if applied || latest { self.rejectMeter() }
            case .unknown:
                // An applied edit stays (the engraving reports a real
                // overflow), with its undo; a waiting one is refused.
                if let commit { self.registerMeterUndo(commit, manager: manager, name: name); return }
                guard latest else { return }
                self.canvas.clearProvisionalTimeSignatures()
                self.refreshLensAfterMeter()
                self.rejectEdit("Couldn't measure this bar's music. Check the score in Source.")
            }
        }
    }

    /// Draws a meter plan on the page at once: each bar whose printed time
    /// signature changes (the plan's bars and the one after them) loses the
    /// engraved one and shows the new one in ghost ink, until LilyPond's
    /// engraving replaces the page. Runs before the edit, on the meters and
    /// links the page was engraved from.
    private func showMeterGhosts(_ plan: StructuralEditing.MeterPlan) {
        canvas.clearProvisionalTimeSignatures()
        let root = score.root
        let order = StructuralEditing.names(in: root.tree)
        let before = StructuralEditing.times(in: root.tree)
        var after = before
        for bar in plan.measures { after[bar] = plan.meter }
        guard let last = plan.measures.compactMap({ order.firstIndex(of: $0) }).max() else { return }
        let bars = plan.measures + (last + 1 < order.count ? [order[last + 1]] : [])
        // The page's time signatures link to the `\time` of each bar's
        // definition in the root as engraved.
        let engraved = root.engravedText
        let engravedTree = engraved.map { $0 == root.text ? root.tree : SyntaxTree($0) }
        let links: [(offset: Int, position: SourcePosition)] = engraved.map { text in
            let source = SourceText(text)
            return root.linkedPositions.compactMap { p in source.index(of: p).map { (source.utf16Offset(of: $0), p) } }
        } ?? []
        let rootPath = root.url.path, path = activeFile.url.path
        let linked = { (bar: String) -> Set<SourcePosition> in
            guard let engraved, let engravedTree,
                  let command = StructuralEditing.timeCommand(in: engravedTree, name: bar) else { return [] }
            let span = OffsetConversion.utf16(fromUTF8: command.lowerBound, in: engraved)
                ..< OffsetConversion.utf16(fromUTF8: command.upperBound, in: engraved)
            return Set(links.filter { span.contains($0.offset) }.map(\.position))
        }
        // A score that hides its meters (no first-bar signature on the
        // page) gets no ghost: the engraving won't show one either.
        guard let opening = order.first, !linked(opening).isEmpty else { return }
        let invocations = StructuralEditing.measures(in: tree)
        for bar in bars {
            guard let i = order.firstIndex(of: bar) else { continue }
            let printed = { (meters: [String: LensTime]) -> LensTime? in
                guard let meter = meters[bar] else { return nil }
                return i == 0 || meters[order[i - 1]] != meter ? meter : nil
            }
            let was = printed(before), will = printed(after)
            guard was != will else { continue }
            let old = linked(bar)
            let first = invocations.first { $0.name == bar }.flatMap { measure in
                tree.events.first { measure.body.contains($0.range.lowerBound) }
            }.map { engravedPositions($0.range) } ?? []
            canvas.provisionalTimeSignature(replacing: old, rootPath: rootPath, before: first, path: path, meter: will)
        }
    }

    /// Draws a meter plan in the open lens at once: its strip with the new
    /// time signatures (`LensScoreWindow.previewingMeters`), until the
    /// edited source builds the real strip or a refusal restores the old.
    /// The lens's bars are numbered from the strip's events: a shown
    /// event's shared bar fixes where the plan's bars fall.
    private func showMeterInLens(_ plan: StructuralEditing.MeterPlan) {
        guard let lens, lens.isOpen, !hasPendingNoteInput, let shown = lens.shown else { return }
        let order = StructuralEditing.names(in: score.root.tree)
        let invocations = StructuralEditing.measures(in: tree)
        let source = tree
        guard let anchor = shown.events.lazy.compactMap({ event -> (index: Int, number: Int)? in
            guard source.events.indices.contains(event.sourceEvent) else { return nil }
            let offset = source.events[event.sourceEvent].range.lowerBound
            guard let bar = invocations.first(where: { $0.body.contains(offset) }),
                  let index = order.firstIndex(of: bar.name) else { return nil }
            return (index, shown.bars.lowerBound + event.measureIndex)
        }).first else { return }
        var meters: [Int: LensTime] = [:]
        for bar in plan.measures {
            guard let index = order.firstIndex(of: bar) else { continue }
            meters[anchor.number + index - anchor.index] = plan.meter
        }
        if let preview = shown.previewingMeters(meters) { lens.preview(preview) }
    }

    /// The open lens shows the source again after a meter plan lands or is
    /// refused, replacing `showMeterInLens`'s preview.
    private func refreshLensAfterMeter() {
        if lens?.isOpen == true { showLens(closesOnRender: false, navigating: true) }
    }

    private var projectTexts: [String: String] {
        Dictionary(uniqueKeysWithValues: score.files.map { ($0.url.path, $0.text) })
    }

    /// Puts an accepted optimistic meter edit on the history, as its own
    /// "Time Signature" step; its undo checks the texts it replaced, as
    /// every structural undo does.
    private func registerMeterUndo(_ commit: (expected: [URL: String], replacements: [URL: String]), manager: UndoManager,
                                   name: String = "Time Signature") {
        registerProjectUndo(expected: commit.expected, replacements: commit.replacements, manager: manager, name: name)
    }

    /// Takes back an optimistic meter edit the probe refused, outside the
    /// history (it never entered it): the replaced texts when nothing changed
    /// them since, else the old meter; nothing when the bar's meter has been
    /// changed again meanwhile.
    private func revertMeter(_ plan: StructuralEditing.MeterPlan, commit: (expected: [URL: String], replacements: [URL: String]),
                             manager: UndoManager, name: String = "Time Signature") {
        guard let previous = plan.previous,
              plan.measures.allSatisfy({ StructuralEditing.time(in: score.root.tree, name: $0) == plan.meter }) else { return }
        let current = Dictionary(uniqueKeysWithValues: score.files.map { ($0.url, $0.text) })
        do {
            if commit.replacements.allSatisfy({ current[$0.key] == $0.value }) {
                let restore = commit.expected.filter { commit.replacements[$0.key] != nil }
                try commitStructuralTexts(expected: current, replacements: restore, manager: manager,
                                          name: name, registeringUndo: false)
            } else {
                // Each bar's edit replaces only its own definition.
                let files = structuralFiles
                let edits = try plan.measures.flatMap { bar in
                    try StructuralEditing.changeMeter(previous, measure: bar, files: files,
                                                      root: score.root.url.path, validatingContract: false).flatMap(\.edits)
                }
                applyStructural([StructuralEditing.Change(file: score.root.url.path, edits: edits.normalized)], name: name, registeringUndo: false)
            }
        } catch { structuralError(error) }
    }

    /// In the lens while it is open (the edit was made there), else on the page.
    private func rejectMeter() {
        let message = "Meter too short for content"
        if let lens, lens.isOpen {
            statusBar.flash(message)
            lens.showRejection(message)
        } else {
            rejectEdit(message)
        }
    }

    private func showTimePicker(events: [Int]) {
        let meters = ["4/4", "3/4", "2/4", "2/2", "6/8", "9/8", "12/8", "3/8", "5/4", "5/8", "7/8", "6/4"]
        showEntryPicker(placeholder: "Time signature — or type one, e.g. 11/8", presets: meters.map { ($0, $0, nil) },
                        custom: Self.ratio) { [weak self] meter in
            self?.changeStructuralMeter(meter, events: events)
        }
    }

    private func showBarCountPicker(events: [Int]) {
        showEntryPicker(placeholder: "How many bars? — or type a number", presets: ["2", "4", "8", "16", "32"].map { ("\($0) bars", $0, nil) },
                        custom: { Int($0).flatMap { (1...999).contains($0) ? String($0) : nil } }) { [weak self] count in
            self?.addBars(Int(count) ?? 1, events: events)
        }
    }

    /// Empty bars after the selection's bar, in its meter; with nothing
    /// selected, after the last bar. Entry continues in the first new bar.
    private func addBars(_ count: Int, events: [Int]) {
        guard StructuralEditing.isManaged(score.root.tree) else {
            structuralError(StructuralEditing.Failure("Enable shared measures in File → Make Score Pondside-Ready… before adding bars from the score."))
            return
        }
        // After the grid cursor's bar when it's out; entry then has no note to continue from.
        let cursorBar = gridBar
        let anchor = cursorBar != nil ? nil : events.max().flatMap { StructuralEditing.measure(in: tree, at: tree.events[$0].range.lowerBound) }
        guard let name = cursorBar ?? anchor?.name ?? StructuralEditing.names(in: score.root.tree).last,
              let time = StructuralEditing.time(in: score.root.tree, name: name) else {
            structuralError(StructuralEditing.Failure("Select a note in a shared measure to add bars after it."))
            return
        }
        let changes: [StructuralEditing.Change]
        do {
            changes = try StructuralEditing.insertMeasures(after: name, count: count, time: time, files: structuralFiles,
                                                           root: score.root.url.path, validatingContract: !score.contractAudited)
        } catch { structuralError(error); return }
        guard applyStructural(changes, name: count == 1 ? "Add Bar" : "Add \(count) Bars"), anchor != nil,
              let last = targets().events.max(),
              let current = StructuralEditing.measure(in: tree, at: tree.events[last].range.lowerBound),
              let block = LensBlockFinder.block(in: tree, at: tree.events[last].range.lowerBound),
              let next = StructuralEditing.measures(in: tree).first(where: {
                  $0.invocation.lowerBound >= current.invocation.upperBound && block.range.contains($0.invocation.lowerBound)
              }),
              let first = tree.events.indices.first(where: { next.body.contains(tree.events[$0].range.lowerBound) }) else { return }
        selectEvents([first])
    }

    /// ⌥⌫: the bars from the selection's first to its last (or the grid
    /// cursor's), in every staff. Entry continues in the bar that followed.
    private func deleteBars(events: [Int]) {
        guard StructuralEditing.isManaged(score.root.tree) else {
            structuralError(StructuralEditing.Failure("Enable shared measures in File → Make Score Pondside-Ready… before deleting bars from the score."))
            return
        }
        let root = score.root.tree
        let bar = { (e: Int) in StructuralEditing.measure(in: self.tree, at: self.tree.events[e].range.lowerBound)?.name }
        let names: [String]
        if let cursor = gridBar {
            names = [cursor]
        } else if let first = events.min().flatMap(bar), let last = events.max().flatMap(bar) {
            names = StructuralEditing.names(from: first, through: last, in: root)
        } else {
            statusBar.flash("Select a note in the bar to delete · ⌥⌫ deletes its bar")
            NSSound.beep()
            return
        }
        guard !names.isEmpty else { NSSound.beep(); return }
        let order = StructuralEditing.names(in: root)
        let survivors = order.filter { !names.contains($0) }
        // Where the selection goes: the bar after, else the one before.
        let lastIndex = names.compactMap { order.firstIndex(of: $0) }.max() ?? 0
        let next = order[(lastIndex + 1)...].first { !names.contains($0) } ?? survivors.last
        let origin = events.min().map { tree.events[$0].range.lowerBound }
        let changes: [StructuralEditing.Change]
        do {
            changes = try StructuralEditing.deleteMeasures(names, files: structuralFiles, root: score.root.url.path,
                                                           validatingContract: !score.contractAudited)
        } catch { structuralError(error); return }
        let gone = highlighted
        let path = activeFile.url.path
        guard applyStructural(changes, name: names.count == 1 ? "Delete Bar" : "Delete \(names.count) Bars") else { return }
        canvas.provisionalDelete(gone, path: path)
        refreshHighlight(reveal: false)
        guard let next, let origin else { return }
        let candidates = StructuralEditing.measures(in: tree).filter { $0.name == next }
        guard let target = candidates.min(by: { abs($0.invocation.lowerBound - origin) < abs($1.invocation.lowerBound - origin) }),
              let first = tree.events.indices.first(where: { target.body.contains(tree.events[$0].range.lowerBound) }) else { return }
        selectEvents([first])
    }

    private func showKeyPicker(events: [Int]) {
        let language = activeFile.entryLanguage
        // Circle of fifths: tonic step and alteration (quarter tones), major then minor.
        let majors: [(Int, Int)] = [(0, 0), (4, 0), (1, 0), (5, 0), (2, 0), (6, 0), (3, 2), (0, 2),
                                    (3, 0), (6, -2), (2, -2), (5, -2), (1, -2), (4, -2), (0, -2)]
        let minors: [(Int, Int)] = [(5, 0), (2, 0), (6, 0), (3, 2), (0, 2), (4, 2), (1, 2), (5, 2),
                                    (1, 0), (4, 0), (0, 0), (3, 0), (6, -2), (2, -2), (5, -2)]
        func label(_ step: Int, _ alteration: Int, _ mode: String) -> String {
            let letter = ["C", "D", "E", "F", "G", "A", "B"][step]
            return letter + (alteration > 0 ? "♯" : alteration < 0 ? "♭" : "") + " " + mode
        }
        let presets = majors.map { (label($0.0, $0.1, "major"), language.spell(step: $0.0, alteration: $0.1) + " \\major", nil as String?) }
            + minors.map { (label($0.0, $0.1, "minor"), language.spell(step: $0.0, alteration: $0.1) + " \\minor", nil as String?) }
        let removal = removalPreset("\\key", events: events, title: "No Key Change", detail: "Delete the key signature before the selection")
        showEntryPicker(placeholder: "Key signature", presets: removal + presets, custom: { _ in nil }) { [weak self] key in
            if key.isEmpty { self?.removeCommand("\\key", events: events); return }
            self?.applyCommand("\\key \(key)", events: events, name: "Key Signature")
        }
    }

    private func showTempoPicker(events: [Int]) {
        let presets: [(String, String, String?)] = [
            "Adagio", "Andante", "Moderato", "Allegro", "Presto",
        ].map { ($0, "\"\($0)\"", nil) } + ["4 = 60", "4 = 90", "4 = 120", "4. = 60", "2 = 60"].map { ($0, $0, nil) }
        showEntryPicker(placeholder: "Tempo — words, 4 = 96, or both: Allegro 4 = 132", presets: presets,
                        custom: Self.tempo) { [weak self] tempo in
            self?.applyCommand("\\tempo \(tempo)", events: events, name: "Tempo")
        }
    }

    /// "Allegro 4=132" → `"Allegro" 4 = 132`, with or without spaces (TempoText).
    private static func tempo(_ text: String) -> String? { TempoText.lilypond(text) }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// ⇧F: a time field over the selection, its duration picked or typed
    /// ("12" becomes 12″).
    private func showTimeFieldPicker() {
        let presets = ["5″", "10″", "15″", "20″", "30″", "45″", "1′", "ca. 10″", "ca. 20″", "ca. 30″"]
        showEntryPicker(placeholder: "Duration of the time field — or type one: 12, ca. 8″, 0′40″",
                        presets: presets.map { ($0, $0, nil) },
                        custom: { typed in
                            let t = typed.trimmingCharacters(in: .whitespaces)
                            return t.allSatisfy({ $0.isNumber || $0 == "." }) && !t.isEmpty ? t + "″" : t
                        }) { [weak self] duration in
            self?.insertGraphic(id: "time-field", params: "((duration . \"\(Self.escaped(duration))\"))", ghost: .timeField(duration))
        }
    }

    private func showTextPicker(events: [Int]) {
        let words = ["dolce", "espressivo", "cantabile", "legato", "leggiero", "sul pont.", "sul tasto", "pizz.", "arco",
                     "rit.", "accel.", "a tempo", "poco a poco"]
        showEntryPicker(placeholder: "Text above the note — or type any words", presets: words.map { ($0, $0, nil) },
                        custom: { $0 }) { [weak self] text in
            guard let self else { return }
            let pitched = events.filter { self.tree.events[$0].acceptsNoteEntry }
            self.apply(ScoreEditor(self.tree).togglePostEvent("^\\markup \\italic \"\(Self.escaped(text))\"", events: Array(pitched.prefix(1))))
        }
    }

    /// `q`: the next cue at the selection's start, on the voice the score
    /// keeps its cues in (`CueStaves.cueVoice`), selected so ⌫ takes it back.
    private func addCue() {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.addCue() }; return }
        synchronizeScoreSource()
        let files = score.files
        guard CueStaves.defined(texts: files.map(\.text)) else {
            statusBar.flash("Cues need \\ecue, from the electronics staff library (lilypond-electronics-staff)")
            NSSound.beep()
            return
        }
        let parsers = files.map { structuralFile($0) }
        let trees = parsers.map(\.tree)
        guard let file = files.firstIndex(where: { $0 === activeFile }),
              gridMoment != nil || targets().events.min() != nil else {
            statusBar.flash("Select the music where the cue goes")
            NSSound.beep()
            return
        }
        guard let target = CueStaves.cueVoice(trees: trees) else {
            statusBar.flash("No electronics staff or cue voice for the cue")
            NSSound.beep()
            return
        }
        let offset = targets().events.min().map { tree.events[$0].range.lowerBound } ?? selectionUTF8().lowerBound
        guard let placed = CueStaves.insertNext(at: offset, file: file, into: target,
                                                trees: trees, moment: gridMoment, parse: { parsers[$0].parse($1) }) else {
            statusBar.flash("No place for a cue at this moment in \\\(target.name)")
            NSSound.beep()
            return
        }
        let destination = files[placed.file]
        if let existing = placed.existing {
            if destination !== activeFile { showFile(destination) }
            selectCue(existing, name: "Cue \(existing.label) is already here")
            return
        }
        let changes = placed.edits.map { StructuralEditing.Change(file: files[$0.key].url.path, edits: $0.value) }
        // The ghost: the new cue's number over the music it starts at, until the engraving shows the box.
        let ghostPath = activeFile.url.path, ghostAt = gridMoment == nil ? firstHighlighted() : nil
        if destination !== activeFile { showFile(destination) }
        let label = placed.label
        let name = placed.renames.isEmpty ? "Add Cue \(label)" : "Insert Cue \(label)"
        // The score's relabeling and the patch's renumbering are one undo.
        let manager = activeFile.undoManager
        let ownsGroup = manager.groupingLevel == 0
        if ownsGroup { manager.beginUndoGrouping() }
        let applied = applyStructural(changes, name: name)
        if applied, !placed.renames.isEmpty, let next = Int(label).map({ String($0 + 1) }) {
            renumberPatch(placed.renames, inserted: label, before: next, forward: true, manager: manager)
        }
        if ownsGroup {
            manager.setActionName(name)
            manager.endUndoGrouping()
        }
        guard applied else { return }
        if let ghostAt {
            canvas.provisionalCues(tree.cues.filter { $0.label == label }, appearances: CueStaves.appearances(in: tree, root: score.root.tree),
                                   at: [ghostAt], path: ghostPath)
        }
        enteringNotes = false
        let renumbered = placed.renames.isEmpty ? "" : " · the cues after it renumbered, in the score and the patch"
        if let made = tree.cues.first(where: { $0.label == label }) {
            selectCue(made, name: "Cue \(label) on \\\(placed.voiceName)\(placed.snapped ? " where the note there ends" : "")\(renumbered)")
        } else {
            statusBar.flash("Cue \(label)")
        }
    }

    /// Cues renumbered in the score (`renames`, old → new): the patch's
    /// blocks and `\cueN` handlers follow them, and `inserted`'s stub goes
    /// before the block of `next` (HandlerSync.renumber); `forward: false`
    /// takes that back. Each registers the other on `manager`, so undo and
    /// redo of the score edit carry the patch with them.
    private func renumberPatch(_ renames: [String: String], inserted: String, before next: String,
                               forward: Bool, manager: UndoManager) {
        if let patch = score.patchURL {
            if let scPane, scPane.fileURL.standardizedFileURL == patch.standardizedFileURL { scPane.flushSave() }
            if let text = try? String(contentsOf: patch, encoding: .utf8) {
                let new = forward ? HandlerSync.renumber(text, renames: renames, inserted: inserted, before: next)
                    : HandlerSync.unrenumber(text, renames: renames, inserted: inserted)
                if new != text {
                    do { try FileRevisionGuard.write(new, to: patch, expected: ContentHash(text)) }
                    catch { statusBar.flash("Could not renumber the cues in \(patch.lastPathComponent): \(error)") }
                }
            }
        }
        let owner = score.files.first(where: { $0.undoManager === manager })?.url ?? activeFile.url
        manager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                guard let undoManager = controller.score.files.first(where: { $0.url == owner })?.undoManager else { return }
                controller.renumberPatch(renames, inserted: inserted, before: next, forward: !forward, manager: undoManager)
            }
        }
    }

    /// The cue the selection is, exactly (its `\ecue "12"`), as a click on its box selects it.
    private func selectedCues() -> [ScoreCue] {
        let ranges = selectionRangesUTF8()
        return tree.cues.filter { ranges.contains($0.command) }
    }

    private func selectCue(_ cue: ScoreCue, name: String) {
        enteringNotes = false
        mouseInsertion = nil
        setSelection(utf8: cue.command)
        window?.makeFirstResponder(canvas)
        statusBar.flash("\(name) · ⌫ deletes it")
    }

    private func isShowing(_ content: PaneContent) -> Bool {
        let layout = panes.layout
        return layout.contents.indices.contains { layout.contents[$0] == content && !layout.isCollapsed($0) }
    }

    /// A cue clicked while the patch is open and the .ly source is not: the
    /// patch pane puts its caret on the first line of the cue's handler
    /// (its `// @pondside cue` header, or a handler written outside the
    /// markers). With the source open, the source keeps the link.
    private func revealHandler(of cue: ScoreCue, clicked link: PointAndClickLocation) {
        guard isShowing(.supercollider), !isShowing(.lilypond), let scPane else { return }
        let cues = score.cueSheet?.cues.filter { $0.name == cue.label } ?? []
        let sheetCue = cues.first { $0.source.map { PathMatching.same($0.file, link.path) && $0.line == link.line } ?? false }
            ?? cues.first
        let id = sheetCue?.id ?? "cue-\(cue.label)"
        let handler = sheetCue?.handler ?? CueSheet.handlerName(cue.label)
        var line = HandlerSync.handlerLine(id: id, handler: handler, in: scPane.editor.string)
        // The pane may be showing another .scd: look in the score's patch too.
        let patch = SuperColliderPane.initialFile(for: score.url).standardizedFileURL
        if line == nil, scPane.fileURL != patch, let text = try? String(contentsOf: patch, encoding: .utf8),
           HandlerSync.handlerLine(id: id, handler: handler, in: text) != nil {
            scPane.open(patch)
            line = HandlerSync.handlerLine(id: id, handler: handler, in: scPane.editor.string)
        }
        guard let line else {
            statusBar.flash("Cue \(cue.label) selected · no handler for it in \(scPane.fileURL.lastPathComponent) · ⌫ deletes it")
            return
        }
        let editor = scPane.editor
        let source = SourceText(editor.string)
        guard let r = source.lineRange(line + 1) else { return }
        let caret = NSRange(location: source.utf16Offset(of: r.lowerBound), length: 0)
        editor.setSelectedRange(caret)
        editor.scrollRangeToVisible(caret)
        editor.showFindIndicator(for: NSRange(location: caret.location, length: r.isEmpty ? 0 : source.utf16Offset(of: r.upperBound) - caret.location))
        statusBar.flash("Cue \(cue.label) selected · its handler is at line \(line + 1) of \(scPane.fileURL.lastPathComponent) · ⌫ deletes it")
    }

    private func deleteCues(_ cues: [ScoreCue], cutting: Bool = false) {
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.deleteCues(cues, cutting: cutting) }; return }
        let before = activeFile.text
        var edit = ScoreEditor(tree).deleteCues(cues, parse: structuralFile(activeFile).parse)
        if cutting { edit?.name = "Cut Cues" }
        enteringNotes = false
        apply(edit, collection: true)
        if activeFile.text != before {
            reconcileCueFeedback()
            refreshHighlight(reveal: false)
            statusBar.flash("\(cues.count) cue\(cues.count == 1 ? "" : "s") \(cutting ? "cut" : "deleted")")
        }
    }

    private func pasteCues(_ clip: CueClipboard) {
        let files = score.files
        let parsers = files.map { structuralFile($0) }
        let trees = parsers.map(\.tree)
        guard CueStaves.defined(texts: files.map(\.text)),
              let file = files.firstIndex(where: { $0 === activeFile }),
              let first = targets().events.min(),
              let target = CueStaves.cueVoice(trees: trees, preferredName: clip.voiceName),
              let placed = CueStaves.paste(clip, at: tree.events[first].range.lowerBound, file: file, into: target,
                                          trees: trees, parse: { parsers[$0].parse($1) }) else {
            statusBar.flash("Select music with room on the cue voice · existing cues are kept")
            NSSound.beep()
            return
        }
        let path = activeFile.url.path, at = firstHighlighted()
        let destination = files[placed.file]
        let changes = placed.edits.map { StructuralEditing.Change(file: files[$0.key].url.path, edits: $0.value) }
        if destination !== activeFile { showFile(destination) }
        guard applyStructural(changes, name: "Paste Cues") else { return }
        enteringNotes = false
        let made = tree.cues.filter { placed.labels.contains($0.label) }
        if let at {
            canvas.provisionalCues(made, appearances: CueStaves.appearances(in: tree, root: score.root.tree), at: [at], path: path)
        }
        setSelections(made.map(\.command))
        window?.makeFirstResponder(canvas)
        statusBar.flash("Pasted cues " + placed.labels.joined(separator: ", ") + (placed.snapped ? " · placed at note endings" : ""))
    }

    /// A double-clicked dynamic, expression or text: its words in the
    /// entry field, written back in place of the mark's own (a text keeps
    /// its markup commands; a dynamic is rewritten as `\\` typing writes it).
    private func editMarkText(_ mark: ScoreEditor.Mark) {
        guard let words = ScoreEditor(tree).editableText(of: mark) else {
            statusBar.flash("\(mark.name): its words are formatted in pieces · ⇧E edits it in the source")
            return
        }
        let dynamic = mark.kind == .dynamic
        let presets = (dynamic ? Self.dynamics + Expression.vocabulary : Expression.vocabulary)
            .map { (title: $0, value: $0, detail: nil as String?) }
        let placeholder = dynamic ? "Expression — dynamics and words: mf, pppp, mf dolce, poco f · empty deletes it"
            : "Text — any words · empty deletes it"
        let before = activeFile.text
        showEntryPicker(placeholder: placeholder, presets: presets, text: words,
                        custom: { dynamic && Expression.postEvent($0) == nil ? nil : $0 }) { [weak self] typed in
            guard let self, self.activeFile.text == before else {
                self?.statusBar.flash("The score changed while editing · double-click the mark again")
                return
            }
            guard let edit = ScoreEditor(self.tree).replaceText(of: mark, with: typed) else { return }
            self.apply(edit)
        }
    }

    /// The menu's way to the `\\mf dolce⏎` expression typed in the score.
    private func showDynamicPicker(events: [Int]) {
        let presets = (Self.dynamics + Expression.vocabulary).map { (title: $0, value: $0, detail: nil as String?) }
        showEntryPicker(placeholder: "Expression — dynamics and words: mf, pppp, mf dolce, poco f", presets: presets,
                        custom: { Expression.postEvent($0) == nil ? nil : $0 }) { [weak self] typed in
            guard let self, let text = Expression.postEvent(typed) else { return }
            let eligible = events.filter { self.tree.events[$0].acceptsNoteEntry }
            let targets = Expression.appliesToEach(typed) ? eligible : Array(eligible.sorted().prefix(1))
            self.apply(ScoreEditor(self.tree).setExpression(text, events: targets))
        }
    }

    private func goToError(backwards: Bool = false) {
        let errors = score.files.enumerated().flatMap { fileIndex, file in
            file.diagnostics.filter { $0.severity == .error || $0.severity == .fatal }
                .map { (fileIndex: fileIndex, file: file, diagnostic: $0) }
        }
        guard !errors.isEmpty else { return }
        let located = errors.compactMap { error in
            Self.location(of: error.diagnostic, in: error.file).map {
                (error: error, location: DiagnosticNavigation.Location(file: error.fileIndex, offset: $0))
            }
        }.sorted { $0.location < $1.location }
        // Some compiler failures have no source position. Still show their output.
        guard !located.isEmpty else {
            revealPane(.compilerOutput)
            statusBar.flash(errors[0].diagnostic.message)
            return
        }
        let here = DiagnosticNavigation.Location(
            file: score.files.firstIndex(where: { $0 === activeFile }) ?? 0,
            offset: editor.textView.selectedRange().location)
        guard let index = DiagnosticNavigation.target(in: located.map(\.location), from: here, backwards: backwards) else { return }
        let target = located[index]
        revealPane(.lilypond)
        if target.error.file !== activeFile { showFile(target.error.file) }
        let source = SourceText(editor.text)
        let start = source.index(utf16Offset: target.location.offset)
        let end = LilyLexing.tokenRange(in: source.string, at: start).upperBound
        editor.select(NSRange(location: target.location.offset,
                              length: max(0, source.utf16Offset(of: end) - target.location.offset)))
        window?.makeFirstResponder(editor.textView)
        let position = source.position(of: start)
        statusBar.flash("Error \(index + 1) of \(located.count) · \(target.error.file.displayName):\(position.line) — \(target.error.diagnostic.message)")
    }

    /// Where a diagnostic points in the file's current text (UTF-16).
    private static func location(of d: Diagnostic, in f: SourceFile) -> Int? {
        let engraved = f.compiledText ?? f.text
        let source = SourceText(engraved)
        guard let p = d.position(in: source), let i = source.index(of: p) else { return nil }
        return EngravingMap(engraved: engraved, current: f.text).currentOffset(forEngraved: source.utf16Offset(of: i))
    }

    // MARK: Panes

    private static let layoutKey = "Pondside.layout"
    private static let workspacesKey = "Pondside.workspaces"
    /// Content that exists today; the rest shows a placeholder naming its milestone.
    private static let builtContent: [PaneContent] = [.score, .lilypond, .compilerOutput, .terminal, .supercollider, .cues, .lexicon, .agentLog]

    private static func savedLayout() -> PaneLayout {
        if let data = UserDefaults.standard.data(forKey: layoutKey),
           let layout = try? JSONDecoder().decode(PaneLayout.self, from: data), !layout.contents.isEmpty {
            return layout
        }
        return PaneLayout.initial
    }

    /// Saves the panes (and where their dividers are) for the next launch.
    func saveLayout() {
        panes.captureFractions()
        if let data = try? JSONEncoder().encode(panes.layout) { UserDefaults.standard.set(data, forKey: Self.layoutKey) }
    }

    private func makeContent(_ content: PaneContent) -> NSView {
        switch content {
        case .score: return canvasScroll
        case .lilypond: return editorPane
        case .compilerOutput:
            compilerOutput.show(score.lastLog)
            return compilerOutput
        case .terminal: return TerminalPane(directory: score.url.deletingLastPathComponent())
        case .supercollider: return makeSuperColliderPane()
        case .lexicon:
            lexiconBrowser.model.installation = score.installation
            lexiconBrowser.model.reload()
            return lexiconBrowser
        case .agentLog: return agentLogView
        case .cues:
            cueInspector.onJump = { [weak self] cue in self?.reveal(cue) }
            cueInspector.show(score.cueSheet, scoreFolder: score.url.deletingLastPathComponent())
            return cueInspector
        default: return PanePlaceholder(content)
        }
    }

    private func responder(for content: PaneContent) -> NSView {
        switch content {
        case .score: return canvas
        case .lilypond: return editor.textView
        case .cues: return cueInspector.responder
        case .agentLog: return agentLogView.responder
        case .supercollider: return (panes.view(for: .supercollider) as? SuperColliderPane)?.responder ?? panes.view(for: content)
        case .terminal: return (panes.view(for: .terminal) as? TerminalPane)?.responder ?? panes.view(for: .terminal)
        default: return panes.view(for: content)
        }
    }

    private func syncFocusedPane() {
        if let i = panes.paneIndex(containing: window?.firstResponder as? NSView) { panes.setFocused(i) }
    }

    private func focusPane(_ i: Int) {
        panes.setFocused(i)
        if let c = panes.layout.focusedContent { window?.makeFirstResponder(responder(for: c)) }
    }

    private func applyLayout(_ layout: PaneLayout) {
        panes.apply(layout)
        focusPane(layout.focused)
        saveLayout()
    }

    /// Folds or opens panes. Focus leaves a pane only when it folds away
    /// (it moves to the nearest open pane); opening one never takes focus.
    private func applyCollapse(_ layout: PaneLayout) {
        syncFocusedPane()
        let focusedBefore = panes.layout.focused
        var l = layout
        l.focused = l.collapsed.contains(focusedBefore) ? l.nearestOpen(to: focusedBefore) : focusedBefore
        let folded = l.collapsed.subtracting(panes.layout.collapsed)
        panes.apply(l)
        if l.focused != focusedBefore || panes.paneIndex(containing: window?.firstResponder as? NSView) == nil {
            focusPane(l.focused)
        }
        saveLayout()
        panes.collapseBar.refresh()
        if let i = folded.first, folded.count == 1 {
            statusBar.flash("\(l.contents[i].title) collapsed · ⌥C expands it")
        }
    }

    private func cyclePane(forward: Bool) {
        syncFocusedPane()
        var l = panes.layout
        l.cycle(forward: forward, available: Self.builtContent)
        applyLayout(l)
        if let c = l.focusedContent { statusBar.flash("\(c.title) · ⌃⇥ next, ⌃1–⌃0 jump") }
    }

    /// ⌘⌥A: the Agent Log in a pane of its own beside the others, or closes
    /// it. The keyboard stays where it was (HIG: don't move focus without
    /// the user's interaction); ⌘J reaches the log.
    private func toggleAgentLog() {
        syncFocusedPane()
        var l = panes.layout
        let showing = l.contents.contains(.agentLog)
        if showing, l.contents.count == 1 {
            statusBar.flash("The Agent Log is the only pane: ⌃⇥ shows something else")
            return
        }
        l.toggle(.agentLog)
        panes.apply(l)
        saveLayout()
        if !showing { statusBar.flash("Agent Log · ⌘⌥A hides it · in the log: d details, v verbose, f filter") }
    }

    private func showInFocusedPane(_ content: PaneContent) {
        syncFocusedPane()
        var l = panes.layout
        l.show(content)
        applyLayout(l)
    }

    /// Help › Agent Discoveries: the Lexicon pane's Discoveries tab.
    func showDiscoveries() {
        lexiconBrowser.model.tab = .discoveries
        revealPane(.lexicon)
    }

    private func revealPane(_ content: PaneContent) {
        syncFocusedPane()
        var layout = panes.layout
        layout.reveal(content)
        if layout.contents == panes.layout.contents {
            focusPane(layout.focused)
        } else {
            applyLayout(layout)
        }
    }

    private func loadWorkspaces() -> Workspaces {
        guard let data = UserDefaults.standard.data(forKey: Self.workspacesKey),
              let w = try? JSONDecoder().decode(Workspaces.self, from: data) else { return Workspaces() }
        return w
    }

    private func saveWorkspace() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Save Workspace"
        alert.informativeText = "Name this arrangement of panes. Open it again with ␣ w o."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Orchestration"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            self.panes.captureFractions()
            var w = self.loadWorkspaces()
            w.save(self.panes.layout, as: name)
            if let data = try? JSONEncoder().encode(w) { UserDefaults.standard.set(data, forKey: Self.workspacesKey) }
            self.statusBar.flash("Saved workspace “\(name)”")
        }
    }

    private func showWorkspacePicker() {
        let saved = loadWorkspaces().saved
        let all = PaneLayout.presets + saved
        showPicker(placeholder: "Open workspace", choices: all.map { l in
            (title: l.name, detail: l.contents.map(\.title).joined(separator: " · ") as String?)
        }) { [weak self] i in
            guard all.indices.contains(i) else { return }
            self?.applyLayout(all[i])
        }
    }

    // MARK: SuperCollider

    private func makeSuperColliderPane() -> SuperColliderPane {
        let pane = SuperColliderPane(score: score.url, cues: score.cueSheet)
        pane.flash = { [weak self] message in self?.statusBar.flash(message) }
        pane.onSave = { [weak self] url, text in self?.patchSaved(url, text: text) }
        help.register(pane.bootButton, "sc.boot")
        help.register(pane.stopButton, "sc.stop")
        help.register(pane.ideButton, "sc.openInIDE")
        pane.openInIDE = { [weak self] in self?.openInSuperColliderIDE() }
        pane.onAsk = { [weak self] request, file, range, text in
            self?.runSelectionPatchRequest(request, file: file, range: range, text: text)
        }
        pane.editor.askAgent = {
            let agent = Self.agent(UserDefaults.standard.string(forKey: Self.agentKey))
            return agent.map { "patch agent (\($0.harness.title))" } ?? "the patch agent"
        }
        scPane = pane
        return pane
    }

    /// Starts the interpreter for commands run before the pane is shown.
    private func ensureSuperCollider() {
        if scPane == nil { SCLangHost.shared.start(near: score.url) }
    }

    @discardableResult
    func flushSuperCollider() -> Bool { scPane?.flushSave() ?? true }

    /// Typing in the patch (or a file it loads) renders the mix again once
    /// the typing pauses, unless the code is plainly unfinished (a bracket or
    /// string still open); a render that fails keeps the last mix.
    private func patchSaved(_ url: URL, text: String) {
        score.scheduleCheckpoint(after: .seconds(30))
        guard let patch = score.patchURL else { return }
        let folder = patch.deletingLastPathComponent().standardizedFileURL.path + "/"
        guard url.standardizedFileURL == patch.standardizedFileURL || url.standardizedFileURL.path.hasPrefix(folder) else { return }
        patchMixDebounce?.cancel()
        patchMixDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            let current = (try? String(contentsOf: url, encoding: .utf8)) ?? text
            guard !SCBalance.isUnfinished(current) else { return }
            self.score.renderMix()
        }
    }

    /// The SuperCollider file in the pane (else the patch) in the SuperCollider
    /// IDE, by launching the IDE itself: while Pondside's own sclang runs,
    /// macOS takes it for SuperCollider.app and a double-clicked .scd fails
    /// ("cannot open files in the Plain Text format").
    private func openInSuperColliderIDE() {
        flushSuperCollider()
        let config = try? ProjectConfig.find(from: score.url)
        guard let file = scPane?.fileURL ?? score.patchURL ?? config?.handlers
                ?? Optional(PatchMigration.patchURL(score: score.url)),
              FileManager.default.fileExists(atPath: file.path) else {
            statusBar.flash("No SuperCollider file to open")
            return
        }
        guard let sclang = SuperColliderToolchain.findSclang(configured: config?.sclang?.path),
              let ide = SuperColliderToolchain.ide(forSclang: sclang) else {
            statusBar.flash("SuperCollider's IDE isn't installed")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ide)
        p.arguments = [file.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            statusBar.flash("Opening \(file.lastPathComponent) in the SuperCollider IDE")
        } catch {
            statusBar.flash("Couldn't start the SuperCollider IDE: \(error.localizedDescription)")
        }
    }

    private func showSuperColliderFilePicker() {
        let files = SuperColliderPane.scdFiles(near: score.url)
        let folder = score.url.deletingLastPathComponent().path + "/"
        var choices = files.map { (title: $0.path.hasPrefix(folder) ? String($0.path.dropFirst(folder.count)) : $0.lastPathComponent,
                                   detail: nil as String?) }
        choices.append((title: "New File…", detail: "Name a new .scd beside the score"))
        showPicker(placeholder: "Open SuperCollider file", choices: choices) { [weak self] i in
            guard let self else { return }
            self.showInFocusedPane(.supercollider)
            guard let pane = self.scPane else { return }
            if files.indices.contains(i) { pane.open(files[i]) } else { pane.chooseFile(creating: true) }
        }
    }
}

// MARK: - Score Setup

extension DocumentWindowController {
    /// The included `front-matter.ily` beside the root, once the score has one.
    private var frontMatterFile: SourceFile? {
        let url = score.url.deletingLastPathComponent().appendingPathComponent(FrontMatter.fileName).standardizedFileURL
        return score.files.first { $0.url.standardizedFileURL == url }
    }

    private var frontMatterURL: URL {
        score.url.deletingLastPathComponent().appendingPathComponent(FrontMatter.fileName)
    }

    private var staffSetup: StaffSetup { StaffSetup(files: score.files.map(\.text)) }

    func showScoreSetup() {
        let panel = scoreSetupPanel ?? makeScoreSetupPanel()
        scoreSetupPanel = panel
        refreshScoreSetup(force: true)
        panel.orderFront(nil)
    }

    private func makeScoreSetupPanel() -> ScoreSetupPanel {
        let panel = ScoreSetupPanel()
        let model = panel.model
        model.onStaffChange = { [weak self] index, change in
            guard let self else { return }
            let setup = self.staffSetup
            let label = setup.staves.indices.contains(index) ? setup.staves[index].label : "Staff"
            for (file, edits) in setup.edits(staff: index, change).sorted(by: { $0.key < $1.key }) where self.score.files.indices.contains(file) {
                self.applyText(edits, to: self.score.files[file], name: "Set Up \(label)")
            }
            self.refreshScoreSetup()
        }
        model.onShowStaff = { [weak self] index in
            guard let self else { return }
            let staves = self.staffSetup.staves
            guard staves.indices.contains(index), self.score.files.indices.contains(staves[index].file) else { return }
            let staff = staves[index]
            let file = self.score.files[staff.file]
            if file !== self.activeFile { self.showFile(file) }
            self.setSelection(utf8: staff.offset..<staff.offset)
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(self.editor.textView)
        }
        model.onHeader = { [weak self] key, value in
            guard let self else { return }
            let doc = EngravingSettingsDocument(root: self.score.root.text,
                                                others: self.score.files.dropFirst().map { (file: $0.displayName, text: $0.text) })
            let label = FrontMatter.headerFields.first { $0.key == key }?.label ?? key
            self.applyText(doc.edits(headerField: key, to: value), to: self.score.root, name: "Set \(label)")
            self.refreshScoreSetup()
        }
        model.onSection = { [weak self] section, on in
            self?.editFrontMatter(name: on ? "Add \(section.title)" : "Remove \(section.title)", creating: on ? [section] : nil) {
                $0.edits(section: section, enabled: on)
            }
        }
        model.onPerformanceDownload = { [weak self] enabled in
            guard let self else { return }
            let current = FrontMatter(self.frontMatterFile?.text ?? "")
            guard let address = current.performanceDownload else { return }
            let other = current.performanceOtherPlatforms
            self.editFrontMatter(name: "Show Performance Download", creating: enabled ? [.cover] : nil) { $0.edits(performanceDownload: address, otherPlatforms: other, enabled: enabled) }
        }
        model.onHeading = { [weak self] section, text in
            self?.editFrontMatter(name: "Set \(section.title) Heading") { $0.edits(heading: section, to: text) }
        }
        model.onParagraphs = { [weak self] paragraphs in
            self?.editFrontMatter(name: "Edit Notes") { $0.edits(paragraphs: paragraphs) }
        }
        model.onAddLegend = { [weak self] items in
            self?.editFrontMatter(name: "Add to Legend", creating: [.legend]) { fm in
                let present = Set(fm.legendItems.map(\.id))
                return fm.edits(adding: items.filter { !present.contains($0.id) })
            }
        }
        model.onAddSymbol = { [weak self] in
            guard let self else { return }
            let taken = Set(FrontMatter(self.frontMatterFile?.text ?? "").legendItems.map(\.id))
            let id = (1...).lazy.map { "symbol-\($0)" }.first { !taken.contains($0) }!
            let item = FrontMatter.NewLegendItem(id: id, title: "New symbol", text: "What it asks of the performer.",
                                                 example: "\\null % notation: \\score { \\new Staff { c''1 } \\layout { indent = 0 line-width = 40\\mm } }")
            self.editFrontMatter(name: "Add to Legend", creating: [.legend]) { $0.edits(adding: [item]) }
        }
        model.onRemoveLegend = { [weak self] id in
            self?.editFrontMatter(name: "Remove from Legend") { $0.edits(removingLegend: id) }
        }
        model.onEditLegend = { [weak self] id, title, text in
            self?.editFrontMatter(name: "Edit Legend") { $0.edits(legend: id, title: title, text: text) }
        }
        model.onArrangeLegend = { [weak self] on in self?.arrangeLegend(on) }
        model.onCoverImage = { [weak self] in self?.showGeneralAgentRequest(coverImage: true) }
        model.onShowFrontMatter = { [weak self] section in
            guard let self else { return }
            if section == .cover {
                // The cover's words are the root's \header.
                let root = self.score.root.text
                let offset = root.range(of: "\\header").map { root.utf8.distance(from: root.startIndex, to: $0.lowerBound) } ?? 0
                if self.activeFile !== self.score.root { self.showFile(self.score.root) }
                self.setSelection(utf8: offset..<offset)
            } else if let file = self.frontMatterFile {
                if file !== self.activeFile { self.showFile(file) }
                let offset = section.flatMap { FrontMatter(file.text).range(of: $0)?.lowerBound } ?? 0
                self.setSelection(utf8: offset..<offset)
            }
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(self.editor.textView)
        }
        if let frame = window?.frame, !panel.setFrameUsingName("Pondside.scoreSetup") {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 24, y: frame.maxY - 64))
        }
        return panel
    }

    /// Edits `front-matter.ily` as one undoable change in that file. A score
    /// without one gets it (with `creating`'s sections) and the include
    /// before its first `\score`; nothing happens if `creating` is nil.
    private func editFrontMatter(name: String, creating: Set<FrontMatter.Section>? = nil,
                                 _ change: (FrontMatter) -> [TextEdit]) {
        if let file = frontMatterFile {
            applyText(change(FrontMatter(file.text)), to: file, name: name)
        } else if let creating {
            // A file of that name the score doesn't include yet is the user's: build on it.
            let existing = (try? String(contentsOf: frontMatterURL, encoding: .utf8)).map(FrontMatter.init)
            var fm = existing ?? FrontMatter(FrontMatter.template(creating))
            for section in creating where !fm.sections.contains(section) {
                fm = FrontMatter(fm.edits(section: section, enabled: true).apply(to: fm.text))
            }
            fm = FrontMatter(change(fm).apply(to: fm.text))
            do {
                try Data(fm.text.utf8).write(to: frontMatterURL, options: .atomic)
            } catch {
                statusBar.flash("Can't write \(FrontMatter.fileName): \(error.localizedDescription)")
                NSSound.beep()
                return
            }
            if let include = FrontMatter.includeEdit(root: score.root.text) {
                applyText([include], to: score.root, name: "Include \(FrontMatter.fileName)")
            }
            statusBar.flash("Wrote \(FrontMatter.fileName); \(score.root.displayName) includes it before the score")
        }
        refreshScoreSetup()
    }

    /// Arrange mode for the legend (␣ f a, Score Setup › Legend). A file
    /// written before the legend could be arranged gets its layout and
    /// current definitions first, so the engraving carries the markers.
    func arrangeLegend(_ on: Bool) {
        guard on else {
            canvas.legendArranging = false
            scoreSetupPanel?.model.arrangingLegend = false
            updateHints()
            statusBar.flash("Done arranging the legend")
            return
        }
        guard let file = frontMatterFile, FrontMatter(file.text).sections.contains(.legend) else {
            statusBar.flash("No legend yet: Score Setup (⌘⇧U) › Legend adds one")
            return
        }
        let fm = FrontMatter(file.text)
        if fm.legendLayout == nil || !fm.upgradeEdits.isEmpty {
            editFrontMatter(name: "Arrange Legend") { fm in
                fm.legendLayout == nil ? fm.edits(legendLayout: .init()) : fm.upgradeEdits
            }
        }
        canvas.legendArranging = true
        scoreSetupPanel?.model.arrangingLegend = true
        canvas.revealLegend()
        updateHints()
        window?.makeFirstResponder(canvas)
        statusBar.flash("Arranging the legend: drag on the page (the hints show what each part does) · ⎋ done")
    }

    /// Writes a finished legend drag as one undoable edit.
    private func commitLegend(_ outcome: LegendArrangement.Outcome) {
        editFrontMatter(name: "Arrange Legend") { fm in
            var text = fm.edits(legendLayout: outcome.layout).apply(to: fm.text)
            if let (row, layout) = outcome.example {
                let next = FrontMatter(text)
                let items = next.legendItems
                if items.indices.contains(row) {
                    text = next.edits(legend: items[row].id, example: layout).apply(to: text)
                }
            }
            return EngravingSettingsDocument.span(from: Array(fm.text.utf8), to: Array(text.utf8))
        }
    }

    func refreshScoreSetup(force: Bool = false) {
        guard let panel = scoreSetupPanel, force || panel.isVisible else { return }
        let model = panel.model
        let setup = staffSetup
        model.staves = setup.staves
        model.fileNames = score.files.map(\.displayName)
        model.rootName = score.root.displayName
        let doc = EngravingSettingsDocument(root: score.root.text,
                                            others: score.files.dropFirst().map { (file: $0.displayName, text: $0.text) })
        model.header = Dictionary(uniqueKeysWithValues: FrontMatter.headerFields.map { ($0.key, doc.headerField($0.key)) })
        let fm = FrontMatter(frontMatterFile?.text ?? "")
        model.sections = fm.sections
        model.performanceDownload = fm.performanceDownload
        model.performanceOtherPlatforms = fm.performanceOtherPlatforms
        model.printsPerformanceDownload = fm.printsPerformanceDownload
        model.notesHeading = fm.heading(.notes)?.value ?? ""
        model.paragraphs = fm.sections.contains(.notes) ? fm.paragraphs?.values : []
        model.legendHeading = fm.heading(.legend)?.value ?? ""
        model.legendItems = fm.legendItems
        // What the instrumental music uses: Lexicon entries, then the score's own symbols.
        let front = frontMatterFile
        let music = score.files.filter { $0 !== front }
        let lex = Lexicon.load(Lexicon.standardScopes(project: score.url.deletingLastPathComponent()))
        var seen = Set<String>()
        var candidates: [ScoreSetupModel.Candidate] = []
        for use in music.flatMap({ LexiconUse.find(in: $0.text) }) where seen.insert(use.id).inserted {
            guard let entry = lex.entries[use.id]?.entry else { continue }
            let item = entry.legendItem
            candidates.append(.init(id: use.id, title: item.title, detail: "Lexicon entry \(use.id)", printed: true, item: item))
        }
        let names = music.map(\.displayName)
        for c in LegendScan.candidates(files: music.map(\.text)) where seen.insert(c.id).inserted {
            let place = names.indices.contains(c.file) ? "\(names[c.file]):\(c.line)" : ""
            candidates.append(.init(id: c.id, title: c.title, detail: "\(c.invocation) · \(c.staff) · \(place) · \(c.uses)×",
                                    printed: c.printed, item: c.legendItem))
        }
        model.candidates = candidates
    }
}

// MARK: - Stopping the agent

extension DocumentWindowController {
    /// An agent is carrying out a lens request or finishing a patch migration.
    var agentWorking: Bool { agentHandle != nil || requestRunning }

    // MARK: Answers

    /// An agent's answer to a question (`answer_user`), over the score; a
    /// follow-up goes back to the same agent, in the same conversation.
    func showAnswer(title: String, markdown: String, patchAgent: Bool) {
        guard let window else { return }
        answerPanel?.dismiss()
        let panel = AnswerPanel(title: title, markdown: markdown) { [weak self] question in
            self?.askFollowUp(question, patchAgent: patchAgent)
        }
        answerPanel = panel
        NSApp.requestUserAttention(.informationalRequest)
        panel.present(over: window)
    }

    private func askFollowUp(_ question: String, patchAgent: Bool) {
        if patchAgent, let last = lastPatchRequest {
            runPatchRequest(question, agent: last.agent, patch: last.patch, context: last.context, general: last.general)
        } else if let last = lastGraphicsRequest {
            runRequest(question, agent: last.agent, context: last.context, target: last.target)
        } else {
            statusBar.flash("No agent conversation to follow up")
        }
    }

    // MARK: Queued requests

    private func queueAgentRequest(_ request: String, run: @escaping () -> Void) {
        let short = request.count > 28 ? String(request.prefix(27)) + "…" : request
        queuedRequests.append((short, run))
        let n = queuedRequests.count
        statusBar.flash("Queued “\(short)”: \(n == 1 ? "it runs next" : "\(n) waiting") · ⌘⌥. stops them all")
        updateStatus()
    }

    /// The next waiting request, once nothing is working.
    private func runNextQueuedRequest() {
        guard !agentWorking, !queuedRequests.isEmpty else { return }
        let next = queuedRequests.removeFirst()
        AgentLog.Run(kind: .graphics, id: "queue").log("dequeue", "Starting queued request “\(next.label)”"
            + (queuedRequests.isEmpty ? "" : " (\(queuedRequests.count) still waiting)"))
        next.run()
    }

    private func dropQueuedRequests(because reason: String?) {
        let n = queuedRequests.count
        guard n > 0 else { return }
        queuedRequests.removeAll()
        AgentLog.Run(kind: .graphics, id: "queue").log("drop", "Dropped \(n) queued request\(n == 1 ? "" : "s")" + (reason.map { ": \($0)" } ?? ""), level: .warning)
        if let reason { statusBar.flash("Dropped \(n) queued request\(n == 1 ? "" : "s"): \(reason)") }
        updateStatus()
    }

    /// Cancels whatever the agent is doing (⌘⌥., the status bar's
    /// Stop). A lens request is interrupted and its conversation kept, so
    /// the next request resumes it; a patch migration's process is ended.
    /// Files it already changed stay changed: ␣ e z puts them back.
    func stopAgent() {
        // Stopping also stops what was waiting.
        if !queuedRequests.isEmpty { dropQueuedRequests(because: nil) }
        if let h = agentHandle {
            AgentLog.Run(kind: .refactor, id: "user").log("stop", "Stopped by the user", level: .warning)
            h.stop()
            statusBar.flash("Stopping the agent… (␣ e z undoes what it changed)")
        } else if requestRunning {
            AgentLog.Run(kind: .graphics, id: "user").log("stop", "Stopped by the user", level: .warning)
            requestSession?.interrupt()
            patchSession?.interrupt()
            statusBar.flash("Stopping the agent… (␣ e z undoes what it changed)")
        } else {
            statusBar.flash("No agent is working")
        }
    }
}

// MARK: - Provider problems

extension DocumentWindowController {
    /// The model's provider refused the request (a usage limit, no credit,
    /// a bad key) or went quiet. HIG Alerts: the user must act, so it is an
    /// alert on the window, not a flash in the status bar, with the action
    /// that fixes it most often: choosing another model.
    func showProviderProblem(_ agent: AgentRun, _ message: String, changed: Bool) {
        statusBar.flash("\(agent.harness.title) couldn't finish: see the alert")
        guard let window else { return }
        let alert = AgentDialog()
        alert.messageText = "\(agent.harness.title) couldn't carry out the request"
        alert.informativeText = message + (changed ? "\n\nIt changed files before it stopped: ␣ e z puts them back." : "")
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { SettingsWindowController.shared.show() }
        }
    }
}

extension DocumentWindowController {
    /// Deploy Patch (␣ s p): one sheet from choosing a build to its result
    /// (`PerformanceDeploymentSheet`).
    private func deployPatch() {
        guard !deploymentRunning else { statusBar.flash("A performance app deployment is already running"); return }
        if hasPendingNoteInput { afterNoteInput { [weak self] in self?.deployPatch() }; return }
        guard let window, window.attachedSheet == nil else { return }
        let project = score.url.deletingLastPathComponent()
        let builds = PerformanceDeployment.savedBuilds(for: project)
        guard !builds.isEmpty || (score.patchURL != nil && score.cueSheet != nil && score.timingLog != nil) else {
            statusBar.flash("Create a patch and engrave the score before deploying")
            return
        }
        let sheet = PerformanceDeploymentSheet()
        deploymentSheet = sheet
        sheet.savedBuilds = { PerformanceDeployment.savedBuilds(for: project) }
        sheet.onClose = { [weak self] in self?.deploymentSheet = nil }
        sheet.prepare = { [weak self] repositoryName, progress in
            guard let self else { throw CancellationError() }
            return try await self.prepareDeployment(repositoryName, progress: progress)
        }
        sheet.publish = { [weak self] prepared, panel, progress in
            guard let self else { throw CancellationError() }
            return try await self.publishDeployment(prepared, on: panel, progress: progress)
        }
        sheet.present(on: window, defaultName: score.url.deletingPathExtension().lastPathComponent + "-performance")
    }

    private func prepareDeployment(_ repositoryName: String, progress: @escaping @MainActor (String) -> Void) async throws -> PerformanceDeployment.Prepared {
        guard let patch = score.patchURL, let sheet = score.cueSheet, let log = score.timingLog else {
            throw PatchContract.Failure("Create a patch and engrave the score before deploying.")
        }
        deploymentRunning = true
        defer { deploymentRunning = false }
        progress("Exporting the score’s systems…")
        // Let the sheet draw the stage before the export takes the main thread.
        await Task.yield()
        let (systems, data) = try PerformanceScoreExport.systems(pages: score.pages, log: log)
        let project = score.url.deletingLastPathComponent()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let localSC = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/installer/sc-headless/SuperCollider.app")
        let bundledSC = URL(fileURLWithPath: SuperColliderToolchain.bundled).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let runtime = [bundledSC, localSC].first { SuperColliderToolchain.isHeadless($0.appendingPathComponent("Contents/MacOS/sclang").path) }
        guard let runtime else { throw PatchContract.Failure("Install Pondside's headless SuperCollider runtime before deploying.") }
        let swiftc = home.appendingPathComponent(".swiftly/bin/swiftc").path
        let compiler = FileManager.default.isExecutableFile(atPath: swiftc) ? swiftc : "/usr/bin/swiftc"
        let destination = try PerformanceDeployment.nextBuild(for: project)
        let relativePatch = String(patch.path.dropFirst(project.path.count + 1))
        let title = score.url.deletingPathExtension().lastPathComponent
        guard let playerSource = Bundle.module.url(forResource: "Player.swift", withExtension: "txt", subdirectory: "Performance") else { throw PatchContract.Failure("Performance player source is missing") }
        let bundledPlayer = Bundle.main.resourceURL?.appendingPathComponent("PerformancePlayer")
        let playerExecutable = bundledPlayer.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
        let icon = Bundle.module.url(forResource: "PlayerIcon", withExtension: "icns", subdirectory: "Performance")
        let report: @Sendable (String) -> Void = { text in Task { @MainActor in progress(text) } }
        return try await Task.detached {
            let manifest = PerformanceDeployment.Manifest(title: title, repository: "unpublished/" + repositoryName, patch: relativePatch, sheet: sheet, systems: systems)
            return try PerformanceDeployment.prepare(project: project, patch: patch, manifest: manifest, systems: data, playerSource: playerSource, headlessApp: runtime, destination: destination, swift: compiler, playerExecutable: playerExecutable, icon: icon, progress: report)
        }.value
    }

    private func publishDeployment(_ prepared: PerformanceDeployment.Prepared, on panel: NSWindow, progress: @escaping @MainActor (String) -> Void) async throws -> PerformanceDeployment.Prepared {
        deploymentRunning = true
        defer { deploymentRunning = false }
        let name = prepared.repository.split(separator: "/").last.map(String.init) ?? prepared.repository
        progress("Connecting to GitHub…")
        let user = try await GitHubLogin().authenticate(on: panel)
        progress("Preparing the release for \(user)/\(name)…")
        let prepared = try await Task.detached {
            try PerformanceDeployment.assignRepository(user + "/" + name, to: prepared)
        }.value
        progress("Uploading the app, score and sounds…")
        try await Task.detached { try PerformanceDeployment.publish(prepared, visibility: "public") }.value
        progress("Adding the download to the score’s cover…")
        editFrontMatter(name: "Add Performance Download", creating: [.cover]) { $0.edits(performanceDownload: prepared.downloadURL, otherPlatforms: prepared.guideURL, enabled: true) }
        score.flushPendingSaves()
        statusBar.flash("Performance app released")
        return prepared
    }
}
