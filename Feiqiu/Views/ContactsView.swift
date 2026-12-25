import SwiftUI
import UniformTypeIdentifiers

struct ContactsView: View {
    @EnvironmentObject private var store: ContactStore
    @State private var showingAdd = false
    @State private var showingSettings = false
    @State private var showingDebugLog = false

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
                                Text(contact.address)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            store.deleteContact(contact)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                .onDelete { offsets in
                    let targets = offsets.map { store.contacts[$0] }
                    for target in targets { store.deleteContact(target) }
                }
            }
            .navigationTitle("飞秋")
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
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { store.scan() } label: {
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
            .sheet(isPresented: $showingAdd) { AddContactView() }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $showingDebugLog) { DebugLogView() }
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

struct SettingsView: View {
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var exportDocument = ContactsBackupDocument()
    @State private var importResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("我的昵称") {
                    TextField("昵称", text: $store.nickname)
                }
                Section("联系人备份") {
                    Button("导出全部联系人") {
                        if let data = store.exportContactsData() {
                            exportDocument = ContactsBackupDocument(data: data)
                            showingExporter = true
                        }
                    }
                    Button("导入联系人备份") { showingImporter = true }
                    if let importResult {
                        Text(importResult).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Text("App 在后台时收不到新消息，打开 App 后接收。这是无服务器方案的固有边界。左滑联系人可删除（聊天记录一并删除，已接收的文件保留在「文件」App 里）；删除后扫描不会再带回，对方发消息或手动重新添加则恢复。文件是拉取模型：发送后保持 App 前台等对方接收；Tailscale 场景下发文件还需 Loon 的 peer-passthrough-ports 放行 TCP 2425。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
                        let count = store.importContactsData(data)
                        importResult = count > 0 ? "已导入 \(count) 个联系人" : "导入失败：文件格式不正确"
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

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(store.debugLog.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(index)
                        }
                        if store.debugLog.isEmpty {
                            Text("暂无日志。让对方发一条消息，看这里有没有「收到包」。没有 = 包没到手机（查 Loon 入站/网络）；有但聊天页没显示 = App 解析或联系人匹配问题。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .onChange(of: store.debugLog.count) { _, count in
                    if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
            .navigationTitle("调试日志")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") { store.clearLog() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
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
