import Foundation

/// Chat + password-generation records mirrored to a user-chosen
/// folder (e.g. Downloads in the Files app) via a security-scoped
/// bookmark, so deleting Feiqiu does not delete the records.
/// iOS cannot write to Downloads without the user picking it once
/// in the document picker; after that the bookmark persists.
///
/// Overwrite protection (v0.6.9): after a reinstall the local
/// records are empty, and picking the same folder again used to
/// sync that emptiness over the backup, destroying it. A sync now
/// reads the existing file first: record lines present externally
/// but missing locally are merged back in (and remembered as
/// "preserved" lines, so later syncs keep carrying them) instead
/// of being overwritten. The one exception is a deletion made in
/// this same install: if the existing file is exactly what this
/// install last wrote, a smaller local set is an intentional
/// deletion and is written as-is.
@MainActor
final class ExternalRecordsStore: ObservableObject {
    static let shared = ExternalRecordsStore()
    @Published var folderName: String?
    @Published var lastSyncText: String?
    var onLog: ((String) -> Void)?

    private static let bookmarkKey = "recordsFolderBookmark"
    private static let preservedKey = "externalPreservedRecordLines"
    private static let lastWrittenKey = "externalLastWrittenRecordLines"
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
        onLog?("记录保存文件夹已设为「\(url.lastPathComponent)」，聊天、密码与剪贴板记录将自动同步到此，删除飞秋不会删除记录")
    }

    // MARK: - Overwrite-protected write

    /// Record blocks in a records file: a "[yyyy-MM-dd HH:mm:ss] ..."
    /// line plus any continuation lines (multi-line message bodies).
    static func recordBlocks(in text: String) -> [String] {
        var blocks: [String] = []
        for line in text.components(separatedBy: "\n") {
            if isRecordLine(line) {
                blocks.append(line)
            } else if !blocks.isEmpty, !line.isEmpty {
                blocks[blocks.count - 1] += "\n" + line
            }
        }
        return blocks
    }

    private static func isRecordLine(_ line: String) -> Bool {
        // "[2026-12-31 22:29:45] ..."
        let chars = Array(line)
        guard chars.count > 20, chars[0] == "[", chars[20] == "]" else { return false }
        let digits: Set<Character> = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"]
        for i in [1, 2, 3, 4, 6, 7, 9, 10, 12, 13, 15, 16, 18, 19] where !digits.contains(chars[i]) {
            return false
        }
        return chars[5] == "-" && chars[8] == "-" && chars[11] == " "
            && chars[14] == ":" && chars[17] == ":"
    }

    /// Blocks in `a` beyond the multiplicity present in `b`.
    private static func multisetDifference(_ a: [String], minus b: [String]) -> [String] {
        var available: [String: Int] = [:]
        for block in b { available[block, default: 0] += 1 }
        var out: [String] = []
        for block in a {
            if let n = available[block], n > 0 {
                available[block] = n - 1
            } else {
                out.append(block)
            }
        }
        return out
    }

    /// Per-block max multiplicity of `a` and `b` (stable when the
    /// same preserved blocks are re-derived on every sync).
    private static func multisetUnion(_ a: [String], _ b: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for block in a { counts[block, default: 0] += 1 }
        var out = a
        var seen: [String: Int] = [:]
        for block in b {
            seen[block, default: 0] += 1
            if seen[block]! > (counts[block] ?? 0) { out.append(block) }
        }
        return out
    }

    private func storedBlocks(_ key: String, for stateKey: String) -> [String] {
        let dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        return dict[stateKey] ?? []
    }

    private func storeBlocks(_ blocks: [String], _ key: String, for stateKey: String) {
        var dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        dict[stateKey] = blocks
        UserDefaults.standard.set(dict, forKey: key)
    }

    /// Write local record blocks to `fileName`, merging in any
    /// external blocks this install does not have (reinstall /
    /// folder switch) rather than overwriting them. Returns the
    /// number of preserved external blocks carried into the file,
    /// or nil if the write was refused or failed.
    private func writeProtected(header: String, localBlocks: [String],
                                  fileName: String, label: String) -> Int? {
        guard let folderURL else { return nil }
        let target = folderURL.appendingPathComponent(fileName)
        let stateKey = folderURL.path + "|" + fileName

        var existingBlocks: [String] = []
        if FileManager.default.fileExists(atPath: target.path) {
            guard let existing = try? String(contentsOf: target, encoding: .utf8) else {
                onLog?("\(label)同步已拒绝：外部文件 \(fileName) 存在但读不出来，为防覆盖丢失未写入")
                return nil
            }
            existingBlocks = Self.recordBlocks(in: existing)
            if existingBlocks.isEmpty,
               !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               localBlocks.isEmpty {
                onLog?("\(label)同步已拒绝：本地为空且外部文件 \(fileName) 有内容，为防覆盖丢失未写入")
                return nil
            }
        }

        var preserved = storedBlocks(Self.preservedKey, for: stateKey)
        let lastWritten = storedBlocks(Self.lastWrittenKey, for: stateKey)
        let extra = Self.multisetDifference(existingBlocks, minus: localBlocks)
        if !extra.isEmpty, existingBlocks != lastWritten {
            // External file was not written by this install (fresh
            // reinstall, or a folder holding an older backup):
            // its extra records must survive. When the file is
            // exactly what this install last wrote, extra blocks
            // are this install's own intentional deletions (or
            // already-preserved blocks) and are not re-added.
            let merged = Self.multisetUnion(preserved, extra)
            if merged.count > preserved.count {
                onLog?("\(label)防覆盖：外部 \(fileName) 有 \(extra.count) 条本地没有的记录，已合并保留，不覆盖（本地 \(localBlocks.count) 条）")
            }
            preserved = merged
        }

        // Local blocks plus preserved external blocks, oldest first.
        // The "[yyyy-MM-dd HH:mm:ss]" prefix sorts lexicographically.
        let finalBlocks = (localBlocks + preserved).enumerated()
            .sorted { (String($0.element.prefix(21)), $0.offset) < (String($1.element.prefix(21)), $1.offset) }
            .map(\.element)
        let text = ([header, ""] + finalBlocks).joined(separator: "\n") + "\n"
        do {
            try text.write(to: target, atomically: true, encoding: .utf8)
        } catch {
            onLog?("记录同步失败 \(fileName)：\(error.localizedDescription)")
            return nil
        }
        lastSyncText = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        storeBlocks(preserved, Self.preservedKey, for: stateKey)
        storeBlocks(finalBlocks, Self.lastWrittenKey, for: stateKey)
        return preserved.count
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
        var blocks: [String] = []
        for m in messages.sorted(by: { $0.date < $1.date }) {
            let who = names[m.contactAddress] ?? m.contactAddress
            let dir = m.isOutgoing ? "我 → \(who)" : "\(who) → 我"
            let body = m.isFile ? "[文件] \(m.fileName ?? "") \(m.text)" : m.text
            blocks.append("[\(fmt.string(from: m.date))] \(dir)：\(body)")
        }
        if let kept = writeProtected(
            header: "飞秋聊天记录（自动同步，删除飞秋不影响本文件）",
            localBlocks: blocks, fileName: "feiqiu-chat-records.txt", label: "聊天记录") {
            let extra = kept > 0 ? "，含外部合并保留 \(kept) 条" : ""
            onLog?("聊天记录已同步到「\(folderName ?? "")」/feiqiu-chat-records.txt（本地 \(messages.count) 条\(extra)）")
        }
    }

    func syncPasswordRecords(_ records: [PasswordRecord]) {
        guard hasFolder else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var blocks: [String] = []
        for r in records.sorted(by: { $0.date < $1.date }) {
            blocks.append("[\(fmt.string(from: r.date))] \(r.password)（长度 \(r.password.count)，\(r.classes)）")
        }
        if let kept = writeProtected(
            header: "飞秋密码生成记录（自动同步，删除飞秋不影响本文件）",
            localBlocks: blocks, fileName: "feiqiu-password-records.txt", label: "密码记录") {
            let extra = kept > 0 ? "，含外部合并保留 \(kept) 条" : ""
            onLog?("密码生成记录已同步到「\(folderName ?? "")」/feiqiu-password-records.txt（本地 \(records.count) 条\(extra)）")
        }
    }
    func syncClipboardRecords(_ records: [ClipboardRecord]) {
        guard hasFolder else { return }
        let blocks = records.sorted(by: { $0.editedDate < $1.editedDate })
            .map { ClipboardRecord.block(for: $0) }
        if let kept = writeProtected(
            header: "飞秋剪贴板记录（自动同步，删除飞秋不影响本文件）",
            localBlocks: blocks, fileName: "feiqiu-clipboard-records.txt", label: "剪贴板记录") {
            let extra = kept > 0 ? "，含外部合并保留 \(kept) 条" : ""
            onLog?("剪贴板记录已同步到「\(folderName ?? "")」/feiqiu-clipboard-records.txt（本地 \(records.count) 条\(extra)）")
        }
    }

    /// External record blocks for import after a reinstall.
    /// nil = no folder, or the file exists but cannot be read
    /// (import and sync must then not overwrite it); [] = no file yet.
    func readExternalBlocks(fileName: String, label: String) -> [String]? {
        guard let folderURL else { return nil }
        let target = folderURL.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: target.path) else { return [] }
        guard let text = try? String(contentsOf: target, encoding: .utf8) else {
            onLog?("\(label)导入已拒绝：外部文件 \(fileName) 存在但读不出来，为防覆盖丢失未导入未写入")
            return nil
        }
        return Self.recordBlocks(in: text)
    }

    func readClipboardExternalBlocks() -> [String]? {
        readExternalBlocks(fileName: "feiqiu-clipboard-records.txt", label: "剪贴板")
    }

    /// True when the external file is exactly what this install
    /// last wrote: anything in it that is missing locally is this
    /// install's own intentional deletion, so import must skip it
    /// (mirrors the writeProtected exception). After a reinstall
    /// there is no last-written state, so this is false and the
    /// backup imports in full.
    func externalIsLastWritten(fileName: String, blocks: [String]) -> Bool {
        guard let folderURL, !blocks.isEmpty else { return false }
        let stateKey = folderURL.path + "|" + fileName
        return blocks == storedBlocks(Self.lastWrittenKey, for: stateKey)
    }

    /// Blocks just imported into local records must leave the
    /// preserved set, or the next sync would write them twice
    /// (once as local, once as preserved external).
    func noteImported(blocks: [String], fileName: String) {
        guard let folderURL, !blocks.isEmpty else { return }
        let stateKey = folderURL.path + "|" + fileName
        let preserved = storedBlocks(Self.preservedKey, for: stateKey)
        guard !preserved.isEmpty else { return }
        storeBlocks(Self.multisetDifference(preserved, minus: blocks),
                    Self.preservedKey, for: stateKey)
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
    private func persistAndSync() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
        ExternalRecordsStore.shared.syncPasswordRecords(records)
    }
    func add(_ record: PasswordRecord) {
        records.append(record)
        persistAndSync()
    }
    func delete(_ record: PasswordRecord) {
        records.removeAll { $0.id == record.id }
        persistAndSync()
    }
    /// Merge records found in the external folder but missing
    /// locally (reinstall / folder switch), same pattern as
    /// ClipboardHistory.importExternal. Block format:
    /// "[yyyy-MM-dd HH:mm:ss] <password>（长度 N，<classes>）";
    /// a block without the suffix (hand-appended) imports as a
    /// plain password. Logs carry counts only, never passwords.
    /// Returns false when there is no folder or the external
    /// file is unreadable (caller must not sync over it then).
    @discardableResult
    func importExternal() -> Bool {
        let external = ExternalRecordsStore.shared
        guard let blocks = external.readExternalBlocks(
            fileName: "feiqiu-password-records.txt", label: "密码记录") else { return false }
        if external.externalIsLastWritten(fileName: "feiqiu-password-records.txt", blocks: blocks) {
            return true
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func key(date: Date, password: String) -> String {
            fmt.string(from: date) + "\u{1}" + password
        }
        var available: [String: Int] = [:]
        for r in records { available[key(date: r.date, password: r.password), default: 0] += 1 }
        var added = 0
        var importedBlocks: [String] = []
        for block in blocks {
            guard block.count > 21,
                  let date = fmt.date(from: String(block.dropFirst().prefix(19)))
            else { continue }
            var rest = String(block.dropFirst(21))
            if rest.hasPrefix(" ") { rest.removeFirst() }
            rest = rest.components(separatedBy: "\n").first ?? rest
            var password = rest
            var classes = "导入"
            if let range = rest.range(of: "（长度 ", options: .backwards),
               rest.hasSuffix("）") {
                password = String(rest[..<range.lowerBound])
                let tail = rest[range.upperBound...].dropLast()
                if let comma = tail.firstIndex(of: "，") {
                    classes = String(tail[tail.index(after: comma)...])
                }
            }
            guard !password.isEmpty else { continue }
            let k = key(date: date, password: password)
            if let n = available[k], n > 0 {
                available[k] = n - 1
            } else {
                records.append(PasswordRecord(password: password, date: date, classes: classes))
                importedBlocks.append(block)
                added += 1
            }
        }
        if added > 0 {
            records.sort { $0.date < $1.date }
            external.noteImported(blocks: importedBlocks, fileName: "feiqiu-password-records.txt")
            external.onLog?("密码记录导入：从外部文件夹合并恢复 \(added) 条，本地共 \(records.count) 条")
            persistAndSync()
        }
        return true
    }
}


