import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ChatView: View {
    @EnvironmentObject private var store: ContactStore
    let contact: Contact
    @State private var draft = ""
    @State private var showingFilePicker = false

    /// Live contact from the store (the passed-in value is a
    /// snapshot), so the title route updates as traffic switches
    /// between TS and WiFi while the chat is open.
    private var liveContact: Contact {
        store.contacts.first(where: { $0.address == contact.address }) ?? contact
    }

    /// Whole conversation as plain text for 全部复制.
    private var copyAllText: String {
        store.messages(for: contact).map { m in
            let who = m.isOutgoing ? "我" : liveContact.displayName
            return m.isFile ? "\(who)：[文件] \(m.fileName ?? "")" : "\(who)：\(m.text)"
        }.joined(separator: "\n")
    }

    var body: some View {
        VStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(store.messages(for: contact)) { message in
                            MessageBubble(message: message, copyAllText: copyAllText)
                                .id(message.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: store.messages.count) { _, _ in
                    if let last = store.messages(for: contact).last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            HStack {
                Button {
                    showingFilePicker = true
                } label: {
                    Image(systemName: "paperclip")
                }
                TextField("输入消息", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                Button("发送") {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    store.send(text: text, to: contact)
                    draft = ""
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .navigationTitle(liveContact.chatTitle)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showingFilePicker,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.sendFile(url: url, to: contact)
            }
        }
    }
}

struct MessageBubble: View {
    @EnvironmentObject private var store: ContactStore
    let message: ChatMessage
    var copyAllText: String = ""
    @State private var showingSelectable = false

    var body: some View {
        HStack {
            if message.isOutgoing { Spacer() }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
                if message.isFile {
                    fileContent
                } else {
                    Text(message.text)
                        .padding(10)
                        .background(message.isOutgoing ? Color.blue : Color.gray.opacity(0.2))
                        .foregroundStyle(message.isOutgoing ? Color.white : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .contextMenu { copyMenu }
                }
                if message.isOutgoing && !message.isFile {
                    HStack(spacing: 8) {
                        Text(sendStateText)
                            .font(.caption2)
                            .foregroundStyle(message.effectiveSendState == .failed
                                             ? Color.red : Color.secondary)
                        if message.effectiveSendState == .failed {
                            Button("重发") { store.retrySend(message) }
                                .font(.caption2)
                        }
                    }
                }
            }
            if !message.isOutgoing { Spacer() }
        }
        .sheet(isPresented: $showingSelectable) {
            SelectableTextSheet(text: message.isFile ? (message.fileName ?? "") : message.text)
        }
    }

    @ViewBuilder
    private var fileContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "doc.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(message.fileName ?? "文件")
                        .font(.subheadline)
                        .lineLimit(2)
                    Text(sizeText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let fraction = store.transferProgress[message.id],
               message.fileState == .sending || message.fileState == .receiving {
                ProgressView(value: fraction)
                Text("\(Int(fraction * 100))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Text(stateText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if !message.isOutgoing,
                   message.fileState == .pending || message.fileState == .failed
                    || message.fileState == .cancelled {
                    Button("接收") { store.receiveFile(message) }
                        .font(.caption)
                }
                if message.fileState == .receiving || message.fileState == .sending
                    || (message.isOutgoing && message.fileState == .offered) {
                    Button(message.isOutgoing && message.fileState == .offered ? "撤销" : "取消") {
                        store.cancelTransfer(message)
                    }
                    .font(.caption)
                }
                if let url = message.localURL,
                   message.fileState == .received || message.fileState == .sent
                    || message.fileState == .offered,
                   FileManager.default.fileExists(atPath: url.path) {
                    ShareLink(item: url) {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.caption)
                    }
                }
            }
        }
        .padding(10)
        .background(message.isOutgoing ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contextMenu { copyMenu }
    }

    @ViewBuilder
    private var copyMenu: some View {
        Button {
            showingSelectable = true
        } label: {
            Label("选择文本", systemImage: "text.cursor")
        }
        Button {
            UIPasteboard.general.string = message.isFile ? (message.fileName ?? "") : message.text
        } label: {
            Label(message.isFile ? "复制文件名" : "复制", systemImage: "doc.on.doc")
        }
        if !copyAllText.isEmpty {
            Button {
                UIPasteboard.general.string = copyAllText
            } label: {
                Label("全部复制", systemImage: "doc.on.doc.fill")
            }
        }
    }

    private var sendStateText: String {
        switch message.effectiveSendState {
        case .sending: return "发送中"
        case .sentUnconfirmed: return "已发送（未确认）"
        case .delivered: return "已送达"
        case .failed: return "发送失败"
        }
    }

    private var sizeText: String {
        guard let size = message.fileSize else { return "" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private var stateText: String {
        switch message.fileState {
        case .offered: return message.delivered ? "等待对方接收" : "已通知，等待对方接收"
        case .sending: return "发送中"
        case .sent: return "已发送"
        case .pending: return "待接收"
        case .receiving: return "接收中"
        case .received: return "已接收（「文件」App 的 Received 文件夹）"
        case .failed: return "传输失败"
        case .cancelled: return "已取消"
        case nil: return ""
        }
    }
}


/// Read-only selectable text (UITextView) so the user can drag-select
/// part of a message and copy it; SwiftUI textSelection conflicts
/// with the bubble contextMenu long-press.
struct SelectableTextSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            SelectableTextView(text: text)
                .padding()
                .navigationTitle("选择文本")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("完成") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("复制全部") { UIPasteboard.general.string = text }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

struct SelectableTextView: UIViewRepresentable {
    let text: String
    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.font = .preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.text = text
        return tv
    }
    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text { tv.text = text }
    }
}
