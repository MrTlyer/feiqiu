import Foundation

@MainActor
final class ContactStore: ObservableObject {
    @Published var contacts: [Contact] = []
    @Published var messages: [ChatMessage] = []
    @Published var debugLog: [String] = []
    /// Live file-transfer fraction (0...1) by message ID; not persisted.
    @Published var transferProgress: [UUID: Double] = [:]
    @Published var nickname: String = UserDefaults.standard.string(forKey: "nickname") ?? "iPhone" {
        didSet { UserDefaults.standard.set(nickname, forKey: "nickname") }
    }

    private let udp = UDPService()
    private let files = FileTransferService()
    private var started = false
    /// Addresses the user swipe-deleted. Discovery (BR_ENTRY/ANSENTRY)
    /// must not resurrect them; an explicit incoming message or manual
    /// re-add clears the suppression. Persisted.
    private var suppressedAddresses: Set<String> = []
    /// Per-message timers flipping "sending" to "sent (unconfirmed)"
    /// when no RECVMSG receipt arrives in time.
    private var receiptTimeouts: [UUID: Task<Void, Never>] = [:]
    private static let receiptTimeoutSeconds: UInt64 = 5
    private var presenceTimer: Task<Void, Never>?
    private var exitTimers: [String: Task<Void, Never>] = [:]
    private var textTriedAddresses: [UUID: Set<String>] = [:]
    /// In-progress inline-image assemblies, keyed by sender+image id.
    private struct ImageAssembly {
        var total: Int
        var chunks: Int
        var code: Int
        var parts: [Int: Data] = [:]
        var startedAt = Date()
    }
    private var imageAssemblies: [String: ImageAssembly] = [:]
    private var completedImageIDs: Set<String> = []

    private var userName: String { "feiqiu-ios" }  // NSUserName() is macOS-only
    /// Identity as in v0.3.7 (fixed "feiqiu-iphone" in v0.4.1 broke
    /// Windows manual file receive on both hosts, reverted).
    private var hostName: String { ProcessInfo.processInfo.hostName }

