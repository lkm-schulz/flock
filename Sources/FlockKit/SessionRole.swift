import Foundation

package struct SessionRole: Hashable, Sendable {
    package let provider: Provider
    package let name: String

    package init?(provider: Provider, name: String) {
        guard provider == .claude || provider == .antigravity,
              !name.isEmpty, !name.hasPrefix("-"), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.provider = provider
        self.name = name
    }

    @concurrent
    package static func claude(directory: String) async -> (roles: [Self], issues: [String]) {
        let project = URL(filePath: directory, directoryHint: .isDirectory)
        let roots = [Provider.claude.configurationHome] + Provider.projectDirectories(from: project).map {
            $0.appending(path: ".claude")
        }
        var names = Set<String>()
        var issues = [String]()
        for root in roots {
            guard let source = ExtensionSource.read(.agents, "Project", root.appending(path: "agents"), .claude) else { continue }
            if let error = source.error { issues.append(error) }
            for name in source.names {
                do { names.insert(try claudeName(source.url.appending(path: name + ".md")) ?? name) }
                catch { issues.append(error.localizedDescription) }
            }
        }
        return (names.sorted().compactMap { Self(provider: .claude, name: $0) }, issues)
    }

    // Claude uses the name in the Markdown front matter, which can differ from the filename.
    static func claudeName(_ url: URL) throws -> String? {
        let path = url.resolvingSymlinksInPath()
        guard try path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 16384) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.first == "---" else { return nil }
        for line in lines.dropFirst().prefix(while: { $0 != "---" }) where line.hasPrefix("name:") {
            let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "'" || quote == "\"" {
                return String(value.dropFirst().prefix(while: { $0 != quote }))
            }
            if let comment = value.firstRange(of: /\s+#/) {
                return String(value[..<comment.lowerBound])
            }
            return value
        }
        return nil
    }

    package static func antigravity(directory: String, executable: String? = nil) async throws -> [Self] {
        let binary = try executable ?? AgentCLI.executable(.antigravity)
        let result = try await AgentCLI.execute(binary, ["agents"], directory: directory, timeout: 5)
        guard result.status == 0 else { throw RuntimeError("Antigravity: listing agents exited with status \(result.status)") }
        let names = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        return Set(names).sorted().compactMap { Self(provider: .antigravity, name: $0) }
    }
}
