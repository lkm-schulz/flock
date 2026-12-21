import Foundation

/// One line of a line-based diff.
struct DiffLine: Hashable {
    enum Kind: Hashable {
        case context, inserted, deleted
    }

    var kind: Kind
    var text: String
}

/// Line diffs for edit tools: of two texts by longest common subsequence, or read from a unified diff.
enum LineDiff {
    /// Above this many line pairs the LCS table is skipped and the result is every old line deleted, then every new
    /// line inserted; chat edits stay far below it.
    static let maximumCells = 250_000

    /// Lines of a unified diff (`git diff` format, as Codex reports a file change): within a hunk, `+` lines inserted,
    /// `-` lines deleted, space-prefixed lines context. Hunk headers (`@@`) and the file headers before them (`diff`,
    /// `index`, `---`, `+++`) are dropped; a `---` or `+++` line inside a hunk is a deleted or inserted line.
    static func lines(unifiedDiff diff: String) -> [DiffLine] {
        var inHunk = false
        return diff.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
            if line.hasPrefix("@@") {
                inHunk = true
                return nil
            }
            if line.hasPrefix("diff ") { inHunk = false }
            guard inHunk else { return nil }
            switch line.first {
            case "+": return DiffLine(kind: .inserted, text: String(line.dropFirst()))
            case "-": return DiffLine(kind: .deleted, text: String(line.dropFirst()))
            case " ": return DiffLine(kind: .context, text: String(line.dropFirst()))
            default: return nil
            }
        }
    }

    /// Lines of a whole file, each of `kind`. A trailing newline ends the last line rather than starting an empty one.
    static func lines(file content: String, kind: DiffLine.Kind) -> [DiffLine] {
        var lines = split(content)
        if lines.last == "" { lines.removeLast() }
        return lines.map { DiffLine(kind: kind, text: $0) }
    }

    /// Lines of `old` and `new` in order: unchanged lines as context, removed as deleted, added as inserted.
    /// Deleted lines precede inserted lines within one change.
    static func lines(old: String, new: String) -> [DiffLine] {
        let a = split(old), b = split(new)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        let head = a[..<prefix].map { DiffLine(kind: .context, text: $0) }
        let tail = a[(a.count - suffix)...].map { DiffLine(kind: .context, text: $0) }
        let midA = Array(a[prefix ..< a.count - suffix]), midB = Array(b[prefix ..< b.count - suffix])
        return head + middle(midA, midB) + tail
    }

    private static func split(_ text: String) -> [String] {
        text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    private static func middle(_ a: [String], _ b: [String]) -> [DiffLine] {
        guard !a.isEmpty, !b.isEmpty, a.count * b.count <= maximumCells else {
            return a.map { DiffLine(kind: .deleted, text: $0) } + b.map { DiffLine(kind: .inserted, text: $0) }
        }
        // lcs[i][j]: length of the LCS of a[i...] and b[j...].
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var result: [DiffLine] = []
        var deleted: [DiffLine] = [], inserted: [DiffLine] = []
        func flush() {
            result += deleted + inserted
            deleted = []
            inserted = []
        }
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                flush()
                result.append(DiffLine(kind: .context, text: a[i]))
                i += 1
                j += 1
            } else if j < b.count, i == a.count || lcs[i][j + 1] >= lcs[i + 1][j] {
                inserted.append(DiffLine(kind: .inserted, text: b[j]))
                j += 1
            } else {
                deleted.append(DiffLine(kind: .deleted, text: a[i]))
                i += 1
            }
        }
        flush()
        return result
    }
}
