import AppKit
import Foundation
import Observation

@MainActor @Observable
final class TransferJob: Identifiable {
    let id: UUID
    let offer: FileOffer
    let index: Int
    let destination: URL?
    var sending: Bool { destination == nil }
    var label: FileLabel { offer.items[index] }
    var total: Int64?
    private(set) var received: Int64 = 0
    private(set) var speed: Double = 0
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var sink: FileSink?
    @ObservationIgnored var committing: Task<URL, Error>?
    @ObservationIgnored var completion: CheckedContinuation<URL, Error>?
    @ObservationIgnored var last: TimeInterval = 0
    @ObservationIgnored private var bytes: Int64 = 0
    @ObservationIgnored private var updated: TimeInterval = 0
    @ObservationIgnored private var started: TimeInterval = 0

    init(id: UUID, offer: FileOffer, index: Int, destination: URL?) {
        self.id = id
        self.offer = offer
        self.index = index
        self.destination = destination
    }
    func touch(_ count: Int = 0) {
        last = ProcessInfo.processInfo.systemUptime
        if started == 0 { started = last }
        bytes += Int64(count)
        guard count > 0, received == 0 || last - updated > 0.15 || bytes == total else { return }
        updated = last
        received = bytes
        speed = Double(bytes) / max(0.001, last - started)
    }
}

/// Quit waits for these owned temporary items. Do not sweep other sessions'
/// files, or leave an asynchronous directory deletion queued on the main run loop.
@MainActor
final class TransferCleanup {
    private var work: [UUID: Task<Void, Never>] = [:]
    var pending: Bool { !work.isEmpty }

    func schedule(_ action: @escaping @Sendable () async -> Void) {
        let id = UUID()
        let task = Task.detached(priority: .utility, operation: action)
        work[id] = task
        Task { [weak self] in
            await task.value
            self?.work[id] = nil
        }
    }
    func drain() async {
        while let (id, task) = work.first {
            await task.value
            work[id] = nil
        }
    }
}

@MainActor @Observable
final class FileTransfers {
    private struct Grant {
        let selection: SelectedFiles
        var unclaimed: Set<Int>
        var last: TimeInterval
    }
    // Clipboard items and Finder promises may arrive one at a time, in any
    // order. Keep a started selection alive across gaps between individual jobs.
    private struct Batch {
        var completed: Set<Int> = []
        var last: TimeInterval
    }
    private var batches: [UUID: Batch] = [:]
    var waitingOffer: UUID? { batches.keys.first }
    var transferring: Bool { !active.isEmpty || !batches.isEmpty }
    let cleanup = TransferCleanup()
    private let link: ShareLink
    private(set) var active: [TransferJob] = []
    private(set) var message: String?
    @ObservationIgnored private var grants: [UUID: Grant] = [:]
    @ObservationIgnored private var cancelled = [UUID]()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(link: ShareLink) { self.link = link }

