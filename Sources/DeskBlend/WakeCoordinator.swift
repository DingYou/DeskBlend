import CoreGraphics
import Foundation
import Observation
import IOKit.pwr_mgt

enum ResumeWakeMode: String, Codable, Sendable {
    case off, direct, all

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let enabled = try? value.decode(Bool.self) {
            self = enabled ? .all : .off
        } else {
            self = Self(rawValue: try value.decode(String.self)) ?? .off
        }
    }
}

struct WakeLease: Codable, Equatable, Sendable {
    let cards: [WakeCard]
    let received: Date

    var current: Bool {
        let age = Date().timeIntervalSince(received)
        return (0...14 * 86400.0).contains(age) && (1...4).contains(cards.count) && cards.allSatisfy(\.valid)
    }
}

/// Sample cursor positions without intercepting events.
/// Enter from inside the screen, dwell on the same enabled edge, leave to rearm.
struct WakeDwell {
    private var previous: CGPoint?
    private var candidate: (edge: SharedEdge, since: TimeInterval, start: CGPoint)?
    private var fired = false
    var edge: SharedEdge? { candidate?.edge }

    mutating func sample(_ point: CGPoint, in layout: DisplayLayout, now: TimeInterval) -> Bool {
        defer { previous = point }
        if let current = candidate {
            let direction = current.edge.side.point(axis: current.edge.side.sign, along: 0)
            if layout.crossing(point: point, movement: direction)?.edge == current.edge,
               hypot(current.start.x - point.x, current.start.y - point.y) < 18 {
                guard !fired, now >= current.since + 0.7 else { return false }
                fired = true
                return true
            }
            candidate = nil
            fired = false
        }
        guard let previous, let hit = layout.crossing(point: point, movement: point - previous),
              let display = layout.local.first(where: { $0.id == hit.edge.local }),
              display.rect.hasPoint(previous),
              hit.edge.side.sign * (hit.edge.side.boundary(display.rect) - hit.edge.side.axis(previous)) > 1.5
        else { return false }
        candidate = (hit.edge, now, point)
        return false
    }
}

@MainActor @Observable
final class WakeCoordinator {
    enum Status: String {
        case idle = "未发送"
        case waiting = "已发送唤醒包，等待重新连接…"
        case connected = "已重新连接"
        case timedOut = "30 秒内未重连，请检查供电和网络唤醒设置。"
        case noRoute = "没有匹配的局域网，请在同一本地 IPv4 子网重连一次。"
        case failed = "未能发送唤醒包，请检查本地网络权限。"
        case displayFailed = "未能点亮对端屏幕。"
    }
    private let links: Connections
    private(set) var status: Status = .idle
    private(set) var advertised = 0
    private(set) var deadline: TimeInterval?
    @ObservationIgnored var interfaces: () -> [WakeInterface] = { WakeNetwork.interfaces() }
    @ObservationIgnored var directActive: (Route) -> Bool = { WakeNetwork.directActive($0) }
    @ObservationIgnored private var lastDirectPeer: NearbyPeer?
    @ObservationIgnored var send: (WakeRoute) -> Bool = { WakeNetwork.send($0) }
    @ObservationIgnored var permitted: () -> Bool = { false }
    @ObservationIgnored var wakeDisplay: (() -> Bool)?
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var lastDisplayWake: TimeInterval = -.infinity
    @ObservationIgnored private var localDisplaySleeping = false
    @ObservationIgnored private var followUpUntil: TimeInterval?
    @ObservationIgnored private var resumeRequest = false
    private(set) var peerDisplaySleeping = false
    @ObservationIgnored private var nextRequest: TimeInterval = 0
    @ObservationIgnored var settingsAllowed: () -> Bool = { true }
    private let defaults: UserDefaults?
    private let blockedKey = "wakeGrant.suspended"
    private var suspended: Bool
    private var rejected = false
    var loginConnected = false
    @ObservationIgnored private var nextSave: TimeInterval = 0

    init(links: Connections, defaults: UserDefaults? = nil) {
        self.links = links
        self.defaults = defaults
        suspended = defaults?.bool(forKey: "wakeGrant.suspended") == true
    }

    var sharing: Bool { links.trusted?.access?.shareWake == true && !suspended }
    var remote: WakeLease? { rejected ? nil : links.trusted?.access?.remoteWake }
    var automatic: Bool { links.trusted?.access?.edgeWake == true && !rejected }
    var resumeWake: ResumeWakeMode { rejected ? .off : links.trusted?.access?.resumeWake ?? .off }
    var canEnableResumeWake: Bool { settingsAllowed() && remote?.current == true }
    var canWake: Bool { canRequest(allowBroadcast: links.mode != .direct) }
    private func canRequest(allowBroadcast: Bool) -> Bool {
        guard status != .waiting, !loginConnected else { return false }
        if links.supportsAccess { return peerDisplaySleeping }
        return allowBroadcast && links.state == .browsing && links.online == nil && remote?.current == true
    }
    private var allowsResumeWake: Bool {
        switch resumeWake {
        case .off: return false
        case .all: return true
        case .direct:
            // A sleeping Mac may have dropped TLS. Recheck that exact interface,
            // never an arbitrary connected adapter or the previous route alone.
            guard links.mode != .lan, links.needsPairing == nil,
                  let peer = links.online ?? lastDirectPeer, peer.pin == links.trusted?.pin,
                  peer.route.kind.isDirect else { return false }
            return directActive(peer.route)
        }
    }
    var watching: Bool { automatic && canWake && savedLayout != nil }
    var savedLayout: DisplayLayout? { links.trusted?.access?.wakeLayout }

