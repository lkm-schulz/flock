import Foundation

/// One WebSocket frame (RFC 6455, section 5.2).
struct WebSocketFrame: Sendable, Hashable {
    enum Opcode: UInt8, Sendable {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    var fin: Bool
    var opcode: Opcode
    var payload: Data
}

/// Client side of the WebSocket wire format: the upgrade request, masked frame encoding, frame decoding and message
/// reassembly. Pure; the socket lives in `UnixWebSocketTransport`.
enum WebSocketCodec {
    struct ProtocolError: Error, Hashable, CustomStringConvertible {
        var description: String
    }

    /// HTTP upgrade request for path `/`.
    static func upgradeRequest(key: String) -> Data {
        Data(
            """
            GET / HTTP/1.1\r
            Host: localhost\r
            Upgrade: websocket\r
            Connection: Upgrade\r
            Sec-WebSocket-Key: \(key)\r
            Sec-WebSocket-Version: 13\r
            \r

            """.utf8
        )
    }

    /// Splits the upgrade response off `buffer`: nil while the header is incomplete, else the bytes after the header.
    /// Throws unless the status is `101`. The `Sec-WebSocket-Accept` value is not checked: Foundation has no SHA-1 and
    /// the peer is a local socket owned by the user.
    static func parseUpgradeResponse(_ buffer: Data) throws -> Data? {
        guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16384 { throw ProtocolError(description: "upgrade response header too large") }
            return nil
        }
        let header = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let status = header.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        guard status.split(separator: " ").dropFirst().first == "101" else {
            throw ProtocolError(description: "upgrade refused: \(status)")
        }
        return Data(buffer[end.upperBound...])
    }

    /// Encodes one final client frame, masked with `mask` (4 bytes).
    static func encode(_ opcode: WebSocketFrame.Opcode, payload: Data, mask: [UInt8]) -> Data {
        var frame = Data([0x80 | opcode.rawValue])
        let count = payload.count
        if count < 126 {
            frame.append(0x80 | UInt8(count))
        } else if count <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(contentsOf: [UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
        } else {
            frame.append(0x80 | 127)
            frame.append(contentsOf: (0..<8).reversed().map { UInt8(UInt64(count) >> (UInt64($0) * 8) & 0xFF) })
        }
        frame.append(contentsOf: mask)
        var masked = [UInt8](payload)
        for index in masked.indices { masked[index] ^= mask[index & 3] }
        frame.append(contentsOf: masked)
        return frame
    }

    /// Decodes frames from a byte stream; keeps an incomplete trailing frame until more bytes arrive.
    struct FrameDecoder {
        private var buffer = Data()

        mutating func append(_ chunk: Data) throws -> [WebSocketFrame] {
            buffer.append(chunk)
            var frames: [WebSocketFrame] = []
            while let (frame, length) = try Self.frame(in: buffer) {
                frames.append(frame)
                buffer.removeFirst(length)
            }
            return frames
        }

        private static func frame(in data: Data) throws -> (WebSocketFrame, Int)? {
            let bytes = [UInt8](data.prefix(14))
            guard bytes.count >= 2 else { return nil }
            guard let opcode = WebSocketFrame.Opcode(rawValue: bytes[0] & 0x0F) else {
                throw ProtocolError(description: "unknown opcode \(bytes[0] & 0x0F)")
            }
            let masked = bytes[1] & 0x80 != 0
            var length = UInt64(bytes[1] & 0x7F)
            var offset = 2
            if length == 126 {
                guard bytes.count >= 4 else { return nil }
                length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
                offset = 4
            } else if length == 127 {
                guard bytes.count >= 10 else { return nil }
                length = bytes[2..<10].reduce(0) { $0 << 8 | UInt64($1) }
                offset = 10
            }
            guard length < 1 << 31 else { throw ProtocolError(description: "frame of \(length) bytes") }
            let maskOffset = offset
            if masked { offset += 4 }
            let total = offset + Int(length)
            guard data.count >= total else { return nil }
            let start = data.startIndex
            var payload = [UInt8](data[(start + offset)..<(start + total)])
            if masked {
                let mask = [UInt8](data[(start + maskOffset)..<(start + maskOffset + 4)])
                for index in payload.indices { payload[index] ^= mask[index & 3] }
            }
            return (WebSocketFrame(fin: bytes[0] & 0x80 != 0, opcode: opcode, payload: Data(payload)), total)
        }
    }

    /// Joins fragmented data frames into messages.
    struct MessageAssembler {
        enum Output: Hashable {
            case text(Data)
            case ping(Data)
            case close
        }

        private var partial: Data?

        mutating func accept(_ frame: WebSocketFrame) throws -> Output? {
            switch frame.opcode {
            case .text, .binary:
                guard partial == nil else { throw ProtocolError(description: "new message inside a fragmented one") }
                if frame.fin { return frame.opcode == .text ? .text(frame.payload) : nil }
                partial = frame.payload
                return nil
            case .continuation:
                guard var message = partial else { throw ProtocolError(description: "continuation without message") }
                message.append(frame.payload)
                if frame.fin {
                    partial = nil
                    return .text(message)
                }
                partial = message
                return nil
            case .ping: return .ping(frame.payload)
            case .pong: return nil
            case .close: return .close
            }
        }
    }
}