    func start() {
        guard !started else { return }
        started = true
        ExternalRecordsStore.shared.onLog = { [weak self] line in self?.log(line) }
        loadPersisted()
        importExternalChatRecords()
        udp.onPacket = { [weak self] packet, from, reply in
            Task { @MainActor in self?.handle(packet, from: from, reply: reply) }
        }
        udp.onLog = { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        files.onLog = { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        files.onServeProgress = { [weak self] messageID, fraction, finished, errorText in
            Task { @MainActor in
                self?.serveProgress(messageID: messageID, fraction: fraction,
                                     finished: finished, errorText: errorText)
            }
        }
        log("App 启动 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")，开始监听")
        udp.startListening()
        files.startListening()
        restoreOffers()
        resolveManualContacts()
        announceOnline()
        startPresenceTimer()
    }

    private var backgroundedAt: Date?

    func markBackgrounded() {
        backgroundedAt = Date()
    }

    /// Returning to the foreground must not restart healthy listeners:
    /// the old code restarted unconditionally on every .active (which
    /// also fires right after launch), and the predecessor's async
    /// .cancelled callback then landed after the new listener was
    /// ready. Only a long suspension — where iOS may have killed the
    /// listeners silently — forces a restart, sequenced inside each
    /// service after the old listener's teardown.
    func restartListening() {
        guard started else { return }
        let suspended = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        let force = suspended > 60
        if force {
            log("后台挂起 \(Int(suspended)) 秒，重启监听")
        } else if suspended > 0 {
            log("回前台（挂起 \(Int(suspended)) 秒，不重启监听）")
        }
        udp.startListening(force: force)
        files.startListening(force: force)
        resolveManualContacts()
        announceOnline()
    }

    func log(_ line: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        debugLog.append("[\(time)] \(line)")
        if debugLog.count > 300 { debugLog.removeFirst(debugLog.count - 300) }
    }

    func clearLog() { debugLog.removeAll() }

    /// Map an incoming raw IP back to a manual contact added by domain.
    private func canonicalAddress(for incoming: String) -> String {
        if let match = contacts.first(where: { $0.allAddresses.contains(incoming) }) {
            return match.address
        }
        if let match = contacts.first(where: { $0.resolvedAddress == incoming }) {
            return match.address
        }
        return incoming
    }

    private func resolved(_ address: String, of contact: Contact) -> String {
        address == contact.address ? (contact.resolvedAddress ?? address) : address
    }
    private func preferredTarget(of contact: Contact) -> String {
        resolved(contact.preferredAddresses.first ?? contact.address, of: contact)
    }

    /// Record the address real traffic just used, so the chat title
    /// shows the current route (TS vs WiFi) and updates on switch.
    private func noteRoute(contactAddress: String, route: String) {
        guard let idx = contacts.firstIndex(where: { $0.address == contactAddress }) else { return }
        if contacts[idx].activeRouteAddress != route {
            contacts[idx].activeRouteAddress = route
            log("聊天路由 \(contacts[idx].displayName) -> \(route)（\(Contact.routeType(route))）")
        }
    }

    private func resolveManualContacts() {
        for contact in contacts where contact.isManual {
            for a in contact.allAddresses { resolve(a) }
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
        suppressedAddresses.remove(trimmed)
        let remark = nickname.trimmingCharacters(in: .whitespaces)
        if let idx = contacts.firstIndex(where: { $0.allAddresses.contains(trimmed) }) {
            if !remark.isEmpty { contacts[idx].remarkName = remark }
            contacts[idx].isManual = true
            probe(address: trimmed); resolve(trimmed); persist(); return
        }
        upsert(Contact(address: trimmed,
                       nickname: remark.isEmpty ? trimmed : remark,
                       remarkName: remark.isEmpty ? nil : remark,
                       isManual: true))
        probe(address: trimmed)
        resolve(trimmed)
        persist()
    }

    /// Edit a contact's remark name and address (IP/domain) in place.
    /// Chat history follows the new address; returns false when the
    /// new address already belongs to another contact.
    @discardableResult
    func editContact(_ contact: Contact, newAddress: String, remark: String, extraAddresses: String = "") -> Bool {
        let trimmed = newAddress.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let idx = contacts.firstIndex(where: { $0.address == contact.address })
        else { return false }
        if trimmed != contact.address,
           contacts.contains(where: { $0.address != contact.address && $0.allAddresses.contains(trimmed) }) {
            log("编辑联系人失败：\(trimmed) 已存在")
            return false
        }
        let extras = extraAddresses.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != trimmed }
        if extras.contains(where: { e in
            contacts.contains(where: { $0.address != contact.address && $0.allAddresses.contains(e) })
        }) {
            log("编辑联系人失败：其他地址已被占用")
            return false
        }
        contacts[idx].extraAddresses = extras.isEmpty ? nil : extras
        for e in extras { suppressedAddresses.remove(e); probe(address: e); resolve(e) }
        let cleanRemark = remark.trimmingCharacters(in: .whitespaces)
        contacts[idx].remarkName = cleanRemark.isEmpty ? nil : cleanRemark
        contacts[idx].nickname = cleanRemark.isEmpty ? trimmed : cleanRemark
        contacts[idx].isManual = true
        if trimmed != contact.address {
            contacts[idx].address = trimmed
            contacts[idx].resolvedAddress = nil
            contacts[idx].lastSeen = nil
            for i in messages.indices where messages[i].contactAddress == contact.address {
                messages[i].contactAddress = trimmed
            }
            suppressedAddresses.remove(trimmed)
        }
        log("已编辑联系人 \(contacts[idx].displayName)（\(trimmed)）")
        probe(address: trimmed)
        resolve(trimmed)
        persist()
        return true
    }

    /// WOL devices live in UserDefaults under WOLStore's key; the
    /// backup reads/writes the same key so no live store is needed.
    private static let wolDevicesKey = "wolDevices.v1"

    private func loadWOLDevices() -> [WOLDevice] {
        guard let data = UserDefaults.standard.data(forKey: Self.wolDevicesKey),
              let decoded = try? JSONDecoder().decode([WOLDevice].self, from: data)
        else { return [] }
        return decoded
    }

    /// Export all added contacts + the WOL wake list as JSON backup.
    func exportContactsData() -> Data? {
        let entries = contacts.map {
            ContactBackup.Entry(address: $0.address,
                                remarkName: $0.remarkName,
                                nickname: $0.peerNickname.isEmpty ? $0.nickname : $0.peerNickname,
                                isManual: $0.isManual,
                                addresses: $0.allAddresses)
        }
        let wol = loadWOLDevices()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try? encoder.encode(ContactBackup(contacts: entries, wolDevices: wol))
        log("导出备份：联系人 \(entries.count) 个，WOL 设备 \(wol.count) 个")
        return data
    }

    /// Import a backup, merging contacts by address and WOL devices
    /// by id (falling back to MAC+target); imported values win,
    /// existing entries not in the backup are kept. Old backups
    /// without the WOL field leave the wake list untouched.
    /// Returns (contacts imported, WOL devices imported); (-1, -1)
    /// when the file is not a valid backup.
    @discardableResult
    func importContactsData(_ data: Data) -> (contacts: Int, wol: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(ContactBackup.self, from: data) else {
            log("导入备份失败：文件格式不正确")
            return (-1, -1)
        }
        var imported = 0
        for entry in backup.contacts {
            let address = entry.address.trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty else { continue }
            suppressedAddresses.remove(address)
            let remark = entry.remarkName?.trimmingCharacters(in: .whitespaces)
            var c = Contact(address: address,
                           nickname: (remark?.isEmpty == false) ? remark! : (entry.nickname.isEmpty ? address : entry.nickname),
                           remarkName: (remark?.isEmpty == false) ? remark : nil,
                           isManual: true)
            c.extraAddresses = (entry.addresses ?? []).filter { $0 != address }
            upsert(c)
            probe(address: address)
            resolve(address)
            imported += 1
        }
        mergeDuplicateContacts()
        persist()
        var wolImported = 0
        if let wolDevices = backup.wolDevices {
            var merged = loadWOLDevices()
            for device in wolDevices {
                let mac = device.mac.trimmingCharacters(in: .whitespaces)
                let target = device.target.trimmingCharacters(in: .whitespaces)
                guard !mac.isEmpty, !target.isEmpty else { continue }
                var d = device
                d.mac = mac
                d.target = target
                if let i = merged.firstIndex(where: {
                    $0.id == d.id ||
                    ($0.mac.lowercased() == mac.lowercased() && $0.target == target)
                }) {
                    d.id = merged[i].id
                    merged[i] = d
                } else {
                    merged.append(d)
                }
                wolImported += 1
            }
            if let encoded = try? JSONEncoder().encode(merged) {
                UserDefaults.standard.set(encoded, forKey: Self.wolDevicesKey)
            }
        }
        log("导入备份：联系人 \(imported) 个（当前共 \(contacts.count) 个），WOL 设备 \(wolImported) 个\(backup.wolDevices == nil ? "（旧备份无 WOL 字段，唤醒列表未动）" : "")")
        return (imported, wolImported)
    }

    /// Swipe-delete a contact (manual or discovered). Its chat history is
    /// removed with it; already-downloaded files stay in Documents/Received
    /// (visible in the Files app). The address is suppressed so subnet
    /// scans do not immediately bring it back; if that peer sends a
    /// message, or the user re-adds it manually, it returns.
    func deleteContact(_ contact: Contact) {
        for a in contact.allAddresses { suppressedAddresses.insert(a) }
        if let resolved = contact.resolvedAddress {
            suppressedAddresses.insert(resolved)
        }
        for message in messages where message.contactAddress == contact.address {
            files.removeOffer(messageID: message.id)
            files.cancelDownload(messageID: message.id)
            transferProgress.removeValue(forKey: message.id)
            receiptTimeouts[message.id]?.cancel()
            receiptTimeouts[message.id] = nil
        }
        messages.removeAll { $0.contactAddress == contact.address }
        contacts.removeAll { $0.address == contact.address }
        log("已删除联系人 \(contact.displayName)（\(contact.address)）及聊天记录")
        persist()
        // Flush now (persist only debounces): the external file
        // must drop these records before any import runs, or the
        // import would resurrect the deleted conversation.
        ExternalRecordsStore.shared.syncChatNow(messages: messages, contacts: contacts)
    }

    /// Merge chat records found in the external folder but missing
    /// locally (reinstall / folder switch), same pattern as the
    /// clipboard import. Block format (see syncChatNow):
    /// "[yyyy-MM-dd HH:mm:ss] 我 → <name>：<body>" or
    /// "[yyyy-MM-dd HH:mm:ss] <name> → 我：<body>", body may span
    /// continuation lines. File records ("[文件] name ...") import
    /// as text bubbles carrying that line, so they display and
    /// search normally and re-sync to the identical block; the
    /// file itself is not in the records folder.
    ///
    /// Peer matching: display name / remark / peer nickname /
    /// any address. Unmatched peers get a placeholder contact
    /// (address "history:<name>", or the name itself when it
    /// looks like an IP/hostname) so the conversation is visible
    /// in the list; swipe-edit its address to the real IP/domain
    /// and the history follows, or re-add the real contact with
    /// the same remark and the duplicate merge rehomes it.
    /// Returns false when there is no folder or the external
    /// file is unreadable (caller must not sync over it then).
    @discardableResult
    func importExternalChatRecords() -> Bool {
        guard started else { return false }
        let external = ExternalRecordsStore.shared
        guard let blocks = external.readExternalBlocks(
            fileName: "feiqiu-chat-records.txt", label: "聊天记录") else { return false }
        if external.externalIsLastWritten(fileName: "feiqiu-chat-records.txt", blocks: blocks) {
            return true
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func normalized(_ body: String) -> String {
            // recordBlocks drops blank lines; match that so a
            // local multi-paragraph message dedupes against its
            // external block.
            body.components(separatedBy: "\n").filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        func key(date: Date, outgoing: Bool, peer: String, body: String) -> String {
            fmt.string(from: date) + "\u{1}" + (outgoing ? "out" : "in")
                + "\u{1}" + peer + "\u{1}" + normalized(body)
        }
        var available: [String: Int] = [:]
        for m in messages {
            let peer = contacts.first(where: { $0.address == m.contactAddress })?.displayName
                ?? m.contactAddress
            let body = m.isFile ? "[文件] \(m.fileName ?? "") \(m.text)" : m.text
            available[key(date: m.date, outgoing: m.isOutgoing, peer: peer, body: body),
                      default: 0] += 1
        }
        var added = 0
        var placeholders = 0
        var importedBlocks: [String] = []
        for block in blocks {
            guard block.count > 21,
                  let date = fmt.date(from: String(block.dropFirst().prefix(19)))
            else { continue }
            var rest = String(block.dropFirst(21))
            if rest.hasPrefix(" ") { rest.removeFirst() }
            let outgoing: Bool
            let peer: String
            let body: String
            if rest.hasPrefix("我 → ") {
                outgoing = true
                let tail = String(rest.dropFirst(4))
                guard let sep = tail.range(of: "：") else { continue }
                peer = String(tail[..<sep.lowerBound])
                body = String(tail[sep.upperBound...])
            } else if let sep = rest.range(of: " → 我：") {
                outgoing = false
                peer = String(rest[..<sep.lowerBound])
                body = String(rest[sep.upperBound...])
            } else {
                continue
            }
            guard !peer.isEmpty else { continue }
            let k = key(date: date, outgoing: outgoing, peer: peer, body: body)
            if let n = available[k], n > 0 {
                available[k] = n - 1
                continue
            }
            let contact: Contact
            if let match = contacts.first(where: {
                $0.displayName == peer || $0.remarkName == peer
                    || $0.peerNickname == peer || $0.nickname == peer
                    || $0.allAddresses.contains(peer) || $0.resolvedAddress == peer
            }) {
                contact = match
            } else {
                let looksLikeAddress = peer.contains(".")
                    && peer.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
                let address = looksLikeAddress ? peer : "history:\(peer)"
                suppressedAddresses.remove(address)
                contact = Contact(address: address, nickname: peer,
                                  remarkName: looksLikeAddress ? nil : peer,
                                  isManual: true)
                contacts.append(contact)
                placeholders += 1
                log("聊天记录导入：未匹配到联系人「\(peer)」，已建占位联系人，左滑编辑改成真实 IP/域名后记录跟随")
            }
            messages.append(ChatMessage(contactAddress: contact.address, text: body,
                                        isOutgoing: outgoing, date: date,
                                        delivered: true,
                                        sendState: outgoing ? .sentUnconfirmed : nil))
            importedBlocks.append(block)
            added += 1
        }
        if added > 0 {
            messages.sort { $0.date < $1.date }
            contacts.sort { $0.displayName < $1.displayName }
            external.noteImported(blocks: importedBlocks, fileName: "feiqiu-chat-records.txt")
            log("聊天记录导入：从外部文件夹合并恢复 \(added) 条（占位联系人 \(placeholders) 个），本地共 \(messages.count) 条")
            persist()
            external.syncChatNow(messages: messages, contacts: contacts)
        }
        return true
    }

    /// Announce ourselves (BR_ENTRY) to every contact so peers list
    /// the phone as online; without this Windows FeiQiu does not
    /// know the phone is online and ignores its messages/files
    /// until Windows sends something first ("activation").
    private var probeStep = 0

    private func announceOnline() {
        guard !contacts.isEmpty else { return }
        probeStep += 1
        for contact in contacts where !contact.address.hasPrefix("history:") {
          for rawAddr in contact.allAddresses {
            let address = resolved(rawAddr, of: contact)
            if contact.isOnline {
                probe(address: address)
            } else {
                // Offline peer may ignore BR_ENTRY (mi-WiFi only came
                // back after restarting Windows FeiQiu); rotate probe
                // types so one of them wakes it up.
                let types: [(UInt32, String)] = [(IPMSG.brEntry, "BR_ENTRY"),
                                                 (IPMSG.ansEntry, "ANSENTRY"),
                                                 (0, "NOOPERATION")]
                let (cmd, name) = types[probeStep % types.count]
                let extra = cmd == 0 ? Data() : IPMSGPacket.presenceExtra(nickname: nickname)
                let pkt = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                      host: hostName, command: cmd, extra: extra)
                udp.send(pkt.serialized(), to: address)
                log("离线探测 \(name) -> \(contact.displayName) (\(address)) 第\(probeStep)轮")
                probe(address: address)
            }
          }
        }
        log("上线宣告 BR_ENTRY -> \(contacts.count) 个联系人")
    }

    /// Re-announce every 30 seconds while foregrounded so peers'
    /// online state for the phone never expires.
    private func startPresenceTimer() {
        presenceTimer?.cancel()
        presenceTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.announceOnline()
            }
        }
    }

    func probe(address: String) {
        // BR_ENTRY then ANSENTRY: some FeiQiu builds (X1) answer
        // BR_ENTRY but do not list the sender as online until they
        // also see an ANSENTRY presence packet from it.
        let extra = IPMSGPacket.presenceExtra(nickname: nickname)
        let entry = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                host: hostName, command: IPMSG.brEntry, extra: extra)
        let entryData = entry.serialized()
        udp.send(entryData, to: address)
        let ans = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                              host: hostName, command: IPMSG.ansEntry, extra: extra)
        let ansData = ans.serialized()
        udp.send(ansData, to: address)
        log("上线宣告包 to=\(address) BR_ENTRY \(entryData.count)字节 ANSENTRY \(ansData.count)字节 user=\(userName) host=\(hostName) nick=\(nickname)")
    }

    func send(text: String, to contact: Contact) {
        let message = ChatMessage(contactAddress: contact.address, text: text,
                                  isOutgoing: true, sendState: .sending)
        messages.append(message)
        persist()
        transmit(messageID: message.id)
    }

    /// Clipboard sync (v0.7.0): send pasteboard text to a contact.
    /// Stored without the wire marker; transmit adds it. Content is
    /// never logged (clipboards often hold passwords).
    func sendClipboard(text: String, to contact: Contact) {
        let message = ChatMessage(contactAddress: contact.address, text: text,
                                  isOutgoing: true, sendState: .sending,
                                  isClipboard: true)
        messages.append(message)
        log("发送剪贴板文本 to=\(contact.displayName)（\(text.count) 字）")
        persist()
        transmit(messageID: message.id)
    }

    /// Re-send a message whose UDP send failed (or was never confirmed).
    func retrySend(_ message: ChatMessage) {
        guard message.isOutgoing, !message.isFile else { return }
        updateMessage(message.id) {
            $0.sendState = .sending
            $0.delivered = false
        }
        persist()
        transmit(messageID: message.id)
    }

    /// Put the message on the wire with a fresh packet number and arm
    /// the receipt timeout. A send error marks it failed (retryable);
    /// no RECVMSG within the timeout marks it sent-unconfirmed, since
    /// inbound UDP receipts may be unreachable (e.g. Tailscale via Loon)
    /// even though the peer got the message.
    private func transmit(messageID: UUID, target: String? = nil) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }) else { return }
        let message = messages[idx]
        let contact = contacts.first(where: { $0.address == message.contactAddress })
        let dest = target ?? contact.map { preferredTarget(of: $0) } ?? message.contactAddress
        textTriedAddresses[messageID, default: []].insert(dest)
        if let contact { noteRoute(contactAddress: contact.address, route: dest) }
        if let contact, contact.allAddresses.count > 1 {
            log("消息发送路由 to=\(dest)（优先WiFi，失败切TS）")
        }
        // Clipboard messages carry the marker on the wire so the
        // receiving FeiQiu iOS shows the one-tap copy button;
        // Windows just displays it as a labelled plain message.
        let wireText = message.isClipboard == true
            ? ChatMessage.clipboardMarker + message.text : message.text
        let (body, needsUTF8) = GBKCodec.encodeForSend(wireText)
        var command = IPMSG.sendMsg | IPMSG.sendCheckOpt
        if needsUTF8 { command |= IPMSG.utf8Opt }
        let packetNo = PacketNo.next()
        let packet = IPMSGPacket(packetNo: packetNo, user: userName, host: hostName,
                                 command: command, extra: body)
        messages[idx].packetNo = packetNo
        persist()
        udp.send(packet.serialized(), to: dest) { [weak self] errorText in
            Task { @MainActor in
                guard let self, let errorText else { return }
                self.receiptTimeouts[messageID]?.cancel()
                self.receiptTimeouts[messageID] = nil
                self.updateMessage(messageID) {
                    if !$0.delivered { $0.sendState = .failed }
                }
                self.log("消息发送失败 to=\(dest)：\(errorText)")
                self.persist()
            }
        }
        scheduleReceiptTimeout(messageID: messageID)
    }

    private func scheduleReceiptTimeout(messageID: UUID) {
        receiptTimeouts[messageID]?.cancel()
        receiptTimeouts[messageID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.receiptTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.receiptTimeouts[messageID] = nil
            guard let idx = self.messages.firstIndex(where: { $0.id == messageID }),
                  self.messages[idx].sendState == .sending,
                  !self.messages[idx].delivered else { return }
            // No receipt via preferred route: try the other address once.
            let msg = self.messages[idx]
            if let contact = self.contacts.first(where: { $0.address == msg.contactAddress }) {
                let tried = self.textTriedAddresses[messageID] ?? []
                if let alt = contact.preferredAddresses.map({ self.resolved($0, of: contact) })
                    .first(where: { !tried.contains($0) }) {
                    self.log("消息未确认，切换地址重发 to=\(alt)")
                    self.transmit(messageID: messageID, target: alt)
                    return
                }
            }
            self.messages[idx].sendState = .sentUnconfirmed
            self.log("消息 \(Self.receiptTimeoutSeconds) 秒未收到送达确认，标记为已发送（未确认）")
            self.persist()
        }
    }

    func messages(for contact: Contact) -> [ChatMessage] {
        messages.filter { $0.contactAddress == contact.address }
    }

    // MARK: - Search & favorites (v0.6.8)

    /// Display name for a message's conversation (contact may have
    /// been deleted since; fall back to its address).
    func contactName(for message: ChatMessage) -> String {
        contacts.first(where: { $0.address == message.contactAddress })?.displayName
            ?? message.contactAddress
    }

    /// Global search across all conversations: message text, file
    /// name, and contact name/address. Newest first.
    func searchMessages(_ query: String) -> [ChatMessage] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return messages.filter { m in
            m.text.localizedCaseInsensitiveContains(q)
                || (m.fileName?.localizedCaseInsensitiveContains(q) ?? false)
                || contactName(for: m).localizedCaseInsensitiveContains(q)
                || m.contactAddress.localizedCaseInsensitiveContains(q)
        }.sorted { $0.date > $1.date }
    }

    var favoriteMessages: [ChatMessage] {
        messages.filter(\.favorited).sorted { $0.date > $1.date }
    }

    func toggleFavorite(_ message: ChatMessage) {
        guard let idx = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[idx].isFavorite = !(messages[idx].isFavorite ?? false)
        log(messages[idx].favorited ? "收藏消息（\(contactName(for: messages[idx]))）"
                                    : "取消收藏消息（\(contactName(for: messages[idx]))）")
        persist()
    }

    // MARK: - File sending

    private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Copy the picked file into Documents/Outgoing (so the offer survives
    /// the picker and app restarts), register it for TCP pull, then
    /// announce it with a SENDMSG + FILEATTACHOPT packet.
    func sendFile(url pickedURL: URL, to contact: Contact) {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }

        let fileName = pickedURL.lastPathComponent
        let outgoingDir = Self.documentsURL.appendingPathComponent("Outgoing", isDirectory: true)
        try? FileManager.default.createDirectory(at: outgoingDir, withIntermediateDirectories: true)
        let storedName = "\(UUID().uuidString)-\(fileName)"
        let storedURL = outgoingDir.appendingPathComponent(storedName)
        do {
            try FileManager.default.copyItem(at: pickedURL, to: storedURL)
        } catch {
            log("文件复制失败 \(fileName)：\(error)")
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: storedURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = UInt32((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)

        let packetNo = PacketNo.next()
        let attachment = FileAttachment(fileID: 0, fileName: fileName, fileSize: size,
                                        modifyTime: mtime, fileAttr: IPMSG.fileRegular)
        let (extra, needsUTF8) = IPMSGPacket.fileAttachExtra(text: "", attachment: attachment)
        var command = IPMSG.sendMsg | IPMSG.sendCheckOpt | IPMSG.fileAttachOpt
        if needsUTF8 { command |= IPMSG.utf8Opt }
        let packet = IPMSGPacket(packetNo: packetNo, user: userName, host: hostName,
                                 command: command, extra: extra)

        let message = ChatMessage(
            contactAddress: contact.address, text: "", isOutgoing: true,
            packetNo: packetNo, fileName: fileName, fileSize: size,
            fileState: .offered, localRelativePath: "Outgoing/\(storedName)",
            attachPacketNo: packetNo, attachFileID: 0
        )
        messages.append(message)
        files.registerOffer(.init(messageID: message.id, packetNo: packetNo,
                                  fileID: 0, fileURL: storedURL, fileSize: size))
        // Ensure the TCP pull listener is up before announcing.
        files.startListening()
        let target = preferredTarget(of: contact)
        let altTarget = contact.preferredAddresses.map { resolved($0, of: contact) }
            .first(where: { $0 != target })
        let notifyData = packet.serialized()
        let messageID = message.id
        // First-send-no-reaction fix: Windows FeiQiu ignores a file
        // notify from a peer it does not currently list as online, and
        // the very first UDP datagram to a cold peer can also be lost
        // (ARP/route warm-up). Previously the notify only worked after
        // the peer had sent us something (which created that state).
        // Warm up with BR_ENTRY presence first, then send the notify,
        // and repeat the same packet once if no RECVMSG receipt came
        // back (same packetNo, so the peer dedupes a double delivery).
        log("文件发送预热：先发 BR_ENTRY to=\(target)，再发文件通知 \(fileName)")
        probe(address: target)
        let sendNotify: (String, String) -> Void = { [weak self] label, dest in
            guard let self else { return }
            self.noteRoute(contactAddress: contact.address, route: dest)
            self.udp.sendFromBoundPort(notifyData, to: dest,
                                       keepAliveSeconds: 180) { errorText in
                Task { @MainActor in
                    if let errorText {
                        self.log("文件通知发送失败（\(label)）\(fileName) to=\(dest)：\(errorText)")
                    } else {
                        self.log("文件通知已发出（\(label)）\(fileName)（\(size) 字节）to=\(dest) packet=\(packetNo)，等待对方拉取")
                    }
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            sendNotify("首次", target)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self,
                  let idx = self.messages.firstIndex(where: { $0.id == messageID }),
                  !self.messages[idx].delivered,
                  self.messages[idx].fileState == .offered else { return }
            let dest = altTarget ?? target
            self.log("文件通知 1.5 秒未收到送达确认，\(altTarget == nil ? "重发一次" : "切换地址重发") \(fileName) to=\(dest)")
            self.probe(address: dest)
            try? await Task.sleep(nanoseconds: 300_000_000)
            sendNotify("重发", dest)
        }
        persist()
    }

    /// Re-register offers for outgoing files not yet pulled, so a peer can
    /// still download after this app was relaunched.
    private func restoreOffers() {
        for message in messages where message.isOutgoing
            && (message.fileState == .offered || message.fileState == .sending) {
            guard let packetNo = message.attachPacketNo,
                  let fileID = message.attachFileID,
                  let url = message.localURL,
                  FileManager.default.fileExists(atPath: url.path)
            else { continue }
            files.registerOffer(.init(messageID: message.id, packetNo: packetNo,
                                      fileID: fileID, fileURL: url,
                                      fileSize: message.fileSize ?? 0))
        }
    }

    private func serveProgress(messageID: UUID, fraction: Double,
                               finished: Bool, errorText: String?) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }) else { return }
        transferProgress[messageID] = fraction
        if finished {
            messages[idx].fileState = errorText == nil ? .sent : .failed
            if errorText == nil {
                transferProgress.removeValue(forKey: messageID)
            }
            persist()
        } else {
            messages[idx].fileState = .sending
        }
    }

    // MARK: - File receiving

    func receiveFile(_ message: ChatMessage) {
        guard let packetNo = message.attachPacketNo,
              let fileID = message.attachFileID,
              let fileName = message.fileName else { return }
        let host = message.senderAddress ?? message.contactAddress
        let receivedDir = Self.documentsURL.appendingPathComponent("Received", isDirectory: true)
        try? FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
        let destName = Self.uniqueFileName(fileName, in: receivedDir)
        let destURL = receivedDir.appendingPathComponent(destName)

        updateMessage(message.id) { $0.fileState = .receiving }
        transferProgress[message.id] = 0
        log("开始接收文件 \(fileName) from=\(host)")
        files.download(host: host, packetNo: packetNo, fileID: fileID,
                       user: userName, hostName: hostName,
                       to: destURL, expectedSize: message.fileSize ?? 0,
                       messageID: message.id,
                       progress: { [weak self] fraction in
                           Task { @MainActor in
                               self?.transferProgress[message.id] = fraction
                           }
                       },
                       completion: { [weak self] errorText in
                           Task { @MainActor in
                               guard let self else { return }
                               if let errorText {
                                   self.log("文件接收失败 \(fileName)：\(errorText)")
                                   self.updateMessage(message.id) {
                                       $0.fileState = errorText == "已取消" ? .cancelled : .failed
                                   }
                                   try? FileManager.default.removeItem(at: destURL)
                               } else {
                                   self.log("文件接收完成 \(fileName) -> Received/\(destName)")
                                   self.updateMessage(message.id) {
                                       $0.fileState = .received
                                       $0.localRelativePath = "Received/\(destName)"
                                   }
                               }
                               self.transferProgress.removeValue(forKey: message.id)
                               self.persist()
                           }
                       })
    }

    func cancelTransfer(_ message: ChatMessage) {
        if message.isOutgoing {
            files.removeOffer(messageID: message.id)
            updateMessage(message.id) { $0.fileState = .cancelled }
        } else {
            files.cancelDownload(messageID: message.id)
        }
        transferProgress.removeValue(forKey: message.id)
        persist()
    }

    private func updateMessage(_ id: UUID, _ mutate: (inout ChatMessage) -> Void) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        mutate(&messages[idx])
    }

    private static func uniqueFileName(_ name: String, in directory: URL) -> String {
        let safe = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        var candidate = safe.isEmpty ? "file" : safe
        var counter = 1
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            let base = (safe as NSString).deletingPathExtension
            let ext = (safe as NSString).pathExtension
            candidate = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            counter += 1
        }
        return candidate
    }

    // MARK: - Incoming

    /// ANSENTRY over the inbound connection (source port 2425); an
    /// ephemeral source port gets ignored by FeiQiu. Logs the full
    /// packet hex so the exact bytes can be checked against a capture.
    private func replyAnsEntry(to rawAddress: String, reply: (Data) -> Void) {
        let ans = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                              host: hostName, command: IPMSG.ansEntry,
                              extra: IPMSGPacket.presenceExtra(nickname: nickname))
        let data = ans.serialized()
        reply(data)
        let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
        log("已回复 ANSENTRY to=\(rawAddress)（源端口 2425，\(data.count) 字节）hex=\(hex)")
    }

    private func handle(_ packet: IPMSGPacket, from rawAddress: String,
                        reply: @escaping (Data) -> Void) {
        let address = canonicalAddress(for: rawAddress)
        // Any packet from a known contact proves it is online,
        // whatever the command (except BR_EXIT).
        if packet.mode != IPMSG.brExit,
           let idx = contacts.firstIndex(where: { $0.address == address }) {
            exitTimers[rawAddress]?.cancel(); exitTimers[rawAddress] = nil
            let wasOnline = contacts[idx].isOnline
            contacts[idx].lastSeen = Date()
            var seen = contacts[idx].addressSeen ?? [:]
            seen[rawAddress] = Date(); contacts[idx].addressSeen = seen
            if contacts[idx].peerUser == nil { contacts[idx].peerUser = packet.user }
            if !wasOnline {
                log("联系人上线 \(contacts[idx].displayName) (\(rawAddress)) cmd=0x\(String(packet.mode, radix: 16))")
            }
        }
        if address != rawAddress {
            log("入站 IP \(rawAddress) 匹配手动联系人 \(address)")
        }
        // Real traffic (message/file notify, delivery receipt) pins
        // the displayed route; presence replies do not.
        if packet.mode == IPMSG.sendMsg || packet.mode == IPMSG.recvMsg {
            noteRoute(contactAddress: address, route: rawAddress)
        }
        switch packet.mode {
        case IPMSG.brEntry:
            if suppressedAddresses.contains(address) || suppressedAddresses.contains(rawAddress) {
                log("忽略已删除联系人的发现包 from=\(rawAddress)")
                break
            }
            upsert(Contact(address: address,
                           nickname: packet.text.isEmpty ? packet.user : packet.text,
                           hostName: packet.host, lastSeen: Date(), peerUser: packet.user))
            replyAnsEntry(to: rawAddress, reply: reply)
        case IPMSG.brExit:
            // Same machine on TS+WiFi flaps BR_EXIT; delay 60s and
            // cancel if any address speaks again.
            log("收到 BR_EXIT from=\(rawAddress) user=\(packet.user)，60秒后确认下线")
            exitTimers[rawAddress]?.cancel()
            let exitAt = Date()
            exitTimers[rawAddress] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self,
                      let idx = self.contacts.firstIndex(where: { $0.address == address })
                else { return }
                let seen = self.contacts[idx].addressSeen ?? [:]
                if seen.values.contains(where: { $0 > exitAt }) { return }
                self.contacts[idx].lastSeen = nil
                self.log("联系人确认下线 \(self.contacts[idx].displayName)")
                self.persist()
            }
        case 0:
            // FeiQiu's online-diagnosis sends NOOPERATION + BR_ENTRY and
            // waits for a reaction; answer NOOPERATION with ANSENTRY too,
            // in case the diagnosis only counts a reply to its probe.
            if suppressedAddresses.contains(address) || suppressedAddresses.contains(rawAddress) {
                break
            }
            log("收到 NOOPERATION 探测 from=\(rawAddress)，回复 ANSENTRY")
            replyAnsEntry(to: rawAddress, reply: reply)
        case IPMSG.ansEntry:
            if suppressedAddresses.contains(address) || suppressedAddresses.contains(rawAddress) {
                break
            }
            upsert(Contact(address: address,
                           nickname: packet.text.isEmpty ? packet.user : packet.text,
                           hostName: packet.host, lastSeen: Date(), peerUser: packet.user))
        case IPMSG.sendMsg:
            // An explicit message resurrects a swipe-deleted contact.
            suppressedAddresses.remove(address)
            suppressedAddresses.remove(rawAddress)
            upsert(Contact(address: address,
                           nickname: contacts.contains(where: { $0.address == address }) ? "" : packet.user,
                           hostName: packet.host, lastSeen: Date(), peerUser: packet.user))
            let attachments = packet.attachments
            var displayText = packet.displayText
            // Inline image placeholder: `/~#><8-hex id><B~` precedes the
            // 0xC0 chunks; don't show the raw marker as a text bubble.
            while let marker = displayText.range(of: "/~#>"),
                  let end = displayText.range(of: "<B~", range: marker.upperBound..<displayText.endIndex) {
                let imageID = String(displayText[marker.upperBound..<end.lowerBound])
                log("收到图片占位标记 id=\(imageID) from=\(rawAddress)，等待分片")
                displayText.removeSubrange(marker.lowerBound..<end.upperBound)
            }
            displayText = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            // Marker-only (or otherwise empty) messages get no text
            // bubble; the picture bubble follows when chunks complete.
            if !displayText.isEmpty && (attachments.isEmpty || !packet.textIsAttachmentList) {
                // Clipboard sync: strip the wire marker, flag the
                // message for the one-tap copy button, and keep the
                // content out of the log.
                if displayText.hasPrefix(ChatMessage.clipboardMarker) {
                    let clip = String(displayText.dropFirst(ChatMessage.clipboardMarker.count))
                    log("收到剪贴板文本 from=\(rawAddress) user=\(packet.user)（\(clip.count) 字）")
                    messages.append(ChatMessage(contactAddress: address, text: clip,
                                                isOutgoing: false, delivered: true,
                                                isClipboard: true))
                } else {
                    log("收到消息 from=\(rawAddress) user=\(packet.user)：\(displayText)")
                    messages.append(ChatMessage(contactAddress: address, text: displayText,
                                                isOutgoing: false, delivered: true))
                }
            }
            for attachment in attachments {
                if attachment.isDirectory {
                    log("收到文件夹附件 \(attachment.fileName)，暂不支持文件夹传输，已忽略")
                    continue
                }
                log("收到文件通知 \(attachment.fileName)（\(attachment.fileSize) 字节）from=\(rawAddress)，点「接收」拉取")
                messages.append(ChatMessage(
                    contactAddress: address, text: "", isOutgoing: false,
                    delivered: true, fileName: attachment.fileName,
                    fileSize: attachment.fileSize, fileState: .pending,
                    attachPacketNo: packet.packetNo,
                    attachFileID: attachment.fileID,
                    senderAddress: rawAddress
                ))
            }
            if packet.command & IPMSG.sendCheckOpt != 0 {
                let receipt = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                                          host: hostName, command: IPMSG.recvMsg,
                                          extra: Data("\(packet.packetNo)".utf8))
                reply(receipt.serialized())  // source port 2425, like ANSENTRY
            }
        case IPMSG.sendImage:
            handleImageChunk(packet, address: address, rawAddress: rawAddress, reply: reply)
        case IPMSG.recvMsg:
            if let no = UInt32(packet.text.trimmingCharacters(in: .whitespaces)),
               let idx = messages.firstIndex(where: { $0.packetNo == no }) {
                messages[idx].delivered = true
                messages[idx].sendState = .delivered
                receiptTimeouts[messages[idx].id]?.cancel()
                receiptTimeouts[messages[idx].id] = nil
                log("收到送达确认 packet=\(no)，标记已送达")
            } else {
                log("收到送达确认但未匹配到消息 extra=\(packet.text) from=\(rawAddress)")
            }
        case IPMSG.releaseFiles:
            if let no = UInt32(packet.text.trimmingCharacters(in: .whitespaces), radix: 16)
                ?? UInt32(packet.text.trimmingCharacters(in: .whitespaces)) {
                files.removeOffers(packetNo: no)
                log("对方放弃接收文件 packet=\(no)，已撤销待发")
            }
        default:
            break
        }
        persist()
    }

    /// SENDIMAGE chunk: ack every chunk with 0xC1 (`<id>|<index>#`,
    /// source port 2425 via reply) or FeiQiu resends it repeatedly,
    /// assemble by index, and on completion save + show as a picture.
    private func handleImageChunk(_ packet: IPMSGPacket, address: String,
                                  rawAddress: String, reply: (Data) -> Void) {
        guard let chunk = ImageChunk.parse(extra: packet.extra) else {
            let head = packet.extra.prefix(80)
            log("图片分片解析失败 from=\(rawAddress) bytes=\(packet.extra.count) head=\(String(decoding: head, as: UTF8.self))")
            return
        }
        let ack = IPMSGPacket(packetNo: PacketNo.next(), user: userName,
                              host: hostName, command: IPMSG.imageAck,
                              extra: Data("\(chunk.id)|\(chunk.index)#".utf8))
        reply(ack.serialized())
        let key = "\(address)|\(chunk.id)"
        if completedImageIDs.contains(key) { return }
        // Drop stale partial assemblies (>2 min).
        imageAssemblies = imageAssemblies.filter { Date().timeIntervalSince($0.value.startedAt) < 120 }
        var assembly = imageAssemblies[key]
            ?? ImageAssembly(total: chunk.total, chunks: chunk.chunks, code: chunk.code)
        let isNew = assembly.parts[chunk.index] == nil
        assembly.parts[chunk.index] = chunk.data
        imageAssemblies[key] = assembly
        if isNew {
            log("图片分片 id=\(chunk.id) \(chunk.index)/\(chunk.chunks) offset=\(chunk.offset) len=\(chunk.data.count) total=\(chunk.total) code=\(chunk.code) 已收 \(assembly.parts.count)/\(chunk.chunks)")
        }
        guard assembly.parts.count >= chunk.chunks else { return }
        imageAssemblies.removeValue(forKey: key)
        completedImageIDs.insert(key)
        var data = Data()
        for i in 1...chunk.chunks {
            guard let part = assembly.parts[i] else {
                log("图片拼装缺片 id=\(chunk.id) index=\(i)，放弃")
                return
            }
            data.append(part)
        }
        if data.count > chunk.total { data = Data(data.prefix(chunk.total)) }
        // code 2 = raw JPEG; code 1 = "LZW!" container holding a DIB.
        // Sniff the magic rather than trusting the code field alone.
        var ext = "bin"
        if data.count > 12, data.prefix(4) == Data("LZW!".utf8) {
            let (rawOpt, lzwDetail) = FeiQLZW.decompress(data)
            if let raw = rawOpt {
                log("图片 LZW 解压成功 id=\(chunk.id) \(data.count) -> \(raw.count) 字节 \(lzwDetail)")
                if raw.prefix(2) == Data("BM".utf8) {
                    data = raw; ext = "bmp"
                } else if let bmp = FeiQLZW.dibToBMP(raw) {
                    data = bmp; ext = "bmp"
                } else if raw.prefix(3) == Data([0xFF, 0xD8, 0xFF]) {
                    data = raw; ext = "jpg"
                } else {
                    let head = raw.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                    log("图片 LZW 解压后非 DIB/BMP/JPEG id=\(chunk.id) head=\(head)，暂存 .bin")
                    data = raw
                }
            } else {
                let head = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                log("图片 LZW 解压失败 id=\(chunk.id) code=\(chunk.code) head=\(head) 原因：\(lzwDetail)，暂存 .bin")
            }
        } else if data.prefix(3) == Data([0xFF, 0xD8, 0xFF]) {
            ext = "jpg"
        } else if data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            ext = "png"
        } else if data.prefix(2) == Data("BM".utf8) {
            ext = "bmp"
        } else if let bmp = FeiQLZW.dibToBMP(data) {
            data = bmp; ext = "bmp"
        } else {
            let head = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("图片格式未识别 id=\(chunk.id) code=\(chunk.code) head=\(head)，暂存 .bin")
        }
        let receivedDir = Self.documentsURL.appendingPathComponent("Received", isDirectory: true)
        try? FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
        let fileName = Self.uniqueFileName("图片-\(chunk.id).\(ext)", in: receivedDir)
        do {
            try data.write(to: receivedDir.appendingPathComponent(fileName))
        } catch {
            log("图片保存失败 id=\(chunk.id)：\(error.localizedDescription)")
            return
        }
        log("图片接收完成 id=\(chunk.id) \(data.count) 字节 -> Received/\(fileName)")
        suppressedAddresses.remove(address)
        messages.append(ChatMessage(
            contactAddress: address, text: "", isOutgoing: false,
            delivered: true, fileName: fileName,
            fileSize: Int64(data.count), fileState: .received,
            localRelativePath: "Received/\(fileName)",
            senderAddress: rawAddress
        ))
    }

    private func upsert(_ contact: Contact) {
        if !contact.isManual && suppressedAddresses.contains(contact.address) {
            return
        }
        // Same machine arriving on its other address (same host+user)
        // merges into the existing contact instead of duplicating.
        var contact = contact
        if !contacts.contains(where: { $0.allAddresses.contains(contact.address) }),
           !contact.hostName.isEmpty,
           let idx = contacts.firstIndex(where: {
               $0.hostName == contact.hostName &&
               ($0.peerUser == nil || contact.peerUser == nil || $0.peerUser == contact.peerUser)
           }) {
            var extras = contacts[idx].extraAddresses ?? []
            if !extras.contains(contact.address) { extras.append(contact.address) }
            contacts[idx].extraAddresses = extras
            log("合并地址 \(contact.address) -> \(contacts[idx].displayName)（同主机 \(contact.hostName)）")
            contact.address = contacts[idx].address
        }
        if let idx = contacts.firstIndex(where: { $0.allAddresses.contains(contact.address) }) {
            var existing = contacts[idx]
            if contact.isManual {
                // Manual add/re-add is the only path that sets the remark.
                existing.remarkName = contact.remarkName
                existing.nickname = contact.nickname
            } else if !contact.nickname.isEmpty {
                // Peer updates (ANSENTRY/BR_ENTRY/message) only refresh
                // the peer nickname; never overwrite the user's remark.
                existing.peerNickname = contact.nickname
                if existing.remarkName == nil && !existing.isManual {
                    existing.nickname = contact.nickname
                }
            }
            if !contact.hostName.isEmpty { existing.hostName = contact.hostName }
            if existing.peerUser == nil { existing.peerUser = contact.peerUser }
            var extras = existing.extraAddresses ?? []
            for a in contact.allAddresses where a != existing.address && !extras.contains(a) {
                extras.append(a)
            }
            existing.extraAddresses = extras.isEmpty ? nil : extras
            existing.isManual = existing.isManual || contact.isManual
            if let seen = contact.lastSeen { existing.lastSeen = seen }
            contacts[idx] = existing
        } else {
            var contact = contact
            if !contact.isManual && contact.peerNickname.isEmpty {
                contact.peerNickname = contact.nickname
            }
            contacts.append(contact)
        }
        contacts.sort { $0.displayName < $1.displayName }
    }

    /// Merge existing duplicates: same host, or remarks differing only
    /// by -TS/-WiFi suffix (MI-TS + mi-WiFi). History moves to keeper.
    func mergeDuplicateContacts() {
        func base(_ c: Contact) -> String {
            var name = (c.remarkName ?? "").lowercased()
            for suf in ["-ts", "-wifi", "-wi-fi", "_ts", "_wifi"] where name.hasSuffix(suf) {
                name = String(name.dropLast(suf.count))
            }
            return name
        }
        var changed = true
        while changed {
            changed = false
            outer: for i in contacts.indices {
                for j in contacts.indices where j > i {
                    let a = contacts[i], b = contacts[j]
                    let sameHost = !a.hostName.isEmpty && a.hostName == b.hostName
                    let sameBase = !base(a).isEmpty && base(a) == base(b)
                    guard sameHost || sameBase else { continue }
                    var keeper = a
                    var extras = keeper.extraAddresses ?? []
                    for addr in b.allAddresses where addr != keeper.address && !extras.contains(addr) {
                        extras.append(addr)
                    }
                    keeper.extraAddresses = extras
                    if sameBase, let r = keeper.remarkName {
                        var name = r
                        for suf in ["-TS", "-WiFi", "-ts", "-wifi", "-Wi-Fi"] where name.hasSuffix(suf) {
                            name = String(name.dropLast(suf.count))
                        }
                        keeper.remarkName = name
                    }
                    if keeper.hostName.isEmpty { keeper.hostName = b.hostName }
                    if keeper.peerUser == nil { keeper.peerUser = b.peerUser }
                    keeper.isManual = keeper.isManual || b.isManual
                    if let seen = b.lastSeen, seen > (keeper.lastSeen ?? .distantPast) {
                        keeper.lastSeen = seen
                    }
                    contacts[i] = keeper
                    for m in messages.indices where messages[m].contactAddress == b.address {
                        messages[m].contactAddress = keeper.address
                    }
                    log("已合并联系人 \(b.displayName)（\(b.address)）-> \(keeper.displayName)，地址：\(keeper.allAddresses.joined(separator: ", "))")
                    contacts.remove(at: j)
                    changed = true
                    break outer
                }
            }
        }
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
        UserDefaults.standard.set(Array(suppressedAddresses), forKey: "suppressedAddresses")
        ExternalRecordsStore.shared.scheduleChatSync(messages: messages, contacts: contacts)
    }

    private func loadPersisted() {
        if let data = UserDefaults.standard.data(forKey: "manualContacts"),
           let saved = try? JSONDecoder().decode([Contact].self, from: data) {
            contacts = saved.map { contact in
                var contact = contact
                if contact.isManual, contact.remarkName == nil,
                   !contact.nickname.isEmpty, contact.nickname != contact.address {
                    contact.remarkName = contact.nickname
                }
                return contact
            }
        }
        if let data = UserDefaults.standard.data(forKey: "messages"),
           let saved = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            // Transfers interrupted by termination revert to a retryable state.
            messages = saved.map { message in
                var message = message
                if message.fileState == .receiving { message.fileState = .pending }
                if message.fileState == .sending { message.fileState = .offered }
                // A text message still "sending" at relaunch will never
                // get its receipt; legacy messages have no state at all.
                // Both read as sent-unconfirmed, not eternally sending.
                if message.isOutgoing, !message.isFile, !message.delivered,
                   message.sendState == nil || message.sendState == .sending {
                    message.sendState = .sentUnconfirmed
                }
                return message
            }
        }
        if let saved = UserDefaults.standard.stringArray(forKey: "suppressedAddresses") {
            suppressedAddresses = Set(saved)
        }
        mergeDuplicateContacts()
    }
}
