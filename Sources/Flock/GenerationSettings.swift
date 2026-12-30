import FlockKit
import HerdrViewUI
import SwiftUI

struct GenerationSettings: View {
    private typealias Key = LocalGeneration.Key
    @AppStorage(PreferenceKey.sessionPreviews) private var previews = true
    @AppStorage(Key.inbox) private var inbox = true
    @AppStorage(Key.summaries, store: LocalGeneration.preferences) private var summaries = LocalGeneration.automatic
    @AppStorage(Key.titles, store: LocalGeneration.preferences) private var titles = LocalGeneration.automatic
    @AppStorage(Key.digest, store: LocalGeneration.preferences) private var digest = LocalGeneration.automatic
    @AppStorage(Key.catchUp, store: LocalGeneration.preferences) private var catchUp = LocalGeneration.automatic
    @AppStorage(Key.cleanup, store: LocalGeneration.preferences) private var cleanup = LocalGeneration.automatic
    @AppStorage(Key.tools, store: LocalGeneration.preferences) private var tools = LocalGeneration.automatic

    var body: some View {
        Section("Session Activity") {
            Toggle(isOn: $previews) {
                label("Session previews", "Hover over a session to see recent messages and pending requests.")
            }
            Toggle(isOn: $inbox) {
                label("Attention inbox", "See questions and approvals across workspaces without using AI.")
            }
        }
        Section {
            policy("Session titles", "Name new sessions and update generated titles when the topic changes. Keep names you set.", $titles)
            policy("Preview summaries", "Summarize recent work in the sidebar preview.", $summaries).disabled(!previews)
            policy("Workspace digest", "Summarize sessions in one workspace or across all open workspaces.", $digest)
            policy("Catch me up", "Review activity since your last visit from the session menu.", $catchUp)
            policy("Note summaries", "Summarize the notes an agent wrote during a turn.", $tools)
            policy("Prompt cleanup", "Review a clearer version of your draft before replacing it.", $cleanup)
        } header: {
            Text("On-Device AI")
        } footer: {
            Text("Automatic pauses on-device AI in Low Power Mode. Always allows generation even in Low Power Mode.")
        }
    }

    private func label(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func policy(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ selection: Binding<LocalGeneration>) -> some View {
        Picker(selection: selection) {
            Text("Off").tag(LocalGeneration.off)
            Text("Automatic").tag(LocalGeneration.automatic)
            Text("Always").tag(LocalGeneration.always)
        } label: {
            label(title, detail)
        }
    }
}
