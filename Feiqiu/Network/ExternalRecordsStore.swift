import Foundation

/// Chat + password-generation records mirrored to a user-chosen
/// folder (e.g. Downloads in the Files app) via a security-scoped
/// bookmark, so deleting Feiqiu does not delete the records.
/// iOS cannot write to Downloads without the user picking it once
/// in the document picker; after that the bookmark persists.
@MainActor
final class ExternalRecordsStore: ObservableObject {
    static let shared = ExternalRecordsStore()
    @Published var folderName: String?
    @Published var lastSyncText: String?
    var onLog: ((String) -> Void)?

    private static let bookmarkKey = "recordsFolderBookmark"
    private var folderURL: URL?
    private var accessing = false
    private var pendingChat: (messages: [ChatMessage], contacts: [Contact])?
    private var chatSyncTask: Task<Void, Never>?

    private init() { resolveBookmark() }

    var hasFolder: Bool { folderURL != nil }

    private func resolveBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        folderURL = url
        folderName = url.lastPathComponent
        accessing = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData() {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
    }

    func setFolder(_ url: URL) {
        if accessing { folderURL?.stopAccessingSecurityScopedResource() }
        accessing = url.startAccessingSecurityScopedResource()
        folderURL = url
        folderName = url.lastPathComponent
        if let data = try? url.bookmarkData() {
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        }
        onLog?("记录保存文件夹已设为「\(url.lastPathComponent)」，聊天与密码记录将自动同步到此，删除飞秋不会删除记录")
    }

    private func write(_ text: String, fileName: String) -> Bool {
        guard let folderURL else { return false }
        let target = folderURL.appendingPathComponent(fileName)
        do {
            try text.write(to: target, atomically: true, encoding: .utf8)
            lastSyncText = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            return true
        } catch {
            onLog?("记录同步失败 \(fileName)：\(error.localizedDescription)")
            return false
        }
    }

    /// Debounced: persist() fires often during transfers.
    func scheduleChatSync(messages: [ChatMessage], contacts: [Contact]) {
        guard hasFolder else { return }
        pendingChat = (messages, contacts)
        chatSyncTask?.cancel()
        chatSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, let pending = self.pendingChat else { return }
            self.pendingChat = nil
            self.syncChatNow(messages: pending.messages, contacts: pending.contacts)
        }
    }

    func syncChatNow(messages: [ChatMessage], contacts: [Contact]) {
        guard hasFolder else { return }
        let names = Dictionary(contacts.map { ($0.address, $0.displayName) },
                               uniquingKeysWith: { first, _ in first })
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = ["飞秋聊天记录（自动同步，删除飞秋不影响本文件）", ""]
        for m in messages.sorted(by: { $0.date < $1.date }) {
            let who = names[m.contactAddress] ?? m.contactAddress
            let dir = m.isOutgoing ? "我 → \(who)" : "\(who) → 我"
            let body = m.isFile ? "[文件] \(m.fileName ?? "") \(m.text)" : m.text
            lines.append("[\(fmt.string(from: m.date))] \(dir)：\(body)")
        }
        if write(lines.joined(separator: "\n") + "\n", fileName: "feiqiu-chat-records.txt") {
            onLog?("聊天记录已同步到「\(folderName ?? "")」/feiqiu-chat-records.txt（\(messages.count) 条）")
        }
    }

    func syncPasswordRecords(_ records: [PasswordRecord]) {
        guard hasFolder else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = ["飞秋密码生成记录（自动同步，删除飞秋不影响本文件）", ""]
        for r in records.sorted(by: { $0.date < $1.date }) {
            lines.append("[\(fmt.string(from: r.date))] \(r.password)（长度 \(r.password.count)，\(r.classes)）")
        }
        if write(lines.joined(separator: "\n") + "\n", fileName: "feiqiu-password-records.txt") {
            onLog?("密码生成记录已同步到「\(folderName ?? "")」/feiqiu-password-records.txt（\(records.count) 条）")
        }
    }
}

struct PasswordRecord: Identifiable, Codable {
    var id = UUID()
    var password: String
    var date = Date()
    var classes: String
}

/// Password history cache (also mirrored to the external folder).
@MainActor
final class PasswordHistory: ObservableObject {
    static let shared = PasswordHistory()
    @Published var records: [PasswordRecord] = []
    private static let key = "passwordRecords"
    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([PasswordRecord].self, from: data) {
            records = saved
        }
    }
    func add(_ record: PasswordRecord) {
        records.append(record)
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
        ExternalRecordsStore.shared.syncPasswordRecords(records)
    }
    func delete(_ record: PasswordRecord) {
        records.removeAll { $0.id == record.id }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
        ExternalRecordsStore.shared.syncPasswordRecords(records)
    }
}
