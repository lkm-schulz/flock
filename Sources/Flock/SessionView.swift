import FlockKit
import HerdrKit
import HerdrViewUI
import SwiftTerm
import SwiftUI
import TerminalKit

struct Terminal: View {
    let session: Catalog.Session
    var control = true
    var attended = true

    var body: some View {
        TerminalPaneView(pane: PaneID(rawValue: session.id), controlsPane: control, attended: attended) { observing in
            let executable = try runtimeExecutable(session.legacy ? "herdr" : "hc")
            guard !session.legacy || !observing else {
                throw TerminalError.unsupported("Another window controls this Herdr terminal")
            }
            let args = session.legacy
                ? ["terminal", "attach", session.terminalID]
                : ["attach"] + (observing ? ["--observe"] : []) + ["--history", "2000", session.terminalID]
            let overrides = (session.terminalEnvironment ?? [:]).filter { Catalog.Session.endpointKeys.contains($0.key) }
            var environment = SwiftTerm.Terminal.getEnvironmentVariables().filter { entry in
                !overrides.keys.contains(String(entry.prefix { $0 != "=" }))
            }
            environment += overrides.map { "\($0.key)=\($0.value)" }
            return (executable, args, environment)
        }
    }
}
