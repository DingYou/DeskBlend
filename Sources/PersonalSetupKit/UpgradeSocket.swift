import Darwin
import Foundation
import LoginKit

/// One local channel for a single administrator-approved operation. The path is
/// derived from a canonical UUID. Each step exchanges one byte in each direction.
/// Authentication uses kernel peer credentials and code, not the name.
final class UpgradeSocket: Sendable {
    private let fd: Int32
    private let directory: String?
    private static func directory(_ id: UUID) -> String { "/private/tmp/.DeskBlend-\(id.uuidString)" }

    private init(_ fd: Int32, directory: String? = nil) throws {
        guard fd >= 0 else { throw UpgradeFailure(.handoff) }
        self.fd = fd
        self.directory = directory
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else {
            throw UpgradeFailure(.handoff)
        }
    }

    deinit {
        close(fd)
        if let directory {
            unlink(directory + "/control")
            rmdir(directory)
        }
    }

    static func listen(id: UUID) throws -> UpgradeSocket {
        let path = directory(id)
        guard mkdir(path, 0o700) == 0 else { throw UpgradeFailure(.handoff) }
        let listener = try UpgradeSocket(socket(AF_UNIX, SOCK_STREAM, 0), directory: path)
        try listener.address(id, bind: true)
        guard fcntl(listener.fd, F_SETFL, O_NONBLOCK) == 0,
              Darwin.listen(listener.fd, 1) == 0 else { throw UpgradeFailure(.handoff) }
        return listener
    }

    static func connect(id: UUID) throws -> UpgradeSocket {
        let client = try UpgradeSocket(socket(AF_UNIX, SOCK_STREAM, 0))
        try client.address(id, bind: false)
        return client
    }

    private func address(_ id: UUID, bind: Bool) throws {
        var value = sockaddr_un()
        let size = MemoryLayout<sockaddr_un>.size
        value.sun_len = UInt8(size)
        value.sun_family = sa_family_t(AF_UNIX)
        let path = (Self.directory(id) + "/control").utf8CString
        guard path.count <= MemoryLayout.size(ofValue: value.sun_path) else { throw UpgradeFailure(.handoff) }
        withUnsafeMutableBytes(of: &value.sun_path) { target in path.withUnsafeBytes { target.copyBytes(from: $0) } }
        let status = withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind ? Darwin.bind(fd, $0, socklen_t(size)) : Darwin.connect(fd, $0, socklen_t(size))
            }
        }
        guard status == 0 else { throw UpgradeFailure(.handoff) }
    }

    func acceptClient() throws -> UpgradeSocket? {
        let socket = accept(fd, nil, nil)
        if socket < 0 && (errno == EAGAIN || errno == EINTR) { return nil }
        let client = try UpgradeSocket(socket)
        guard fcntl(client.fd, F_SETFL, 0) == 0 else { throw UpgradeFailure(.handoff) }
        return client
    }

    func peer() throws -> (uid: uid_t, pid: pid_t) {
        var uid = uid_t.max, gid = gid_t.max, pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 1 else {
            throw UpgradeFailure(.handoff)
        }
        return (uid, pid)
    }

    func verifyController(_ request: PersonalRequest) throws {
        let peer = try peer()
        guard peer.uid == request.uid, peer.pid == request.pid,
              LoginCaller.resolve(uid: peer.uid) == .manager(uid: peer.uid),
              request.matchesController(at: PersonalPaths.system.controller) else { throw UpgradeFailure(.handoff) }
    }

    func matchesInstaller(_ identity: PersonalIdentity) -> Bool {
        var token = audit_token_t()
        let size = socklen_t(MemoryLayout<audit_token_t>.size)
        var length = size
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0, length == size else { return false }
        let audit = withUnsafeBytes(of: token) { Data($0) }
        return PersonalRequest.installerMatches(audit: audit, identity: identity)
    }

    func verifyInstaller(_ identity: PersonalIdentity) throws {
        guard try peer().uid == 0, matchesInstaller(identity) else {
            throw UpgradeFailure(.handoff)
        }
    }

    func send(_ value: UInt8) throws {
        var byte = value
        guard Darwin.write(fd, &byte, 1) == 1 else { throw UpgradeFailure(.handoff) }
    }

    func sendReply(_ reply: UpgradeResponse) throws {
        try send(reply.rawValue)
        guard reply != .ready else { return }
        // The installer checks the socket peer again after each reply and
        // after stopping the old service. Let it close first. SO_RCVTIMEO
        // bounds this wait and no further commands are accepted.
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(fd, &byte, 1)
            if count == 0 { return }
            if count < 0 && errno == EINTR { continue }
            throw UpgradeFailure(.handoff)
        }
    }

    func readByte() throws -> UInt8 {
        var byte: UInt8 = 0
        guard Darwin.read(fd, &byte, 1) == 1 else { throw UpgradeFailure(.handoff) }
        return byte
    }

    func respondToSteps(upgrading: Bool, verify: () throws -> Void,
                        respond: @MainActor @Sendable (UpgradeStep) async -> UpgradeResponse) async throws {
        let steps: [UpgradeStep] = upgrading ? [.prepare, .retire, .readBack] : [.prepare, .retire]
        for step in steps {
            try verify()
            guard try readByte() == step.rawValue, !Task.isCancelled else { throw UpgradeFailure(.handoff) }
            let reply = await respond(step)
            if step == .retire && upgrading && reply == .cleared {
                // Do not wait for the helper to close while it still needs
                // the controller to check the new daemon.
                try send(reply.rawValue)
            } else {
                try sendReply(reply)
                if reply != .ready { return }
            }
        }
    }
}

extension UpgradeTransaction {
    package static func authorized(_ request: PersonalRequest, verify: @escaping () throws -> Void) throws -> Self {
        guard getuid() == 0, geteuid() == 0, let id = request.handoffID else { throw SetupError.unauthorized }
        let client = try UpgradeSocket.connect(id: id)
        return Self(exchange: { step in
            try client.verifyController(request)
            try client.send(step.rawValue)
            guard let answer = UpgradeResponse(rawValue: try client.readByte()) else { throw UpgradeFailure(.handoff) }
            try client.verifyController(request)
            return answer
        }, verify: {
            try client.verifyController(request)
            try verify()
        })
    }
}

package struct UpgradeListener: Sendable {
    private let listener: UpgradeSocket
    package init(id: UUID) throws { listener = try UpgradeSocket.listen(id: id) }

    @concurrent package func run(identity: PersonalIdentity, upgrading: Bool,
                                 respond: @MainActor @Sendable (UpgradeStep) async -> UpgradeResponse) async throws {
        while !Task.isCancelled {
            guard let client = try listener.acceptClient() else {
                try await Task.sleep(for: .milliseconds(40))
                continue
            }
            try await client.respondToSteps(upgrading: upgrading, verify: { try client.verifyInstaller(identity) },
                                            respond: respond)
            return
        }
    }
}
