import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContactsView: View {
    @EnvironmentObject private var store: ContactStore
    @State private var showingAdd = false
    @State private var showingSettings = false
    @State private var showingDebugLog = false
    @State private var showingWOL = false
    @State private var showingPassword = false
    @State private var showingSearch = false
    @State private var showingClipboard = false
    @State private var editingContact: Contact?
    @State private var localIPs: (lan: String?, ts: String?) = UDPService.localAddresses()

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.contacts) { contact in
                    NavigationLink(value: contact) {
                        HStack {
                            Circle()
                                .fill(contact.isOnline ? Color.green : Color.gray)
                                .frame(width: 10, height: 10)
                            VStack(alignment: .leading) {
                                Text(contact.displayName)
                                Text(contact.allAddresses.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            store.deleteContact(contact)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            editingContact = contact
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
                .onDelete { offsets in
                    let targets = offsets.map { store.contacts[$0] }
                    for target in targets { store.deleteContact(target) }
                }
            }
            .navigationTitle("飞秋")
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 2) {
                    Text("内网 \(localIPs.lan ?? "未检测") · TS \(localIPs.ts ?? "未检测")")
                    HStack(spacing: 6) {
                    Text("飞秋 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                    Link(destination: URL(string: "https://github.com/MrTlyer/feiqiu")!) {
                        Image("GitHubMark")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    }
                    .accessibilityLabel("GitHub 项目")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }

            .navigationDestination(for: Contact.self) { contact in
                ChatView(contact: contact)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { showingSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                    Button { showingDebugLog = true } label: {
                        Image(systemName: "ladybug")
                    }
                    Button { showingWOL = true } label: {
                        Image(systemName: "power")
                    }
                    Button { showingPassword = true } label: {
                        Image(systemName: "key")
                    }
                    Button { showingSearch = true } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    Button { showingClipboard = true } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { localIPs = UDPService.localAddresses(); store.scan() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    Button { showingAdd = true } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .overlay {
                if store.contacts.isEmpty {
                    ContentUnavailableView(
                        "暂无联系人",
                        systemImage: "person.2.slash",
                        description: Text("点右上角刷新扫描局域网，或 + 手动添加 IP / MagicDNS 域名（Tailscale 场景）")
                    )
                }
            }
            .onAppear { localIPs = UDPService.localAddresses() }
            .sheet(isPresented: $showingAdd) { AddContactView() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $showingDebugLog) { DebugLogView() }
            .sheet(isPresented: $showingWOL) { WOLView() }
            .sheet(isPresented: $showingPassword) { PasswordGeneratorView() }
            .sheet(isPresented: $showingSearch) { SearchFavoritesView() }
            .sheet(isPresented: $showingClipboard) { ClipboardView() }
            .sheet(item: $editingContact) { contact in
                EditContactView(contact: contact)
            }
        }
    }
}

struct AddContactView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var nickname = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("IP 或 MagicDNS 域名", text: $address)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("备注名（可空）", text: $nickname)
            }
            .navigationTitle("添加联系人")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        store.addManualContact(address: address, nickname: nickname)
                        dismiss()
                    }
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

struct EditContactView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    let contact: Contact
    @State private var address: String
    @State private var extraAddresses: String
    @State private var remark: String
    @State private var errorText: String?

    init(contact: Contact) {
        self.contact = contact
        _address = State(initialValue: contact.address)
        _extraAddresses = State(initialValue: (contact.extraAddresses ?? []).joined(separator: ", "))
        _remark = State(initialValue: contact.remarkName ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("备注名（可空，空则显示对方昵称）", text: $remark)
                }
                Section("IP / 域名") {
                    TextField("IP 或 MagicDNS 域名", text: $address)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                }
                Section("其他地址（同一台机器的 TS/WiFi，逗号分隔）") {
                    TextField("如 100.x.x.x, 192.168.x.x", text: $extraAddresses)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                }
                if let errorText {
                    Text(errorText).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("编辑联系人")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if store.editContact(contact, newAddress: address, remark: remark,
                                             extraAddresses: extraAddresses) {
                            dismiss()
                        } else {
                            errorText = "保存失败：该 IP/域名已存在于联系人列表"
                        }
                    }
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var exportDocument = ContactsBackupDocument()
    @State private var importResult: String?
    @State private var showingFolderPicker = false
    @ObservedObject private var external = ExternalRecordsStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("我的昵称") {
                    TextField("昵称", text: $store.nickname)
                }
                Section("备份（联系人 + WOL 唤醒列表）") {
                    Button("导出备份") {
                        if let data = store.exportContactsData() {
                            exportDocument = ContactsBackupDocument(data: data)
                            showingExporter = true
                        }
                    }
                    Button("导入备份") { showingImporter = true }
                    if let importResult {
                        Text(importResult).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("记录保存文件夹（删飞秋不删记录）") {
                    if let name = external.folderName {
                        Text("当前：\(name)（feiqiu-chat-records.txt / feiqiu-password-records.txt / feiqiu-clipboard-records.txt 自动同步）")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("未选择。选「文件」App 的下载文件夹后，聊天记录、密码生成记录与剪贴板内容自动同步到那里，删除飞秋不会删除；重装后选同一文件夹，剪贴板内容自动导入。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(external.folderName == nil ? "选择文件夹（如下载）" : "更换文件夹") {
                        showingFolderPicker = true
                    }
                    if external.hasFolder {
                        Button("立即同步一次") {
                            external.syncChatNow(messages: store.messages, contacts: store.contacts)
                            external.syncPasswordRecords(PasswordHistory.shared.records)
                            ClipboardHistory.shared.importExternal()
                            external.syncClipboardRecords(ClipboardHistory.shared.records)
                        }
                    }
                }
                Section {
                    Text("App 在后台时收不到新消息，打开 App 后接收。这是无服务器方案的固有边界。左滑联系人可删除（聊天记录一并删除，已接收的文件保留在「文件」App 里）；删除后扫描不会再带回，对方发消息或手动重新添加则恢复。文件是拉取模型：发送后保持 App 前台等对方接收；Tailscale 场景下发文件还需 Loon 的 peer-passthrough-ports 放行 TCP 2425。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .fileImporter(isPresented: $showingFolderPicker,
                          allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    external.setFolder(url)
                    external.syncChatNow(messages: store.messages, contacts: store.contacts)
                    external.syncPasswordRecords(PasswordHistory.shared.records)
                    ClipboardHistory.shared.importExternal()
                    external.syncClipboardRecords(ClipboardHistory.shared.records)
                }
            }
            .fileExporter(isPresented: $showingExporter,
                          document: exportDocument,
                          contentType: .json,
                          defaultFilename: "feiqiu-contacts-backup.json") { _ in }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        let result = store.importContactsData(data)
                        importResult = result.contacts >= 0
                            ? "已导入 \(result.contacts) 个联系人、\(result.wol) 个 WOL 设备"
                            : "导入失败：文件格式不正确"
                    } else {
                        importResult = "导入失败：无法读取文件"
                    }
                case .failure:
                    importResult = "导入已取消或失败"
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct DebugLogView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectAllTrigger = 0
    @State private var selectedText = ""
    @State private var copiedHint: String?

    private var logText: String {
        store.debugLog.isEmpty
            ? "暂无日志。让对方发一条消息，看这里有没有「收到包」。没有 = 包没到手机（查 Loon 入站/网络）；有但聊天页没显示 = App 解析或联系人匹配问题。"
            : store.debugLog.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            LogTextView(text: logText,
                        selectAllTrigger: selectAllTrigger,
                        onSelectionChange: { selectedText = $0 })
                .padding(.horizontal, 8)
                .navigationTitle("调试日志")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("清空") { store.clearLog() }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                selectAllTrigger += 1
                            } label: { Label("全选", systemImage: "selection.pin.in.out") }
                            Button {
                                UIPasteboard.general.string = logText
                                showCopied("已复制全部")
                            } label: { Label("复制全部", systemImage: "doc.on.doc") }
                            Button {
                                UIPasteboard.general.string = selectedText
                                showCopied("已复制选中")
                            } label: { Label("复制选中", systemImage: "doc.on.clipboard") }
                            .disabled(selectedText.isEmpty)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        Button("完成") { dismiss() }
                    }
                }
                .overlay(alignment: .bottom) {
                    if let copiedHint {
                        Text(copiedHint)
                            .font(.footnote)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 12)
                    }
                }
        }
    }

    private func showCopied(_ hint: String) {
        copiedHint = hint
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedHint = nil
        }
    }
}

