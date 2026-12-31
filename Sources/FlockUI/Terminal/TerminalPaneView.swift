import AppKit
import Carbon.HIToolbox
import HerdrKit
import OSLog
import PerfKit
import SwiftTerm
import SwiftUI
import TerminalKit
import ThemeKit

/// Live, interactive mirror of one Herdr pane over a control `TerminalFeed`.
///
/// Sizing policy (docs/design-rationale.md): the mirror resizes the pane to the grid that fits the split and follows every
/// split resize; closing the mirror restores the pane size. Herdr allows one control client per pane, so control
/// follows focus (`TerminalControlLeases`): only the mirror in the split controlling the pane holds the control
/// session; other mirrors of the pane observe read-only at their own size ("View Only").
public struct TerminalPaneView: View {
    let pane: PaneID
    /// The split of this mirror controls the pane in its window (`SplitLayout.controls`).
    let controlsPane: Bool
    /// The window of this mirror is the key window of the active app; its mirror then claims control from other windows.
    let attended: Bool
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme
    @State private var mirror = TerminalMirror()
    private var nativeAgent: String?
    private var attach: TerminalAttachment?
    @State private var local: AttachedTerminalView?
    @State private var localProblem: TerminalMirror.Problem?
    @State private var localSize: TerminalSize?
    @State private var generation = 0
    /// The user accepted that the pane keeps the window size after closing, because its size could not be measured.
    @State private var allowsUnrestorableResize = false
    /// Grid an observer renders at; follows the split size after it settles.
    @State private var observerGrid: TerminalSize?

    public init(pane: PaneID, controlsPane: Bool = true, attended: Bool = false) {
        self.pane = pane
        self.controlsPane = controlsPane
        self.attended = attended
    }

    package init(pane: PaneID, controlsPane: Bool, attended: Bool, nativeAgent: String? = nil, attach: @escaping TerminalAttachment) {
        self.init(pane: pane, controlsPane: controlsPane, attended: attended)
        self.nativeAgent = nativeAgent
        self.attach = attach
    }

    public var body: some View {
        let leases = services.terminalControl
        let observing = !controlsPane || !leases.mayControl(pane, mirror.id)
        VStack(spacing: 0) {
            header(observing: observing)
            Divider()
            ZStack {
                // The placeholder background is translucent or absent, so the stale screen would show through it.
                if attach == nil {
                    TerminalMirrorRepresentable(mirror: mirror).opacity(mirror.problem == nil ? 1 : 0)
                } else if let local {
                    AttachedTerminal(terminal: local, theme: services.theme, observing: observing)
                        .id(ObjectIdentifier(local))
                        .background(services.theme.splitBackground(dark: colorScheme == .dark))
                } else if localProblem == nil {
                    ProgressView()
                }
                if let problem = localProblem ?? mirror.problem { problemView(problem) }
            }
        }
        // Covers the header and the area under the toolbar; the mirror container paints the rest.
        .toolbarBandBacking(services.theme.splitBackground(dark: colorScheme == .dark))
        .task(id: SessionKey(
            pane: pane, generation: generation, observing: observing, allowsUnrestorableResize: allowsUnrestorableResize,
            observerGrid: observing ? observerGrid : nil
        )) {
            if let attach {
                await runAttachment(attach, observing: observing, leases: leases)
            } else if !observing {
                guard leases.acquire(pane, for: mirror.id) else { return }
                await leases.awaitClosedSessions(of: pane)
                let close = await mirror.runControl(
                    pane: pane, factory: services.terminals, allowsUnrestorableResize: allowsUnrestorableResize
                )
                leases.release(pane, by: mirror.id, closing: close)
            } else if let observerGrid {
                await mirror.runObserver(pane: pane, factory: services.terminals, size: observerGrid)
            }
        }
        .task(id: mirror.fittingGrid) {
            guard attach == nil else { return }
            // Each observer reopen redraws the screen; wait until a split drag settles.
            if observerGrid != nil { try? await Task.sleep(for: .milliseconds(300)) }
            if !Task.isCancelled { observerGrid = mirror.fittingGrid }
        }
        .onChange(of: controlsPane && attended, initial: true) { _, claims in
            if claims { leases.claim(pane, for: mirror.id) } else { leases.withdraw(pane, by: mirror.id) }
        }
        .onAppear { PaneSwitchProbe.appeared(pane) }
        .onDisappear { leases.withdraw(pane, by: mirror.id) }
        .onChange(of: services.theme, initial: true) { _, theme in
            if attach == nil { mirror.apply(theme: theme, scheme: colorScheme) }
        }
        .onChange(of: colorScheme) { _, scheme in
            if attach == nil { mirror.apply(theme: services.theme, scheme: scheme) }
        }
    }

