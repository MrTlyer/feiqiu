import Foundation
import Network

/// IPMSG file transfer is a pull model over TCP 2425:
/// the sender announces a file in a UDP SENDMSG (FILEATTACHOPT), the
/// receiver connects back over TCP and sends GETFILEDATA with
/// `packetID:fileID:offset` (hex), and the sender streams raw bytes.
///
/// This service is both sides: a TCP listener serving files this device
/// offered, and a downloader pulling files peers offered.
///
/// Network note: receiving a file needs the UDP announcement to reach the
/// phone first; the TCP pull itself is an outbound connection from the
/// receiver. Sending a file needs inbound TCP 2425 to reach the phone —
/// under Loon/Tailscale that means `peer-passthrough-ports` must include
/// 2425 (TCP passthrough), otherwise the peer's pull never arrives.
final class FileTransferService {
    var onLog: ((String) -> Void)?
    /// (messageID, fraction 0...1, finished, errorText)
    var onServeProgress: ((UUID, Double, Bool, String?) -> Void)?

    struct Offer {
        var messageID: UUID
        var packetNo: UInt32
        var fileID: UInt32
        var fileURL: URL
        var fileSize: Int64
    }

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "feiqiu.filetcp")
    private var offers: [String: Offer] = [:]          // "packetNo-fileID"
    private var serveConnections: [UUID: NWConnection] = [:]
    private var downloads: [UUID: NWConnection] = [:]
    private let lock = NSLock()

    private static func key(packetNo: UInt32, fileID: UInt32) -> String {
        "\(packetNo)-\(fileID)"
    }

    // MARK: - Offers (outgoing files waiting to be pulled)

    func registerOffer(_ offer: Offer) {
        lock.lock()
        offers[Self.key(packetNo: offer.packetNo, fileID: offer.fileID)] = offer
        lock.unlock()
    }

    func removeOffer(packetNo: UInt32, fileID: UInt32) {
        lock.lock()
        offers.removeValue(forKey: Self.key(packetNo: packetNo, fileID: fileID))
        lock.unlock()
    }

    func removeOffers(packetNo: UInt32) {
        lock.lock()
        offers = offers.filter { $0.value.packetNo != packetNo }
        lock.unlock()
    }

    func removeOffer(messageID: UUID) {
        lock.lock()
        offers = offers.filter { $0.value.messageID != messageID }
        let connection = serveConnections.removeValue(forKey: messageID)
        lock.unlock()
        connection?.cancel()
    }

    private func offer(packetNo: UInt32, fileID: UInt32) -> Offer? {
        lock.lock()
        defer { lock.unlock() }
        return offers[Self.key(packetNo: packetNo, fileID: fileID)]
    }

    // MARK: - TCP listener (serve pulls)

    // Same lifecycle rules as UDPService: state confined to `queue`,
    // generation-tagged callbacks, no restart while healthy, and a
    // forced restart waits for the old listener's .cancelled before
    // binding again (binding immediately raced teardown and produced
    // POSIX 48 Address already in use on alternate foreground returns).
    private var generation = 0
    private var pendingRestart = false
    private var bindRetries = 0

    func startListening(port: UInt16 = IPMSG.port, force: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            if let old = self.listener {
                guard force else { return }
                self.listener = nil
                self.generation += 1
                self.pendingRestart = true
                old.cancel()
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
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            onLog?("文件 TCP 监听创建失败：无法绑定 \(port)")
            return
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if gen != self.generation {
                if case .cancelled = state, self.pendingRestart, self.listener == nil {
                    self.pendingRestart = false
                    self.startListener(port: port)
                }
                return
            }
            switch state {
            case .ready:
                self.bindRetries = 0
                self.onLog?("文件 TCP 监听就绪 \(port)（等待对方拉取）")
            case .failed(let error):
                self.listener = nil
                // A just-cancelled predecessor can hold the port briefly.
                if self.bindRetries < 3 {
                    self.bindRetries += 1
                    self.onLog?("文件 TCP 监听失败：\(error)，稍后重试")
                    self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.listener == nil else { return }
                        self.startListener(port: port)
                    }
                } else {
                    self.onLog?("文件 TCP 监听失败：\(error)")
                }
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
            self.handlePullRequest(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    // MARK: - Ephemeral pull listener (file-notify source port)

    /// FeiQiu TCP-connects to the source port of the file-notify UDP
    /// packet, so each outgoing file also gets a temporary TCP listener
    /// on that exact local port (inside Loon's 49152-65535 passthrough
    /// range). Closed after the pull finishes or on timeout.
    private var pullListeners: [UInt16: NWListener] = [:]

    func startPullListener(port: UInt16, timeoutSeconds: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pullListeners[port] != nil {
                self.onLog?("同端口 TCP 监听已存在 port=\(port)")
                return
            }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: port),
                  let listener = try? NWListener(using: params, on: nwPort) else {
                self.onLog?("同端口 TCP 监听创建失败 port=\(port)")
                return
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.onLog?("同端口 TCP 监听就绪 port=\(port)（等待对方拉取）")
                case .failed(let error):
                    self?.onLog?("同端口 TCP 监听失败 port=\(port)：\(error)")
                    self?.pullListeners.removeValue(forKey: port)
                case .cancelled:
                    self?.pullListeners.removeValue(forKey: port)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.onLog?("同端口 TCP 入站连接 port=\(port)")
                self.handlePullRequest(connection)
            }
            self.pullListeners[port] = listener
            listener.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self, let listener = self.pullListeners.removeValue(forKey: port) else { return }
                listener.cancel()
                self.onLog?("同端口 TCP 监听超时关闭 port=\(port)")
            }
        }
    }

    private func handlePullRequest(_ connection: NWConnection) {
        var from = "?"
        if case let .hostPort(host, _) = connection.endpoint {
            from = "\(host)"
        }
        onLog?("文件 TCP 入站连接 from=\(connection.endpoint) 本地端点：\(String(describing: connection.currentPath?.localEndpoint))")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onLog?("文件 TCP 连接就绪 from=\(from)，等待 GETFILEDATA")
            case .failed(let error):
                self?.onLog?("文件 TCP 连接失败 from=\(from)：\(error)")
            case .cancelled:
                self?.onLog?("文件 TCP 连接已关闭 from=\(from)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        var buffer = Data()
        func receiveRequest() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
                [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let packet = IPMSGPacket.parse(buffer) {
                    let raw = String(decoding: buffer, as: UTF8.self)
                    self.onLog?("文件 TCP 收到请求 from=\(from) bytes=\(buffer.count) 内容：\(raw)")
                    self.serve(packet: packet, on: connection, from: from)
                    return
                }
                if isComplete || error != nil || buffer.count > 8192 {
                    let reason = error.map { "\($0)" } ?? (isComplete ? "对方提前断开" : "请求过长")
                    let head = buffer.prefix(120).map { String(format: "%02x", $0) }.joined(separator: " ")
                    self.onLog?("文件 TCP 请求无法解析 from=\(from) bytes=\(buffer.count) 原因：\(reason) hex=\(head)")
                    connection.cancel()
                    return
                }
                receiveRequest()
            }
        }
        receiveRequest()
    }

    private func serve(packet: IPMSGPacket, on connection: NWConnection, from: String) {
        guard packet.mode == IPMSG.getFileData else {
            onLog?("文件 TCP 收到非 GETFILEDATA 命令 0x\(String(packet.mode, radix: 16)) from=\(from)")
            connection.cancel()
            return
        }
        // Extra: packetID:fileID:offset, all hex.
        let fields = packet.text.split(separator: ":")
        guard fields.count >= 3,
              let packetNo = UInt32(fields[0], radix: 16),
              let fileID = UInt32(fields[1], radix: 16),
              let offset = Int64(fields[2], radix: 16)
        else {
            onLog?("GETFILEDATA 参数解析失败：\(packet.text)")
            connection.cancel()
            return
        }
        onLog?("收到 GETFILEDATA from=\(from) packet=\(packetNo) fileID=\(fileID) offset=\(offset) 原文：\(packet.text)")
        guard let offer = offer(packetNo: packetNo, fileID: fileID) else {
            onLog?("GETFILEDATA 无对应待发文件 packet=\(packetNo) fileID=\(fileID) from=\(from)，当前待发：\(offers.keys.sorted().joined(separator: ","))")
            connection.cancel()
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: offer.fileURL) else {
            onLog?("待发文件打不开：\(offer.fileURL.lastPathComponent)")
            onServeProgress?(offer.messageID, 0, true, "本地文件打不开")
            connection.cancel()
            return
        }
        handle.seek(toFileOffset: UInt64(max(0, offset)))
        lock.lock()
        serveConnections[offer.messageID] = connection
        lock.unlock()
        onLog?("开始发送文件 \(offer.fileURL.lastPathComponent) to=\(from) offset=\(offset) size=\(offer.fileSize)")
        onServeProgress?(offer.messageID, 0, false, nil)

        var sent: Int64 = max(0, offset)
        func sendNext() {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty {
                try? handle.close()
                connection.send(content: nil, completion: .contentProcessed { [weak self] _ in
                    connection.cancel()
                    self?.lock.lock()
                    self?.serveConnections.removeValue(forKey: offer.messageID)
                    self?.lock.unlock()
                    self?.onLog?("文件发送完成 \(offer.fileURL.lastPathComponent) to=\(from) 已发送=\(sent)/\(offer.fileSize) 字节")
                    self?.onServeProgress?(offer.messageID, 1, true, nil)
                })
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    try? handle.close()
                    connection.cancel()
                    self.lock.lock()
                    self.serveConnections.removeValue(forKey: offer.messageID)
                    self.lock.unlock()
                    self.onLog?("文件发送中断 \(offer.fileURL.lastPathComponent) to=\(from) 已发送=\(sent)/\(offer.fileSize) 字节，原因：\(error)")
                    self.onServeProgress?(offer.messageID,
                                           offer.fileSize > 0 ? Double(sent) / Double(offer.fileSize) : 0,
                                           true, "\(error)")
                    return
                }
                sent += Int64(chunk.count)
                if offer.fileSize > 0 {
                    self.onServeProgress?(offer.messageID,
                                           Double(sent) / Double(offer.fileSize), false, nil)
                }
                sendNext()
            })
        }
        sendNext()
    }

    // MARK: - Download (pull a peer's file)

    /// Pull `fileID` from the SENDMSG numbered `packetNo` at `host`.
    /// Progress/completion are called on the service queue.
    func download(host: String, packetNo: UInt32, fileID: UInt32,
                  user: String, hostName: String,
                  to destination: URL, expectedSize: Int64,
                  messageID: UUID,
                  progress: @escaping (Double) -> Void,
                  completion: @escaping (String?) -> Void) {
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: IPMSG.port) ?? 2425,
            using: .tcp
        )
        lock.lock()
        downloads[messageID] = connection
        lock.unlock()

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            finishDownload(messageID)
            completion("无法创建接收文件")
            return
        }

        var received: Int64 = 0
        var finished = false
        var lastProgressLog: Int64 = 0
        onLog?("文件下载连接中 to=\(host):\(IPMSG.port) packet=\(packetNo) fileID=\(fileID) 期望=\(expectedSize) 字节")
        // Connect timeout: NWConnection can sit in .waiting forever
        // (e.g. route/local-network issue) with no error callback.
        self.queue.asyncAfter(deadline: .now() + 15) {
            if !finished && received == 0 {
                finish("连接/首字节超时（15 秒无数据，received=0）。请检查 Windows 防火墙是否放行飞秋/TCP 2425 入站")
            }
        }
        func finish(_ errorText: String?) {
            guard !finished else { return }
            finished = true
            if let errorText {
                self.onLog?("文件下载失败 to=\(host) received=\(received)/\(expectedSize)：\(errorText)")
            } else {
                self.onLog?("文件下载完成 to=\(host) received=\(received)/\(expectedSize) 字节")
            }
            try? handle.close()
            connection.cancel()
            finishDownload(messageID)
            completion(errorText)
        }

        var receiveNext: (() -> Void)?
        receiveNext = {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
                data, _, isComplete, error in
                if let data, !data.isEmpty {
                    do {
                        try handle.write(contentsOf: data)
                    } catch {
                        finish("写入失败：\(error)")
                        return
                    }
                    received += Int64(data.count)
                    if received - lastProgressLog >= 1024 * 1024 {
                        lastProgressLog = received
                        self.onLog?("文件下载进度 received=\(received)/\(expectedSize)")
                    }
                    let snapshot = received
                    self.queue.asyncAfter(deadline: .now() + 30) {
                        if !finished && received == snapshot && received < expectedSize {
                            finish("接收停滞超时（30 秒无新数据，received=\(received)/\(expectedSize)）")
                        }
                    }
                    if expectedSize > 0 {
                        progress(min(1, Double(received) / Double(expectedSize)))
                    }
                    if expectedSize > 0 && received >= expectedSize {
                        finish(nil)
                        return
                    }
                }
                if let error {
                    finish("接收中断：\(error)")
                    return
                }
                if isComplete {
                    if expectedSize == 0 || received >= expectedSize {
                        finish(nil)
                    } else {
                        finish("对方提前断开（\(received)/\(expectedSize) 字节）")
                    }
                    return
                }
                receiveNext?()
            }
        }

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .waiting(let error):
                self.onLog?("文件下载等待连接 to=\(host)：\(error)")
            case .preparing:
                self.onLog?("文件下载准备连接 to=\(host)")
            case .ready:
                self.onLog?("文件下载 TCP 已连接 to=\(host):\(IPMSG.port)")
                let extra = String(format: "%x:%x:%x:", packetNo, fileID, 0)
                let request = IPMSGPacket(
                    packetNo: PacketNo.next(), user: user, host: hostName,
                    command: IPMSG.getFileData, extra: Data(extra.utf8) + Data([0])
                )
                let raw = request.serialized()
                self.onLog?("发送 GETFILEDATA to=\(host) packet=\(packetNo) fileID=\(fileID) extra=\(extra) user=\(user) host=\(hostName) hex=\(raw.map { String(format: "%02x", $0) }.joined())")
                connection.send(content: raw,
                                completion: .contentProcessed { error in
                    if let error {
                        finish("请求发送失败：\(error)")
                        return
                    }
                    receiveNext?()
                })
            case .failed(let error):
                finish("连接失败：\(error)。请检查 Windows 防火墙是否放行飞秋/TCP 2425 入站")
            case .cancelled:
                finish("已取消")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancelDownload(messageID: UUID) {
        lock.lock()
        let connection = downloads.removeValue(forKey: messageID)
        lock.unlock()
        connection?.cancel()
    }

    private func finishDownload(_ messageID: UUID) {
        lock.lock()
        downloads.removeValue(forKey: messageID)
        lock.unlock()
    }
}
