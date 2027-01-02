import SwiftUI
import UIKit
import UniformTypeIdentifiers
import QuickLook
import AVFoundation
import PhotosUI
import CoreTransferable

struct ChatView: View {
    @EnvironmentObject private var store: ContactStore
    let contact: Contact
    @State private var draft = ""
    @State private var showingFilePicker = false
    @State private var showingPhotosPicker = false
    @State private var pickedItem: PhotosPickerItem?
    /// Clipboard text awaiting send confirmation (preview first, so
    /// a stray tap never sends whatever happens to be copied).
    @State private var clipboardToSend: String?
    @State private var clipboardEmpty = false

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

    /// Truncated preview for the clipboard-send confirmation.
    private var clipboardPreview: String {
        guard let s = clipboardToSend else { return "" }
        let head = String(s.prefix(120))
        return s.count > 120 ? "\(head)…（共 \(s.count) 字）" : head
    }

    var body: some View {
        VStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(store.messages(for: contact)) { message in
                            MessageBubble(message: message, copyAllText: copyAllText,
                                          onReply: { quoted in
                                              draft = "回复「\(quoted)」："
                                          })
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
                Button {
                    showingPhotosPicker = true
                } label: {
                    Image(systemName: "photo.on.rectangle")
                }
                Button {
                    // Read the pasteboard only on explicit tap.
                    if let s = UIPasteboard.general.string,
                       !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        clipboardToSend = s
                    } else {
                        clipboardEmpty = true
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .accessibilityLabel("发送剪贴板")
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
        .onAppear { store.importExternalChatRecords() }
        .navigationTitle(liveContact.chatTitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("发送剪贴板到 \(liveContact.displayName)？",
                            isPresented: Binding(
                                get: { clipboardToSend != nil },
                                set: { if !$0 { clipboardToSend = nil } }),
                            titleVisibility: .visible) {
            Button("发送") {
                if let s = clipboardToSend {
                    store.sendClipboard(text: s, to: contact)
                }
                clipboardToSend = nil
            }
            Button("取消", role: .cancel) { clipboardToSend = nil }
        } message: {
            Text(clipboardPreview)
        }
        .alert("剪贴板没有文本", isPresented: $clipboardEmpty) {
            Button("好", role: .cancel) {}
        }
        .photosPicker(isPresented: $showingPhotosPicker,
                      selection: $pickedItem,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            pickedItem = nil
            Task { await sendPicked(item) }
        }
        .fileImporter(isPresented: $showingFilePicker,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.sendFile(url: url, to: contact)
            }
        }
    }

    /// Album pick -> existing file-send path. Images are re-encoded
    /// as JPEG (HEIC would not display on Windows FeiQiu); videos
    /// are copied as-is via a file representation (no full load
    /// into memory).
    private func sendPicked(_ item: PhotosPickerItem) async {
        let types = item.supportedContentTypes
        if types.contains(where: { $0.conforms(to: .movie) }) {
            if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                store.sendFile(url: movie.url, to: contact)
            } else {
                store.log("相册视频读取失败")
            }
            return
        }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            store.log("相册图片读取失败")
            return
        }
        let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) ?? data
        let name = "照片-\(Int(Date().timeIntervalSince1970)).jpg"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try jpeg.write(to: url)
            store.sendFile(url: url, to: contact)
        } catch {
            store.log("相册图片暂存失败：\(error)")
        }
    }
}

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("视频-\(Int(Date().timeIntervalSince1970)).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

struct MessageBubble: View {
    @EnvironmentObject private var store: ContactStore
    let message: ChatMessage
    var copyAllText: String = ""
    var onReply: (String) -> Void = { _ in }
    @State private var showingSelectable = false
    @State private var showingPreview = false
    @State private var videoThumbnail: UIImage?
    @State private var clipboardCopied = false

    var body: some View {
        HStack {
            if message.isOutgoing { Spacer() }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
                if message.isFile {
                    fileContent
                } else {
                    BubbleTextView(text: message.text,
                                   isOutgoing: message.isOutgoing,
                                   copyAllText: copyAllText,
                                   onReply: onReply,
                                   isFavorite: message.favorited,
                                   onToggleFavorite: { store.toggleFavorite(message) })
                        .padding(10)
                        .background(message.isOutgoing ? Color.blue : Color.gray.opacity(0.2))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                if message.favorited {
                    Label("已收藏", systemImage: "star.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
                if message.isClipboardMessage && !message.isFile {
                    HStack(spacing: 8) {
                        Label("剪贴板", systemImage: "doc.on.clipboard")
                            .font(.caption2).foregroundStyle(.secondary)
                        Button(clipboardCopied ? "已复制" : "一键复制") {
                            UIPasteboard.general.string = message.clipboardText
                            clipboardCopied = true
                            store.log("剪贴板文本已一键复制（\(message.clipboardText.count) 字）")
                        }
                        .font(.caption2)
                    }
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
        .fullScreenCover(isPresented: $showingPreview) {
            if let url = message.localURL {
                MediaPreview(url: url, isImage: message.isImageFile)
            }
        }
        .sheet(isPresented: $showingSelectable) {
            SelectableTextSheet(text: message.isFile ? (message.fileName ?? "") : message.text)
        }
    }

    @ViewBuilder
    private var fileContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if message.isImageFile, let url = message.localURL,
               let uiImage = UIImage(contentsOfFile: url.path) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 220, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { showingPreview = true }
            }
            if message.isVideoFile, let url = message.localURL,
               FileManager.default.fileExists(atPath: url.path) {
                ZStack {
                    if let videoThumbnail {
                        Image(uiImage: videoThumbnail)
                            .resizable().scaledToFill()
                            .frame(width: 220, height: 140)
                            .clipped()
                    } else {
                        Rectangle().fill(Color.black.opacity(0.7))
                            .frame(width: 220, height: 140)
                    }
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .frame(width: 220, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onTapGesture { showingPreview = true }
                .task { await loadVideoThumbnail(url: url) }
            }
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
        if message.isPreviewableFile, let url = message.localURL,
           FileManager.default.fileExists(atPath: url.path) {
            Button { showingPreview = true } label: {
                Label("预览", systemImage: "eye")
            }
        }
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
        Button {
            onReply(message.isFile ? "[文件] \(message.fileName ?? "")" : message.text)
        } label: {
            Label("回复", systemImage: "arrowshape.turn.up.left")
        }
        Button {
            store.toggleFavorite(message)
        } label: {
            Label(message.favorited ? "取消收藏" : "收藏",
                  systemImage: message.favorited ? "star.slash" : "star")
        }
        if let url = message.localURL, message.isFile,
           FileManager.default.fileExists(atPath: url.path) {
            ShareLink(item: url) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        } else {
            ShareLink(item: message.isFile ? (message.fileName ?? "") : message.text) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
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

/// In-bubble read-only UITextView: native long-press selection with
/// drag handles and highlighted range, like the Muse app. Short
/// messages default to select-all on first long-press; the user can
/// then drag the handles to shrink to a partial range (highlight
/// follows). Edit menu: 复制 / 回复 / 选择 / 分享 / 全部复制.
struct BubbleTextView: UIViewRepresentable {
    let text: String
    let isOutgoing: Bool
    var copyAllText: String = ""
    var onReply: (String) -> Void = { _ in }
    var isFavorite: Bool = false
    var onToggleFavorite: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.dataDetectorTypes = []
        tv.font = .preferredFont(forTextStyle: .body)
        tv.delegate = context.coordinator
        apply(to: tv)
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.parent = self
        if tv.text != text { apply(to: tv) }
    }

    private func apply(to tv: UITextView) {
        tv.text = text
        tv.textColor = isOutgoing ? .white : .label
        // Selection highlight/handles: white tint reads on the blue
        // outgoing bubble; system blue on the gray incoming bubble.
        tv.tintColor = isOutgoing ? .white : .systemBlue
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView,
                      context: Context) -> CGSize? {
        let maxWidth = min(proposal.width ?? 280, 300)
        let size = uiView.sizeThatFits(CGSize(width: maxWidth,
                                              height: .greatestFiniteMagnitude))
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: BubbleTextView
        /// Expand-to-all happens once per selection session, so
        /// dragging handles to a partial range afterwards sticks.
        private var expandedOnce = false

        init(parent: BubbleTextView) { self.parent = parent }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length == 0 { expandedOnce = false }
        }

        func textView(_ textView: UITextView,
                      editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let full = NSRange(location: 0, length: (textView.text as NSString).length)
            // Short message: long-press defaults to all selected.
            if !expandedOnce, full.length <= 80, !NSEqualRanges(range, full) {
                textView.selectedRange = full
                expandedOnce = true
            }
            func selectedText() -> String {
                let r = textView.selectedRange
                guard r.length > 0 else { return textView.text }
                return (textView.text as NSString).substring(with: r)
            }
            var actions: [UIMenuElement] = [
                UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = selectedText()
                },
                UIAction(title: "回复",
                         image: UIImage(systemName: "arrowshape.turn.up.left")) { [weak self] _ in
                    self?.parent.onReply(selectedText())
                },
                UIAction(title: "选择", image: UIImage(systemName: "text.cursor")) { _ in
                    textView.selectedRange = full
                },
                UIAction(title: parent.isFavorite ? "取消收藏" : "收藏",
                         image: UIImage(systemName: parent.isFavorite ? "star.slash" : "star")) { [weak self] _ in
                    self?.parent.onToggleFavorite()
                },
                UIAction(title: "分享",
                         image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    let vc = UIActivityViewController(activityItems: [selectedText()],
                                                      applicationActivities: nil)
                    UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap { $0.windows }
                        .first(where: { $0.isKeyWindow })?
                        .rootViewController?.present(vc, animated: true)
                },
            ]
            if !parent.copyAllText.isEmpty {
                actions.append(UIAction(title: "全部复制",
                                        image: UIImage(systemName: "doc.on.doc.fill")) { [weak self] _ in
                    UIPasteboard.general.string = self?.parent.copyAllText
                })
            }
            return UIMenu(children: actions)
        }
    }
}


extension MessageBubble {
    func loadVideoThumbnail(url: URL) async {
        guard videoThumbnail == nil else { return }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 440, height: 280)
        if let cg = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image {
            videoThumbnail = UIImage(cgImage: cg)
        }
    }
}

/// Full-screen preview. Images use a custom view so single/double
/// tap exits (QuickLook's double tap only zooms and there was no
/// obvious way out); pinch zoom and drag pan still work. Videos
/// keep QuickLook playback, with an explicit close button.
struct MediaPreview: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let isImage: Bool
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isImage, let uiImage = UIImage(contentsOfFile: url.path) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = min(max(lastScale * value, 1), 5)
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1 { offset = .zero; lastOffset = .zero }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard scale > 1 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + value.translation.width,
                                    height: lastOffset.height + value.translation.height)
                            }
                            .onEnded { _ in lastOffset = offset }
                    )
                    .onTapGesture(count: 2) { dismiss() }
                    .onTapGesture { dismiss() }
            } else {
                QuickLookPreview(url: url).ignoresSafeArea()
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white.opacity(0.9))
                            .shadow(radius: 4)
                    }
                    .padding()
                }
                Spacer()
            }
        }
        .statusBarHidden()
    }
}

/// Full-screen QuickLook preview for videos (playback controls).
struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let vc = QLPreviewController()
        vc.dataSource = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