    private func runAttachment(_ attach: TerminalAttachment, observing: Bool, leases: TerminalControlLeases) async {
        if !observing {
            guard leases.acquire(pane, for: mirror.id) else { return }
            await leases.awaitClosedSessions(of: pane)
        }
        var closing: Task<Void, Never>?
        defer {
            if !observing { leases.release(pane, by: mirror.id, closing: closing) }
        }
        guard !Task.isCancelled else { return }
        localProblem = nil
        localSize = nil
        do {
            let command = try attach(observing)
            let view = AttachedTerminalView(frame: .zero)
            view.launch = command
            local = view
            for await event in view.events {
                guard !Task.isCancelled, local === view else { break }
                switch event {
                case .size(let size): localSize = size
                case .closed(let reason):
                    localProblem = .init(title: "Terminal disconnected", reason: reason, sizeUnknown: false)
                }
            }
            if local === view { local = nil }
            closing = view.stop()
        } catch {
            localProblem = .init(title: "Couldn't open terminal", reason: error.localizedDescription, sizeUnknown: false)
        }
    }

    private func header(observing: Bool) -> some View {
        HStack {
            if let nativeAgent {
                Text("Exit \(nativeAgent) to return to chat").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if let size = localSize ?? mirror.gridSize {
                Text("\(size.columns)×\(size.rows)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    .help("Pane \(pane.rawValue): \(size.columns) columns, \(size.rows) rows")
            }
            Spacer(minLength: 8)
            if observing {
                Label("View Only", systemImage: "eye")
                    .lineLimit(1)
                    .font(.caption).foregroundStyle(.secondary)
                    .help(controlsPane
                        ? "Another window controls this pane; this one takes control when you use this window"
                        : "The focused split controls this pane; this split takes control when you focus it")
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 26)
    }

    @ViewBuilder private func problemView(_ problem: TerminalMirror.Problem) -> some View {
        ContentUnavailableView {
            Label(problem.title, systemImage: "terminal")
        } description: {
            Text(problem.reason)
        } actions: {
            if problem.sizeUnknown && !allowsUnrestorableResize {
                Button("Open Anyway") { allowsUnrestorableResize = true }
                    .help("The pane keeps the size of this split after the mirror closes")
            }
            Button("Reconnect") { generation += 1 }
        }
        // The split column paints the strip column beside the terminal (`SplitDock.inset`).
        .splitPlaceholder(edges: [.top, .bottom, .trailing])
    }
}

private struct SessionKey: Hashable {
    let pane: PaneID
    let generation: Int
    let observing: Bool
    let allowsUnrestorableResize: Bool
    let observerGrid: TerminalSize?
}

/// State of one mirror: the feed, the SwiftTerm view, and the serial input queue.
@MainActor @Observable
final class TerminalMirror {
    struct Problem {
        let title: String
        let reason: String
        /// The pane size could not be measured, so the pane size could not be restored after closing.
        let sizeUnknown: Bool
    }

    /// Identity of this mirror for `TerminalControlLeases`.
    @ObservationIgnored let id = UUID()
    private(set) var problem: Problem?
    private(set) var gridSize: TerminalSize?
    /// Grid that fits the view at the theme font; nil before the first layout.
    private(set) var fittingGrid: TerminalSize?
    @ObservationIgnored lazy var container: TerminalMirrorContainer = {
        let container = TerminalMirrorContainer()
        container.onInput = { [weak self] input in
            if Self.isInteraction(input) { self?.onInteraction?() }
            self?.inputs?.yield(input)
        }
        container.onFitGrid = { [weak self] size in self?.fitGridChanged(size) }
        return container
    }()
    @ObservationIgnored private var feed: (any TerminalFeed)?
    @ObservationIgnored private var inputs: AsyncStream<TerminalInput>.Continuation?
    @ObservationIgnored private var requested: TerminalSize?
    /// Called on typed input and mouse presses, not on scrolling or pointer motion (`PaneInteraction`).
    @ObservationIgnored var onInteraction: (() -> Void)?

    /// Opens a control feed at the size of the view, follows view resizes, and mirrors frames until the task is
    /// cancelled or the session ends. Returns the close of the feed, nil when no feed opened.
    func runControl(
        pane: PaneID, factory: any TerminalFeedFactory, allowsUnrestorableResize: Bool
    ) async -> Task<Void, Never>? {
        problem = nil
        guard let size = await firstFittingGrid() else { return nil }
        let feed: any TerminalFeed
        let opening = Perf.begin("terminal.open", .terminal)
        do {
            defer { Perf.end(opening) }
            feed = try await factory.open(
                pane: pane, control: true, size: size, allowsUnrestorableResize: allowsUnrestorableResize
            )
        } catch {
            var sizeUnknown = false
            if case .unsupported = error as? TerminalError { sizeUnknown = !allowsUnrestorableResize }
            fail("Couldn't open terminal", error, sizeUnknown: sizeUnknown)
            return nil
        }
        requested = size
        let close = await mirror(feed, pane: pane)
        requested = nil
        return close
    }

    /// Opens a read-only observer rendering at `size` and mirrors frames until the task is cancelled or the session ends.
    func runObserver(pane: PaneID, factory: any TerminalFeedFactory, size: TerminalSize) async {
        problem = nil
        do {
            let opening = Perf.begin("terminal.open", .terminal)
            let feed = try await factory.open(pane: pane, control: false, size: size)
            Perf.end(opening)
            _ = await mirror(feed, pane: pane)
        } catch {
            fail("Couldn't open terminal", error, sizeUnknown: false)
        }
    }

    private func firstFittingGrid() async -> TerminalSize? {
        while fittingGrid == nil {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return nil }
        }
        return fittingGrid
    }

    private func fail(_ title: String, _ error: any Error, sizeUnknown: Bool) {
        problem = Problem(title: title, reason: error.localizedDescription, sizeUnknown: sizeUnknown)
    }

    /// Mirrors frames of `feed` until the task is cancelled or the session ends; returns the close of `feed`.
    private func mirror(_ feed: any TerminalFeed, pane: PaneID) async -> Task<Void, Never> {
        if Task.isCancelled { return Task { await feed.close() } }
        self.feed = feed
        let (stream, continuation) = AsyncStream.makeStream(of: TerminalInput.self)
        if feed.capabilities.contains(.input) { inputs = continuation }
        // One consumer keeps keystrokes in order; a Task per keystroke could reorder them.
        let writer = Task { [weak self] in
            for await input in stream {
                do { try await feed.send(input) } catch {
                    self?.fail("Couldn't send input", error, sizeUnknown: false)
                }
            }
        }
        do {
            var first = true
            for try await frame in feed.frames {
                // `terminal.frame.screen` runs to the commit of the run-loop pass that applied the frame: SwiftTerm
                // draws in `draw(_:)`, which a subclass outside its module cannot override (docs/design-rationale.md).
                let screen = Perf.begin("terminal.frame.screen", .terminal)
                let applying = Perf.begin("terminal.frame.apply", .terminal)
                container.apply(frame)
                Perf.end(applying, units: frame.emulatorBytes.count)
                MainRunLoop.afterCommit { Perf.end(screen) }
                if first {
                    first = false
                    PaneSwitchProbe.contentShown(pane)
                }
                gridSize = TerminalSize(columns: frame.columns, rows: frame.rows)
            }
            if !Task.isCancelled {
                problem = Problem(title: "Terminal closed", reason: "The Herdr session finished", sizeUnknown: false)
            }
        } catch {
            fail("Terminal closed", error, sizeUnknown: false)
        }
        continuation.finish()
        writer.cancel()
        inputs = nil
        self.feed = nil
        // Unstructured, so the size restore and graceful stop are not cut short by the cancelled view task.
        return Task { await feed.close() }
    }

    func apply(theme: ThemeKit.Theme, scheme: ColorScheme) {
        container.apply(
            palette: scheme == .dark ? theme.dark : theme.light, opacity: theme.backgroundOpacity, font: theme.codeFont
        )
    }

    private static func isInteraction(_ input: TerminalInput) -> Bool {
        switch input {
        case .bytes, .text: true
        case .scroll: false
        case let .mouse(event): event.action == .down
        }
    }

    private func fitGridChanged(_ size: TerminalSize) {
        if fittingGrid != size { fittingGrid = size }
        guard let feed, feed.capabilities.contains(.resize), size != requested else { return }
        requested = size
        Task { [weak self] in
            do { try await feed.resize(columns: size.columns, rows: size.rows) } catch {
                self?.fail("Couldn't resize pane", error, sizeUnknown: false)
            }
        }
    }
}

struct TerminalMirrorRepresentable: NSViewRepresentable {
    let mirror: TerminalMirror
    func makeNSView(context: Context) -> TerminalMirrorContainer { mirror.container }
    func updateNSView(_ view: TerminalMirrorContainer, context: Context) {
        let registrar = context.environment.keyViewRegistrar
        registrar?.register(view.terminal)
        view.windowModel = registrar?.model
        view.acceptsKeyboard = registrar.map { registrar in { registrar.hasKeyboardFocus() } } ?? { false }
        // SwiftTerm draws nothing while the window is occluded and catches up when the window becomes visible.
        view.terminal.suspendsRenderingWhenNotVisible = true
        mirror.onInteraction = context.environment.paneInteraction.map { interaction in { interaction() } }
    }
}

/// Hosts the SwiftTerm view at the natural size of its grid and places it in the bounds with `MirrorPlacement`.
///
/// The grid size always comes from the frames, never from the view size: SwiftTerm derives its grid from its frame, so
/// the terminal view keeps its natural frame and the scaling happens in `scaler` through a bounds transform.
final class TerminalMirrorContainer: NSView {
    var onInput: ((TerminalInput) -> Void)?
    /// Whether the split of this terminal has visible focus and shows this terminal. Typed and pasted bytes reach the
    /// pane only while true, whichever view held the keyboard; false until a split registers the terminal.
    var acceptsKeyboard: () -> Bool = { false }
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.flock.Flock", category: "keyboard")
    /// Called on each layout with the grid that fits the bounds.
    var onFitGrid: ((TerminalSize) -> Void)?

    let terminal = MirrorTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200), font: nil)
    private let scaler = NSView()
    weak var windowModel: WindowModel?
    private var scrollMonitor: Any?
    private var keyMonitor: Any?
    private var scrolling = ScrollAccumulator()
    private var grid: TerminalSize { terminal.grid }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // A grid briefly larger than the view (until the pane resize lands) is clipped, not drawn over neighbours.
        layer?.masksToBounds = true
        addSubview(scaler)
        scaler.addSubview(terminal)
        terminal.terminalDelegate = self
        // Mouse reports go to Herdr as `terminal.mouse` (see `MirrorTerminalView`); SwiftTerm keeps local selection.
        terminal.allowMouseReporting = false
        terminal.onMouse = { [weak self] event in self?.onInput?(.mouse(event)) }
        terminal.resize(cols: grid.columns, rows: grid.rows)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var isFlipped: Bool { true }

