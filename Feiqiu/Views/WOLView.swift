import SwiftUI
import Network
import Darwin
import UIKit

// MARK: - Wake-on-LAN (RemoteBoot-style)

struct WOLDevice: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var mac: String
    /// Target: Tailscale IP, LAN/broadcast IP, IPv6 literal, or a
    /// domain name (resolved at send time, so a DDNS name pointing
    /// at the machine's IPv6 works).
    var target: String
    var port: Int = 9
    var selected: Bool = true
}

enum WOLStatus: Equatable {
    case unknown      // 未检测
    case checking     // 检测中
    case waking       // 已发魔术包，等待上线
    case awake        // 已唤醒（探测到在线）
    case asleep       // 未唤醒（探测不到）

    var label: String {
        switch self {
        case .unknown: return "未检测"
        case .checking: return "检测中…"
        case .waking: return "唤醒中…"
        case .awake: return "已唤醒"
        case .asleep: return "未唤醒"
        }
    }
    var isAwake: Bool { self == .awake }
}

@MainActor
final class WOLStore: ObservableObject {
    @Published var devices: [WOLDevice] = [] { didSet { save() } }
    @Published var statuses: [UUID: WOLStatus] = [:]
    @Published var resolvedIPs: [UUID: [String]] = [:]
    @Published var lastMessage: String?
    /// Wired to ContactStore.log so WOL activity shows in 调试日志.
    var onLog: ((String) -> Void)?
    func log(_ line: String) { onLog?("WOL \(line)") }

