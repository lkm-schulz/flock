import AgentKit
import SwiftUI

/// Commands a stopped subagent left running, for the dialog that asks whether to stop them.
struct LeftoverShells {
    let session: any AgentSession
    let subagent: Subagent
    let shells: [BackgroundShell]

    /// Commands the dialog names; the message counts the others.
    static let listed = 5

    var title: String { shells.count == 1 ? "Stop the running command?" : "Stop \(shells.count) running commands?" }
    var stopLabel: String { shells.count == 1 ? "Stop Command" : "Stop Commands" }

    var message: String {
        var lines = shells.prefix(Self.listed).map(\.title)
        if shells.count > Self.listed { lines.append("and \(shells.count - Self.listed) more") }
        return "The subagent stopped, but left \(shells.count == 1 ? "this command" : "these commands") running:\n\n"
            + lines.joined(separator: "\n")
    }
}

extension View {
    /// Asks whether to stop the commands in `leftover`; `stop` runs only on the explicit choice.
    func leftoverShellsDialog(_ leftover: Binding<LeftoverShells?>, stop: @escaping (LeftoverShells) -> Void) -> some View {
        confirmationDialog(
            leftover.wrappedValue?.title ?? "", isPresented: Binding { leftover.wrappedValue != nil } set: { if !$0 { leftover.wrappedValue = nil } },
            presenting: leftover.wrappedValue
        ) { shells in
            Button(shells.stopLabel, role: .destructive) { stop(shells) }
            Button("Keep Running", role: .cancel) {}
        } message: { shells in
            Text(shells.message)
        }
    }
}
