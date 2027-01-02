import SwiftUI
import UIKit

/// Global search + favorites list (v0.6.8; search widened in
/// v0.7.4 to clipboard entries and password records). Presented
/// as a sheet from the contacts screen; tapping a chat result
/// opens that conversation, a clipboard result opens its editor,
/// a password result opens the generator with that record
/// highlighted. Long-press / swipe toggles the favorite on chat
/// results. The query and matched content are never logged.
struct SearchFavoritesView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var clipboardHistory = ClipboardHistory.shared
    @ObservedObject private var passwordHistory = PasswordHistory.shared
    @State private var query = ""
    @State private var tab = 0  // 0 search, 1 favorites
    @State private var editingClipboard: ClipboardRecord?
    @State private var highlightedPassword: PasswordRecord?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var chatResults: [ChatMessage] {
        store.searchMessages(query)
    }

    private var clipboardResults: [ClipboardRecord] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        return clipboardHistory.records
            .filter { $0.content.localizedCaseInsensitiveContains(q) }
            .sorted { $0.editedDate > $1.editedDate }
    }

    private var passwordResults: [PasswordRecord] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        return passwordHistory.records
            .filter {
                $0.password.localizedCaseInsensitiveContains(q)
                    || $0.classes.localizedCaseInsensitiveContains(q)
            }
            .sorted { $0.date > $1.date }
    }

    private var searchIsEmpty: Bool {
        chatResults.isEmpty && clipboardResults.isEmpty && passwordResults.isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text("搜索").tag(0)
                    Text("收藏（\(store.favoriteMessages.count)）").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 8)
                if tab == 0 {
                    TextField("搜索聊天 / 剪贴板 / 密码记录", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .padding()
                }
                List {
                    if tab == 1 {
                        ForEach(store.favoriteMessages) { message in
                            row(message)
                        }
                    } else {
                        if !chatResults.isEmpty {
                            Section("聊天记录（\(chatResults.count)）") {
                                ForEach(chatResults) { message in
                                    row(message)
                                }
                            }
                        }
                        if !clipboardResults.isEmpty {
                            Section("剪贴板（\(clipboardResults.count)）") {
                                ForEach(clipboardResults) { record in
                                    clipboardRow(record)
                                }
                            }
                        }
                        if !passwordResults.isEmpty {
                            Section("密码记录（\(passwordResults.count)）") {
                                ForEach(passwordResults) { record in
                                    passwordRow(record)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if tab == 1 ? store.favoriteMessages.isEmpty : searchIsEmpty {
                        ContentUnavailableView(
                            tab == 0
                                ? (trimmedQuery.isEmpty
                                   ? "输入关键词搜索" : "没有匹配的结果")
                                : "暂无收藏",
                            systemImage: tab == 0 ? "magnifyingglass" : "star",
                            description: Text(tab == 0
                                ? "搜索范围：全部聊天记录（文字 / 文件名 / 联系人）、剪贴板内容、密码生成记录"
                                : "在聊天里长按消息，选「收藏」即可加到这里"))
                    }
                }
            }
            .navigationTitle("搜索与收藏")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Contact.self) { contact in
                ChatView(contact: contact)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editingClipboard) { record in
                ClipboardEditorView(record: record)
            }
            .sheet(item: $highlightedPassword) { record in
                PasswordGeneratorView(highlightRecordID: record.id)
                    .environmentObject(store)
            }
            .onAppear {
                // Pick up anything restored into the external
                // folder since the tool pages were last opened.
                clipboardHistory.importExternal()
                passwordHistory.importExternal()
            }
        }
    }

    private func clipboardRow(_ record: ClipboardRecord) -> some View {
        Button { editingClipboard = record } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label("剪贴板", systemImage: "doc.on.clipboard")
                        .font(.subheadline).bold()
                    Spacer()
                    Text(record.editedDate, format: .dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text(record.content)
                    .font(.body)
                    .lineLimit(3)
                    .foregroundStyle(.primary)
                Text("\(record.content.count) 字 · 点按编辑")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = record.content
            } label: {
                Label("复制到剪贴板", systemImage: "doc.on.doc")
            }
        }
    }

    private func passwordRow(_ record: PasswordRecord) -> some View {
        Button { highlightedPassword = record } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label("密码记录", systemImage: "key")
                        .font(.subheadline).bold()
                    Spacer()
                    Text(record.date, format: .dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text(record.password)
                    .font(.body.monospaced())
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                Text("\(record.classes) · 点按打开密码生成器")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = record.password
            } label: {
                Label("复制密码", systemImage: "doc.on.doc")
            }
        }
    }

    @ViewBuilder
    private func row(_ message: ChatMessage) -> some View {
        let contact = store.contacts.first(where: { $0.address == message.contactAddress })
        Group {
            if let contact {
                NavigationLink(value: contact) { rowContent(message) }
            } else {
                rowContent(message)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                store.toggleFavorite(message)
            } label: {
                Label(message.favorited ? "取消收藏" : "收藏",
                      systemImage: message.favorited ? "star.slash" : "star")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button {
                store.toggleFavorite(message)
            } label: {
                Label(message.favorited ? "取消收藏" : "收藏",
                      systemImage: message.favorited ? "star.slash" : "star")
            }
            Button {
                UIPasteboard.general.string =
                    message.isFile ? (message.fileName ?? "") : message.text
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
    }

    private func rowContent(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(store.contactName(for: message))
                    .font(.subheadline).bold()
                if message.favorited {
                    Image(systemName: "star.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
                Text(message.date, format: .dateTime.month().day().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(message.isFile
                 ? "[文件] \(message.fileName ?? "")"
                 : message.text)
                .font(.body)
                .lineLimit(3)
            Text(message.isOutgoing ? "我发送" : "对方发送")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