    private let key = "wolDevices.v1"
    private var wakeTasks: [UUID: Task<Void, Never>] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WOLDevice].self, from: data) {
            devices = decoded
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func status(of device: WOLDevice) -> WOLStatus { statuses[device.id] ?? .unknown }

    func upsert(_ device: WOLDevice) {
        if let i = devices.firstIndex(where: { $0.id == device.id }) {
            devices[i] = device
        } else {
            devices.append(device)
        }
        log("保存设备 \(device.name) 目标=\(device.target) MAC=\(device.mac) 端口=\(device.port)")
        resolve(device)
    }

    /// Resolve a domain target to its IPs for display + logging.
    func resolve(_ device: WOLDevice) {
        guard WOLService.isDomain(device.target) else {
            resolvedIPs[device.id] = [device.target]
            return
        }
        Task {
            let ips = await WOLService.resolveAll(device.target)
            resolvedIPs[device.id] = ips
            log("解析 \(device.name) \(device.target) → \(ips.isEmpty ? "失败（无结果）" : ips.joined(separator: ", "))")
        }
    }
    func resolveAll() { for d in devices { resolve(d) } }

    func delete(_ device: WOLDevice) {
        wakeTasks[device.id]?.cancel()
        devices.removeAll { $0.id == device.id }
        statuses[device.id] = nil
    }

    func toggleSelected(_ device: WOLDevice) {
        guard let i = devices.firstIndex(where: { $0.id == device.id }) else { return }
        devices[i].selected.toggle()
    }

    /// Probe once: awake if any well-known TCP port accepts.
    func check(_ device: WOLDevice) {
        if statuses[device.id] == .waking { return }
        statuses[device.id] = .checking
        Task {
            let ips = await WOLService.resolveAll(device.target)
            if WOLService.isDomain(device.target) { resolvedIPs[device.id] = ips }
            let r = await WOLService.probeDetail(targets: ips.isEmpty ? [device.target] : ips)
            log("探测 \(device.name) 目标=\(device.target) 解析=\(resolvedIPs[device.id]?.joined(separator: ",") ?? "-") 结果=\(r.awake ? "在线（TCP \(r.port ?? 0) 通）" : "不在线（22/5900/445 均不通）")")
            if statuses[device.id] == .checking {
                statuses[device.id] = r.awake ? .awake : .asleep
            }
        }
    }

    func checkAll() { for d in devices { check(d) } }

    /// Send magic packets to all selected devices, then poll each
    /// one for up to ~60s and flip it to 已唤醒 when it answers.
    func bootSelected() {
        let targets = devices.filter { $0.selected }
        guard !targets.isEmpty else {
            lastMessage = "先勾选要唤醒的设备"
            return
        }
        for device in targets { boot(device) }
    }

    func boot(_ device: WOLDevice) {
        guard WOLService.macBytes(device.mac) != nil else {
            lastMessage = "\(device.name)：MAC 地址格式不对"
            log("发送失败 \(device.name)：MAC 格式不对 mac=\(device.mac)")
            return
        }
        wakeTasks[device.id]?.cancel()
        statuses[device.id] = .waking
        lastMessage = "已向 \(device.name) 发送魔术包，等待上线…"
        wakeTasks[device.id] = Task {
            let ips = await WOLService.resolveAll(device.target)
            if WOLService.isDomain(device.target) { resolvedIPs[device.id] = ips }
            log("发送魔术包 \(device.name) 目标=\(device.target) 解析IP=\(ips.isEmpty ? "解析失败" : ips.joined(separator: ",")) 端口=\(device.port) MAC=\(device.mac)")
            let sent = await WOLService.sendMagicPacket(mac: device.mac,
                                             targets: ips.isEmpty ? [device.target] : ips,
                                             port: device.port)
            log("魔术包发送结果 \(device.name)：\(sent) 次成功（每目标 3 次，UDP 无回执，成功=已发出）")
            // Poll for ~60 seconds; a sleeping Mac that accepts the
            // packet usually answers within a few seconds.
            for round in 0..<12 {
                if Task.isCancelled { return }
                let r = await WOLService.probeDetail(targets: ips.isEmpty ? [device.target] : ips)
                log("唤醒探测 \(device.name) 第\(round + 1)次 目标=\(device.target) 结果=\(r.awake ? "在线（TCP \(r.port ?? 0) 通）" : "不在线")")
                if r.awake {
                    statuses[device.id] = .awake
                    lastMessage = "\(device.name) 已唤醒"
                    log("\(device.name) 已唤醒")
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            if !Task.isCancelled {
                statuses[device.id] = .asleep
                log("\(device.name) 未唤醒：60 秒探测均不在线")
                lastMessage = "\(device.name) 未唤醒：魔术包已发，但 60 秒内探测不到在线（查目标地址、Mac 的「唤醒以供网络访问」设置）"
            }
        }
    }
}

enum WOLService {
    /// Parse "aa:bb:cc:dd:ee:ff" / "aa-bb-…" / plain hex into 6 bytes.
    static func macBytes(_ mac: String) -> [UInt8]? {
        let hex = mac.filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var bytes: [UInt8] = []
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return bytes
    }

    static func magicPacket(mac: String) -> Data? {
        guard let bytes = macBytes(mac) else { return nil }
        var data = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { data.append(contentsOf: bytes) }
        return data
    }

    /// Send the 102-byte magic packet over UDP, 3 times. The target
    /// may be a TS IP, a LAN/broadcast IP, an IPv6 literal, or a
    /// domain name (NWConnection resolves it, IPv6 included).
    static func isDomain(_ target: String) -> Bool {
        var a4 = in_addr(); var a6 = in6_addr()
        return inet_pton(AF_INET, target, &a4) != 1 && inet_pton(AF_INET6, target, &a6) != 1
    }

    /// All A/AAAA results for a domain (or the literal itself).
    /// Uses DoH (AAAA first) so a proxy TUN fake-IP DNS (198.18/15,
    /// e.g. Loon) cannot hand back a fake IPv4 for a name whose real
    /// record is IPv6. Fake-range answers are filtered out.
    static func resolveAll(_ target: String) async -> [String] {
        if !isDomain(target) { return [target] }
        var ips: [String] = []
        for type in ["AAAA", "A"] {
            for ip in await dohQuery(name: target, type: type) where !ips.contains(ip) && !isFakeIP(ip) {
                ips.append(ip)
            }
        }
        if !ips.isEmpty { return ips }
        // DoH unreachable: fall back to system resolver, still
        // dropping fake-range answers rather than displaying them.
        return await systemResolve(target).filter { !isFakeIP($0) }
    }

    static func isFakeIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 198 && (parts[1] == 18 || parts[1] == 19)
    }

    private struct DoHResponse: Decodable {
        struct Answer: Decodable { let type: Int; let data: String }
        let Answer: [Answer]?
    }

    private static func dohQuery(name: String, type: String) async -> [String] {
        let wantType = type == "AAAA" ? 28 : 1
        let endpoints = [
            "https://cloudflare-dns.com/dns-query",
            "https://dns.alidns.com/resolve",
            "https://dns.google/resolve",
        ]
        for base in endpoints {
            var comps = URLComponents(string: base)
            comps?.queryItems = [URLQueryItem(name: "name", value: name),
                                 URLQueryItem(name: "type", value: type)]
            guard let url = comps?.url else { continue }
            var req = URLRequest(url: url, timeoutInterval: 5)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(DoHResponse.self, from: data),
                  let answers = decoded.Answer else { continue }
            let ips = answers.filter { $0.type == wantType }.map { $0.data }
                .filter { !isDomain($0) }
            if !ips.isEmpty { return ips }
        }
        return []
    }

    private static func systemResolve(_ target: String) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_DGRAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(target, nil, &hints, &result) == 0, let first = result else { return [] }
            defer { freeaddrinfo(result) }
            var ips: [String] = []
            var cur: UnsafeMutablePointer<addrinfo>? = first
            while let node = cur {
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                let family = node.pointee.ai_family
                if family == AF_INET {
                    var sin = node.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(buf.count)) != nil {
                        let ip = String(cString: buf); if !ips.contains(ip) { ips.append(ip) }
                    }
                } else if family == AF_INET6 {
                    var sin6 = node.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(buf.count)) != nil {
                        let ip = String(cString: buf); if !ips.contains(ip) { ips.append(ip) }
                    }
                }
                cur = node.pointee.ai_next
            }
            // IPv6 first: a DDNS name for WOL usually points at IPv6.
            return ips.sorted { $0.contains(":") && !$1.contains(":") }
        }.value
    }

    /// Returns how many of the 3 sends were handed to the network.
    @discardableResult
    static func sendMagicPacket(mac: String, targets: [String], port: Int) async -> Int {
        guard let packet = magicPacket(mac: mac),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return 0 }
        var ok = 0
        for attempt in 0..<3 {
            for target in targets {
                if await sendOnce(packet, target: target, port: nwPort) { ok += 1 }
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
        return ok
    }

    private static func sendOnce(_ packet: Data, target: String, port: NWEndpoint.Port) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(target), port: port, using: .udp)
            let box = ResumeOnceBool(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: packet, completion: .contentProcessed { error in
                        conn.cancel()
                        box.resume(error == nil)
                    })
                case .failed, .cancelled:
                    box.resume(false)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                conn.cancel()
                box.resume(false)
            }
        }
    }

    /// Online probe: try TCP connect to ports a woken Mac/PC usually
    /// listens on (SSH, Screen Sharing, SMB). Any success = awake.
    /// Note: a refused connection also proves the host is up, but
    /// NWConnection reports it as failure, so only open ports count.
    static func probeDetail(targets: [String]) async -> (awake: Bool, port: Int?) {
        for target in targets {
            for port in [22, 5900, 445] {
                if await tcpConnect(target: target, port: UInt16(port), timeout: 2) {
                    return (true, port)
                }
            }
        }
        return (false, nil)
    }

    private static func tcpConnect(target: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(target), port: nwPort, using: .tcp)
            let box = ResumeOnceBool(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.cancel()
                    box.resume(true)
                case .failed, .cancelled:
                    box.resume(false)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                conn.cancel()
                box.resume(false)
            }
        }
    }
}

