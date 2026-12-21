import Foundation

package enum FlockLaunch: Equatable {
    case agent(Provider)
    case workspace(String)

    package init?(_ arguments: ArraySlice<String>, cwd: String) {
        guard let first = arguments.first else { return nil }
        let path: String
        if first == "ws" || first == "workspace" {
            guard arguments.count == 3, arguments.dropFirst().first == "open",
                  let last = arguments.last else { return nil }
            path = last
        } else {
            guard arguments.count == 1 else { return nil }
            if let provider = Provider.agent(command: first) {
                self = .agent(provider)
                return
            }
            path = first
        }
        guard !path.isEmpty, !path.hasPrefix("-") else { return nil }
        let base = URL(filePath: cwd, directoryHint: .isDirectory)
        self = .workspace(URL(filePath: path, directoryHint: .isDirectory, relativeTo: base).path)
    }
}