    /// Grid that fits the bounds at the current font, or nil before the first layout.
    var fittingGrid: TerminalSize? {
        let cell = terminal.cellSize
        guard bounds.width > 0, bounds.height > 0, cell.width > 0, cell.height > 0 else { return nil }
        return TerminalSize(
            columns: max(Int(bounds.width / cell.width), 2), rows: max(Int(bounds.height / cell.height), 1)
        )
    }

    func apply(_ frame: TerminalFrame) {
        let size = TerminalSize(columns: frame.columns, rows: frame.rows)
        if size != grid, size.columns > 0, size.rows > 0 {
            terminal.grid = size
            terminal.resize(cols: frame.columns, rows: frame.rows)
            enableBracketedPaste()
            needsLayout = true
        }
        terminal.feed(byteArray: ArraySlice(frame.emulatorBytes))
    }

    /// Herdr frames never carry terminal modes and the control session has no paste message, so the mirror cannot
    /// know whether the pane app asked for bracketed paste. Shells and editors in Herdr panes do, and an unbracketed
    /// multi-line paste runs each line in a shell, so pastes are always bracketed. `resize` resets modes, so this runs
    /// again after each grid change.
    private func enableBracketedPaste() {
        terminal.feed(text: "\u{1B}[?2004h")
    }

