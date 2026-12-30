import Foundation

package struct DirectoryCompletion: Sendable {
    private let home: URL

    private let base: URL

    package init(home: URL = FileManager.default.homeDirectoryForCurrentUser, workspace: String? = nil) {
        base = workspace.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? home
        self.home = home
    }

    package func resolve(_ path: String) -> URL {
        if path == "~" { return home }
        let fromHome = path.hasPrefix("~/")
        let relative = fromHome ? String(path.dropFirst(2)) : path
        return URL(filePath: relative, directoryHint: .isDirectory, relativeTo: fromHome ? home : base).absoluteURL.standardized
    }

    package func workspacePath(_ input: String) -> String {
        var path = resolve(input).path
        if path == home.path || path.hasPrefix(home.path + "/") {
            path = "~" + path.dropFirst(home.path.count)
        }
        if input.hasSuffix("/"), !path.hasSuffix("/") { path += "/" }
        return path
    }

    package func suggestions(for input: String) -> [String] {
        guard !input.isEmpty else { return [] }
        if input == "~" { return ["~/"] }
        let split = input.lastIndex(of: "/").map { input.index(after: $0) } ?? input.startIndex
        let prefix = String(input[..<split])
        let fragment = String(input[split...])
        let directory = resolve(prefix)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys),
            options: fragment.hasPrefix(".") ? [] : [.skipsHiddenFiles]
        ) else { return [] }
        let lower = fragment.lowercased()
        var matches: [String] = []
        for child in children {
            if Task.isCancelled { return [] }
            let name = child.lastPathComponent
            guard name.lowercased().hasPrefix(lower),
                  let values = try? child.resourceValues(forKeys: keys) else { continue }
            if values.isDirectory == true || (values.isSymbolicLink == true && FileManager.default.isDirectory(atPath: child.path)) {
                matches.append(name)
            }
        }
        return matches.sorted { lhs, rhs in
            if lhs.hasPrefix(fragment) != rhs.hasPrefix(fragment) { return lhs.hasPrefix(fragment) }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }.map { prefix + $0 + "/" }
    }
}

private extension FileManager {
    func isDirectory(atPath path: String) -> Bool {
        var directory: ObjCBool = false
        return fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }
}

package struct DirectoryMatches: Sendable, Hashable {
    package let input: String
    private let paths: [String]
    private var index = 0

    package init?(input: String, paths: [String]) {
        guard !paths.isEmpty else { return nil }
        self.input = input
        self.paths = paths
    }

    package var path: String { paths[index] }

    // Keep the typed spelling until acceptance, including case-insensitive matches.
    package var preview: String { input + path.dropFirst(input.count) }

    package var selection: NSRange {
        NSRange(location: input.utf16.count, length: preview.utf16.count - input.utf16.count)
    }

    package mutating func cycle(_ step: Int) {
        index = (index + step + paths.count) % paths.count
    }
}
