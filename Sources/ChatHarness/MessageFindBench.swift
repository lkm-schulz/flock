import AppKit
@testable import HerdrViewUI
import SwiftUI

/// Main thread CPU time of find in a message window: per typed character and per ⌘G, on a reply of `stages` sections with
/// a table and a code block each and one diagram.
@MainActor
enum MessageFindBench {
    static func run(stages: Int) {
        let services = SampleChat.services(request: nil, theme: .system, records: [], idle: true)
        var parts = (1 ... stages).map { i in
            """
            ## Stage \(i)

            Stage \(i) reads `input_\(i).json`, checks it, and writes a *summary*.

            | Step | Items | Time |
            | --- | ---: | ---: |
            | Load | \(i * 120) | \(i * 3) ms |
            | Check | \(i * 118) | \(i * 7) ms |

            ```swift
            let stage = Stage(id: \(i))
            try await stage.run()
            ```

            - Input validated
            - Output written
            """
        }
        parts.insert("```mermaid\ngraph LR\n  A[Load] --> B[Write]\n```", at: stages / 2)
        let document = MessageDocument(text: parts.joined(separator: "\n\n"), title: "Reply", fileExtension: "md", directory: nil)
        let (window, host) = Snapshot.open(
            MessageDocumentView(document: document).environment(services), size: CGSize(width: 900, height: 800), dark: false
        )
        Snapshot.pump(host, for: .seconds(2))
        let idle = cpu(host) {}
        _ = LongPromptShots.press("f", keyCode: 3, in: window)
        Snapshot.pump(host, for: .milliseconds(500))
        guard let field = window.firstResponder as? NSTextView, field.isFieldEditor else { return print("find field not focused") }
        report("type", "stage 3".map { character in
            cpu(host) { field.insertText(String(character), replacementRange: field.selectedRange()) } - idle
        })
        report("next", (0 ..< 10).map { _ in cpu(host) { _ = LongPromptShots.press("g", keyCode: 5, in: window) } - idle })
        window.close()
    }

    /// Milliseconds of main thread CPU time from `action` until 400 ms later.
    private static func cpu(_ host: NSView, _ action: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        action()
        Snapshot.pump(host, for: .milliseconds(400))
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
    }

    private static func report(_ name: String, _ values: [Double]) {
        print(name, values.map { String(format: "%.1f", $0) }.joined(separator: " "), "ms")
    }
}
