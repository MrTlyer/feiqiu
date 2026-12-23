import Foundation

struct Contact: Identifiable, Hashable, Codable {
    var id: String { address }
    /// IP or MagicDNS hostname.
    var address: String
    var nickname: String
    var hostName: String = ""
    var isManual: Bool = false
    var lastSeen: Date? = nil

    var isOnline: Bool {
        guard let lastSeen else { return false }
        return Date().timeIntervalSince(lastSeen) < 120
    }
}

struct ChatMessage: Identifiable, Hashable, Codable {
    var id = UUID()
    var contactAddress: String
    var text: String
    var isOutgoing: Bool
    var date = Date()
    var delivered: Bool = false
    /// IPMSG packet number, for matching RECVMSG receipts.
    var packetNo: UInt32? = nil
}
