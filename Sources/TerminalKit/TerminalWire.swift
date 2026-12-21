import Foundation
import HerdrKit

/// JSON-lines wire format of `herdr terminal session observe|control` (docs/research/herdr.md section 3).
/// Pure and thread-safe.
public enum TerminalWire {
    /// One decoded output line.
    public enum Message: Sendable, Hashable {
        case frame(TerminalFrame)
        /// `terminal.closed`; `reason` as sent, e.g. `detached`.
        case closed(reason: String)
        /// Other message types, kept for forward compatibility.
        case unknown(type: String)
    }

    /// Decodes `{"type":"terminal.frame","encoding":"ansi","full","width","height","seq","bytes":"<base64>"}` and
    /// `{"type":"terminal.closed","reason"}`. Throws `TerminalError.closed` for malformed lines, because the feed
    /// state is unknown after one.
    public static func decode(_ line: Data) throws -> Message {
        guard let json = try? JSONValue.parse(line), let type = json["type"]?.stringValue else {
            throw TerminalError.closed(reason: "malformed terminal output: \(String(decoding: line.prefix(200), as: UTF8.self))")
        }
        switch type {
        case "terminal.frame":
            guard json["encoding"]?.stringValue ?? "ansi" == "ansi",
                  let width = json["width"]?.intValue, let height = json["height"]?.intValue,
                  let seq = json["seq"]?.intValue, seq >= 0,
                  let base64 = json["bytes"]?.stringValue, let bytes = Data(base64Encoded: base64) else {
                throw TerminalError.closed(reason: "malformed terminal.frame")
            }
            return .frame(TerminalFrame(
                sequence: UInt64(seq), columns: width, rows: height, isFull: json["full"]?.boolValue ?? true, bytes: bytes
            ))
        case "terminal.closed":
            return .closed(reason: json["reason"]?.stringValue ?? "closed")
        default:
            return .unknown(type: type)
        }
    }

    /// `control` stdin lines for input, each newline-terminated. Throws `TerminalError.unsupported` for a scroll of
    /// fewer than one line and for a cell outside 0...65535, which Herdr rejects.
    ///
    /// Herdr encodes `terminal.scroll` and `terminal.mouse` for the pane app (docs/research/herdr.md section 3).
    /// A `terminal.scroll` reaches an app that tracks the mouse or uses the alternate screen as one event whatever its
    /// `lines`, so a scroll of n lines becomes n messages of one line each; scrollback moves n lines either way.
    public static func encode(_ input: TerminalInput) throws -> Data {
        switch input {
        case let .bytes(data):
            return try line(["type": "terminal.input", "bytes": .string(data.base64EncodedString())])
        case let .text(text):
            return try line(["type": "terminal.input", "text": .string(text)])
        case let .scroll(direction, lines, cell):
            guard lines > 0 else { throw TerminalError.unsupported("scroll by \(lines) lines") }
            var message: [String: JSONValue] = [
                "type": "terminal.scroll", "direction": .string(direction.rawValue), "lines": 1,
            ]
            if let cell { message.merge(try fields(cell)) { $1 } }
            let step = try line(.object(message))
            return Data((0..<lines).flatMap { _ in step })
        case let .mouse(event):
            var message: [String: JSONValue] = [
                "type": "terminal.mouse", "action": .string(event.action.rawValue),
                "modifiers": .int(Int(event.modifiers.rawValue)),
            ]
            if let button = event.button { message["button"] = .string(button.rawValue) }
            message.merge(try fields(event.cell)) { $1 }
            return try line(.object(message))
        }
    }

    private static func fields(_ cell: TerminalCell) throws -> [String: JSONValue] {
        let range = 0...Int(UInt16.max)
        guard range.contains(cell.column), range.contains(cell.row) else {
            throw TerminalError.unsupported("cell \(cell.column),\(cell.row)")
        }
        return ["column": .int(cell.column), "row": .int(cell.row)]
    }

    private static func line(_ message: JSONValue) throws -> Data {
        try message.data() + Data("\n".utf8)
    }

    /// `control` stdin line for a resize, newline-terminated. Throws `TerminalError.unsupported` for a size below one
    /// cell, which Herdr rejects.
    public static func encodeResize(columns: Int, rows: Int) throws -> Data {
        guard columns > 0, rows > 0 else { throw TerminalError.unsupported("resize to \(columns)x\(rows)") }
        let message: JSONValue = ["type": "terminal.resize", "cols": .int(columns), "rows": .int(rows)]
        return try message.data() + Data("\n".utf8)
    }
}
