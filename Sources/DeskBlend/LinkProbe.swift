import Foundation
import LoginKit

typealias LinkKind = LoginKit.LinkKind
typealias LinkMode = LoginKit.LinkMode
typealias Route = LoginKit.Route
typealias LinkProbe = LoginKit.LinkProbe

extension LinkMode {
    static let preferenceKey = "linkMode"

    static func saved(in defaults: UserDefaults?) -> LinkMode? {
        defaults?.string(forKey: preferenceKey).flatMap(LinkMode.init(rawValue:))
    }
}

/// Both endpoints compute the same ordering even if a LAN connection uses
/// Wi-Fi on one side and Ethernet on the other. Local interface names alone
/// cannot break ties because en indices differ between Macs.
struct PathRank: Comparable, Sendable {
    private let slow: Int
    private let fast: Int
    private let tie: String
    init?(_ local: LinkKind, _ remote: LinkKind, _ a: UUID, _ b: UUID) {
        if local.isDirect || remote.isDirect || local == .loopback || remote == .loopback {
            guard local == remote else { return nil }
        }
        slow = max(local.rank, remote.rank)
        fast = min(local.rank, remote.rank)
        tie = [a.uuidString, b.uuidString].sorted().joined()
    }
    static func < (a: Self, b: Self) -> Bool {
        (a.slow, a.fast, a.tie) < (b.slow, b.fast, b.tie)
    }
}

/// Candidate filtering only. A matching Bonjour name never grants trust.
struct RouteMaintenance {
    var trusted: String?
    var mode: LinkMode
    private(set) var active: LinkKind?
    private var retired = Set<Int>()
    private var backoff = 1

    init(trusted: String?, mode: LinkMode) {
        self.trusted = trusted
        self.mode = mode
    }
    static func initiates(local: String, peer: String) -> Bool { local < peer }
    func includes(_ advertisement: String) -> Bool {
        guard let trusted else { return true }
        return advertisement == "db-" + trusted.prefix(24)
    }
    func shouldDial(_ kind: LinkKind, index: Int) -> Bool {
        guard mode.allows(kind), kind != .loopback else { return false }
        guard let active else { return true }
        return kind.rank < active.rank && !retired.contains(index)
    }
    mutating func select(_ kind: LinkKind?) {
        active = kind
        retired.removeAll()
        backoff = 1
    }
    mutating func refresh(indices: Set<Int>) {
        retired.formIntersection(indices)
        backoff = 1
    }
    mutating func retire(_ index: Int) { retired.insert(index) }
    mutating func retryDelay() -> Int {
        defer { backoff = min(30, backoff * 2) }
        return backoff
    }
}
