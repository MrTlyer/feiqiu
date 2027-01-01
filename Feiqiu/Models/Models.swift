import Foundation

struct Contact: Identifiable, Hashable, Codable {
    var id: String { address }
    /// IP or MagicDNS hostname.
    var address: String
    /// Legacy/display fallback. For manual contacts this holds the
    /// remark (or address); peer updates must not overwrite it.
    var nickname: String
    /// User-set remark name. Takes priority over the peer nickname
    /// and is never changed by ANSENTRY/message updates.
    var remarkName: String? = nil
    /// Nickname reported by the peer (ANSENTRY/BR_ENTRY/message).
    var peerNickname: String = ""
    var hostName: String = ""
    var isManual: Bool = false
    /// Resolved IPv4 for a MagicDNS hostname; incoming packets carry the
    /// raw IP, so this maps them back to the manual (domain) contact.
    var resolvedAddress: String? = nil
    var lastSeen: Date? = nil
    /// Additional addresses for the same machine (e.g. TS + WiFi).
    /// Optional so contacts persisted before v0.4.8 still decode.
    var extraAddresses: [String]? = nil
    /// Last packet time per raw address, for route preference.
    var addressSeen: [String: Date]? = nil
    /// Peer user name from packets, part of merge identity.
    var peerUser: String? = nil
    /// Address of the most recent real traffic (sent message/file
    /// notify, or received message/delivery receipt). Presence
    /// replies alone do not set it: both TS and WiFi answer those,
    /// so they would make the displayed route flap. Optional so
    /// contacts persisted before v0.4.9 still decode.
    var activeRouteAddress: String? = nil

    /// Route shown in the chat title: last real-traffic address,
    /// else the most recently seen address, else preferred.
    var currentRouteAddress: String {
        if let activeRouteAddress, !activeRouteAddress.isEmpty { return activeRouteAddress }
        if let latest = addressSeen?.max(by: { $0.value < $1.value })?.key { return latest }
        return preferredAddresses.first ?? address
    }
    static func routeType(_ a: String) -> String {
        if isLAN(a) { return "WiFi" }
        let p = a.split(separator: ".").compactMap { Int($0) }
        if p.count == 4, p[0] == 100, (64...127).contains(p[1]) { return "TS" }
        return "直连"
    }
    /// Chat title: name + current route IP and type, e.g.
    /// "X1 · 192.168.x.x WiFi" / "X1 · 100.x.x.x TS".
    var chatTitle: String {
        "\(displayName) · \(currentRouteAddress) \(Self.routeType(currentRouteAddress))"
    }

    var allAddresses: [String] {
        var seen = Set<String>(); var out: [String] = []
        for a in [address] + (extraAddresses ?? []) where !a.isEmpty && seen.insert(a).inserted { out.append(a) }
        return out
    }
    /// LAN (WiFi) addresses first, then TS/other.
    var preferredAddresses: [String] {
        allAddresses.sorted { Self.isLAN($0) && !Self.isLAN($1) }
    }
    static func isLAN(_ a: String) -> Bool {
        let p = a.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        if p[0] == 192 && p[1] == 168 { return true }
        if p[0] == 10 { return true }
        if p[0] == 172 && (16...31).contains(p[1]) { return true }
        return false
    }

    /// Remark first, then peer nickname, then legacy nickname/address.
    var displayName: String {
        if let remarkName, !remarkName.isEmpty { return remarkName }
        if !peerNickname.isEmpty { return peerNickname }
        return nickname.isEmpty ? address : nickname
    }

    var isOnline: Bool {
        guard let lastSeen else { return false }
        return Date().timeIntervalSince(lastSeen) < 120
    }
}

/// Export/import backup of added contacts (address, remark, type).
struct ContactBackup: Codable {
    struct Entry: Codable {
        var address: String
        var remarkName: String? = nil
        var nickname: String = ""
        var isManual: Bool = true
        var addresses: [String]? = nil
    }
    var version: Int = 2
    var exportedAt: Date = Date()
    var contacts: [Entry] = []
    /// WOL wake list (v0.6.6+). Optional so backups exported by
    /// older versions (no such field) still decode; importing one
    /// leaves the current WOL list untouched.
    var wolDevices: [WOLDevice]? = nil
}

