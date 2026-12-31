import Foundation

struct Latency: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        let sent: TimeInterval
        let time: TimeInterval
        let ms: Double?
    }
    static let timeout: TimeInterval = 2
    private var inFlight: [UInt64: TimeInterval] = [:]
    private var lastSend: TimeInterval?
    private(set) var samples: [Sample] = []
    private(set) var lastReply: TimeInterval?

    var nextDeadline: TimeInterval? {
        guard let lastSend else { return nil }
        let timeout = inFlight.values.min().map { $0 + Self.timeout } ?? .infinity
        return min(lastSend + 1, timeout)
    }

    mutating func due(now: TimeInterval) -> UInt64? {
        advance(now: now)
        if let lastSend, now - lastSend < 1 { return nil }
        let token = UInt64.random(in: 1...UInt64.max)
        inFlight[token] = now
        lastSend = now
        return token
    }
    mutating func advance(now: TimeInterval) {
        for (token, start) in inFlight where now - start >= Self.timeout {
            record(.init(sent: start, time: start + Self.timeout, ms: nil))
            inFlight.removeValue(forKey: token)
        }
        samples.removeAll { now - $0.sent >= 60 }
    }
    private mutating func record(_ sample: Sample) {
        // Order the chart and the live value by send time. A slow response
        // still belongs in P95 but may arrive after a newer fast response.
        let index = samples.firstIndex { $0.sent > sample.sent } ?? samples.endIndex
        samples.insert(sample, at: index)
    }
    mutating func reply(_ token: UInt64, now: TimeInterval) -> Bool {
        advance(now: now)
        guard let start = inFlight.removeValue(forKey: token), now >= start else { return false }
        record(.init(sent: start, time: now, ms: (now - start) * 1000))
        lastReply = now
        return true
    }
    func current(now: TimeInterval) -> Double? {
        guard let latest = samples.last, now - latest.time < 3 else { return nil }
        return latest.ms
    }
    // Never publish a new value just because an invisible token was sent.
    var display: Self {
        var result = Self()
        result.samples = samples
        result.lastReply = lastReply
        return result
    }
    // The UI publishes at most once a second. A sample can age out between
    // publications without another reply or a reason to wake the UI.
    func window(at now: TimeInterval) -> Self {
        guard let oldest = samples.first, now - oldest.sent >= 60 else { return self }
        var result = self
        result.samples.removeAll { now - $0.sent >= 60 }
        return result
    }
    var timeouts: Int { samples.filter { $0.ms == nil }.count }
    var median: Double? {
        let values = samples.compactMap(\.ms).sorted()
        guard !values.isEmpty else { return nil }
        return (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
    }
    var p95: Double? {
        let values = samples.compactMap(\.ms).sorted()
        return values.isEmpty ? nil : values[Int(ceil(0.95 * Double(values.count))) - 1]
    }
    static func format(_ ms: Double?) -> String {
        guard let ms else { return "—" }
        return ms < 0.1 ? "<0.1" : String(format: ms < 100 ? "%.1f" : "%.0f", ms)
    }
}

extension Latency {
    mutating func resetWindow() {
        let heartbeat = lastReply
        self = Latency()
        lastReply = heartbeat
    }
}