/// One saved clipboard text entry. `editedDate` is shown in the
/// list and is the timestamp written to the external records file.
struct ClipboardRecord: Identifiable, Codable {
    var id = UUID()
    var content: String
    var editedDate = Date()

    private static var dateFormatter: DateFormatter {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt
    }

    /// External-file block: "[yyyy-MM-dd HH:mm:ss] first line",
    /// continuation lines indented by two spaces so blank lines
    /// and record-looking lines inside the content survive a
    /// round trip through ExternalRecordsStore.recordBlocks.
    static func block(for record: ClipboardRecord) -> String {
        let lines = record.content.components(separatedBy: "\n")
        var out = "[\(dateFormatter.string(from: record.editedDate))] \(lines.first ?? "")"
        for line in lines.dropFirst() { out += "\n  " + line }
        return out
    }

    static func parse(block: String) -> ClipboardRecord? {
        guard block.count > 21 else { return nil }
        let dateText = String(block.dropFirst().prefix(19))
        guard let date = dateFormatter.date(from: dateText) else { return nil }
        var rest = String(block.dropFirst(21))
        if rest.hasPrefix(" ") { rest.removeFirst() }
        let lines = rest.components(separatedBy: "\n").enumerated().map { index, line in
            index > 0 && line.hasPrefix("  ") ? String(line.dropFirst(2)) : line
        }
        return ClipboardRecord(content: lines.joined(separator: "\n"), editedDate: date)
    }