/// Selectable read-only log text. UITextView gives the native
/// long-press menu (Select / Select All / Copy) that per-line
/// SwiftUI Text does not.
struct LogTextView: UIViewRepresentable {
    var text: String
    var selectAllTrigger: Int
    var onSelectionChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelectionChange) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .label
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        view.text = text
        context.coordinator.lastSelectAllTrigger = selectAllTrigger
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text {
            // Keep following new lines only when already at the bottom,
            // so a selection being read/copied is not yanked away.
            let atBottom = view.contentOffset.y + view.bounds.height
                >= view.contentSize.height - 40
            let selected = view.selectedRange
            view.text = text
            if selected.length > 0, selected.location + selected.length <= (text as NSString).length {
                view.selectedRange = selected
            } else if atBottom {
                view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
            }
        }
        if selectAllTrigger != context.coordinator.lastSelectAllTrigger {
            context.coordinator.lastSelectAllTrigger = selectAllTrigger
            view.becomeFirstResponder()
            view.selectAll(nil)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let onSelectionChange: (String) -> Void
        var lastSelectAllTrigger = 0
        init(_ onSelectionChange: @escaping (String) -> Void) {
            self.onSelectionChange = onSelectionChange
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            let selected = range.length > 0
                ? (textView.text as NSString).substring(with: range) : ""
            DispatchQueue.main.async { self.onSelectionChange(selected) }
        }
    }
}


/// JSON contacts backup for fileExporter/fileImporter.
struct ContactsBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data = Data()) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
