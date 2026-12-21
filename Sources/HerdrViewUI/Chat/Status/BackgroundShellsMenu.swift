import AgentKit
import SwiftUI

/// Status line item `2 shells` for the background shell commands of the main session that still run; its menu lists
/// them in start order with their elapsed time, and choosing one opens its output file. With `stop` (capability
/// `stopBackgroundShells`), each shell is a submenu with Open Output and Stop, and Stop All ends a menu of several. Empty
/// without running shells.
struct BackgroundShellsMenu: View {
    let shells: [BackgroundShell]
    let openOutput: (BackgroundShell) -> Void
    var stop: ((BackgroundShell) -> Void)?
    var stopAll: (() -> Void)?

    var body: some View {
        if !shells.isEmpty {
            // Elapsed times tick only while a shell runs, so the settled chat stays idle.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Menu {
                    ForEach(shells) { shell in
                        if let stop {
                            Menu {
                                if shell.outputFile != nil { Button("Open Output") { openOutput(shell) } }
                                Button("Stop") { stop(shell) }
                            } label: {
                                Text(shell.title)
                                Text(Self.elapsed(shell, now: context.date))
                            }
                        } else {
                            Button { openOutput(shell) } label: {
                                Text(shell.title)
                                Text(Self.subtitle(shell, now: context.date))
                            }
                            .disabled(shell.outputFile == nil)
                        }
                    }
                    if let stopAll, shells.count > 1 {
                        Divider()
                        Button("Stop All", action: stopAll)
                    }
                } label: {
                    Label(shells.count == 1 ? "1 shell" : "\(shells.count) shells", systemImage: "terminal")
                        .labelStyle(CompactLabelStyle())
                }
                .menuStyle(.button)
                .buttonStyle(HoverButtonStyle())
                .menuIndicator(.hidden)
                // Same typography as the status line items beside it.
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .help(stop == nil ? "Background shell commands; choose one to open its output" : "Background shell commands")
            }
        }
    }

    /// `Running 2m 31s · Open Output`.
    private static func subtitle(_ shell: BackgroundShell, now: Date) -> String {
        shell.outputFile == nil ? elapsed(shell, now: now) : "\(elapsed(shell, now: now)) · Open Output"
    }

    /// `Running 2m 31s`.
    private static func elapsed(_ shell: BackgroundShell, now: Date) -> String {
        shell.elapsedMilliseconds(at: now).map { "Running \(StatusFormat.duration($0))" } ?? "Running"
    }
}
