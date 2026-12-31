import Foundation
import Synchronization
import Testing
@testable import DeskBlend

@Suite @MainActor struct CPUSchedulingTests {
    @Test func periodicChecksCoalesceAndRequireLiveConfirmationToGrant() async throws {
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Permissions", localTest: true))
        defer { app.terminate() }
        let calls = Mutex(0)
        let allowed = desktop.grants
        desktop.grants.post = false
        let denied = desktop.grants
        app.periodicPreflight = { _ in
            calls.withLock { $0 += 1 }
            return denied
        }
        let first = try #require(app.pollPermissions())
        app.pollPermissions()
        await first.value
        #expect(calls.withLock { $0 } == 1 && !app.permissions.post)
        app.periodicPreflight = { _ in allowed }
        await app.pollPermissions()?.value
        #expect(!app.permissions.post)
        desktop.grants.post = true
        desktop.grants.secure = true
        await app.pollPermissions()?.value
        #expect(app.permissions.post && app.permissions.secure)
    }

    @Test func latePreflightCannotOverwriteAnExplicitRefreshAndSecureInputIsLive() async throws {
        let desktop = Desktop()
        defer { desktop.cleanUp() }
        let app = try desktop.app(Connections(name: "Permissions", localTest: true))
        defer { app.terminate() }
        let gate = AsyncStream<Permissions>.makeStream()
        defer { gate.continuation.finish() }
        let started = Mutex(false)
        app.periodicPreflight = { _ in
            started.withLock { $0 = true }
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            return Permissions(listen: false, post: false, targets: false, secure: false)
        }
        let stale = try #require(app.pollPermissions())
        try await eventually { started.withLock { $0 } }
        desktop.grants.listen = false
        app.refreshPermissions()
        gate.continuation.yield(desktop.grants)
        await stale.value
        #expect(app.permissions == desktop.grants)
        let previous = desktop.grants
        app.periodicPreflight = { _ in previous }
        let check = try #require(app.pollPermissions())
        desktop.grants.secure = true
        await check.value
        #expect(app.permissions == desktop.grants)
    }

    @Test func accessChecksReuseTheDesktopTickConsoleSnapshot() {
        let links = Connections(name: "CPU scheduling", localTest: true)
        defer { links.stop() }
        let access = AccessCenter(links: links)
        var reads = 0
        access.console = {
            reads += 1
            return .desktop
        }

        #expect(access.wake.permitted())
        #expect(reads == 1)

        access.beginTick(console: .locked)
        #expect(!access.wake.permitted())
        #expect(reads == 1)
        access.endTick()

        #expect(access.wake.permitted())
        #expect(reads == 2)
    }

}
