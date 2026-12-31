import SwiftUI
import UIKit

/// Global message search + favorites list (v0.6.8). Presented as a
/// sheet from the contacts screen; tapping a result opens that
/// conversation. Long-press / swipe toggles the favorite.
struct SearchFavoritesView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var tab = 0  // 0 search, 1 favorites

    private var results: [ChatMessage] {
        tab == 0 ? store.searchMessages(query) : store.favoriteMessages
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
                    TextField("搜索全部聊天记录（文字 / 文件名 / 联系人）", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .padding()
                }
                List {
                    ForEach(results) { message in
                        row(message)
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if results.isEmpty {
                        ContentUnavailableView(
                            tab == 0
                                ? (query.trimmingCharacters(in: .whitespaces).isEmpty
                                   ? "输入关键词搜索" : "没有匹配的消息")
                                : "暂无收藏",
                            systemImage: tab == 0 ? "magnifyingglass" : "star",
                            description: Text(tab == 0
                                ? "搜索范围：全部联系人的文字消息与文件名"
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
