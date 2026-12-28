import Foundation
import Testing
@testable import DeskBlend

@Suite @MainActor struct LocalUpdateTests {
    private func build(_ number: Int, version: String = "1.3.1", minimum: String = "27.0",
                       signer: String? = "local") -> UpdateBuild {
        UpdateBuild(version: version, build: number, minimum: minimum, signer: signer, code: "code-\(number)")
    }

    @Test func onlyAllowsCompatibleNewerCopiesFromTheSameSigner() throws {
        let old = build(25, version: "1.3.0")
        try UpdatePlan(old: old, new: build(26)).validate()
        try UpdatePlan(old: old, new: build(26, version: "1.3.0")).validate()
        for invalid in [build(25), build(24), build(26, version: "1.2.9"), build(26, signer: nil),
                        build(26, signer: "other"), build(26, minimum: "999.0"), build(26, minimum: "bad")] {
            #expect(throws: (any Error).self) { try UpdatePlan(old: old, new: invalid).validate() }
        }
        #expect(throws: (any Error).self) {
            try UpdatePlan(old: build(25, signer: nil), new: build(26, signer: nil)).validate()
        }
    }

    @Test func openingASecondCopyOnlyOffersAnUpdateWhenInstalled() throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let target = s.url("DeskBlend.app")
        let source = s.url("下载/DeskBlend.app")
        let update = LocalUpdate(source: source, target: target)
        #expect(!update.shouldOffer)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        #expect(update.shouldOffer)
        #expect(!LocalUpdate(source: target, target: target).shouldOffer)
        try FileManager.default.createSymbolicLink(at: s.url("Alias.app"), withDestinationURL: target)
        #expect(!LocalUpdate(source: s.url("Alias.app"), target: target).shouldOffer)
    }

    private func fixture(_ s: ScratchSpace) throws -> LocalUpdate {
        let source = s.url("下载/DeskBlend.app")
        let target = s.url("Applications/DeskBlend.app")
        for (url, revision) in [(target, "25"), (source, "26")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(revision.utf8).write(to: url.appendingPathComponent("build"))
        }
        return LocalUpdate(source: source, target: target) { app in
            let data = try Data(contentsOf: app.appendingPathComponent("build"))
            guard let revision = Int(String(decoding: data, as: UTF8.self)) else { throw UpdateIssue.invalid }
            return build(revision)
        }
    }

    @Test func stagesBeforeQuitAndKeepsOriginalUntilLaunchSucceeds() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let plan = try update.plan()
        var launches = [Int]()
        var stopped = false
        try await update.install(plan, quit: {
            #expect((try? update.read(update.target)) == plan.old)
            #expect((try? update.read(update.staged)) == plan.new)
            stopped = true
        }, idle: { stopped }, open: { build in
            #expect((try? update.read(update.staged)) == plan.old)
            #expect((try? update.read(update.target)) == build)
            launches.append(build.build)
        })
        #expect(launches == [26])
        #expect((try? update.read(update.target)) == plan.new)
        #expect((try? update.read(update.source)) == plan.new)
        #expect(!FileManager.default.fileExists(atPath: update.directory.path))
    }

    @Test(arguments: [false, true])
    func failedLaunchRestoresAndReopensThePreviousVersion(unexpectedProcess: Bool) async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let plan = try update.plan()
        var attempts = [Int]()
        do {
            try await update.install(plan, quit: {}, idle: { !unexpectedProcess || attempts.isEmpty }, open: { build in
                attempts.append(build.build)
                #expect((try? update.read(update.target)) == build)
                if build == plan.new { throw CocoaError(.executableNotLoadable) }
            })
            Issue.record("Launch failure was ignored")
        } catch {
            #expect(error as? UpdateIssue == (unexpectedProcess ? .recovery : .restored))
        }
        if unexpectedProcess {
            #expect(attempts == [26])
            #expect((try? update.read(update.staged)) == plan.old)
            #expect((try? update.read(update.target)) == plan.new)
        } else {
            #expect(attempts == [26, 25])
            #expect((try? update.read(update.target)) == plan.old)
            #expect(!FileManager.default.fileExists(atPath: update.directory.path))
        }
    }

    @Test func rechecksBothBundlesAndRecoversIfStagingChangesAfterQuit() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let plan = try update.plan()
        var attempts = [Int]()
        do {
            try await update.install(plan, quit: {
                try Data("27".utf8).write(to: update.staged.appendingPathComponent("build"))
            }, idle: { true }, open: { attempts.append($0.build) })
            Issue.record("Unconfirmed build installed")
        } catch { #expect(error as? UpdateIssue == .restored) }
        #expect(attempts == [25])
        #expect((try? update.read(update.target)) == plan.old)
    }

    @Test func changedSourceAndConcurrentUpdatesCannotStopTheRunningApp() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let plan = try update.plan()
        let fm = FileManager.default
        try fm.createDirectory(at: update.directory, withIntermediateDirectories: false)
        func refuse(_ reason: UpdateIssue) async {
            do {
                try await update.install(plan, quit: { Issue.record("Stopped an active app") },
                                         idle: { false }, open: { _ in Issue.record("Launched an unverified package") })
                Issue.record("Unexpected update")
            } catch { #expect(error as? UpdateIssue == reason) }
        }
        try Data("reserved".utf8).write(to: update.staged)
        await refuse(.busy)
        #expect(try Data(contentsOf: update.staged) == Data("reserved".utf8))
        try fm.removeItem(at: update.directory)
        try Data("27".utf8).write(to: update.source.appendingPathComponent("build"))
        await refuse(.changed)
        #expect((try? update.read(update.target)) == plan.old)
    }

    @Test func unwritableOrLinkedTargetIsRejectedBeforeQuit() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let plan = try update.plan()
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: update.target.path)
        do {
            try await update.install(plan, quit: { Issue.record("Quit before checking permissions") },
                                     idle: { true }, open: { _ in Issue.record("Opened a read-only target") })
            Issue.record("Accepted a read-only target")
        } catch { #expect(error as? UpdateIssue == .staging) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: update.target.path)
        try fm.moveItem(at: update.target, to: s.url("moved"))
        try fm.createSymbolicLink(at: update.target, withDestinationURL: s.url("moved"))
        #expect(throws: UpdateIssue.invalid) { try update.plan() }
    }

    @Test func replacedWorkDirectoryIsNeverRemovedOnExit() async throws {
        let s = try ScratchSpace()
        defer { s.remove() }
        let update = try fixture(s)
        let fm = FileManager.default
        let marker = update.directory.appendingPathComponent("unrelated")
        do {
            try await update.install(update.plan(), quit: {
                try fm.moveItem(at: update.directory, to: s.url("moved"))
                try fm.createDirectory(at: update.directory, withIntermediateDirectories: false)
                try Data().write(to: marker)
                throw UpdateIssue.running
            }, idle: { false }, open: { _ in Issue.record("Opened after a refused quit") })
            Issue.record("Quit timeout was ignored")
        } catch { #expect(error as? UpdateIssue == .running) }
        #expect(fm.fileExists(atPath: marker.path))
        #expect((try? update.read(update.target)) == build(25))
    }

    @Test func quitGateOnlyDelaysUpdateRequestsAndLeavesTheConnectionAlone() async throws {
        let s = try ScratchSpace()
        let left = Desktop(), right = Desktop()
        let pair = try PairFixture()
        defer { s.remove(); pair.stop(); left.cleanUp(); right.cleanUp() }
        let a = try left.app(pair.a), b = try right.app(pair.b)
        defer { a.terminate(); b.terminate() }
        let request = UpdateRequest(directory: s.root, pid: getpid())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.root.path)
        try await pair.connect()
        try await pair.offer()
        try #require(pair.a.confirmation != nil)
        #expect(!request.shouldDelay(a))
        try Data().write(to: request.request)
        #expect(request.shouldDelay(a))
        #expect(FileManager.default.fileExists(atPath: request.blocked.path))
        try FileManager.default.removeItem(at: request.blocked)
        #expect(pair.a.confirmation != nil)
        pair.a.approve()
        pair.b.approve()
        try await eventually { pair.a.online != nil && pair.b.online != nil }
        let both = ShareOptions(clipboard: true, files: true)
        a.setExchange(both)
        b.setExchange(both)
        try await eventually { a.exchange.link.ready && b.exchange.link.ready }
        left.board.clearContents()
        left.board.setString("in flight", forType: .string)
        a.exchange.tick()
        try #require(a.exchange.clipboard.transferring)
        try Data().write(to: request.request)
        #expect(request.shouldDelay(a))
        #expect(FileManager.default.fileExists(atPath: request.waiting.path))
        try await eventually { right.board.string(forType: .string) == "in flight" && a.reopenBlocker == nil }
        try FileManager.default.removeItem(at: request.waiting)
        let file = s.url("payload")
        try Data([1, 2, 3]).write(to: file)
        let selection = try #require(SelectedFiles([file]))
        let offer = try #require(b.exchange.files.publish(selection))
        b.exchange.link.receive = { _ in }
        let job = Task { try await a.exchange.files.fetch(offer, index: 0, destination: s.url("received")) }
        try await eventually { a.exchange.transferringFiles }
        try Data().write(to: request.request)
        #expect(request.shouldDelay(a))
        #expect(FileManager.default.fileExists(atPath: request.waiting.path))
        #expect(a.exchange.transferringFiles)
        a.exchange.files.cancel(offer.id)
        _ = await job.result
        try await eventually { a.reopenBlocker == nil }
        try Data().write(to: request.request)
        #expect(!request.shouldDelay(a))
        #expect(a.exchange.link.effective == both && pair.a.online != nil)
        a.reportedLock(true)
        #expect(request.shouldDelay(a))
        #expect(FileManager.default.fileExists(atPath: request.blocked.path))
    }
}
