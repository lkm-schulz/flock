import Foundation

/// Lexical syntax highlighting for code blocks: comments, strings, numbers, keywords, type names, diff lines.
///
/// One regular expression per comment family, no grammar: good enough to read chat code at a glance, synchronous and
/// cheap. Languages are recognised by the fence info string; a block without a language or with an unknown one stays
/// plain, since prose and command output would otherwise light up as keywords and type names. Diff and Markdown have
/// line-based rules of their own and reuse the kinds (`markdownTokens`).
enum CodeHighlighter {
    enum Kind: Int, Hashable {
        case comment, string, number, keyword, type, inserted, deleted
    }

    struct Token: Hashable {
        var kind: Kind
        /// UTF-16 range in the source.
        var range: NSRange
    }

    /// Sources longer than this stay plain; highlighting them would stall the main thread.
    static let maximumLength = 20_000

    static func tokens(_ source: String, language: String?) -> [Token] {
        let length = (source as NSString).length
        guard length <= maximumLength else { return [] }
        guard let language = language?.lowercased() else { return [] }
        let name = aliases[language] ?? language
        if name == "diff" { return diffTokens(source) }
        if name == "markdown" { return markdownTokens(source) }
        guard let rules = languages[name] else { return [] }

        let pattern = "(?<comment>\(rules.comment.pattern))"
            + #"|(?<string>"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)"#
            + #"|(?<number>\b(?:0[xX][0-9a-fA-F_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)\b)"#
            + #"|(?<word>[A-Za-z_@#$][A-Za-z0-9_]*)"#
        guard let regex = cache(pattern) else { return [] }
        var tokens: [Token] = []
        let ns = source as NSString
        for match in regex.matches(in: source, range: NSRange(location: 0, length: length)) {
            if match.range(withName: "comment").location != NSNotFound {
                tokens.append(Token(kind: .comment, range: match.range))
            } else if match.range(withName: "string").location != NSNotFound {
                tokens.append(Token(kind: .string, range: match.range))
            } else if match.range(withName: "number").location != NSNotFound {
                tokens.append(Token(kind: .number, range: match.range))
            } else {
                let word = ns.substring(with: match.range)
                if rules.keywords.contains(rules.caseInsensitiveKeywords ? word.uppercased() : word) {
                    tokens.append(Token(kind: .keyword, range: match.range))
                } else if rules.capitalisedTypes, isTypeName(word) {
                    tokens.append(Token(kind: .type, range: match.range))
                }
            }
        }
        return tokens
    }

