// Sends one command to every window of running offscreen dev-channel HerdrView builds (`DevCommand` in
// Sources/HerdrViewUI/Shell/DevCommands.swift lists the commands). Release builds and visible dev builds ignore it.
// Usage: swift scripts/dev-command.swift <command> [argument]
//   DEV_COMMAND_TARGET=<bundle id> limits the command to the dev build with that bundle identifier, e.g. the copy of
//   scripts/e2e-session.sh (dev.herdrview.HerdrView.dev.e2e.<session>).
//   e.g. swift scripts/dev-command.swift toggleSidebar; swift scripts/dev-command.swift selectAgent 1
import Foundation

let words = CommandLine.arguments.dropFirst()
guard !words.isEmpty else {
    FileHandle.standardError.write(Data("usage: swift scripts/dev-command.swift <command> [argument]\n".utf8))
    exit(2)
}
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("dev.herdrview.dev.command"), object: words.joined(separator: " "),
    userInfo: ProcessInfo.processInfo.environment["DEV_COMMAND_TARGET"].map { ["target": $0] },
    deliverImmediately: true
)
