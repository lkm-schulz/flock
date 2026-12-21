import AppKit
import FlockKit
import SwiftTerm

@MainActor
final class AgentTerminal: NSWindow {
    private static var windows = Set<AgentTerminal>()
    private let terminal = LocalProcessTerminalView(frame: .zero)

    static func open(_ provider: Provider, _ arguments: [String], directory: String) throws {
        let executable = try AgentCLI.executable(provider)
        let window = AgentTerminal(contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
                                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.insert(window)
        window.title = provider.name
        window.contentView = window.terminal
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(window.terminal)
        // SwiftTerm defaults omit PATH and provider-specific configuration homes.
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["PWD"] = directory
        window.terminal.startProcess(executable: executable, args: arguments,
                                     environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: directory)
    }

    override func close() {
        terminal.terminate()
        super.close()
        Self.windows.remove(self)
    }
}
