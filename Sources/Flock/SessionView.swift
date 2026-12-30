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
        let address = session.handoffTerminalID ?? session.terminalID
        let agent = session.handoffTerminalID.flatMap { _ in session.provider.flatMap(Provider.init)?.name }
        TerminalPaneView(pane: PaneID(rawValue: session.id), controlsPane: control, attended: attended, nativeAgent: agent) { observing in
            let executable = try runtimeExecutable(session.legacy ? "herdr" : "hc")
            guard !session.legacy || !observing else {
                throw TerminalError.unsupported("Another window controls this Herdr terminal")
            }
            let args = session.legacy
                ? ["terminal", "attach", session.terminalID]
                : ["attach"] + (observing ? ["--observe"] : []) + ["--history", "2000", address]
            let overrides = (session.terminalEnvironment ?? [:]).filter { Catalog.Session.endpointKeys.contains($0.key) }
            let replaced = session.handoffTerminalID == nil ? Set(overrides.keys) : Catalog.Session.endpointKeys
            var environment = SwiftTerm.Terminal.getEnvironmentVariables().filter { entry in
                !replaced.contains(String(entry.prefix { $0 != "=" }))
            }
            environment += overrides.map { "\($0.key)=\($0.value)" }
            return (executable, args, environment)
        }
        .id(address)
    }
}