    func remember(_ layout: DisplayLayout, now: TimeInterval) {
        guard automatic, layout != savedLayout, links.supportsAccess, now >= nextSave, layout.valid,
              permitted() else { return }
        nextSave = now + (links.updateAccess { $0.wakeLayout = layout } ? 0.5 : 30)
    }

    @discardableResult
    func setSharing(_ value: Bool) -> Bool {
        guard permitted(), !value || (links.supportsAccess && settingsAllowed()) else { return false }
        if !value {
            suspended = true
            defaults?.set(true, forKey: blockedKey)
            announce()
        }
        guard links.updateAccess({ $0.shareWake = value }) else { return false }
        suspended = false
        defaults?.removeObject(forKey: blockedKey)
        announce()
        return true
    }
    @discardableResult
    func setAutomatic(_ value: Bool) -> Bool {
        guard permitted(), !value || (settingsAllowed() && links.mode != .direct && remote?.current == true) else { return false }
        return links.updateAccess {
            $0.edgeWake = value
            if !value { $0.wakeLayout = nil }
        }
    }
    @discardableResult
    func setResumeWake(_ value: ResumeWakeMode) -> Bool {
        guard permitted(), value == .off || canEnableResumeWake else { return false }
        return links.updateAccess { $0.resumeWake = value }
    }
    func displaySleep(_ sleeping: Bool) {
        localDisplaySleeping = sleeping
        if links.supportsAccess { links.publish(.access(.displaySleeping(sharing && sleeping))) }
    }
    func receiveDisplayRequest(now: TimeInterval) {
        guard links.supportsAccess, sharing, localDisplaySleeping, now - lastDisplayWake >= 10 else { return }
        lastDisplayWake = now
        let success = wakeDisplay?() ?? (IOPMAssertionDeclareUserActivity("DeskBlend 远程唤醒" as CFString,
                                        kIOPMUserActiveRemote, &assertion) == kIOReturnSuccess)
        if !success { links.publish(.access(.displayFailed)) }
    }
    func peerDisplay(_ sleeping: Bool, now: TimeInterval) {
        guard links.supportsAccess, permitted() else { return }
        // A later sleep must not show a failure from the previous attempt.
        if peerDisplaySleeping, !sleeping, status == .displayFailed || status == .timedOut {
            status = .idle
        }
        peerDisplaySleeping = sleeping
        if sleeping, let until = followUpUntil, until > now {
            followUpUntil = nil
            guard !resumeRequest || allowsResumeWake else { return }
            links.publish(.access(.requestDisplay))
            status = .waiting
            deadline = until
        } else if !sleeping && status == .waiting {
            status = .connected
            deadline = nil
        }
    }
    func displayFailed() {
        if status == .waiting { status = .displayFailed; deadline = nil }
    }
    func announce() {
        guard links.supportsAccess else { return }
        displaySleep(localDisplaySleeping)
        guard permitted() else { return }
        // An authorized direct session can exchange LAN cards for linked wake.
        let cards = sharing ? Array(interfaces().prefix(4).map(\.card)) : []
        advertised = cards.count
        links.publish(.access(.wake(cards)))
    }
    func receive(_ cards: [WakeCard]) {
        guard permitted(), links.supportsAccess else { return }
        guard !cards.isEmpty, cards.count <= 4, cards.allSatisfy(\.valid) else {
            if links.trusted?.access?.remoteWake != nil || automatic || resumeWake != .off {
                rejected = true
                links.updateAccess { $0.remoteWake = nil; $0.edgeWake = false; $0.resumeWake = .off; $0.wakeLayout = nil }
            }
            return
        }
        if let remote, remote.cards == cards, remote.current, Date().timeIntervalSince(remote.received) < 86400 { return }
        rejected = !links.updateAccess { $0.remoteWake = WakeLease(cards: cards, received: Date()) }
    }
    func connected() {
        lastDirectPeer = links.online?.route.kind.isDirect == true ? links.online : nil
        peerDisplaySleeping = false
        if status == .waiting { status = .connected; followUpUntil = deadline }
        else { status = .idle }
        deadline = nil
    }
    func reset(keepRoute: Bool = false) {
        if !keepRoute { lastDirectPeer = nil }
        status = .idle
        deadline = nil
        advertised = 0
        peerDisplaySleeping = false
        followUpUntil = nil
        resumeRequest = false
    }
    func forget() {
        reset()
        nextRequest = 0
        nextSave = 0
        rejected = false
        suspended = false
        defaults?.removeObject(forKey: blockedKey)
    }
    func request(now: TimeInterval, onResume: Bool = false) {
        guard permitted(), now >= nextRequest, canRequest(allowBroadcast: onResume || links.mode != .direct),
              !onResume || allowsResumeWake else { return }
        resumeRequest = onResume
        followUpUntil = nil
        if links.supportsAccess && peerDisplaySleeping {
            nextRequest = now + 10
            status = .waiting
            deadline = now + 30
            links.publish(.access(.requestDisplay))
            return
        }
        guard let remote else { return }
        // A linked wake explicitly allows a LAN packet even for a direct-only session.
        let routes = WakeNetwork.routes(cards: remote.cards, interfaces: interfaces(), mode: onResume ? .lan : links.mode)
        nextRequest = now + 10
        guard !routes.isEmpty else { status = .noRoute; return }
        let sent = routes.map(send)
        guard sent.contains(true) else { status = .failed; return }
        status = .waiting
        deadline = now + 30
    }
    func tick(now: TimeInterval) {
        if let deadline, now >= deadline { status = .timedOut; self.deadline = nil }
    }
}
