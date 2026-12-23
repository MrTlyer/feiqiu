import Foundation

/// Windows FeiQ speaks GBK/CP936. Sending defaults to GBK; text that GBK
/// cannot represent (e.g. emoji) falls back to UTF-8 with UTF8OPT set.
/// Receiving decodes by the UTF8OPT flag, otherwise GB18030.
enum GBKCodec {
    static let gb18030: String.Encoding = {
        let cf = CFStringEncoding(0x0632)  // kCFStringEncodingGB_18030_2000
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }()

    /// Encode for sending. Returns data plus whether UTF8OPT must be set.
    static func encodeForSend(_ text: String) -> (data: Data, needsUTF8Opt: Bool) {
        if let gbk = text.data(using: gb18030),
           String(data: gbk, encoding: gb18030) == text {
            return (gbk, false)
        }
        return (Data(text.utf8), true)
    }

    static func decode(_ data: Data, utf8Opt: Bool) -> String {
        if utf8Opt {
            return String(decoding: data, as: UTF8.self)
        }
        return String(data: data, encoding: gb18030) ?? String(decoding: data, as: UTF8.self)
    }
}
