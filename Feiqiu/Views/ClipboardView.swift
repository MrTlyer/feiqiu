import SwiftUI
import UIKit

/// Clipboard tool: saved text entries with edit times, tap to
/// edit, copy back to the system pasteboard. Entries mirror to
/// feiqiu-clipboard-records.txt in the user-chosen records folder
/// (see ExternalRecordsStore), so deleting Feiqiu keeps them and
/// a reinstall imports them back. Content is never logged.
struct ClipboardView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var history = ClipboardHistory.shared
    @ObservedObject private var external = ExternalRecordsStore.shared
    @State private var editing: ClipboardRecord?
    @State private var creatingManual = false
    @State private var hint: String?

    private var sorted: [ClipboardRecord] {
        history.records.sorted { $0.editedDate > $1.editedDate }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if sorted.isEmpty {
                        Text("暂无保存内容。点右上角 + 从系统剪贴板保存，或手动新建。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(sorted) { record in
                        Button { editing = record } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.content)
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                                Text("\(record.editedDate.formatted(date: .numeric, time: .standard)) · \(record.content.count) 字")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { history.delete(record) } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button { copy(record) } label: {
                                Label("复制", systemImage: "doc.on.doc")
                            }
                            .tint(.blue)
                        }
                        .contextMenu {
                            Button { copy(record) } label: {
                                Label("复制到剪贴板", systemImage: "doc.on.doc")
                            }
                            Button { editing = record } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            Button(role: .destructive) { history.delete(record) } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } footer: {
                    if let name = external.folderName {
                        Text("已同步到文件夹「\(name)」：feiqiu-clipboard-records.txt，删除飞秋不会删除，重装后选同一文件夹自动导入。")
                    } else {
                        Text("未选记录文件夹：在设置 → 记录保存文件夹 里选「下载」文件夹，之后剪贴板内容自动同步，删除飞秋不会删除，重装后选同一文件夹自动导入。")
                    }
                }
            }
            .navigationTitle("剪贴板")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { saveFromPasteboard() } label: {
                            Label("从系统剪贴板保存", systemImage: "doc.on.clipboard")
                        }
                        Button { creatingManual = true } label: {
                            Label("手动新建", systemImage: "square.and.pencil")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let hint {
                    Text(hint)
                        .font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 12)
                }
            }
            .sheet(item: $editing) { record in
                ClipboardEditorView(record: record)
            }
            .sheet(isPresented: $creatingManual) {
                ClipboardEditorView(record: nil)
            }
            .onAppear { history.importExternal() }
        }
    }

    private func copy(_ record: ClipboardRecord) {
        UIPasteboard.general.string = record.content
        showHint("已复制（\(record.content.count) 字）")
    }

    private func saveFromPasteboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showHint("系统剪贴板没有文本")
            return
        }
        history.add(content: text)
        showHint("已保存（\(text.count) 字）")
    }

    private func showHint(_ text: String) {
        hint = text
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            hint = nil
        }
    }
}

struct ClipboardEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var history = ClipboardHistory.shared
    let record: ClipboardRecord?
    @State private var text: String
    @State private var hint: String?

    init(record: ClipboardRecord?) {
        self.record = record
        _text = State(initialValue: record?.content ?? "")
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                if let record {
                    Text("编辑时间：\(record.editedDate.formatted(date: .numeric, time: .standard))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextEditor(text: $text)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                HStack {
                    Text("\(text.count) 字").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let hint {
                        Text(hint).font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        UIPasteboard.general.string = text
                        hint = "已复制"
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .disabled(text.isEmpty)
                }
            }
            .padding()
            .navigationTitle(record == nil ? "新建剪贴板内容" : "编辑剪贴板内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let record {
                            history.update(record, content: text)
                        } else {
                            history.add(content: text)
                        }
                        dismiss()
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
    }
}
