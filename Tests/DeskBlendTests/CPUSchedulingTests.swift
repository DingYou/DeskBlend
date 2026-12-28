import Testing
@testable import DeskBlend

@Suite @MainActor struct CPUSchedulingTests {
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
