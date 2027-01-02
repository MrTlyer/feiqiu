import SwiftUI
import UIKit

struct PasswordGeneratorView: View {
    /// Set when opened from a password search result: that record
    /// is scrolled to and highlighted in the history list.
    var highlightRecordID: UUID? = nil
    @EnvironmentObject private var store: ContactStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var history = PasswordHistory.shared
    @ObservedObject private var external = ExternalRecordsStore.shared
    @State private var useDigits = true
    @State private var useLower = true
    @State private var useUpper = true
    @State private var useSymbols = true
    @State private var length: Double = 15
    @State private var generated = ""
    @State private var copiedHint: String?

    private var anyClass: Bool { useDigits || useLower || useUpper || useSymbols }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section {
                    Toggle("数字", isOn: $useDigits)
                    Toggle("小写字母", isOn: $useLower)
                    Toggle("大写字母", isOn: $useUpper)
                    Toggle("特殊符号", isOn: $useSymbols)
                    HStack {
                        Text("密码长度")
                        Slider(value: $length, in: 4...64, step: 1)
                        Text("\(Int(length))").monospacedDigit().frame(width: 32)
                    }
                }
                Section {
                    Button("生成密码") { generate() }
                        .frame(maxWidth: .infinity)
                        .disabled(!anyClass)
                    if !generated.isEmpty {
                        HStack {
                            Text(generated).font(.body.monospaced()).textSelection(.enabled)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = generated
                                copiedHint = "已复制"
                            } label: { Image(systemName: "doc.on.doc") }
                        }
                    }
                    if let copiedHint {
                        Text(copiedHint).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("记录保存") {
                    if let name = external.folderName {
                        Text("已同步到文件夹「\(name)」：feiqiu-password-records.txt / feiqiu-chat-records.txt，删除飞秋不会删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("未选记录文件夹：在设置 → 记录保存文件夹 里选「下载」文件夹，之后聊天记录与密码记录自动同步，删除飞秋不会删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !history.records.isEmpty {
                    Section("生成记录（带时间）") {
                        ForEach(history.records.sorted { $0.date > $1.date }) { record in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(record.password).font(.body.monospaced()).textSelection(.enabled)
                                    Text(record.date.formatted(date: .numeric, time: .standard))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = record.password
                                    copiedHint = "已复制"
                                } label: { Image(systemName: "doc.on.doc") }
                            }
                            .id(record.id)
                            .listRowBackground(record.id == highlightRecordID
                                ? Color.yellow.opacity(0.35) : nil)
                            .swipeActions {
                                Button(role: .destructive) { history.delete(record) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                history.importExternal()
                if let highlightRecordID {
                    // Let the form lay out, then bring the searched
                    // record into view.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        withAnimation {
                            proxy.scrollTo(highlightRecordID, anchor: .center)
                        }
                    }
                }
            }
            }
            .navigationTitle("密码生成器")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func generate() {
        let sets: [(name: String, chars: String)] = [
            ("数字", "0123456789"),
            ("小写", "abcdefghijklmnopqrstuvwxyz"),
            ("大写", "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
            ("符号", "!@#$%^&*()-_=+[]{};:,.<>?/~"),
        ]
        let flags = [useDigits, useLower, useUpper, useSymbols]
        let chosen = zip(sets, flags).filter { $0.1 }.map { $0.0 }
        guard !chosen.isEmpty else { return }
        let target = max(Int(length), chosen.count)
        var rng = SystemRandomNumberGenerator()
        var chars: [Character] = chosen.map { Array($0.chars).randomElement(using: &rng)! }
        let pool = Array(chosen.map(\.chars).joined())
        while chars.count < target {
            chars.append(pool.randomElement(using: &rng)!)
        }
        chars.shuffle(using: &rng)
        generated = String(chars)
        let classes = chosen.map(\.name).joined(separator: "+")
        history.add(PasswordRecord(password: generated, classes: classes))
        // Log metadata only, never the password itself.
        store.log("密码生成器：生成 \(target) 位密码（\(classes)），已记入生成记录\(external.hasFolder ? "并同步到外部文件夹" : "（未选记录文件夹）")")
    }
}
