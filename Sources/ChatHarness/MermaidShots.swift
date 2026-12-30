import AgentKit
import AppKit
@testable import HerdrViewUI
import SwiftUI

/// Mermaid screenshots, light and dark: a valid diagram, and a diagram with a syntax error, which shows its source as a
/// code block with an error caption.
@MainActor
enum MermaidShots {
    static let broken = """
        Before the diagram.

        ```mermaid
        flowchart LR
            A["Blob store<br/>checkpoints")] --> B
        ```

        After the diagram.
        """

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 12.5, lineSpacing: 2)
        for (name, markdown) in [("valid", "Before.\n\n" + SampleText.mermaid + "\n\nAfter."), ("broken", broken)] {
            for dark in [false, true] {
                let view = TextKitMarkdownRenderer().render(markdown, style: style)
                    .padding(16)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Color(nsColor: .textBackgroundColor))
                let url = directory.appending(path: "mermaid-\(name)-\(dark ? "dark" : "light").png")
                Snapshot.write(view, size: CGSize(width: 600, height: 320), dark: dark, to: url, settle: .seconds(2))
                print(url.path)
            }
        }
    }
}
