import Foundation
import LoginKit
import Network

/// A saved contact can only come from the authenticated socket's numeric host.
/// Never resolve a hostname or interpret a peer's string as an SSH command.
struct BootContact: Codable, Equatable, Sendable {
    let peer: String
    let captured: Date
    let address: String
    let interface: String

    init?(host: NWEndpoint.Host, route: Route, peer: String) {
        guard route.kind == .wifi || route.kind == .ethernet, LoginProfile.validPin(peer),
              Self.validInterface(route.name) else { return nil }
        let value: String
        switch host {
        case .ipv4(let ip):
            guard WakeCard.unicast(ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }) else { return nil }
            value = String(describing: ip).components(separatedBy: "%")[0]
        case .ipv6(let ip):
            guard !ip.isMulticast, !ip.isLoopback, ip.rawValue.contains(where: { $0 != 0 }),
                  ip.asIPv4 == nil else { return nil }
            value = String(describing: ip).components(separatedBy: "%")[0]
        default: return nil
        }
        address = value
        self.peer = peer
        captured = Date()
        interface = route.name
    }
    private static func validInterface(_ name: String) -> Bool {
        name.hasPrefix("en") && (3...12).contains(name.utf8.count) &&
        name.utf8.dropFirst(2).allSatisfy { (48...57).contains($0) }
    }
    func current(peer: String, mode: LinkMode, now: Date = Date()) -> Bool {
        self.peer == peer && mode != .direct && (0...14 * 86400.0).contains(now.timeIntervalSince(captured))
    }
    var displayAddress: String {
        if let v6 = IPv6Address(address), v6.isLinkLocal { return address + "%" + interface }
        return address
    }
    func url(account: String) -> URL? {
        guard let validated = Self(host: .init(address), route: .init(kind: .ethernet, name: interface), peer: peer),
              validated.address == address, account.utf8.count <= 64, !account.hasPrefix("-"),
              account.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                        (48...57).contains($0) || [45, 46, 95].contains($0) })
        else { return nil }
        let user = account.isEmpty ? "" : account + "@"
        let host = address.contains(":") ? "[" + displayAddress.replacingOccurrences(of: "%", with: "%25") + "]" : address
        return URL(string: "ssh://" + user + host)
    }
}