    func publish(_ files: SelectedFiles) -> FileOffer? {
        guard link.effective.files, grants.count < 16 else { return nil }
        grants[files.offer.id] = Grant(selection: files, unclaimed: Set(files.urls.indices), last: now)
        return files.offer
    }
    func providers(for offer: FileOffer) -> [NSFilePromiseProvider] {
        guard link.effective.files, offer.valid else { return [] }
        let session = link.generation
        return offer.items.enumerated().map { index, label in
            FilePromise.make(label) { [weak self] url in
                guard let self, self.link.generation == session else { throw TransferError.disconnected }
                _ = try await self.fetch(offer, index: index, destination: url)
            }
        }
    }
    func fetch(_ offer: FileOffer, index: Int, destination: URL) async throws -> URL {
        try Task.checkCancellation()
        guard link.effective.files, offer.valid, offer.items.indices.contains(index), destination.isFileURL,
              !cancelled.contains(offer.id) else { throw TransferError.cancelled }
        guard active.count < 66 else { throw TransferError.busy }
        let job = TransferJob(id: UUID(), offer: offer, index: index, destination: destination)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.completion = continuation
                active.append(job)
                pump()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.active.contains(where: { $0.id == job.id }) == true { self?.cancel(offer.id) }
            }
        }
    }
    /// Many Finder promises can be redeemed at once. Keep just one in flight
    /// per direction, with independent cancellation for each selection.
    private func pump() {
        guard let job = active.first(where: { !$0.sending }), job.worker == nil else { return }
        message = nil
        job.touch()
        job.worker = Task { [weak self, weak job] in
            guard let self, let job, !Task.isCancelled else { return }
            do { try await self.link.send(.fetch(job.id, job.offer.id, job.index)) }
            catch { self.fail(job, .disconnected) }
        }
    }
    private func upload(_ id: UUID, grant: UUID, index: Int) async {
        guard link.effective.files, var source = grants[grant], source.unclaimed.remove(index) != nil,
              !active.contains(where: { $0.sending || $0.id == id }) else {
            if batches[grant] != nil { cancel(grant, reason: .invalid, notify: false) }
            try? await link.send(.cancel(grant, .invalid))
            return
        }
        source.last = now
        grants[grant] = source.unclaimed.isEmpty ? nil : source
        let job = TransferJob(id: id, offer: source.selection.offer, index: index, destination: nil)
        let url = source.selection.urls[index], stamp = source.selection.stamps[index]
        job.touch()
        active.append(job)
        message = nil
        job.worker = Task { [weak self, weak job] in
            guard let self, let job, !Task.isCancelled else { return }
            do {
                let plan = try await FileSource.scan(url, label: job.label, expected: stamp)
                job.total = plan.total
                try await self.transmit(.plan(id, plan.total, plan.count), job: job)
                let digest = try await plan.stream { entry in
                    try await self.transmit(.entry(id, entry), job: job)
                } bytes: { chunk in
                    try await self.transmit(.bytes(id, chunk), job: job, bytes: chunk.count)
                }
                try await self.transmit(.finish(id, digest), job: job)
            } catch { self.fail(job, error as? TransferError ?? .inaccessible) }
        }
    }
    private func transmit(_ packet: SharePacket, job: TransferJob, bytes: Int = 0) async throws {
        try Task.checkCancellation()
        guard active.contains(where: { $0 === job }) else { throw TransferError.cancelled }
        try await link.send(packet)
        job.touch(bytes)
    }
    private func download(_ id: UUID) -> TransferJob? {
        active.first { !$0.sending && $0.id == id && $0.worker != nil }
    }

    func receive(_ packet: SharePacket) async {
        guard link.effective.files else { return }
        switch packet {
        case .fetch(let id, let offer, let index):
            await upload(id, grant: offer, index: index)
        case .plan(let id, let total, let count):
            guard let job = download(id), let destination = job.destination else { return }
            guard job.sink == nil else { fail(job, .invalid); return }
            do {
                job.sink = try FileSink(destination: destination, label: job.label, total: total, entries: count)
                job.total = total
                job.touch()
            } catch { fail(job, error as? TransferError ?? .disk) }
        case .entry(let id, let entry):
            guard let job = download(id) else { return }
            guard let sink = job.sink else { fail(job, .invalid); return }
            do { try await sink.append(entry); job.touch() }
            catch { fail(job, error as? TransferError ?? .disk) }
        case .bytes(let id, let data):
            guard let job = download(id) else { return }
            guard let sink = job.sink else { fail(job, .invalid); return }
            do { try await sink.write(data); job.touch(data.count) }
            catch { fail(job, error as? TransferError ?? .disk) }
        case .finish(let id, let hash):
            guard let job = download(id) else { return }
            guard let sink = job.sink else { fail(job, .invalid); return }
            do {
                let commit = Task { try await sink.commit(hash) }
                job.committing = commit
                let result = try await commit.value
                guard download(id) === job else { return }
                try await link.send(.receipt(id))
                guard download(id) === job else { return }
                complete(job)
                job.completion?.resume(returning: result)
                job.completion = nil
                pump()
            } catch { fail(job, error as? TransferError ?? .disk) }
        case .receipt(let id):
            if let job = active.first(where: { $0.sending && $0.id == id }) { complete(job) }
        case .cancel(let offer, let reason):
            cancel(offer, reason: reason, notify: false)
        case .bind, .clipboard: break
        }
    }
    private func complete(_ job: TransferJob) {
        active.removeAll { $0 === job }
        job.worker = nil
        let offer = job.offer.id
        let time = now
        grants[offer]?.last = time
        if job.offer.items.count > 1 {
            var batch = batches[offer] ?? Batch(last: time)
            batch.completed.insert(job.index)
            if batch.completed.count < job.offer.items.count {
                batch.last = time
                batches[offer] = batch
                message = "已完成 \(batch.completed.count)/\(job.offer.items.count) 项，等待下一项"
                return
            }
            batches[offer] = nil
        }
        message = job.sending ? "文件已送达" : "文件已接收"
    }
    private func fail(_ job: TransferJob, _ reason: TransferError) {
        if active.contains(where: { $0 === job }) { cancel(job.offer.id, reason: reason) }
    }
    func cancel(_ offer: UUID, reason: TransferError = .cancelled, notify: Bool = true) {
        let work = active.filter { $0.offer.id == offer }
        let partial = batches.removeValue(forKey: offer) != nil
        grants[offer] = nil
        let first = !cancelled.contains(offer)
        if first { cancelled.append(offer) }
        if cancelled.count > 128 { cancelled.removeFirst() }
        if partial || !work.isEmpty { message = reason.localizedDescription }
        active.removeAll { $0.offer.id == offer }
        for job in work {
            job.worker?.cancel()
            job.committing?.cancel()
            if let sink = job.sink { cleanup.schedule { await sink.cancel() } }
            job.completion?.resume(throwing: reason)
            job.completion = nil
        }
        if notify, first, link.ready {
            let session = link.generation
            Task { [weak self] in
                guard let self, self.link.generation == session else { return }
                try? await self.link.send(.cancel(offer, reason))
            }
        }
        pump()
    }
    func reset() {
        grants = [:]
        for id in Set(active.map(\.offer.id)).union(batches.keys) {
            cancel(id, reason: .disconnected, notify: false)
        }
        cancelled = []
    }
    func tick(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        for job in active where job.worker != nil && time - job.last > 90 { fail(job, .interrupted) }
        for (id, batch) in batches where time - batch.last >= 120 && !active.contains(where: { $0.offer.id == id }) {
            cancel(id, reason: .interrupted)
        }
        grants = grants.filter { id, grant in time - grant.last < 120 || active.contains { $0.offer.id == id } }
    }
}
