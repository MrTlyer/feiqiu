import Foundation
import Network
import Darwin

/// UDP 2425 listener + unicast sender.
///
/// iOS broadcast/multicast needs a special entitlement a free SideStore
/// signature cannot get, so discovery is unicast only: probe each address
/// in the Wi-Fi /24 with BR_ENTRY and collect ANSENTRY replies, and
/// manually added IP/MagicDNS contacts for Tailscale.
final class UDPService {
    /// Third argument sends a reply back over the inbound connection,
    /// so the source port is 2425. FeiQiu appears to ignore ANSENTRY
    /// replies sent from an ephemeral source port (the peer never
    /// shows the phone as online and never sends SENDMSG).
    var onPacket: ((IPMSGPacket, String, @escaping (Data) -> Void) -> Void)?
    /// Human-readable diagnostic lines for the in-app debug log.
    var onLog: ((String) -> Void)?

    // Listener state is confined to `queue`. `generation` distinguishes
    // the current listener from a cancelled predecessor whose state
    // callbacks arrive asynchronously (previously the old listener's
    // .cancelled log landed after the new listener was ready, and every
    // foreground return restarted a healthy listener).
    private var listener: NWListener?
    private var generation = 0
    private var pendingRestart = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "feiqiu.udp")

    /// Start listening unless already listening. `force` restarts, but
    /// only after the old listener reports .cancelled, so the new bind
    /// never races the old one's teardown.
    func startListening(port: UInt16 = IPMSG.port, force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            if let old = self.listener {
                guard force else { return }  // already listening; keep it
                self.listener = nil
                self.generation += 1
                self.pendingRestart = true
                old.cancel()
                // Fallback if the cancelled callback never arrives.
                let gen = self.generation
                self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self, self.pendingRestart,
                          self.generation == gen, self.listener == nil else { return }
                    self.pendingRestart = false
                    self.startListener(port: port)
                }
            } else if !self.pendingRestart {
                self.startListener(port: port)
            }
        }
    }

    private func startListener(port: UInt16) {
        generation += 1
        let gen = generation
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        // Bind by port only (all interfaces). The previous build used
        // requiredLocalEndpoint = ipv4(.any), which can silently fail or
        // miss traffic arriving over the VPN/TUN interface.
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            onLog?("监听创建失败：无法绑定 UDP \(port)")
            return
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if gen != self.generation {
                // Stale callback from a cancelled predecessor. Its only
                // job now is to release a pending forced restart.
                if case .cancelled = state, self.pendingRestart, self.listener == nil {
                    self.pendingRestart = false
                    self.startListener(port: port)
                }
                return
            }
            switch state {
            case .ready:
                self.onLog?("监听就绪 UDP \(port)（等待入站包）")
            case .failed(let error):
                self.onLog?("监听失败：\(error)")
                self.listener = nil
            case .waiting(let error):
                self.onLog?("监听等待中：\(error)")
            case .cancelled:
                self.listener = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, gen == self.generation else {
                connection.cancel()
                return
            }
            self.onLog?("新入站连接：\(connection.endpoint) 本地端点：\(String(describing: connection.currentPath?.localEndpoint))")
            // Inbound connections from NWListener arrive unstarted;
            // receiveMessage never delivers until start() is called.
            // (start: false is only for the send path, where the
            // connection is already running.)
            self.receiveLoop(on: connection, start: true)
        }
        self.listener = listener
        onLog?("监听启动中 UDP \(port)…")
        listener.start(queue: queue)
    }

    func stopListening() {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.pendingRestart = false
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func receiveLoop(on connection: NWConnection, start: Bool = true) {
        connections[ObjectIdentifier(connection)] = connection
        // Set when the connection is cancelled/failed (e.g. the 15s
        // keep-alive after send expires). receiveMessage then completes
        // immediately with ECANCELED forever if re-armed, flooding the
        // debug log with dozens of identical lines per second.
        var stopped = false
        var loggedReceiveError = false
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                stopped = true
                self?.onLog?("入站连接失败 \(connection.endpoint)：\(error)")
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            case .cancelled:
                stopped = true
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            default:
                break
            }
        }
        if start { connection.start(queue: queue) }
        func receiveNext() {
            guard !stopped else { return }
            connection.receiveMessage { [weak self] data, _, isComplete, error in
                guard let self, !stopped else { return }
                if let data, !data.isEmpty {
                    var from = "?"
                    if case let .hostPort(host, _) = connection.endpoint {
                        from = "\(host)"
                    }
                    if let packet = IPMSGPacket.parse(data) {
                        self.onLog?("收到包 from=\(from) cmd=0x\(String(packet.mode, radix: 16)) user=\(packet.user) bytes=\(data.count)")
                        self.onPacket?(packet, from) { [weak self] replyData in
                            connection.send(content: replyData, completion: .contentProcessed { error in
                                if let error {
                                    self?.onLog?("入站连接回复失败 to=\(from)：\(error)")
                                }
                            })
                        }
                    } else {
                        let head = data.prefix(60).map { String(format: "%02x", $0) }.joined(separator: " ")
                        self.onLog?("收到无法解析的包 from=\(from) bytes=\(data.count) hex=\(head)")
                    }
                }
                // NOTE: for UDP, receiveMessage sets isComplete on
                // every datagram (each one is a complete message).
                // Treating it as end-of-stream killed the loop after
                // the first packet; only cancellation/failure stops it.
                _ = isComplete
                if let error {
                    if case .posix(let code) = error, code == .ECANCELED {
                        // Connection was cancelled (keep-alive expiry);
                        // stop silently instead of re-arming forever.
                        stopped = true
                        self.connections.removeValue(forKey: ObjectIdentifier(connection))
                        return
                    }
                    // Other UDP errors (e.g. ICMP unreachable) must not
                    // kill the receive loop; log once per connection.
                    if !loggedReceiveError {
                        loggedReceiveError = true
                        self.onLog?("接收错误 \(connection.endpoint)：\(error)，继续监听")
                    }
                }
                receiveNext()
            }
        }
        receiveNext()
    }

    /// Send one UDP datagram. `completion` fires exactly once with nil on
    /// success (handed to the network; UDP gives no delivery guarantee)
    /// or an error string when the send itself failed.
    func send(_ data: Data, to address: String, port: UInt16 = IPMSG.port,
              keepAliveSeconds: Double = 15,
              prepareLocalPort: ((UInt16) -> Void)? = nil,
              completion: ((String?) -> Void)? = nil) {
        // FeiQiu's file pull TCP-connects to the *source port* of the
        // file-notify UDP packet, not to 2425 (confirmed by Wireshark:
        // SYN to ephemeral 52062/52072, RST). Binding the notify socket
        // to local 2425 did not take effect under Loon TUN (local
        // endpoint stayed ephemeral 61586, NAT showed 52072 outside),
        // so for file notifies the caller uses prepareLocalPort to open
        // a TCP listener on the connection's actual local port before
        // the datagram goes out; the pull then lands on that listener.
        let params = NWParameters.udp
        let connection = NWConnection(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: port) ?? 2425,
            using: params
        )
        var finished = false
        func finish(_ errorText: String?) {
            guard !finished else { return }
            finished = true
            completion?(errorText)
            if errorText != nil {
                connection.cancel()
            } else {
                // Keep the connection alive to receive the RECVMSG
                // receipt: FeiQiu replies to the SENDMSG source
                // endpoint (ephemeral port), not to port 2425, so
                // cancelling right after send loses the receipt and
                // the message stays "sent, unconfirmed" forever.
                self.receiveLoop(on: connection, start: false)
                self.queue.asyncAfter(deadline: .now() + keepAliveSeconds) {
                    connection.cancel()
                }
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let prepareLocalPort {
                    let local = connection.currentPath?.localEndpoint
                    self?.onLog?("文件通知源端点：\(String(describing: local))")
                    if case let .hostPort(_, localPort) = local {
                        prepareLocalPort(localPort.rawValue)
                    } else {
                        self?.onLog?("文件通知拿不到本地端口，无法开同端口 TCP 监听")
                    }
                }
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        self?.onLog?("发送失败 to=\(address)：\(error)")
                        finish("\(error)")
                    } else {
                        finish(nil)
                    }
                })
            } else if case .failed(let error) = state {
                self?.onLog?("发送连接失败 to=\(address)：\(error)")
                finish("\(error)")
            }
        }
        connection.start(queue: queue)
    }


    /// Send via a raw BSD UDP socket explicitly bound to `bindPort`.
    /// NWConnection's requiredLocalEndpoint did not take effect under
    /// Loon TUN (notify source stayed ephemeral, NAT remapped it, and
    /// FeiQiu's TCP pull to that source port was RST). A bound BSD
    /// socket makes the notify source port 2425, where the permanent
    /// TCP pull listener already serves GETFILEDATA. The socket stays
    /// open for `keepAliveSeconds` to receive the RECVMSG receipt.
    func sendFromBoundPort(_ data: Data, to address: String,
                           port: UInt16 = IPMSG.port,
                           bindPort: UInt16 = IPMSG.port,
                           keepAliveSeconds: Double = 180,
                           completion: ((String?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetIP = Self.resolveIPv4(address) ?? address
            var targetAddr = in_addr()
            guard inet_pton(AF_INET, targetIP, &targetAddr) == 1 else {
                self.onLog?("BSD socket 发送失败：地址无法解析 \(address)")
                completion?("地址无法解析 \(address)")
                return
            }
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                let e = String(cString: strerror(errno))
                self.onLog?("BSD socket 创建失败：\(e)")
                completion?(e)
                return
            }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one,
                       socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one,
                       socklen_t(MemoryLayout<Int32>.size))
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = bindPort.bigEndian
            local.sin_addr = in_addr(s_addr: 0)  // INADDR_ANY
            let bindResult = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                let e = String(cString: strerror(errno))
                self.onLog?("BSD socket bind \(bindPort) 失败：\(e)（继续用临时端口发送）")
            }
            var actual = sockaddr_in()
            var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = getsockname(fd, $0, &actualLen)
                }
            }
            let actualPort = UInt16(bigEndian: actual.sin_port)
            self.onLog?("BSD socket bind 结果=\(bindResult == 0 ? "成功" : "失败") getsockname 实际端口=\(actualPort)（应为 \(bindPort)）")
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            dest.sin_addr = targetAddr
            let sent = data.withUnsafeBytes { raw in
                withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, data.count, 0, $0,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 {
                let e = String(cString: strerror(errno))
                self.onLog?("BSD socket sendto 失败 to=\(targetIP)：\(e)")
                close(fd)
                completion?(e)
                return
            }
            self.onLog?("BSD socket 已发送 \(sent) 字节 to=\(targetIP):\(port) 源端口=\(actualPort)")
            completion?(nil)
            // Receive receipts (RECVMSG) on the same socket until timeout.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    var peer = sockaddr_in()
                    var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = withUnsafeMutablePointer(to: &peer) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(fd, &buffer, buffer.count, 0, $0, &peerLen)
                        }
                    }
                    if n <= 0 { break }
                    var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var peerAddr = peer.sin_addr
                    inet_ntop(AF_INET, &peerAddr, &ipBuf, socklen_t(ipBuf.count))
                    let from = String(cString: ipBuf)
                    let packetData = Data(buffer[0..<n])
                    guard let self, let packet = IPMSGPacket.parse(packetData) else { continue }
                    self.onLog?("收到包（BSD socket）from=\(from) cmd=0x\(String(packet.mode, radix: 16)) user=\(packet.user) bytes=\(n)")
                    self.onPacket?(packet, from) { replyData in
                        var replyDest = peer
                        replyData.withUnsafeBytes { raw in
                            withUnsafePointer(to: &replyDest) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    _ = sendto(fd, raw.baseAddress, replyData.count, 0, $0,
                                               socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }
                        }
                    }
                }
            }
            self.queue.asyncAfter(deadline: .now() + keepAliveSeconds) {
                close(fd)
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
