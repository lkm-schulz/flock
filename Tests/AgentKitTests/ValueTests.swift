import AgentKit
import Foundation
import Testing

struct ValueTests {
    @Test func parsesGitPorcelain() {
        let output = """
        # branch.oid 0123
        # branch.head main
        # branch.upstream origin/main
        # branch.ab +2 -1
        1 .M N... 100644 100644 100644 a b src/a.swift
        ? notes.txt
        """
        #expect(GitStatus(porcelainV2: output) == GitStatus(
            branch: "main", ahead: 2, behind: 1, hasUnstaged: true, hasUntracked: true
        ))
        #expect(GitStatus(porcelainV2: "# branch.head (detached)\n1 M. N... x")?.hasStaged == true)
        #expect(GitStatus(porcelainV2: "") == nil)
    }

    @Test func interpretsSGRAndDropsOtherEscapes() {
        let text = StyledText(ansi: "\u{1B}[2mdim\u{1B}[0m \u{1B}[1;31mred\u{1B}[22;39m \u{1B}[38;5;208mpal\u{1B}[m\u{1B}[2K\u{1B}]8;;https://x\u{07}link\u{1B}]8;;\u{1B}\\!")
        #expect(text.spans == [
            .init("dim", style: .init(dim: true)), .init(" "), .init("red", style: .init(bold: true, foreground: .palette(1))),
            .init(" "), .init("pal", style: .init(foreground: .palette(208))), .init("link!"),
        ])
    }

    @Test func durationTextUsesWholeUnits() {
        #expect(DurationText.compact(999) == "0s")
        #expect(DurationText.compact(59000) == "59s")
        #expect(DurationText.compact(5 * 60000 + 59000) == "5m")
        #expect(DurationText.compact(2 * 3_600_000 + 5 * 60000) == "2h 05m")
        #expect(DurationText.compact(72 * 3_600_000) == "3d")
    }
}

struct ShellCommandTextTests {
    @Test(arguments: [
        ("cd /private/tmp/x && export UMBRA_URL=https://dev && umbra status smoke-2", "umbra status smoke-2"),
        ("UMBRA_URL=https://dev-codex- umbra resume smoke-2", "umbra resume smoke-2"),
        ("TF_CLI_ARGS_destroy=-auto-approve timeout 1200 just destroy-dev", "timeout 1200 just destroy-dev"),
        ("cd \"/a b\"; FOO='x y' make", "make"),
        ("cd /x", "cd /x"),
        ("A=1", "A=1"),
        ("swift test \\\n  --filter X", "swift test    --filter X"),
        ("git log && git status", "git log && git status"),
    ])
    func short(command: String, expected: String) {
        #expect(ShellCommandText.short(command) == expected)
    }
}
