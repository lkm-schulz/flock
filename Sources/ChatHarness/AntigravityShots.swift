import AgentKit
@testable import AntigravityKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport
import ThemeKit

/// Screenshots of `ChatView` on an Antigravity pane, with `AntigravityIntegration` over a temporary gemini home holding
/// the recorded transcripts of `Tests/AntigravityKitTests/Fixtures` (run from the package root) and a captured
/// statusline: a tool turn, a command approval from the hook bridge, and a turn with a denied call, API errors and a
/// cancel. Laptop and large-display sizes, light and dark.
@MainActor
enum AntigravityShots {
    static let conversation = "6446158b-210f-44c0-979e-1316dee1d41f"
    static let fixtures = URL(filePath: "Tests/AntigravityKitTests/Fixtures")

    private enum Scene: String, CaseIterable {
        case conversation, approval, errors
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scene in Scene.allCases {
            for (sizeName, size) in Shots.sizes where scene == .conversation || sizeName == "laptop" {
                for dark in [false, true] {
                    let root = FileManager.default.temporaryDirectory.appending(path: "agy-shots-\(UUID().uuidString)")
                    defer { try? FileManager.default.removeItem(at: root) }
                    let integration: AntigravityIntegration
                    do {
                        integration = try prepare(scene, root: root)
                    } catch {
                        print("antigravity-shots: \(error); run from the package root")
                        exit(1)
                    }
                    let services = AppServices(
                        session: FakeHerdrSessionStore(snapshot: snapshot(working: scene == .approval)), commands: FakeHerdrCommands(),
                        agents: AgentRegistry([integration]), keymaps: FakeKeymapSource(),
                        terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
                        statuslines: InMemoryStatuslineStore(), markdown: TextKitMarkdownRenderer(), channel: .dev
                    )
                    services.start()
                    let url = directory.appending(path: "agy-\(scene.rawValue)-\(sizeName)-\(dark ? "dark" : "light").png")
                    Snapshot.write(
                        ChatView(pane: SampleChat.pane, expansion: RowExpansion(expandsByDefault: scene != .approval))
                            .environment(services),
                        size: size, dark: dark, to: url,
                        settle: .milliseconds(2500)
                    )
                    print(url.path)
                }
            }
        }
    }

    /// Gemini home with the scene's transcript and an installed setup, and a bridge with the captured statusline and,
    /// for the approval scene, the request the hook writes for the `ls -l` call.
    private static func prepare(_ scene: Scene, root: URL) throws -> AntigravityIntegration {
        let fm = FileManager.default
        let home = GeminiHome(url: root.appending(path: ".gemini"))
        let bridge = root.appending(path: "app")
        let transcript = home.transcript(conversation: conversation)
        try fm.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        var lines = try Data(contentsOf: fixtures.appending(path: scene == .errors ? "transcript.jsonl" : "transcript_full.jsonl"))
        if scene == .approval {
            // The transcript up to the planner step of the command; its result arrives after the approval.
            lines = Data(lines.split(separator: UInt8(ascii: "\n")).prefix(8).joined(separator: [UInt8(ascii: "\n")]) + [UInt8(ascii: "\n")])
        }
        try lines.write(to: transcript)

        let status = bridge.appending(path: "antigravity/status")
        try fm.createDirectory(at: status, withIntermediateDirectories: true)
        // The recorded statusline shows a pending approval; the finished turns show it idle.
        var line = try JSONValue.parse(Data(contentsOf: fixtures.appending(path: "status-tool-pending.json")))
        if scene != .approval, case var .object(fields) = line {
            fields["agent_state"] = "idle"
            fields["tool_confirmation_pending"] = false
            line = .object(fields)
        }
        try line.data().write(to: status.appending(path: "\(conversation).json"))
        if scene == .approval {
            let requests = bridge.appending(path: "antigravity/requests")
            try fm.createDirectory(at: requests, withIntermediateDirectories: true)
            let hook = try JSONValue.parse(Data(contentsOf: fixtures.appending(path: "pretooluse-run-command.json")))
            let request: JSONValue = [
                "id": "r1", "created": .double(Date().timeIntervalSince1970),
                "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)), "pane": "w1:p2", "hook": hook,
            ]
            try request.data().write(to: requests.appending(path: "r1.json"))
        }
        let repo = URL(filePath: "hooks")
        let scripts = [AntigravitySetup.hookScriptName, AntigravitySetup.statuslineScriptName]
            .reduce(into: [String: URL]()) { $0[$1] = repo.appending(path: $1) }
        _ = try AntigravitySetup.install(home: home, scripts: scripts)
        return AntigravityIntegration(
            geminiHome: home.url, bridge: bridge, input: FakeHerdrCommands(), scripts: scripts,
            herdr: { _ in "antigravity-cli: current (v4) (\(home.hooksDirectory.path)/herdr-agent-state.sh)" }
        )
    }

    /// The fixture snapshot with the Claude pane `w1:p2` running agy in the recorded conversation; Herdr reports the
    /// agent `idle` unless `working`.
    private static func snapshot(working: Bool) -> SessionSnapshot {
        let claude = #""agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"11111111-2222-3333-4444-555555555555"},"#
        let agy = #""agent_session":{"source":"herdr:antigravity_cli","agent":"agy","kind":"id","value":"\#(conversation)"},"#
        var json = Fixtures.snapshotJSON
            .replacingOccurrences(of: claude, with: agy)
            .replacingOccurrences(of: #""agent":"claude""#, with: #""agent":"agy""#)
            .replacingOccurrences(of: "✳ Fix the parser", with: "notes")
            .replacingOccurrences(of: #""terminal_title_stripped":"Fix the parser""#, with: #""terminal_title_stripped":"notes""#)
        if !working { json = json.replacingOccurrences(of: #""agent_status":"working""#, with: #""agent_status":"idle""#) }
        return try! JSONValue.parse(Data(json.utf8))["snapshot"]!.decode(SessionSnapshot.self)
    }
}
