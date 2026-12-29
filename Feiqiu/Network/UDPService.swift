import Foundation
import Network
import Darwin

/// UDP 2425 listener + unicast sender, single BSD socket bound to 2425.
///
/// NWListener UDP was unreliable here: inbound connections arrived with
/// an ephemeral local endpoint (e.g. 192.168.x.x:50940 instead of
/// :2425) and datagrams were never delivered to receiveMessage on LAN
/// direct connections, so no packets were received and no ANSENTRY /
/// RECVMSG replies went out. A plain BSD socket bound to 2425 receives
/// every datagram, and sending from the same socket makes the source
/// port 2425 (FeiQiu replies to / pulls from the source endpoint).
final class UDPService {
    var onPacket: ((IPMSGPacket, String, @escaping (Data) -> Void) -> Void)?
    var onLog: ((String) -> Void)?

    private let queue = DispatchQueue(label: "feiqiu.udp")
    private var fd: Int32 = -1
    private var generation = 0
    private var listenPort: UInt16 = IPMSG.port

    func startListening(port: UInt16 = IPMSG.port, force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                guard force else { return }
                self.closeSocketLocked()
            }
            self.listenPort = port
            self.openSocketLocked(port: port)
        }
    }

    func stopListening() {
        queue.async { [weak self] in
            guard let self else { return }
            self.closeSocketLocked()
        }
    }

    private func closeSocketLocked() {
        generation += 1
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            fd = -1
        }
    }

    private func openSocketLocked(port: UInt16) {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            onLog?("UDP socket 创建失败：\(String(cString: strerror(errno)))")
            return
        }
        var one: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = port.bigEndian
        local.sin_addr = in_addr(s_addr: 0)
        let r = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard r == 0 else {
            onLog?("UDP bind \(port) 失败：\(String(cString: strerror(errno)))")
            close(sock)
            return
        }
        fd = sock
        generation += 1
        let gen = generation
        onLog?("监听就绪 UDP \(port)（BSD socket INADDR_ANY，等待入站包）本机Wi-Fi=\(Self.localWiFiIPv4() ?? "无")")
        Self.primeLocalNetworkPermission()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.receiveLoop(sock: sock, generation: gen)
        }
    }

    private func isCurrent(_ gen: Int) -> Bool {
        queue.sync { generation == gen }
    }

    private func receiveLoop(sock: Int32, generation gen: Int) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while isCurrent(gen) {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(sock, &buffer, buffer.count, 0, $0, &peerLen)
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                break
            }
            if n == 0 { continue }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var peerAddr = peer.sin_addr
            inet_ntop(AF_INET, &peerAddr, &ipBuf, socklen_t(ipBuf.count))
            let from = String(cString: ipBuf)
            let data = Data(buffer[0..<n])
            if let packet = IPMSGPacket.parse(data) {
                onLog?("收到包 from=\(from) cmd=0x\(String(packet.mode, radix: 16)) user=\(packet.user) bytes=\(n)")
                onPacket?(packet, from) { [weak self] replyData in
                    // Reply from the listening socket: source port 2425.
                    self?.sendRaw(replyData, to: peer, via: sock)
                }
            } else {
                let head = data.prefix(60).map { String(format: "%02x", $0) }.joined(separator: " ")
                onLog?("收到无法解析的包 from=\(from) bytes=\(n) hex=\(head)")
            }
        }
    }

    @discardableResult
    private func sendRaw(_ data: Data, to destIn: sockaddr_in, via sock: Int32) -> Bool {
        var dest = destIn
        let sent = data.withUnsafeBytes { raw in
            withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sock, raw.baseAddress, data.count, 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    func send(_ data: Data, to address: String, port: UInt16 = IPMSG.port,
              keepAliveSeconds: Double = 15,
              prepareLocalPort: ((UInt16) -> Void)? = nil,
              completion: ((String?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetIP = Self.resolveIPv4(address) ?? address
            var targetAddr = in_addr()
            guard inet_pton(AF_INET, targetIP, &targetAddr) == 1 else {
                self.onLog?("发送失败：地址无法解析 \(address)")
                completion?("地址无法解析 \(address)")
                return
            }
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            dest.sin_addr = targetAddr
            if self.fd < 0 { self.openSocketLocked(port: self.listenPort) }
            guard self.fd >= 0 else {
                completion?("UDP socket 未就绪")
                return
            }
            prepareLocalPort?(self.listenPort)
            if self.sendRaw(data, to: dest, via: self.fd) {
                completion?(nil)
                return
            }
            let firstErrno = errno
            // EHOSTUNREACH on LAN usually means the socket was opened while
            // a VPN/TUN route was active (stale route) or local-network
            // permission was not yet granted. Reopen the socket (fresh
            // route lookup) and retry once.
            if firstErrno == EHOSTUNREACH || firstErrno == EACCES || firstErrno == ENETUNREACH {
                self.onLog?("发送失败 to=\(address)：\(String(cString: strerror(firstErrno)))，重建 socket 重试")
                Self.primeLocalNetworkPermission()
                self.closeSocketLocked()
                self.openSocketLocked(port: self.listenPort)
                if self.fd >= 0, self.sendRaw(data, to: dest, via: self.fd) {
                    completion?(nil)
                    return
                }
            }
            let e = String(cString: strerror(errno))
            self.onLog?("发送失败 to=\(address)：\(e)（若为 No route to host，请确认 iOS 设置→飞秋→本地网络已打开）")
            completion?(e)
        }
    }

    /// File notify: same listening socket, source port 2425.
    func sendFromBoundPort(_ data: Data, to address: String,
                           port: UInt16 = IPMSG.port,
                           bindPort: UInt16 = IPMSG.port,
                           keepAliveSeconds: Double = 180,
                           completion: ((String?) -> Void)? = nil) {
        onLog?("文件通知经监听 socket 发送（源端口 \(bindPort)）")
        send(data, to: address, port: port, completion: completion)
    }

    private static var primerBrowser: NWBrowser?
    /// Raw BSD sockets do not trigger the iOS local-network permission
    /// prompt and fail with EHOSTUNREACH when permission is missing.
    /// A short Bonjour browse via Network framework triggers the prompt.
    static func primeLocalNetworkPermission() {
        DispatchQueue.main.async {
            guard primerBrowser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: "_feiqiu._udp", domain: nil), using: .udp)
            primerBrowser = browser
            browser.stateUpdateHandler = { state in
                if case .failed = state { browser.cancel(); primerBrowser = nil }
            }
            browser.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                browser.cancel()
                primerBrowser = nil
            }
        }
    }

    /// Resolve a hostname (MagicDNS) to IPv4, nil if already an IP/fails.
    static func resolveIPv4(_ hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let sin = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var inAddr = sin.sin_addr
        guard inet_ntop(AF_INET, &inAddr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let ip = String(cString: buffer)
        return ip == "0.0.0.0" ? nil : ip
    }

    /// Unicast BR_ENTRY probe of every host in the local Wi-Fi /24.
    func scanLocalSubnet(nickname: String, user: String, host: String) {
        guard let localIP = Self.localWiFiIPv4() else {
            onLog?("扫描跳过：拿不到 Wi-Fi IP")
            return
        }
        let octets = localIP.split(separator: ".")
        guard octets.count == 4 else { return }
        let prefix = octets[0...2].joined(separator: ".")
        onLog?("扫描局域网 \(prefix).0/24（本机 \(localIP)）")
        let extra = IPMSGPacket.presenceExtra(nickname: nickname)
        for last in 1...254 {
            let target = "\(prefix).\(last)"
            if target == localIP { continue }
            let packet = IPMSGPacket(
                packetNo: PacketNo.next(), user: user, host: host,
                command: IPMSG.brEntry, extra: extra
            )
            send(packet.serialized(), to: target)
        }
    }

    /// All local IPv4 addresses by interface, for the main-screen
    /// "本机 IP" line. LAN = en0/private ranges; TS = 100.64/10
    /// (CGNAT range Tailscale uses). Under Loon the TS interface
    /// usually is not visible (TUN shows a 198.18/15 fake address,
    /// which we deliberately ignore), so ts may be nil -> UI shows
    /// 未检测 instead of guessing.
    static func localAddresses() -> (lan: String?, ts: String?) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (nil, nil) }
        defer { freeifaddrs(ifaddr) }
        var lan: String?
        var ts: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            pointer = interface.ifa_next
            guard interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: hostname)
            let o = ip.split(separator: ".").compactMap { Int($0) }
            guard o.count == 4 else { continue }
            if o[0] == 100, (64...127).contains(o[1]) {
                if ts == nil { ts = ip }
            } else if name == "en0" || o[0] == 192 && o[1] == 168
                        || o[0] == 10 || o[0] == 172 && (16...31).contains(o[1]) {
                if lan == nil || name == "en0" { lan = ip }
            }
            // 198.18/15 (Loon TUN fake) and loopback are ignored.
        }
        return (lan, ts)
    }

    static func localWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: interface.ifa_name) == "en0" {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(
                    interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                    &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST
                )
                return String(cString: hostname)
            }
            pointer = interface.ifa_next
        }
        return nil
    }
}
