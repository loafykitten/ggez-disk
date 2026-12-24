import Darwin
import Foundation

/// A port a process waits for connections on.
public struct ListeningPort: Codable, Sendable, Hashable {
    public enum Transport: String, Codable, Sendable {
        case tcp = "TCP", udp = "UDP"
    }

    public var pid: Int32
    public var port: UInt16
    public var transport: Transport
    /// Empty when it listens on every address.
    public var address: String

    public init(pid: Int32, port: UInt16, transport: Transport, address: String) {
        self.pid = pid
        self.port = port
        self.transport = transport
        self.address = address
    }

    public var isLocalOnly: Bool {
        address == "::1" || address.hasPrefix("127.") || address.hasPrefix("::ffff:127.")
    }
}

public enum Ports {
    public static func listening() -> Inspection<ListeningPort> {
        var items: [ListeningPort] = [], owners: [RunningProcess] = [], hidden = 0
        for pid in ProcessList.identifiers() {
            guard let descriptors = OpenFiles.descriptors(of: pid) else {
                if kill(pid, 0) == 0 || errno == EPERM { hidden += 1 }
                continue
            }
            // The same port is often opened twice, for old and new internet addresses.
            var found: Set<ListeningPort> = []
            for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                if let port = port(pid, descriptor.proc_fd) { found.insert(port) }
            }
            guard !found.isEmpty, let process = ProcessList.process(pid) else { continue }
            items += found
            owners.append(process)
        }
        items.sort { ($0.port, $0.pid, $0.address) < ($1.port, $1.pid, $1.address) }
        return Inspection(items: items, processes: owners, hiddenProcesses: hidden)
    }

    private static func port(_ pid: Int32, _ descriptor: Int32) -> ListeningPort? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        let socket: in_sockinfo, transport: ListeningPort.Transport
        switch Int(info.psi.soi_kind) {
        case SOCKINFO_TCP:
            guard info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
            (socket, transport) = (info.psi.soi_proto.pri_tcp.tcpsi_ini, .tcp)
        case SOCKINFO_IN:
            guard info.psi.soi_protocol == IPPROTO_UDP, info.psi.soi_proto.pri_in.insi_fport == 0 else { return nil }
            (socket, transport) = (info.psi.soi_proto.pri_in, .udp)
        default: return nil
        }
        let port = UInt16(truncatingIfNeeded: socket.insi_lport).byteSwapped
        guard port != 0 else { return nil }
        return ListeningPort(pid: pid, port: port, transport: transport, address: address(of: socket))
    }

    private static func address(of socket: in_sockinfo) -> String {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if socket.insi_vflag & UInt8(INI_IPV6) != 0 {
            var address = socket.insi_laddr.ina_6
            inet_ntop(AF_INET6, &address, &text, socklen_t(text.count))
        } else {
            var address = socket.insi_laddr.ina_46.i46a_addr4
            inet_ntop(AF_INET, &address, &text, socklen_t(text.count))
        }
        let result = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return result == "::" || result == "0.0.0.0" ? "" : result
    }
}
