import AgentKit
import AppKit
import SwiftUI
@testable import HerdrViewUI

// Usage: ChatHarness bench [count] [rounds] | ChatHarness shots <output directory> | ChatHarness dock-shots <output directory>
//        | ChatHarness toolbar-shots <output directory>
//        | ChatHarness placeholder-shots <output directory> | ChatHarness chat-state-shots <output directory> | ChatHarness message-time-shots <output directory>
//        | ChatHarness usage-shots <output directory> | ChatHarness overflow-shots <output directory> | ChatHarness drag-shots <output directory>
//        | ChatHarness command-bar-shots <output directory> | ChatHarness mirror-shots <output directory> | ChatHarness status-bench [steps] | ChatHarness width-probe | ChatHarness shell-probe | ChatHarness split-drag-probe | ChatHarness sidebar-drag-probe | ChatHarness first-scroll-probe
//        | ChatHarness idle [sample|subagents|subagent] [width] [height] [seconds] | ChatHarness hover <output directory>
//        | ChatHarness mermaid-shots <output directory> | ChatHarness codex-shots <output directory>
//        | ChatHarness long-prompt-shots <output directory> [lines]
//        | ChatHarness long-reply-probe <output directory> [sections]
//        | ChatHarness prompt-stress [rounds] | ChatHarness prompt-shots <output directory>
//        | ChatHarness transcript-bench <projects directory> <session> [rounds]
//        | ChatHarness transcript-swap <projects directory> [rounds]
let arguments = CommandLine.arguments.dropFirst()
// Line-buffered so progress shows when output goes to a file.
setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

MainActor.assumeIsolated {
    switch arguments.first {
    case "bench":
        let count = arguments.dropFirst().first.flatMap(Int.init) ?? 2000
        let rounds = arguments.dropFirst(2).first.flatMap(Int.init) ?? 12
        // PlainText is the floor: SwiftUI list cost without Markdown.
        let all: [Benchmark.Variant] = [
            .init(name: "TextKit", renderer: TextKitMarkdownRenderer()),
            .init(name: "PlainText", renderer: PlainTextRenderer()),
            .init(name: "Bubbles", renderer: TextKitMarkdownRenderer(), bubbles: true),
            .init(name: "Fade", renderer: TextKitMarkdownRenderer(), fade: true),
        ]
        let filter = ProcessInfo.processInfo.environment["BENCH_VARIANTS"]?.split(separator: ",").map(String.init)
        Benchmark.run(
            variants: filter.map { names in all.filter { names.contains($0.name) } } ?? all,
            count: count, rounds: rounds,
            warmup: ProcessInfo.processInfo.environment["BENCH_WARMUP"].flatMap(Int.init) ?? 2, size: CGSize(width: 1000, height: 800)
        )
    case "codex-shots":
        CodexShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "mermaid-shots":
        MermaidShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "markdown-shots":
        MarkdownShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "long-prompt-shots":
        LongPromptShots.run(
            directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"), lines: arguments.dropFirst(2).first.flatMap(Int.init) ?? 2000
        )
    case "message-window-shots":
        LongPromptShots.messageWindow(
            directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"), lines: arguments.dropFirst(2).first.flatMap(Int.init) ?? 1500
        )
    case "message-find-bench":
        MessageFindBench.run(stages: arguments.dropFirst().first.flatMap(Int.init) ?? 40)
    case "hover":
        HoverCheck.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "shots":
        Shots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "overflow-shots":
        OverflowShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "usage-shots":
        UsageShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "drag-shots":
        DragShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "message-time-shots":
        MessageTimeShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "placeholder-shots":
        PlaceholderShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "chat-state-shots":
        ChatStateShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "sign-in-shots":
        SignInShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "command-bar-shots":
        CommandBarShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "palette-highlight-probe":
        exit(PaletteHighlightProbe.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots")) ? 0 : 1)
    case "chat-keys-shots":
        ChatKeysShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "flock-shortcuts-shots":
        FlockShortcutsShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "mirror-shots":
        MirrorShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "prompt-stress":
        PromptProbe.stress(rounds: arguments.dropFirst().first.flatMap(Int.init) ?? 50)
    case "prompt-shots":
        PromptProbe.shots(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "status-bench":
        StatusBench.run(steps: arguments.dropFirst().first.flatMap(Int.init) ?? 400)
    case "width-probe":
        WidthProbe.run()
    case "shell-probe":
        ShellProbe.run()
    case "split-drag-probe":
        if !SplitDragProbe.run() { exit(1) }
    case "sidebar-drag-probe":
        if !SidebarDragProbe.run() { exit(1) }
    case "sidebar-toggle-probe":
        if !SidebarToggleProbe.run() { exit(1) }
    case "first-scroll-probe":
        if !FirstScrollProbe.run() { exit(1) }
    case "long-reply-probe":
        let directory = URL(fileURLWithPath: arguments.dropFirst().first ?? "shots")
        if !LongReplyProbe.run(directory: directory, sections: arguments.dropFirst(2).first.flatMap(Int.init) ?? 30) { exit(1) }
    case "dock-shots":
        DockShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "toolbar-shots":
        ToolbarShots.run(directory: URL(fileURLWithPath: arguments.dropFirst().first ?? "shots"))
    case "transcript-bench":
        let rest = Array(arguments.dropFirst())
        guard rest.count >= 2 else { print("usage: ChatHarness transcript-bench <projects directory> <session> [rounds] | ChatHarness transcript-swap <projects directory> [rounds]"); break }
        TranscriptBench.run(projects: URL(fileURLWithPath: rest[0]), session: rest[1], rounds: rest.dropFirst(2).first.flatMap(Int.init) ?? 1)
    case "transcript-swap":
        guard let projects = arguments.dropFirst().first else { print("usage: ChatHarness transcript-swap <projects directory> [rounds]"); break }
        TranscriptSwapProbe.run(projects: URL(fileURLWithPath: projects), rounds: arguments.dropFirst(2).first.flatMap(Int.init) ?? 1)
    case "idle":
        let content = arguments.dropFirst().first.flatMap(IdleCheck.Content.init) ?? .sample
        let numbers = arguments.dropFirst(2).compactMap(Double.init)
        IdleCheck.run(
            size: CGSize(width: numbers.first ?? 660, height: numbers.dropFirst().first ?? 700),
            seconds: numbers.dropFirst(2).first ?? 5, content: content
        )
    default:
        print("usage: ChatHarness bench [count] [rounds] | ChatHarness shots <directory> | ChatHarness dock-shots <directory> | ChatHarness toolbar-shots <directory> | ChatHarness placeholder-shots <directory> | ChatHarness chat-state-shots <directory> | ChatHarness usage-shots <directory> | ChatHarness overflow-shots <directory> | ChatHarness drag-shots <directory> | ChatHarness mirror-shots <directory> | ChatHarness status-bench [steps] | ChatHarness width-probe | ChatHarness shell-probe | ChatHarness split-drag-probe | ChatHarness sidebar-drag-probe | ChatHarness sidebar-toggle-probe | ChatHarness first-scroll-probe | ChatHarness long-reply-probe <directory> [sections] | ChatHarness command-bar-shots <directory> | ChatHarness palette-highlight-probe <directory> | ChatHarness idle [sample|subagents|subagent] [width] [height] [seconds] | ChatHarness hover <directory> | ChatHarness prompt-stress [rounds] | ChatHarness prompt-shots <directory> | ChatHarness transcript-bench <projects directory> <session> [rounds]")
    }
}
