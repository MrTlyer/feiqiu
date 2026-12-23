import Foundation
import Network

/// UDP 2425 listener + unicast sender.
///
/// iOS broadcast/multicast needs a special entitlement a free SideStore
/// signature cannot get, so discovery is unicast only: probe each address
/// in the Wi-Fi /24 with BR_ENTRY and collect ANSENTRY replies, and
/// manually added IP/MagicDNS contacts for Tailscale.
final class UDPService {
    var onPacket: ((IPMSGPacket, String) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "feiqiu.udp")

    func startListening(port: UInt16 = IPMSG.port) {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.any),
            port: NWEndpoint.Port(rawValue: port) ?? 2425
        )
        guard let listener = try? NWListener(using: params) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            self?.receiveLoop(on: connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func receiveLoop(on connection: NWConnection) {
        connection.start(queue: queue)
        func receiveNext() {
            connection.receiveMessage { [weak self] data, _, _, error in
                if let data, !data.isEmpty,
                   let packet = IPMSGPacket.parse(data),
                   case let .hostPort(host, _) = connection.endpoint {
                    self?.onPacket?(packet, "\(host)")
                }
                if error == nil { receiveNext() }
            }
        }
        receiveNext()
    }

    func send(_ data: Data, to address: String, port: UInt16 = IPMSG.port) {
        let connection = NWConnection(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: port) ?? 2425,
            using: .udp
        )
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                connection.send(content: data, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
    }

    /// Unicast BR_ENTRY probe of every host in the local Wi-Fi /24.
    func scanLocalSubnet(nickname: String, user: String, host: String) {
        guard let localIP = Self.localWiFiIPv4() else { return }
        let octets = localIP.split(separator: ".")
        guard octets.count == 4 else { return }
        let prefix = octets[0...2].joined(separator: ".")
        let (extra, _) = GBKCodec.encodeForSend(nickname)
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
