import SwiftTerm
import SwiftUI
import TerminalKit
import ThemeKit

package typealias TerminalAttachment = @MainActor (_ observing: Bool) throws -> (
    executable: String, arguments: [String], environment: [String]
)

struct AttachedTerminal: NSViewRepresentable {
    let terminal: AttachedTerminalView
    let theme: ThemeKit.Theme
    let observing: Bool

    func makeNSView(context: Context) -> AttachedTerminalView { terminal }

    func updateNSView(_ view: AttachedTerminalView, context: Context) {
        let registrar = context.environment.keyViewRegistrar
        registrar?.register(view)
        // The discovery sheet attaches outside a split and has no registrar.
        view.acceptsKeyboard = { [observing] in !observing && (registrar?.hasKeyboardFocus() ?? true) }
        view.interaction = context.environment.paneInteraction
        view.suspendsRenderingWhenNotVisible = !context.environment.drawsWhileOccluded
        let palette = context.environment.colorScheme == .dark ? theme.dark : theme.light
        view.apply(palette: palette, opacity: theme.backgroundOpacity, font: theme.codeFont)
    }
}

final class AttachedTerminalView: LocalProcessTerminalView, SplitKeyView {
    enum Event: Sendable {
        case size(TerminalSize)
        case closed(String)
    }

    var joinedWindow: (@MainActor () -> Void)?
    var acceptsKeyboard: () -> Bool = { false }
    var interaction: PaneInteraction?
    var launch: (executable: String, arguments: [String], environment: [String])?
    private let observer = AttachmentObserver()
    var events: AsyncStream<Event> { observer.events }
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        joinedWindow?()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.firstResponder === self, self.acceptsKeyboard() else { return event }
            return self.sendEditingKey(event) ? nil : event
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let launch, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        self.launch = nil
        processDelegate = observer
        let size = getWindowSize()
        observer.sizeChanged(source: self, newCols: Int(size.ws_col), newRows: Int(size.ws_row))
        startProcess(executable: launch.executable, args: launch.arguments, environment: launch.environment)
    }

    func stop() -> Task<Void, Never>? {
        launch = nil
        acceptsKeyboard = { false }
        interaction = nil
        guard process.running else { return nil }
        terminate()
        // Give the attach client time to drop its resize lease before the next mirror attaches.
        return Task {
            for _ in 0..<40 where process.running { try? await Task.sleep(for: .milliseconds(25)) }
        }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard acceptsKeyboard() else { return }
        interaction?()
        super.send(source: source, data: data)
    }

    override func copy(_ sender: Any) { copySelection() }
}

private final class AttachmentObserver: LocalProcessTerminalViewDelegate {
    let (events, continuation) = AsyncStream<AttachedTerminalView.Event>.makeStream()

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        continuation.yield(.size(TerminalSize(columns: newCols, rows: newRows)))
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        let reason = exitCode.map { "Terminal attachment exited with status \($0)" } ?? "Terminal attachment ended"
        continuation.yield(.closed(reason))
        continuation.finish()
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        continuation.yield(.closed(error.localizedDescription))
        continuation.finish()
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
}