/// Resume a continuation exactly once, from any queue.
private final class ResumeOnceBool: @unchecked Sendable {
    private var cont: CheckedContinuation<Bool, Never>?
    private let lock = NSLock()
    init(_ cont: CheckedContinuation<Bool, Never>) { self.cont = cont }
    func resume(_ value: Bool) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: value)
    }
}

// MARK: - Views

struct WOLView: View {
    @EnvironmentObject private var contactStore: ContactStore
    @StateObject private var store = WOLStore()
    @Environment(\.dismiss) private var dismiss
    @State private var editing: WOLDevice?
    @State private var showingAdd = false

    /// Domain targets show their resolved IP(s) under the name.
    private func targetLabel(_ device: WOLDevice) -> String {
        guard WOLService.isDomain(device.target) else { return device.target }
        if let ips = store.resolvedIPs[device.id] {
            return ips.isEmpty ? "\(device.target) → 解析失败"
                               : "\(device.target) → \(ips.joined(separator: ", "))"
        }
        return "\(device.target) → 解析中…"
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.devices) { device in
                    HStack(spacing: 12) {
                        Button {
                            store.toggleSelected(device)
                        } label: {
                            Image(systemName: device.selected ? "checkmark.square.fill" : "square")
                                .font(.title3)
                                .foregroundStyle(device.selected ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)

                        ZStack {
                            Circle().fill(Color.accentColor).frame(width: 52, height: 52)
                            Image(systemName: "laptopcomputer")
                                .foregroundStyle(.white)
                                .font(.title3)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(device.name).font(.headline)
                            HStack(spacing: 6) {
                                Image(systemName: "lightbulb.fill")
                                    .foregroundStyle(store.status(of: device).isAwake ? Color.green : Color.gray)
                                Text(targetLabel(device))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            Text("\(device.mac) · 端口 \(device.port) · \(store.status(of: device).label)")
                                .font(.caption)
                                .foregroundStyle(store.status(of: device).isAwake ? Color.green : Color.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = device }
                    .contextMenu {
                        // Long-press copy: resolved IP(s) first (the
                        // common need), then domain/target and MAC.
                        let ips = (store.resolvedIPs[device.id] ?? [])
                            .filter { $0 != device.target }
                        ForEach(ips, id: \.self) { ip in
                            Button {
                                UIPasteboard.general.string = ip
                                store.lastMessage = "已复制解析 IP：\(ip)"
                            } label: {
                                Label("复制解析 IP \(ip)", systemImage: "doc.on.doc")
                            }
                        }
                        Button {
                            UIPasteboard.general.string = device.target
                            store.lastMessage = "已复制\(WOLService.isDomain(device.target) ? "域名" : "目标地址")：\(device.target)"
                        } label: {
                            Label("复制\(WOLService.isDomain(device.target) ? "域名" : "目标地址") \(device.target)",
                                  systemImage: "doc.on.doc")
                        }
                        Button {
                            UIPasteboard.general.string = device.mac
                            store.lastMessage = "已复制 MAC：\(device.mac)"
                        } label: {
                            Label("复制 MAC \(device.mac)", systemImage: "doc.on.doc")
                        }
                        Divider()
                        Button { store.boot(device) } label: {
                            Label("唤醒", systemImage: "power")
                        }
                        Button { editing = device } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { store.delete(device) } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button { store.boot(device) } label: {
                            Label("唤醒", systemImage: "power")
                        }
                        .tint(.green)
                    }
                }
                .onDelete { offsets in
                    for d in offsets.map({ store.devices[$0] }) { store.delete(d) }
                }
            }
            .navigationTitle("WOL 唤醒")
            .overlay {
                if store.devices.isEmpty {
                    ContentUnavailableView(
                        "暂无设备",
                        systemImage: "power",
                        description: Text("点右上角 + 添加：名称、MAC、目标（TS IP / 域名解析的 IPv6 / 局域网广播地址），端口默认 9")
                    )
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if let msg = store.lastMessage {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button {
                        store.bootSelected()
                    } label: {
                        Label("BOOT 唤醒所选设备", systemImage: "power")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.devices.isEmpty)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { store.checkAll() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    Button { showingAdd = true } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .onAppear {
                store.onLog = { [weak contactStore] in contactStore?.log($0) }
                store.resolveAll()
                store.checkAll()
            }
            .sheet(isPresented: $showingAdd) {
                WOLEditView(device: nil) { store.upsert($0) }
            }
            .sheet(item: $editing) { device in
                WOLEditView(device: device) { store.upsert($0) }
            }
        }
    }
}

struct WOLEditView: View {
    @Environment(\.dismiss) private var dismiss
    let device: WOLDevice?
    var onSave: (WOLDevice) -> Void

    @State private var name: String
    @State private var mac: String
    @State private var target: String
    @State private var portText: String

    init(device: WOLDevice?, onSave: @escaping (WOLDevice) -> Void) {
        self.device = device
        self.onSave = onSave
        _name = State(initialValue: device?.name ?? "")
        _mac = State(initialValue: device?.mac ?? "")
        _target = State(initialValue: device?.target ?? "")
        _portText = State(initialValue: String(device?.port ?? 9))
    }

    private var macValid: Bool { WOLService.macBytes(mac) != nil }
    private var portValid: Bool {
        if let p = Int(portText), (1...65535).contains(p) { return true }
        return false
    }
    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && macValid
            && !target.trimmingCharacters(in: .whitespaces).isEmpty
            && portValid
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设备") {
                    TextField("名称，如 Mac", text: $name)
                    TextField("MAC，如 aa:bb:cc:dd:ee:ff", text: $mac)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                    if !mac.isEmpty && !macValid {
                        Text("MAC 需为 12 位十六进制").font(.footnote).foregroundStyle(.red)
                    }
                }
                Section("魔术包目标") {
                    TextField("TS IP / IPv6 / 域名 / 广播地址", text: $target)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("9", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                    Text("目标填域名时发送时解析（域名指向 IPv6 即可）；同局域网也可填广播地址如 192.168.x.255。Mac 需在「设置 → 电池/节能」开启「唤醒以供网络访问」，合盖且未接电源时可能不唤醒。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(device == nil ? "添加设备" : "编辑设备")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var d = device ?? WOLDevice(name: "", mac: "", target: "")
                        d.name = name.trimmingCharacters(in: .whitespaces)
                        d.mac = mac.trimmingCharacters(in: .whitespaces)
                        d.target = target.trimmingCharacters(in: .whitespaces)
                        d.port = Int(portText) ?? 9
                        onSave(d)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
