import Foundation

@MainActor
final class ContactStore: ObservableObject {
    @Published var contacts: [Contact] = []
    @Published var messages: [ChatMessage] = []
    @Published var debugLog: [String] = []
    @Published var nickname: String = UserDefaults.standard.string(forKey: "nickname") ?? "iPhone" {
        didSet { UserDefaults.standard.set(nickname, forKey: "nickname") }
    }

    private let udp = UDPService()
    private var started = false

    private var userName: String { "feiqiu-ios" }  // NSUserName() is macOS-only
    private var hostName: String { ProcessInfo.processInfo.hostName }

    func start() {
        guard !started else { return }
        started = true
        loadPersisted()
        udp.onPacket = { [weak self] packet, from in
            Task { @MainActor in self?.handle(packet, from: from) }
        }
        udp.onLog = { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        log("App 启动，开始监听")
        udp.startListening()
        resolveManualContacts()
    }

    /// iOS may kill the UDP listener while suspended; restart on foreground.
    func restartListening() {
        guard started else { return }
        log("回到前台，重启监听")
        udp.startListening()
        resolveManualContacts()
    }

    func log(_ line: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        debugLog.append("[\(time)] \(line)")
        if debugLog.count > 300 { debugLog.removeFirst(debugLog.count - 300) }
    }

    func clearLog() { debugLog.removeAll() }

    /// Map an incoming raw IP back to a manual contact added by domain.
    private func canonicalAddress(for incoming: String) -> String {
        if contacts.contains(where: { $0.address == incoming }) { return incoming }
        if let match = contacts.first(where: { $0.resolvedAddress == incoming }) {
            return match.address
        }
        return incoming
    }

    private func resolveManualContacts() {
        for contact in contacts where contact.isManual {
            resolve(contact.address)
        }
    }

    private func resolve(_ address: String) {
        // Skip plain IPv4 addresses.
        if address.split(separator: ".").count == 4,
           address.allSatisfy({ $0.isNumber || $0 == "." }) { return }
        Task.detached { [weak self] in
            let ip = UDPService.resolveIPv4(address)
            await MainActor.run {
                guard let self else { return }
                if let ip, let idx = self.contacts.firstIndex(where: { $0.address == address }) {
                    self.contacts[idx].resolvedAddress = ip
                    self.log("域名解析 \(address) -> \(ip)")
                    self.persist()
                } else {
                    self.log("域名解析失败 \(address)")
                }
            }
        }
    }

    func scan() {
        udp.scanLocalSubnet(nickname: nickname, user: userName, host: hostName)
    }

    func addManualContact(address: String, nickname: String) {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        upsert(Contact(address: trimmed,
                       nickname: nickname.isEmpty ? trimmed : nickname,
                       isManual: true))
        probe(address: trimmed)
        resolve(trimmed)
        persist()
    }

    func probe(address: String) {
        let (extra, _) = GBKCodec.encodeForSend(nickname)
        let packet = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                 host: hostName, command: IPMSG.brEntry, extra: extra)
        udp.send(packet.serialized(), to: address)
    }

    func send(text: String, to contact: Contact) {
        let (body, needsUTF8) = GBKCodec.encodeForSend(text)
        var command = IPMSG.sendMsg | IPMSG.sendCheckOpt
        if needsUTF8 { command |= IPMSG.utf8Opt }
        let packetNo = PacketNo.next()
        let packet = IPMSGPacket(packetNo: packetNo, user: userName, host: hostName,
                                 command: command, extra: body)
        udp.send(packet.serialized(), to: contact.address)
        messages.append(ChatMessage(contactAddress: contact.address, text: text,
                                    isOutgoing: true, packetNo: packetNo))
        persist()
    }

    func messages(for contact: Contact) -> [ChatMessage] {
        messages.filter { $0.contactAddress == contact.address }
    }

    // MARK: - Incoming

    private func handle(_ packet: IPMSGPacket, from rawAddress: String) {
        let address = canonicalAddress(for: rawAddress)
        if address != rawAddress {
            log("入站 IP \(rawAddress) 匹配手动联系人 \(address)")
        }
        switch packet.mode {
        case IPMSG.brEntry:
            upsert(Contact(address: address,
                           nickname: packet.text.isEmpty ? packet.user : packet.text,
                           hostName: packet.host, lastSeen: Date()))
            let (extra, _) = GBKCodec.encodeForSend(nickname)
            let reply = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                    host: hostName, command: IPMSG.ansEntry, extra: extra)
            udp.send(reply.serialized(), to: rawAddress)
        case IPMSG.ansEntry:
            upsert(Contact(address: address,
                           nickname: packet.text.isEmpty ? packet.user : packet.text,
                           hostName: packet.host, lastSeen: Date()))
        case IPMSG.sendMsg:
            log("收到消息 from=\(rawAddress) user=\(packet.user)：\(packet.text)")
            upsert(Contact(address: address,
                           nickname: contacts.contains(where: { $0.address == address }) ? "" : packet.user,
                           hostName: packet.host, lastSeen: Date()))
            messages.append(ChatMessage(contactAddress: address, text: packet.text,
                                        isOutgoing: false, delivered: true))
            if packet.command & IPMSG.sendCheckOpt != 0 {
                let receipt = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                          host: hostName, command: IPMSG.recvMsg,
                                          extra: Data("\(packet.packetNo)".utf8))
                udp.send(receipt.serialized(), to: rawAddress)
            }
        case IPMSG.recvMsg:
            if let no = UInt32(packet.text.trimmingCharacters(in: .whitespaces)),
               let idx = messages.firstIndex(where: { $0.packetNo == no }) {
                messages[idx].delivered = true
            }
        default:
            break
        }
        persist()
    }

    private func upsert(_ contact: Contact) {
        if let idx = contacts.firstIndex(where: { $0.address == contact.address }) {
            var existing = contacts[idx]
            if !contact.nickname.isEmpty { existing.nickname = contact.nickname }
            if !contact.hostName.isEmpty { existing.hostName = contact.hostName }
            existing.isManual = existing.isManual || contact.isManual
            if let seen = contact.lastSeen { existing.lastSeen = seen }
            contacts[idx] = existing
        } else {
            contacts.append(contact)
        }
        contacts.sort { $0.nickname < $1.nickname }
    }

    // MARK: - Persistence (UserDefaults JSON; swap for a real store later)

    private func persist() {
        let manual = contacts.filter(\.isManual)
        if let data = try? JSONEncoder().encode(manual) {
            UserDefaults.standard.set(data, forKey: "manualContacts")
        }
        if let data = try? JSONEncoder().encode(messages) {
            UserDefaults.standard.set(data, forKey: "messages")
        }
    }

    private func loadPersisted() {
        if let data = UserDefaults.standard.data(forKey: "manualContacts"),
           let saved = try? JSONDecoder().decode([Contact].self, from: data) {
            contacts = saved
        }
        if let data = UserDefaults.standard.data(forKey: "messages"),
           let saved = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            messages = saved
        }
    }
}
