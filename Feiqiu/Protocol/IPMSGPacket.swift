import Foundation

/// IP Messenger (FeiQ-compatible) packet:
/// `version:packetNo:user:host:command:extra`
/// Command low 8 bits = mode, high 24 bits = option flags.
enum IPMSG {
    static let port: UInt16 = 2425

    static let brEntry: UInt32 = 0x01
    static let brExit: UInt32 = 0x02
    static let ansEntry: UInt32 = 0x03
    static let sendMsg: UInt32 = 0x20
    static let recvMsg: UInt32 = 0x21

    static let sendCheckOpt: UInt32 = 0x0000_0100
    static let fileAttachOpt: UInt32 = 0x0020_0000
    static let utf8Opt: UInt32 = 0x0080_0000
}

struct IPMSGPacket {
    var packetNo: UInt32
    var user: String
    var host: String
    var command: UInt32
    var extra: Data

    var mode: UInt32 { command & 0xFF }
    var hasUTF8Opt: Bool { command & IPMSG.utf8Opt != 0 }

    /// Extra field text up to the first NUL, decoded per UTF8OPT.
    var text: String {
        let body = extra.split(separator: 0, maxSplits: 1).first ?? Data()
        return GBKCodec.decode(Data(body), utf8Opt: hasUTF8Opt)
    }

    static func parse(_ data: Data) -> IPMSGPacket? {
        // Split on the first five ':' bytes; extra may contain ':'.
        var parts: [Data] = []
        var rest = data
        for _ in 0..<5 {
            guard let idx = rest.firstIndex(of: UInt8(ascii: ":")) else { return nil }
            parts.append(Data(rest[..<idx]))
            rest = Data(rest[rest.index(after: idx)...])
        }
        guard let packetNo = UInt32(String(decoding: parts[1], as: UTF8.self)),
              let command = UInt32(String(decoding: parts[4], as: UTF8.self))
        else { return nil }
        return IPMSGPacket(
            packetNo: packetNo,
            user: GBKCodec.decode(parts[2], utf8Opt: false),
            host: GBKCodec.decode(parts[3], utf8Opt: false),
            command: command,
            extra: rest
        )
    }

    func serialized() -> Data {
        let head = "1:\(packetNo):\(user):\(host):\(command):"
        var data = Data(head.utf8)
        data.append(extra)
        return data
    }
}

enum PacketNo {
    private static var counter = UInt32(Date().timeIntervalSince1970) % 100_000
    private static let lock = NSLock()

    static func next() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return counter
    }
}