/// Lifecycle of a file message. Raw values are persisted, keep stable.
enum FileState: String, Codable {
    case offered      // outgoing: announced, waiting for peer to pull
    case sending      // outgoing: peer is pulling over TCP
    case sent         // outgoing: pull finished
    case pending      // incoming: announced, not downloaded yet
    case receiving    // incoming: TCP pull in progress
    case received     // incoming: saved locally
    case failed
    case cancelled
}

/// Outgoing text-message lifecycle. RECVMSG receipts arrive as inbound
/// UDP, which may never reach the phone (e.g. Loon Tailscale inbound
/// passthrough is TCP-only), so "sending" must time out into
/// `sentUnconfirmed` instead of spinning forever even though the peer
/// already received the message. Raw values are persisted, keep stable.
enum MessageSendState: String, Codable {
    case sending          // packet handed to UDP, awaiting RECVMSG
    case sentUnconfirmed  // sent, but no receipt within the timeout
    case delivered        // RECVMSG received
    case failed           // UDP send itself errored; user can retry
}

struct ChatMessage: Identifiable, Hashable, Codable {
    var id = UUID()
    var contactAddress: String
    var text: String
    var isOutgoing: Bool
    var date = Date()
    var delivered: Bool = false
    /// Nil on messages persisted before send states existed.
    var sendState: MessageSendState? = nil
    /// IPMSG packet number, for matching RECVMSG receipts.
    var packetNo: UInt32? = nil

    /// State for display. Legacy messages (no sendState) that were never
    /// confirmed read as sent-unconfirmed, not eternally "sending".
    var effectiveSendState: MessageSendState {
        if delivered { return .delivered }
        return sendState ?? .sentUnconfirmed
    }

    // MARK: File attachment (nil for plain text messages)
    var fileName: String? = nil
    var fileSize: Int64? = nil
    var fileState: FileState? = nil
    /// Path relative to Documents (outgoing copy or received file).
    var localRelativePath: String? = nil
    /// Incoming pull coordinates: sender packet number + file ID within it.
    var attachPacketNo: UInt32? = nil
    var attachFileID: UInt32? = nil
    /// Raw sender IP for the TCP pull (contactAddress may be a domain).
    var senderAddress: String? = nil
    /// Favorited by long-press (v0.6.8+). Optional so messages
    /// persisted before favorites existed still decode.
    var isFavorite: Bool? = nil

    var favorited: Bool { isFavorite == true }

    /// Clipboard-sync message (v0.7.0+). Optional so older records
    /// decode. On the wire the text carries `clipboardMarker` as a
    /// prefix (Windows FeiQiu just shows it as a plain message);
    /// locally the marker is stripped and this flag drives the
    /// one-tap copy button. Marker detection also covers messages
    /// received from older/other clients that send the prefix.
    var isClipboard: Bool? = nil

    static let clipboardMarker = "[剪贴板]\n"

    var isClipboardMessage: Bool {
        isClipboard == true || text.hasPrefix(Self.clipboardMarker)
    }

    /// Text to put on the pasteboard (marker stripped).
    var clipboardText: String {
        text.hasPrefix(Self.clipboardMarker)
            ? String(text.dropFirst(Self.clipboardMarker.count)) : text
    }

    var isFile: Bool { fileName != nil }

    /// Inline image received via SENDIMAGE chunks (shown as picture).
    var isImageFile: Bool {
        guard let fileName else { return false }
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "bmp"].contains(ext)
    }

    var isVideoFile: Bool {
        guard let fileName else { return false }
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "avi", "mkv", "webm"].contains(ext)
    }

    var isPreviewableFile: Bool { isImageFile || isVideoFile }

    var localURL: URL? {
        guard let localRelativePath else { return nil }
        return FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(localRelativePath)
    }
}
