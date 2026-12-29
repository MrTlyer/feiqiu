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

/// FeiQ "LZW!" container (SENDIMAGE code 1, large screenshots):
/// [0:4] "LZW!", [4:8] uint32 LE uncompressed length,
/// [8:12] uint32 LE IEEE CRC-32 of uncompressed payload,
/// [12:] 9..12-bit circular-dictionary LZW stream
/// (MSB-first bits per byte, LSB-first code bits).
/// Payload is usually a raw Windows DIB. Format verified against
/// GoIM's FeiQ 2013 implementation (Ezreal-byte/GoIM feiq_image.go).
enum FeiQLZW {
    /// Try the GoIM port first, then bit-order / width-bump-timing
    /// variants; CRC-32 in the header is the arbiter. Returns the
    /// payload plus a log line naming the variant that worked, or
    /// nil plus every variant's concrete failure reason.
    static func decompress(_ src: Data) -> (data: Data?, detail: String) {
        var failures: [String] = []
        for msbCode in [false, true] {
            for bump in [0, -1, 1] {
                let name = "\(msbCode ? "msb" : "lsb")/bump\(bump >= 0 ? "+" : "")\(bump)"
                switch decompressVariant(src, msbCode: msbCode, bump: bump) {
                case .success(let raw):
                    return (raw, "variant=\(name)")
                case .failure(let reason):
                    failures.append("\(name): \(reason)")
                }
            }
        }
        return (nil, failures.joined(separator: "; "))
    }

    private enum LZWResult {
        case success(Data)
        case failure(String)
    }

    private static func decompressVariant(_ src: Data, msbCode: Bool, bump: Int) -> LZWResult {
        let bytes = [UInt8](src)
        // Magic is "LZW!" = 4C 5A 57 21 (v0.5.9 had W/Z transposed
        // here, so every variant failed with "bad header" even
        // though the caller's sniff matched).
        guard bytes.count > 12,
              bytes[0] == 0x4C, bytes[1] == 0x5A, bytes[2] == 0x57, bytes[3] == 0x21
        else {
            let magic = bytes.prefix(4).map { String(format: "%02x", $0) }
                .joined(separator: " ")
            return .failure("bad header magic=\(magic) count=\(bytes.count)")
        }
        func u32le(_ i: Int) -> UInt32 {
            UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8
                | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
        }
        let origLen = Int(u32le(4))
        let wantCRC = u32le(8)
        guard origLen > 0, origLen <= 64 * 1024 * 1024 else {
            return .failure("origLen=\(origLen) out of range")
        }
        var out = [UInt8](repeating: 0, count: origLen)
        // Dictionary entries are (offset, length) into `out`.
        var dictOff = [Int](repeating: 0, count: 4096)
        var dictLenArr = [Int](repeating: 0, count: 4096)
        for i in 0..<256 { dictLenArr[i] = 1 }

        var bytePos = 12
        var bitIdx = 0
        var width = 9
        var codeCount = 0x100
        var dictHead = 0x100
        var dictLen = 0
        var outPos = 0
        var codes = 0

        while outPos < origLen {
            var code = 0
            for i in 0..<width {
                guard bytePos < bytes.count else {
                    return .failure("truncated codes=\(codes) outPos=\(outPos)/\(origLen)")
                }
                if bytes[bytePos] & (1 << UInt8(7 - bitIdx)) != 0 {
                    code |= 1 << (msbCode ? width - 1 - i : i)
                }
                bitIdx += 1
                if bitIdx == 8 { bitIdx = 0; bytePos += 1 }
            }
            codes += 1
            if code <= 0xFF {
                out[outPos] = UInt8(code)
            } else {
                if dictLen < 0xF00, code > dictLen + 0xFF {
                    return .failure("invalid code=\(code) dictLen=\(dictLen) codes=\(codes) outPos=\(outPos)")
                }
                let eOff = dictOff[code]
                let eLen = dictLenArr[code]
                guard eLen > 0, eOff >= 0, eOff + eLen <= origLen,
                      outPos + eLen <= origLen else {
                    return .failure("dict OOB code=\(code) eOff=\(eOff) eLen=\(eLen) codes=\(codes) outPos=\(outPos)/\(origLen)")
                }
                for j in 0..<eLen { out[outPos + j] = out[eOff + j] }
            }
            if dictLen == 0xF00 {
                dictHead += 1
                if dictHead >= 0x1000 { dictHead = 0x100 }
            }
            var slot: Int
            if dictLen < 0xF00 {
                slot = dictHead + dictLen
            } else {
                slot = dictHead - 1
                if slot == 0xFF { slot += 0xF00 }
            }
            let entryLen = dictLenArr[code]
            dictOff[slot] = outPos
            dictLenArr[slot] = entryLen + 1
            if dictLen < 0xF00 { dictLen += 1 }
            outPos += entryLen
            codeCount += 1
            if width < 12, codeCount == (1 << width) + bump { width += 1 }
        }
        let gotCRC = crc32(out)
        guard gotCRC == wantCRC else {
            return .failure(String(format: "CRC got=%08x want=%08x codes=%d", gotCRC, wantCRC, codes))
        }
        return .success(Data(out))
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1
            }
            table[i] = c
        }
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Wrap a raw Windows DIB (BITMAPINFOHEADER...) in a BMP file
    /// header so UIImage/QuickLook can display it. Returns nil when
    /// the payload is not a plausible uncompressed DIB.
    static func dibToBMP(_ dib: Data) -> Data? {
        let b = [UInt8](dib)
        guard b.count >= 40 else { return nil }
        func u16le(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32le(_ i: Int) -> Int {
            Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
        }
        let hdrSize = u32le(0)
        let width = Int32(bitPattern: UInt32(u32le(4)))
        let rawHeight = Int32(bitPattern: UInt32(u32le(8)))
        let planes = u16le(12)
        let bpp = u16le(14)
        let compression = u32le(16)
        let colorsUsed = u32le(32)
        guard hdrSize >= 40, hdrSize <= b.count,
              width >= 1, width <= 16384,
              rawHeight != 0, abs(rawHeight) <= 16384,
              planes == 1, [8, 24, 32].contains(bpp),
              compression == 0 || (compression == 3 && bpp == 32)
        else { return nil }
        var pixelOff = hdrSize
        if bpp == 8 {
            let nColors = colorsUsed == 0 ? 256 : colorsUsed
            guard nColors <= 256 else { return nil }
            pixelOff += nColors * 4
        } else if compression == 3, hdrSize == 40 {
            pixelOff += 12
        }
        guard pixelOff <= b.count else { return nil }
        var bmp = Data()
        func appendU16(_ v: Int) {
            bmp.append(UInt8(v & 0xFF)); bmp.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ v: Int) {
            for s in [0, 8, 16, 24] { bmp.append(UInt8((v >> s) & 0xFF)) }
        }
        bmp.append(contentsOf: [0x42, 0x4D]) // "BM"
        appendU32(14 + b.count)
        appendU16(0); appendU16(0)
        appendU32(14 + pixelOff)
        bmp.append(dib)
        return bmp
    }
}
