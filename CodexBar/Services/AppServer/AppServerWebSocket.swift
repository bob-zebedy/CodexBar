import Foundation

nonisolated enum AppServerWebSocket {
    static let headerTerminator: [UInt8] = [13, 10, 13, 10]
    private static let tokenBytes = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let optionalWhitespace = CharacterSet(charactersIn: " \t")

    static func handshakeFailure(_ header: Data, expectedAccept: String) -> String? {
        guard header.suffix(4).elementsEqual(headerTerminator) else { return "Incomplete HTTP header" }
        // 未知 HTTP 头字段的值可能含有非 UTF-8 字节, 所以按字节拆行
        let lines = header.dropLast(3).split(separator: 10, omittingEmptySubsequences: false)
        guard let first = lines.first, first.last == 13 else { return "Invalid HTTP status line" }
        let status = first.dropLast().split(separator: 32, maxSplits: 2, omittingEmptySubsequences: false)
        guard status.count == 3, status[2].allSatisfy(isFieldByte), status[0].elementsEqual("HTTP/1.1".utf8), status[1].elementsEqual("101".utf8) else {
            return "Expected HTTP/1.1 101"
        }

        var upgrade: [String] = []
        var hasConnectionUpgrade = false
        var accept: String?
        for line in lines.dropFirst() {
            guard line.last == 13, let colon = line.firstIndex(of: 58) else { return "Invalid HTTP field" }
            let name = line[..<colon]
            let bytes = line[line.index(after: colon)...].dropLast()
            guard !name.isEmpty, name.allSatisfy(tokenBytes.contains),
                  bytes.allSatisfy(isFieldByte) else { return "Invalid HTTP field" }
            let value = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: optionalWhitespace)
            switch String(bytes: name, encoding: .ascii)?.lowercased() {
            case "upgrade": upgrade.append(value ?? "")
            case "connection":
                guard let value else { return "Invalid Connection option" }
                for member in value.split(separator: ",") {
                    let option = member.trimmingCharacters(in: optionalWhitespace)
                    guard option.utf8.allSatisfy(tokenBytes.contains) else { return "Invalid Connection option" }
                    if option.lowercased() == "upgrade" {
                        hasConnectionUpgrade = true
                    }
                }
            case "sec-websocket-accept":
                guard accept == nil else { return "Duplicate Sec-WebSocket-Accept" }
                accept = value ?? ""
            case "sec-websocket-protocol", "sec-websocket-extensions": return "Unrequested WebSocket negotiation"
            default: break
            }
        }

        guard upgrade.count == 1, upgrade[0].lowercased() == "websocket" else { return "Invalid Upgrade" }
        guard hasConnectionUpgrade else { return "Missing Connection upgrade token" }
        guard let accept, accept.utf8.elementsEqual(expectedAccept.utf8) else { return "Invalid Sec-WebSocket-Accept" }
        return nil
    }

    private static func isFieldByte(_ byte: UInt8) -> Bool {
        byte == 9 || (byte >= 32 && byte != 127)
    }

    enum Event {
        case text(Data)
        case control(opcode: UInt8, payload: Data)
        case close(CloseFrame)
    }

    /// 每条连接单独保留未读完的帧, 下次轮询或读取 RPC 响应时可以接着读
    struct Reader {
        private var header: [UInt8] = []
        private var frame: (opcode: UInt8, remaining: Int)?
        private var message = Data()
        private var control = Data()
        // 0 表示分片消息已经开始但还没有正文, 丢弃正文时也要按整条消息检查大小上限
        private var fragmentedBytes: UInt64?
        private(set) var deadline: ContinuousClock.Instant?

        var bytesNeeded: Int {
            frame?.remaining ?? (headerLength - header.count)
        }

        private var headerLength: Int {
            guard header.count >= 2 else { return 2 }
            switch header[1] & 127 {
            case 126: return 4
            case 127: return 10
            default: return 2
            }
        }

        mutating func consume(_ bytes: ArraySlice<UInt8>, maximumMessageSize: Int, discarding: Bool) throws -> Event? {
            if deadline == nil {
                deadline = .now + .seconds(10)
            }
            if let opcode = frame?.opcode {
                if opcode >= 8 {
                    control.append(contentsOf: bytes)
                } else if !discarding {
                    message.append(contentsOf: bytes)
                }
                frame?.remaining -= bytes.count
            } else {
                header.append(contentsOf: bytes)
                guard header.count >= 2 else { return nil }
                let opcode = header[0] & 15
                if opcode == 8, header[0] != 0x88 || header[1] > 125 {
                    return .close(.invalid(code: 1002, diagnostic: "Invalid close frame header"))
                }
                guard header.count == headerLength else { return nil }
                try beginFrame(opcode: opcode, maximumMessageSize: maximumMessageSize)
            }
            guard let completed = frame, completed.remaining == 0 else { return nil }
            frame = nil
            if fragmentedBytes == nil {
                deadline = nil
            }
            if completed.opcode >= 8 {
                defer { control = Data() }
                return completed.opcode == 8 ? .close(.init(payload: control)) : .control(opcode: completed.opcode, payload: control)
            }
            guard fragmentedBytes == nil else { return nil }
            defer { message = Data() }
            return .text(message)
        }

        private mutating func beginFrame(opcode: UInt8, maximumMessageSize: Int) throws {
            let final = header[0] & 128 != 0
            let length = header.count == 2 ? UInt64(header[1] & 127) : header.dropFirst(2).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard header[1] & 128 == 0, header[0] & 0x70 == 0, length <= UInt64(Int64.max) else { throw AppServerError.invalidServerResponse }
            if opcode >= 8 {
                guard [8, 9, 10].contains(opcode), final, length <= 125 else { throw AppServerError.invalidServerResponse }
            } else {
                guard opcode == (fragmentedBytes == nil ? 1 : 0) else { throw AppServerError.invalidServerResponse }
                let total = (fragmentedBytes ?? 0) + length
                guard total <= maximumMessageSize else { throw AppServerError.messageTooLarge(bytes: total, limit: maximumMessageSize) }
                fragmentedBytes = final ? nil : total
            }
            frame = (opcode, Int(length))
            header.removeAll(keepingCapacity: true)
        }
    }

    enum CloseFrame {
        case received(code: UInt16?, reason: String)
        case invalid(code: UInt16, diagnostic: String)

        init(payload: Data) {
            guard !payload.isEmpty else {
                self = .received(code: nil, reason: "")
                return
            }
            guard payload.count >= 2 else {
                self = .invalid(code: 1002, diagnostic: "Incomplete close code")
                return
            }
            let code = payload.prefix(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
            switch code {
            case 1000 ... 1003, 1007 ... 1009, 1011 ... 1014, 3000 ... 4999: break
            default:
                self = .invalid(code: 1002, diagnostic: "Invalid server close code \(code)")
                return
            }
            guard let reason = String(data: payload.dropFirst(2), encoding: .utf8) else {
                self = .invalid(code: 1007, diagnostic: "Invalid UTF-8 close reason")
                return
            }
            self = .received(code: code, reason: reason)
        }

        static func payload(code: UInt16?) -> Data {
            guard let code else { return Data() }
            return Data([UInt8(code >> 8), UInt8(truncatingIfNeeded: code)])
        }
    }
}
