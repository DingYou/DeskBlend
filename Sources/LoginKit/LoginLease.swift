import Foundation

/// A stale or interrupted XPC authorization never keeps a receiver usable.
package struct LoginLease: Sendable {
    private var deadline: TimeInterval = 0
    private var id: UUID?
    package init() {}
    package mutating func start(_ id: UUID, now: TimeInterval) {
        self.id = id
        deadline = now + 2.5
    }
    package mutating func refresh(_ id: UUID, response: LoginReply, now: TimeInterval) -> Bool {
        guard valid(now: now), self.id == id, response == .valid else {
            self.id = nil
            return false
        }
        start(id, now: now)
        return true
    }
    package func valid(now: TimeInterval) -> Bool { id != nil && now < deadline }
}
