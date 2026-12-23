import SwiftUI

struct ContactsView: View {
    @EnvironmentObject private var store: ContactStore
    @State private var showingAdd = false
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            List(store.contacts) { contact in
                NavigationLink(value: contact) {
                    HStack {
                        Circle()
                            .fill(contact.isOnline ? Color.green : Color.gray)
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading) {
                            Text(contact.nickname)
                            Text(contact.address)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("飞秋")
            .navigationDestination(for: Contact.self) { contact in
                ChatView(contact: contact)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingSettings = true } label: {
                        Image(systemName: "gearshape")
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
                TextField("昵称（可空）", text: $nickname)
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

    var body: some View {
        NavigationStack {
            Form {
                Section("我的昵称") {
                    TextField("昵称", text: $store.nickname)
                }
                Section {
                    Text("App 在后台时收不到新消息，打开 App 后接收。这是无服务器方案的固有边界。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
