import Darwin
import Foundation
import SystemConfiguration

/// IPv4 values are in host byte order. A peer never chooses a destination or a port.
struct WakeCard: Codable, Hashable, Sendable {
    let ip: UInt32
    let mask: UInt32
    let mac: Data

    static func unicast(_ ip: UInt32) -> Bool {
        let prefix = ip >> 24
        return (1...223).contains(prefix) && prefix != 127
    }
    var valid: Bool {
        let host = ~mask
        guard (8...30).contains(mask.nonzeroBitCount), (host & (host &+ 1)) == 0,
              Self.unicast(ip & mask), Self.unicast(ip | host),
              ip & host != 0, ip & host != host,
              mac.count == 6, let first = mac.first, first & 1 == 0,
              mac.contains(where: { $0 != 0 }), mac != Data([2, 0, 0, 0, 0, 0]) else { return false }
        return true
    }
}

struct WakeInterface: Hashable, Sendable {
    let name: String
    let card: WakeCard
}

struct WakeRoute: Hashable, Sendable {
    let name: String
    let broadcast: UInt32
    let packet: Data
}

enum WakeNetwork {
    static func directActive(_ route: Route) -> Bool {
        // USB ports and Thunderbolt bridges can stay UP and RUNNING without a cable.
        guard route.kind.isDirect, LinkProbe.snapshot().direct[route.name] == route.kind else { return false }
        let key = SCDynamicStoreKeyCreateNetworkInterfaceEntity(nil, kSCDynamicStoreDomainState,
                                                               route.name as CFString, kSCEntNetLink)
        let link = SCDynamicStoreCopyValue(nil, key) as? [String: Any]
        return link?[kSCPropNetLinkActive as String] as? Bool == true
    }

    static func interfaces() -> [WakeInterface] {
        let direct = LinkProbe.snapshot().direct
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return [] }
        defer { freeifaddrs(head) }
        var macs = [String: Data]()
        var addresses = [(String, UInt32, UInt32)]()
        var cursor = list
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            let flags = Int32(bitPattern: entry.ifa_flags)
            let required = IFF_UP | IFF_RUNNING | IFF_BROADCAST
            guard name.hasPrefix("en"), direct[name] == nil, flags & required == required,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0, let addr = entry.ifa_addr else { continue }
            switch Int32(addr.pointee.sa_family) {
            case AF_LINK:
                // sockaddr_dl has a variable length name followed by the link address.
                let dl = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_dl.self)
                guard dl.pointee.sdl_alen == 6,
                      let base = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { continue }
                let offset = base + Int(dl.pointee.sdl_nlen)
                guard offset + 6 <= Int(addr.pointee.sa_len) else { continue }
                macs[name] = Data(bytes: UnsafeRawPointer(addr).advanced(by: offset), count: 6)
            case AF_INET:
                guard let netmask = entry.ifa_netmask else { continue }
                let ip = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
                let mask = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
                addresses.append((name, UInt32(bigEndian: ip), UInt32(bigEndian: mask)))
            default: continue
            }
        }
        return addresses.compactMap { name, ip, mask in
            guard let mac = macs[name] else { return nil }
            let card = WakeCard(ip: ip, mask: mask, mac: mac)
            return card.valid ? WakeInterface(name: name, card: card) : nil
        }.sorted { $0.name < $1.name }
    }

    static func routes(cards: [WakeCard], interfaces: [WakeInterface], mode: LinkMode) -> [WakeRoute] {
        guard mode != .direct, cards.count <= 4 else { return [] }
        var result = Set<WakeRoute>()
        for nic in interfaces where nic.card.valid {
            let local = nic.card
            for target in cards where target.valid && target.mask == local.mask &&
                target.ip != local.ip && target.mac != local.mac &&
                (target.ip & local.mask) == (local.ip & local.mask) {
                var packet = Data(repeating: 255, count: 6)
                for _ in 0..<16 { packet.append(target.mac) }
                result.insert(.init(name: nic.name, broadcast: local.ip | ~local.mask, packet: packet))
            }
        }
        return Array(result)
    }

    static func send(_ route: WakeRoute) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var enabled: Int32 = 1
        var index = if_nametoindex(route.name)
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard index != 0, setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_DONTROUTE, &enabled, size) == 0,
              setsockopt(fd, IPPROTO_IP, IP_TTL, &enabled, size) == 0,
              setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, size) == 0 else { return false }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = UInt16(9).bigEndian
        address.sin_addr = in_addr(s_addr: route.broadcast.bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { remote in
                route.packet.withUnsafeBytes { bytes in
                    sendto(fd, bytes.baseAddress, bytes.count, MSG_DONTWAIT, remote,
                           socklen_t(MemoryLayout<sockaddr_in>.size)) == bytes.count
                }
            }
        }
    }
}