    /// Capitalised with a lowercase letter after it: `Foo`, not `X` or the constant `MAX_SIZE`.
    private static func isTypeName(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) else { return false }
        return word.unicodeScalars.contains { CharacterSet.lowercaseLetters.contains($0) }
    }

    private static func diffTokens(_ source: String) -> [Token] {
        var tokens: [Token] = []
        var location = 0
        for line in source.components(separatedBy: "\n") {
            let length = (line as NSString).length
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                tokens.append(Token(kind: .inserted, range: NSRange(location: location, length: length)))
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                tokens.append(Token(kind: .deleted, range: NSRange(location: location, length: length)))
            } else if line.hasPrefix("@@") {
                tokens.append(Token(kind: .comment, range: NSRange(location: location, length: length)))
            }
            location += length + 1
        }
        return tokens
    }

    /// Markdown source, line by line: a fence line and the lines it encloses are `.string`, a heading `.keyword`, a block
    /// quote, thematic break or HTML comment `.comment`. Other lines: list marker `.keyword`, code span `.string`,
    /// link `.type`, strong and emphasis `.number`. Fences count at any indentation (list items nest them) and after
    /// block quote markers.
    ///
    /// Inline spans are bounded (`inlineSpan` characters): an unclosed opener otherwise scans to the end of its line,
    /// which made one long line quadratic (seconds of main-thread time at `maximumLength`).
    /// Link text excludes `[`: a run of openers then fails at the next `[` instead of scanning `inlineSpan` characters
    /// from each one; link text with nested brackets stays plain.
    private static func markdownTokens(_ source: String) -> [Token] {
        let span = "{0,\(inlineSpan)}"
        guard let block = cache(#"^ {0,3}(?:#{1,6}(?:[ \t].*)?|>.*|(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,}|<!--.*-->)$"#),
              let marker = cache(#"^[ \t]*(?:[-*+]|\d{1,9}[.)])(?=[ \t])"#),
              let inline = cache(
                  #"(?<code>(?<ticks>`+)(?!`)[^\n]"# + span + #"?(?<!`)\k<ticks>(?!`))"#
                      + #"|(?<link>!?\[[^\[\]\n]"# + span + #"\]\([^)\s]"# + span + #"\))"#
                      + #"|(?<strong>(?<stars>\*{2,3})(?=\S)[^\n]"# + span + #"?\S\k<stars>|(?<!\w)__(?=\S)[^\n]"# + span + #"?\S__(?!\w))"#
                      + #"|(?<emphasis>(?<![*\w])\*(?=[^\s*])[^*\n]"# + span + #"?(?<=[^\s*])\*(?![*\w])"#
                      + #"|(?<!\w)_(?=[^\s_])[^_\n]"# + span + #"?(?<=[^\s_])_(?!\w))"#
              )
        else { return [] }
        var tokens: [Token] = []
        var fence: (character: Character, length: Int)?
        var location = 0
        for line in source.components(separatedBy: "\n") {
            let ns = line as NSString
            let whole = NSRange(location: 0, length: ns.length)
            defer { location += ns.length + 1 }
            func add(_ kind: Kind, _ range: NSRange) {
                tokens.append(Token(kind: kind, range: NSRange(location: location + range.location, length: range.length)))
            }
            let body = fenceBody(line)
            if let open = fence {
                add(.string, whole)
                let run = body.prefix { $0 == open.character }
                if run.count >= open.length, body.dropFirst(run.count).allSatisfy(\.isWhitespace) { fence = nil }
                continue
            }
            if let first = body.first, first == "`" || first == "~" {
                let run = body.prefix { $0 == first }
                if run.count >= 3, first == "~" || !body.dropFirst(run.count).contains("`") {
                    fence = (first, run.count)
                    add(.string, whole)
                    continue
                }
            }
            if block.firstMatch(in: line, range: whole) != nil {
                add(line.drop { $0 == " " }.first == "#" ? .keyword : .comment, whole)
                continue
            }
            if let match = marker.firstMatch(in: line, range: whole) { add(.keyword, match.range) }
            for match in inline.matches(in: line, range: whole) {
                if match.range(withName: "code").location != NSNotFound {
                    add(.string, match.range)
                } else if match.range(withName: "link").location != NSNotFound {
                    add(.type, match.range)
                } else {
                    add(.number, match.range)
                }
            }
        }
        return tokens
    }

    /// Longest code span, link part, strong or emphasis text the Markdown rules color.
    static let inlineSpan = 300

    /// `line` without leading whitespace and block quote markers, where a fence may start or close.
    private static func fenceBody(_ line: String) -> Substring {
        var body = line[...]
        while true {
            body = body.drop { $0 == " " || $0 == "\t" }
            guard body.first == ">" else { return body }
            body = body.dropFirst()
        }
    }

    private enum Comment {
        case slash, hash, dash

        var pattern: String {
            switch self {
            case .slash: #"//[^\n]*|/\*[\s\S]*?\*/"#
            case .hash: #"#[^\n]*"#
            case .dash: #"--[^\n]*"#
            }
        }
    }

    /// Lexical rules of one language. `capitalisedTypes` colours capitalised identifiers as types: set only where the
    /// naming convention makes them types (or classes), not for shell, SQL or data formats.
    private struct Rules {
        var comment: Comment
        var keywords: Set<String> = []
        var capitalisedTypes = false
        /// Keywords are stored upper case and matched against the upper-cased word (SQL).
        var caseInsensitiveKeywords = false
    }

    private static let aliases = [
        "sh": "bash", "shell": "bash", "zsh": "bash", "console": "bash", "py": "python", "rb": "ruby", "yml": "yaml",
        "js": "javascript", "jsx": "javascript", "ts": "typescript", "tsx": "typescript", "patch": "diff",
        "c++": "cpp", "cc": "cpp", "hpp": "cpp", "h": "c", "objc": "objective-c", "objectivec": "objective-c",
        "m": "objective-c", "cs": "csharp", "kt": "kotlin", "rs": "rust", "golang": "go", "jsonc": "json",
        "makefile": "make", "ps1": "powershell", "hs": "haskell", "txt": "text", "plaintext": "text", "md": "markdown",
    ]

    // Array literals, so a word listed twice does not trap as a duplicate set element.
    private static let cLike = [
        "break", "case", "continue", "default", "do", "else", "enum", "for", "goto", "if", "return", "sizeof", "static",
        "struct", "switch", "typedef", "union", "while", "const", "extern", "volatile", "register", "auto", "void",
        "int", "char", "float", "double", "long", "short", "unsigned", "signed", "inline", "true", "false", "NULL",
    ]
    private static let cpp = cLike + [
        "class", "namespace", "template", "typename", "new", "delete", "this", "public", "private", "protected",
        "virtual", "override", "final", "using", "nullptr", "constexpr", "bool", "try", "catch", "throw", "operator",
        "explicit", "noexcept", "auto",
    ]
    private static let objectiveC = cpp + [
        "@interface", "@implementation", "@end", "@property", "@protocol", "@selector", "nil", "self", "super", "id",
        "BOOL", "YES", "NO", "nonatomic", "strong", "weak",
    ]
    private static let swift = [
        "actor", "any", "as", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "do",
        "else", "enum", "extension", "false", "fallthrough", "fileprivate", "final", "for", "func", "guard", "if",
        "import", "in", "init", "inout", "internal", "is", "let", "mutating", "nil", "nonisolated", "open", "operator",
        "override", "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some", "static",
        "struct", "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
        "#if", "#else", "#endif", "@MainActor", "@Observable", "@State", "@Binding",
    ]
    private static let java = [
        "abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "const", "continue",
        "default", "do", "double", "else", "enum", "extends", "final", "finally", "float", "for", "goto", "if",
        "implements", "import", "instanceof", "int", "interface", "long", "native", "new", "null", "package", "private",
        "protected", "public", "return", "short", "static", "super", "switch", "synchronized", "this", "throw",
        "throws", "try", "var", "void", "volatile", "while", "true", "false", "record", "sealed", "permits",
    ]
    private static let kotlin = [
        "as", "break", "class", "continue", "do", "else", "false", "for", "fun", "if", "in", "interface", "is", "null",
        "object", "package", "return", "super", "this", "throw", "true", "try", "typealias", "val", "var", "when",
        "while", "by", "catch", "constructor", "data", "enum", "finally", "import", "init", "inner", "internal",
        "lateinit", "open", "override", "private", "protected", "public", "sealed", "suspend", "companion", "abstract",
    ]
    private static let csharp = [
        "abstract", "as", "async", "await", "base", "bool", "break", "case", "catch", "class", "const", "continue",
        "default", "do", "double", "else", "enum", "false", "finally", "float", "for", "foreach", "if", "in", "int",
        "interface", "internal", "is", "namespace", "new", "null", "object", "out", "override", "private", "protected",
        "public", "readonly", "record", "ref", "return", "sealed", "static", "string", "struct", "switch", "this",
        "throw", "true", "try", "using", "var", "virtual", "void", "while",
    ]
    private static let scala = [
        "abstract", "case", "catch", "class", "def", "do", "else", "extends", "false", "final", "finally", "for",
        "given", "if", "implicit", "import", "lazy", "match", "new", "null", "object", "override", "package", "private",
        "protected", "return", "sealed", "super", "this", "throw", "trait", "true", "try", "type", "val", "var", "while",
        "with", "yield", "enum", "using",
    ]
    private static let javaScript = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "export", "extends", "false", "finally", "for", "from", "function", "if", "import", "in", "instanceof",
        "let", "new", "null", "of", "return", "static", "super", "switch", "this", "throw", "true", "try", "typeof",
        "undefined", "var", "void", "while", "with", "yield",
    ]
    private static let typeScript = javaScript + [
        "abstract", "as", "declare", "enum", "implements", "interface", "keyof", "namespace", "private", "protected",
        "public", "readonly", "satisfies", "type", "unknown", "never", "any", "is", "infer",
    ]
    private static let python = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except",
        "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not",
        "or", "pass", "raise", "return", "True", "try", "while", "with", "yield", "match", "case",
    ]
    private static let rust = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn",
        "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
        "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while",
    ]
    private static let go = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go",
        "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type",
        "var", "nil", "true", "false",
    ]
    private static let ruby = [
        "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end", "ensure",
        "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "rescue", "retry", "return", "self",
        "super", "then", "true", "undef", "unless", "until", "when", "while", "yield", "require", "attr_accessor",
    ]
    private static let shell = [
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in", "function",
        "return", "local", "export", "echo", "set", "unset", "source", "exit", "break", "continue", "readonly",
    ]
    private static let sql = [
        "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON",
        "GROUP", "ORDER", "BY", "LIMIT", "AS", "AND", "OR", "NOT", "NULL", "CREATE", "TABLE", "INTO", "VALUES", "SET",
        "DROP", "ALTER", "INDEX", "PRIMARY", "KEY", "HAVING", "DISTINCT", "UNION", "IN", "IS", "LIKE", "BETWEEN",
        "CASE", "WHEN", "THEN", "ELSE", "END", "WITH", "OFFSET",
    ]
    private static let literals = ["true", "false", "null"]

    /// Capitalised identifiers are types in Swift, Objective-C, C++, Java, Kotlin, C#, Scala, JavaScript, TypeScript,
    /// Rust and Go by naming convention, and classes in Python and Ruby (PEP 8 `CapWords`, constants must start
    /// upper case). Not in C (no convention), shell (paths, environment variables), SQL, YAML, TOML, JSON.
    private static let languages: [String: Rules] = [
        "swift": Rules(comment: .slash, keywords: Set(swift), capitalisedTypes: true),
        "c": Rules(comment: .slash, keywords: Set(cLike)),
        "cpp": Rules(comment: .slash, keywords: Set(cpp), capitalisedTypes: true),
        "objective-c": Rules(comment: .slash, keywords: Set(objectiveC), capitalisedTypes: true),
        "java": Rules(comment: .slash, keywords: Set(java), capitalisedTypes: true),
        "kotlin": Rules(comment: .slash, keywords: Set(kotlin), capitalisedTypes: true),
        "csharp": Rules(comment: .slash, keywords: Set(csharp), capitalisedTypes: true),
        "scala": Rules(comment: .slash, keywords: Set(scala), capitalisedTypes: true),
        "javascript": Rules(comment: .slash, keywords: Set(javaScript), capitalisedTypes: true),
        "typescript": Rules(comment: .slash, keywords: Set(typeScript), capitalisedTypes: true),
        "rust": Rules(comment: .slash, keywords: Set(rust), capitalisedTypes: true),
        "go": Rules(comment: .slash, keywords: Set(go), capitalisedTypes: true),
        "python": Rules(comment: .hash, keywords: Set(python), capitalisedTypes: true),
        "ruby": Rules(comment: .hash, keywords: Set(ruby), capitalisedTypes: true),
        "bash": Rules(comment: .hash, keywords: Set(shell)),
        "fish": Rules(comment: .hash, keywords: Set(shell)),
        "powershell": Rules(comment: .hash),
        "sql": Rules(comment: .dash, keywords: Set(sql), caseInsensitiveKeywords: true),
        "json": Rules(comment: .slash, keywords: Set(literals)),
        "yaml": Rules(comment: .hash, keywords: Set(literals)),
        "toml": Rules(comment: .hash, keywords: Set(literals)),
        "ini": Rules(comment: .hash), "conf": Rules(comment: .hash), "make": Rules(comment: .hash),
        "dockerfile": Rules(comment: .hash), "just": Rules(comment: .hash), "cmake": Rules(comment: .hash),
        "nix": Rules(comment: .hash), "perl": Rules(comment: .hash), "r": Rules(comment: .hash),
        "elixir": Rules(comment: .hash), "lua": Rules(comment: .dash), "haskell": Rules(comment: .dash),
        "elm": Rules(comment: .dash),
    ]

    nonisolated(unsafe) private static var regexes: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()

    private static func cache(_ pattern: String) -> NSRegularExpression? {
        lock.withLock {
            if let regex = regexes[pattern] { return regex }
            let regex = try? NSRegularExpression(pattern: pattern)
            regexes[pattern] = regex
            return regex
        }
    }
}
