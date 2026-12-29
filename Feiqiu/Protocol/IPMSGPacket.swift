import Foundation
import UIKit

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
    /// TCP: request file data. Extra = `packetID:fileID:offset`, all hex.
    static let getFileData: UInt32 = 0x60
    /// UDP: receiver discards the attachment offer. Extra = packetID (hex).
    static let releaseFiles: UInt32 = 0x61
    static let getDirFiles: UInt32 = 0x62
    /// UDP: inline (pasted) image chunk, 512 raw bytes per packet.
    static let sendImage: UInt32 = 0xC0
    /// UDP: per-chunk image acknowledgement. Extra = `<id>|<index>#`.
    static let imageAck: UInt32 = 0xC1

    static let sendCheckOpt: UInt32 = 0x0000_0100
    static let fileAttachOpt: UInt32 = 0x0020_0000
    static let utf8Opt: UInt32 = 0x0080_0000

    /// Attachment fileattr low 8 bits.
    static let fileRegular: UInt32 = 0x01
    static let fileDir: UInt32 = 0x02
}

/// One entry of the attachment list that follows the message text
/// (after a NUL byte) in a SENDMSG packet with FILEATTACHOPT:
/// `fileID:filename:size:mtime:fileattr:` — size/mtime/fileattr in hex,
/// entries separated by 0x07, ':' inside a filename escaped as '::'.
struct FileAttachment {
    var fileID: UInt32
    var fileName: String
    var fileSize: Int64
    var modifyTime: UInt32
    var fileAttr: UInt32

    var isDirectory: Bool { fileAttr & 0xFF == IPMSG.fileDir }
}

struct IPMSGPacket {
    var packetNo: UInt32
    var user: String
    var host: String
    var command: UInt32
    var extra: Data

    var mode: UInt32 { command & 0xFF }
    var hasUTF8Opt: Bool { command & IPMSG.utf8Opt != 0 }
    var hasFileAttach: Bool { command & IPMSG.fileAttachOpt != 0 }

    /// Extra field text up to the first NUL, decoded per UTF8OPT.
    var text: String {
        let body = extra.split(separator: 0, maxSplits: 1).first ?? Data()
        return GBKCodec.decode(Data(body), utf8Opt: hasUTF8Opt)
    }