    /// `opacity` below 1 makes the default background translucent. The container layer is then its only painter, so
    /// the terminal and the letterbox around it share one color; the terminal draws a clear default background.
    /// Text and explicit cell backgrounds stay opaque.
    func apply(palette: ThemePalette, opacity: Double, font: FontSpec) {
        let background = NSColor(palette.background)
        terminal.apply(palette: palette, opacity: opacity, font: font)
        layer?.backgroundColor = background.withAlphaComponent(opacity).cgColor
        needsLayout = true
    }

    /// Terminal font for `spec`: the named family, else the monospaced system font.
    static func font(_ spec: FontSpec) -> NSFont {
        let size = CGFloat(spec.size)
        return spec.family.flatMap { NSFont(name: $0, size: size) } ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    override func layout() {
        super.layout()
        if let grid = fittingGrid { onFitGrid?(grid) }
        // Half a point of slack keeps SwiftTerm from rounding the grid one row or column down.
        var natural = terminal.getOptimalFrameSize().size
        natural.width += 0.5
        natural.height += 0.5
        if terminal.frame.size != natural { terminal.frame = NSRect(origin: .zero, size: natural) }
        scaler.frame = MirrorPlacement.frame(natural: natural, bounds: bounds.size)
        scaler.bounds = NSRect(origin: .zero, size: natural)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        scrollMonitor = nil
        keyMonitor = nil
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.firstResponder === self.terminal else { return event }
            return self.terminal.sendEditingKey(event) ? nil : event
        }
        // SwiftTerm `scrollWheel` is not overridable and scrolls its local buffer, which holds only the frames of
        // the visible screen; scrolling goes to Herdr, which routes it to the pane app or its scrollback.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            // Let AppKit route the wheel to the switcher above the terminal.
            if self.windowModel?.sessionSwitcher != nil { return event }
            self.scroll(event)
            return nil
        }
    }

    private func scroll(_ event: NSEvent) {
        guard let step = scrolling.add(
            delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, lineHeight: terminal.cellSize.height
        ) else { return }
        onInput?(.scroll(step.direction, lines: step.lines, at: terminal.cell(at: event)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(terminal)
        super.mouseDown(with: event)
    }
}

extension TerminalMirrorContainer: TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard acceptsKeyboard() else {
            // Keyboard focus moves away from a split without focus first, so a drop means that move did not happen.
            Self.log.error("Dropped \(data.count) typed bytes: the terminal split has no keyboard focus")
            return
        }
        onInput?(.bytes(Data(data)))
    }
    /// The grid size follows the frames; this view never resizes the feed from SwiftTerm.
    ///
    /// SwiftTerm refits its grid to its frame on its own, for example when the font changes. Such a grid no longer
    /// matches the Herdr grid of the frames, so the view puts the Herdr grid back; the next layout then asks Herdr for
    /// the grid that fits the bounds at the new cell size.
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard TerminalSize(columns: newCols, rows: newRows) != grid else { return }
        terminal.resize(cols: grid.columns, rows: grid.rows)
        enableBracketedPaste()
        needsLayout = true
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// SwiftTerm view that reports mouse buttons and drags to Herdr and keeps local selection.
///
/// Herdr encodes each report for the pane app and drops it unless the app enabled a matching mouse mode, so the view
/// reports every event without knowing the mode. Local selection runs as well, because the mode is unknown here: in a
/// shell a drag selects text, in an app that tracks the mouse the app also receives the drag. Shift keeps an event
/// local, as in Ghostty and SwiftTerm.
final class MirrorTerminalView: TerminalView, SplitKeyView {
    var onMouse: ((TerminalMouseEvent) -> Void)?
    var joinedWindow: (@MainActor () -> Void)?
    /// Grid of this view; SwiftTerm does not expose the size of its grid on macOS.
    var grid = TerminalSize(columns: 80, rows: 24)
    private var lastDrag: TerminalCell?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { joinedWindow?() }
    }

    /// Copies the selection without the row padding of Herdr frames.
    override func copy(_ sender: Any) {
        copySelection()
    }

    /// Size of one cell in points.
    var cellSize: CGSize {
        let natural = getOptimalFrameSize().size
        return CGSize(width: natural.width / CGFloat(grid.columns), height: natural.height / CGFloat(grid.rows))
    }

    /// Cell under the pointer of `event`, clamped to the grid.
    func cell(at event: NSEvent) -> TerminalCell {
        let point = convert(event.locationInWindow, from: nil)
        let cell = cellSize
        // Same origin as SwiftTerm hit testing: rows count down from the top of the frame.
        return grid.cell(x: point.x, yFromTop: frame.height - point.y, cellWidth: cell.width, cellHeight: cell.height)
    }

    override func mouseDown(with event: NSEvent) {
        report(.down, .left, event)
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        report(.drag, .left, event)
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        report(.up, .left, event)
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        report(.down, .right, event)
        super.rightMouseDown(with: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        report(.drag, .right, event)
        super.rightMouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        report(.up, .right, event)
        super.rightMouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { report(.down, .middle, event) }
        super.otherMouseDown(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2 { report(.drag, .middle, event) }
        super.otherMouseDragged(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { report(.up, .middle, event) }
        super.otherMouseUp(with: event)
    }

    private func report(_ action: TerminalMouseEvent.Action, _ button: TerminalMouseEvent.Button, _ event: NSEvent) {
        let cell = cell(at: event)
        if action == .drag {
            // Terminals report motion once per cell, not per pointer event.
            guard cell != lastDrag else { return }
            lastDrag = cell
        } else {
            lastDrag = nil
        }
        let flags = event.modifierFlags
        guard !flags.contains(.shift) else { return }
        var modifiers: TerminalMouseEvent.Modifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        onMouse?(TerminalMouseEvent(action, button: button, at: cell, modifiers: modifiers))
    }
}

private extension NSColor {
    convenience init(_ color: RGBAColor) {
        self.init(srgbRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }
}

/// Where the mirrored grid sits in its view, in flipped view coordinates: shrunk to fit when larger than the view
/// (only until the pane resize to the view size lands, or for an observer of a larger pane), centred horizontally and
/// top-aligned.
enum MirrorPlacement {
    static func frame(natural: CGSize, bounds: CGSize) -> CGRect {
        guard natural.width > 0, natural.height > 0 else { return .zero }
        let scale = min(1, bounds.width / natural.width, bounds.height / natural.height)
        let shown = CGSize(width: natural.width * scale, height: natural.height * scale)
        return CGRect(x: ((bounds.width - shown.width) / 2).rounded(.down), y: 0, width: shown.width, height: shown.height)
    }
}

extension TerminalView {
    func apply(palette: ThemePalette, opacity: Double, font: FontSpec) {
        let background = NSColor(palette.background)
        nativeBackgroundColor = opacity < 1 ? background.withAlphaComponent(0) : background
        // Font smoothing assumes an opaque background; over a clear one it thins dark text until it is barely legible.
        fontSmoothing = opacity >= 1
        nativeForegroundColor = NSColor(palette.foreground)
        caretColor = NSColor(palette.accent)
        selectedTextBackgroundColor = NSColor(palette.accent).withAlphaComponent(0.35)
        let resolved = TerminalMirrorContainer.font(font)
        if self.font != resolved { self.font = resolved }
    }

    func copySelection() {
        guard let selection = getSelection() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TerminalText.copyable(selection), forType: .string)
    }

    /// Sends a macOS editing shortcut (Command-Backspace, Option-Left, Shift-Return, ...) as line editor bytes
    /// (`TerminalEditingKeys`) and returns true; returns false for any other key.
    ///
    /// SwiftTerm maps these keys to text system commands and sends nothing for most of them, and its `keyDown` is not
    /// open, so `TerminalMirrorContainer` calls this from a key monitor. A menu item with the same shortcut wins, and
    /// keys during an input method preedit stay with the input method.
    func sendEditingKey(_ event: NSEvent) -> Bool {
        guard !hasMarkedText(), let key = TerminalView.editingKey(event.keyCode),
              let bytes = TerminalEditingKeys.bytes(for: key, modifiers: TerminalView.modifiers(event.modifierFlags)) else {
            return false
        }
        if event.modifierFlags.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        send(bytes)
        return true
    }

    private static func editingKey(_ keyCode: UInt16) -> TerminalEditingKeys.Key? {
        switch Int(keyCode) {
        case kVK_Delete: .backspace
        case kVK_ForwardDelete: .forwardDelete
        case kVK_LeftArrow: .leftArrow
        case kVK_RightArrow: .rightArrow
        case kVK_Return: .returnKey
        default: nil
        }
    }

    private static func modifiers(_ flags: NSEvent.ModifierFlags) -> TerminalEditingKeys.Modifiers {
        var modifiers: TerminalEditingKeys.Modifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        return modifiers
    }
}