    /// Identity for import dedupe: the external file only carries
    /// second-precision dates, so compare at that precision.
    var importKey: String {
        Self.dateFormatter.string(from: editedDate) + "\u{1}" + content
    }
}

/// Clipboard history cache (also mirrored to the external folder,
/// so deleting Feiqiu keeps feiqiu-clipboard-records.txt and a
/// reinstall can import it back). Logs carry counts/lengths only,
/// never clipboard content.
@MainActor
final class ClipboardHistory: ObservableObject {
    static let shared = ClipboardHistory()
    @Published var records: [ClipboardRecord] = []
    private static let key = "clipboardRecords"
    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([ClipboardRecord].self, from: data) {
            records = saved
        }
    }
    private func persistAndSync() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
        ExternalRecordsStore.shared.syncClipboardRecords(records)
    }
    func add(content: String) {
        records.append(ClipboardRecord(content: content))
        persistAndSync()
        ExternalRecordsStore.shared.onLog?("剪贴板工具：新增 1 条（\(content.count) 字），共 \(records.count) 条")
    }
    func update(_ record: ClipboardRecord, content: String) {
        guard let i = records.firstIndex(where: { $0.id == record.id }),
              records[i].content != content else { return }
        records[i].content = content
        records[i].editedDate = Date()
        persistAndSync()
        ExternalRecordsStore.shared.onLog?("剪贴板工具：编辑 1 条（\(content.count) 字），共 \(records.count) 条")
    }
    func delete(_ record: ClipboardRecord) {
        records.removeAll { $0.id == record.id }
        persistAndSync()
        ExternalRecordsStore.shared.onLog?("剪贴板工具：删除 1 条，共 \(records.count) 条")
    }
    /// Merge entries found in the external folder but missing
    /// locally (reinstall / folder switch). Multiset merge, so
    /// duplicate entries keep their multiplicity and nothing
    /// local is ever dropped. Unreadable external file: no import,
    /// and the protected sync refuses to overwrite it.
    @discardableResult
    func importExternal() -> Bool {
        let external = ExternalRecordsStore.shared
        guard let blocks = external.readClipboardExternalBlocks() else { return false }
        if external.externalIsLastWritten(fileName: "feiqiu-clipboard-records.txt", blocks: blocks) {
            return true
        }
        var available: [String: Int] = [:]
        for r in records { available[r.importKey, default: 0] += 1 }
        var added = 0
        var importedBlocks: [String] = []
        for block in blocks {
            guard let parsed = ClipboardRecord.parse(block: block) else { continue }
            if let n = available[parsed.importKey], n > 0 {
                available[parsed.importKey] = n - 1
            } else {
                records.append(parsed)
                importedBlocks.append(block)
                added += 1
            }
        }
        if added > 0 {
            records.sort { $0.editedDate < $1.editedDate }
            external.noteImported(blocks: importedBlocks, fileName: "feiqiu-clipboard-records.txt")
            external.onLog?("剪贴板导入：从外部文件夹合并恢复 \(added) 条，本地共 \(records.count) 条")
            persistAndSync()
        }
        return true
    }
}
