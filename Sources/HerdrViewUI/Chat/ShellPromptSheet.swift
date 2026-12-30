import ShellKit
import SwiftUI

struct ShellPromptSheet: View {
    let prompt: ShellPrompt
    let run: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Run a Shell Command?", systemImage: "terminal").font(.headline)
            Label(prompt.directory, systemImage: "folder").textSelection(.enabled)
            GroupBox {
                let source = Text(verbatim: prompt.command)
                    .font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                ViewThatFits(in: .vertical) {
                    source.fixedSize(horizontal: false, vertical: true)
                    ScrollView { source }
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("Codex runs this command outside the sandbox with your Mac account’s permissions. The command and output appear in this conversation.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Run Command", action: run)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
