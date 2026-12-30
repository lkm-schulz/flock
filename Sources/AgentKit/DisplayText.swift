import Foundation

/// Shell commands as one short line.
public enum ShellCommandText {
    /// The command on one line without its setup prefixes: leading `cd <dir> &&` (or `;`), `export X=... &&` and
    /// `X=... ` assignments are dropped while a command follows. Line continuations and newlines become spaces.
    public static func short(_ command: String) -> String {
        var text = command.replacingOccurrences(of: "\\\n", with: " ")
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        while true {
            let next: String
            if text.hasPrefix("cd ") || text.hasPrefix("export ") || text.hasPrefix("pushd ") {
                guard let rest = afterSeparator(text) else { break }
                next = rest
            } else if let rest = afterAssignment(text) {
                next = rest
            } else {
                break
            }
            guard !next.isEmpty else { break }
            text = next
        }
        return text
    }

    /// Text after the first `&&` or `;` outside quotes, trimmed; nil when there is none.
    private static func afterSeparator(_ text: String) -> String? {
        var quote: Character?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == ";" {
                return String(text[text.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            } else if character == "&", text[text.index(after: index)...].first == "&" {
                return String(text[text.index(index, offsetBy: 2)...]).trimmingCharacters(in: .whitespaces)
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Text after a leading `NAME=value` word (value quoted or not), trimmed; nil when the text starts otherwise.
    private static func afterAssignment(_ text: String) -> String? {
        guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { return nil }
        let name = text[..<equals]
        guard name.first.map({ $0.isLetter || $0 == "_" }) == true,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        var quote: Character?
        var index = text.index(after: equals)
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == " " {
                return String(text[index...]).trimmingCharacters(in: .whitespaces)
            }
            index = text.index(after: index)
        }
        return nil
    }
}

/// Durations as the chat shows them.
public enum DurationText {
    /// `42s`, `5m`, `2h 05m`, `3d`; whole units, rounded down.
    public static func compact(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1000)
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return String(format: "%dh %02dm", hours, minutes % 60) }
        return "\(hours / 24)d"
    }
}