    /// Text for display: FeiQiu appends a font descriptor like
    /// `{/font;-11 0 0 0 400 ... 微软雅黑 8404992;}` to messages;
    /// strip it (and any similar `{/...;}` tag) before showing.
    var displayText: String {
        var result = text
        while let open = result.range(of: "{/"),
              let close = result.range(of: ";}", range: open.lowerBound..<result.endIndex) {
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the text body is actually the raw attachment list
    /// (`fileID:filename:size:mtime:attr:`) rather than a message.
    /// Some FeiQiu builds put it before the NUL, so showing it as a
    /// text bubble duplicates the file bubble.
    var textIsAttachmentList: Bool {
        guard hasFileAttach, !attachments.isEmpty else { return false }
        let body = displayText.trimmingCharacters(in: CharacterSet(charactersIn: "\u{07}"))
        return attachments.contains { body.hasPrefix("\(String($0.fileID, radix: 16)):") && body.contains($0.fileName) }
            || Self.parseAttachmentEntry(body) != nil
    }

    /// Parsed attachment list (empty unless FILEATTACHOPT with a NUL section).
    var attachments: [FileAttachment] {
        guard hasFileAttach,
              let nul = extra.firstIndex(of: 0) else { return [] }
        let listData = extra[extra.index(after: nul)...]
        return listData.split(separator: 0x07).compactMap { entry in
            Self.parseAttachmentEntry(GBKCodec.decode(Data(entry), utf8Opt: hasUTF8Opt))
        }
    }

    private static func parseAttachmentEntry(_ entry: String) -> FileAttachment? {
        // Split on single ':'; '::' is an escaped ':' inside the filename.
        var fields: [String] = []
        var current = ""
        var chars = Array(entry)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == ":" {
                if i + 1 < chars.count && chars[i + 1] == ":" {
                    current.append(":")
                    i += 2
                } else {
                    fields.append(current)
                    current = ""
                    i += 1
                }
            } else {
                current.append(c)
                i += 1
            }
        }
        fields.append(current)
        guard fields.count >= 5,
              let fileID = UInt32(fields[0], radix: 16) ?? UInt32(fields[0]),
              !fields[1].isEmpty,
              let size = Int64(fields[2], radix: 16)
        else { return nil }
        return FileAttachment(
            fileID: fileID,
            fileName: fields[1],
            fileSize: size,
            modifyTime: UInt32(fields[3], radix: 16) ?? 0,
            fileAttr: UInt32(fields[4], radix: 16) ?? IPMSG.fileRegular
        )
    }

    /// Build the extra field for a SENDMSG announcing one file:
    /// message text, NUL, attachment entry, 0x07 terminator.
    /// Filename is GBK unless it needs UTF-8 (then UTF8OPT must be set,
    /// reported via the returned flag).
    static func fileAttachExtra(text: String, attachment: FileAttachment)
        -> (extra: Data, needsUTF8Opt: Bool)
    {
        let safeName = attachment.fileName
            .replacingOccurrences(of: ":", with: "::")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let entry = String(
            format: "%x:%@:%llx:%x:%x:",
            attachment.fileID, safeName, attachment.fileSize,
            attachment.modifyTime, attachment.fileAttr
        )
        let (textData, textNeedsUTF8) = GBKCodec.encodeForSend(text)
        let (entryData, entryNeedsUTF8) = GBKCodec.encodeForSend(entry)
        if textNeedsUTF8 || entryNeedsUTF8 {
            var extra = Data(text.utf8)
            extra.append(0)
            extra.append(Data(entry.utf8))
            extra.append(0x07)
            return (extra, true)
        }
        var extra = textData
        extra.append(0)
        extra.append(entryData)
        extra.append(0x07)
        return (extra, false)
    }

    /// Extra field for presence packets (BR_ENTRY / ANSENTRY):
    /// `nickname\0group\0` — GBK, BOTH NULs required. Standard IPMSG
    /// parsers match `(.*?)\0(.*?)\0`; a missing trailing NUL after an
    /// empty group (`nickname\0`) can make FeiQiu drop the packet and
    /// never list the sender as online.
    static func presenceExtra(nickname: String, group: String = "") -> Data {
        var extra = GBKCodec.encodeForSend(nickname).data
        extra.append(0)
        extra.append(GBKCodec.encodeForSend(group).data)
        extra.append(0)
        return extra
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

    /// FeiQiu's extended version field, as sent by the Windows client
    /// (2013-era format): `1_lbt6_0#128#<MAC>#0#0#0#4001#9`.
    /// Plain IPMSG "1" works with some FeiQiu builds but others (X1)
    /// accept the UDP packets yet drop the TCP GETFILEDATA request
    /// immediately. iOS hides the real Wi-Fi MAC, so derive a stable
    /// locally-administered one from identifierForVendor.
    static let versionField: String = {
        let uuid = UIDevice.current.identifierForVendor?.uuidString
            .replacingOccurrences(of: "-", with: "") ?? "020000000001"
        var mac = Array(uuid.prefix(12).uppercased())
        while mac.count < 12 { mac.append("0") }
        mac[1] = "2" // locally administered, unicast
        return "1_lbt6_0#128#\(String(mac))#0#0#0#4001#9"
    }()

    func serialized() -> Data {
        let head = "\(Self.versionField):\(packetNo):\(user):\(host):\(command):"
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

/// One chunk of a FeiQiu inline image (SENDIMAGE 0xC0).
/// Extra = `id|total|offset|chunks|index|chunkLen|0|code|0|flags#`
/// + one NUL + raw bytes. index is 1-based; code 2 = JPEG,
/// code 1 = FeiQiu's proprietary `LZW!` container.
struct ImageChunk {
    var id: String
    var total: Int
    var offset: Int
    var chunks: Int
    var index: Int
    var code: Int
    var data: Data

    static func parse(extra: Data) -> ImageChunk? {
        guard let hash = extra.firstIndex(of: UInt8(ascii: "#")) else { return nil }
        let header = String(decoding: extra[..<hash], as: UTF8.self)
        let f = header.split(separator: "|", omittingEmptySubsequences: false)
        guard f.count >= 10,
              let total = Int(f[1]), let offset = Int(f[2]),
              let chunks = Int(f[3]), let index = Int(f[4]),
              let chunkLen = Int(f[5]), let code = Int(f[7]),
              total > 0, chunks > 0, index >= 1, index <= chunks,
              offset >= 0, chunkLen > 0
        else { return nil }
        var start = extra.index(after: hash)
        if start < extra.endIndex, extra[start] == 0 {
            start = extra.index(after: start)
        }
        let available = extra.distance(from: start, to: extra.endIndex)
        let take = min(chunkLen, available)
        guard take > 0 else { return nil }
        let end = extra.index(start, offsetBy: take)
        return ImageChunk(id: String(f[0]), total: total, offset: offset,
                          chunks: chunks, index: index, code: code,
                          data: Data(extra[start..<end]))
    }
}
