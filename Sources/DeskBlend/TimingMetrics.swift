import Foundation
import Synchronization

/// Local clock only. No timestamps, input data or new fields go on the wire.
struct ProbeSend: Sendable {
    let start: TimeInterval
    let encoding: TimeInterval
    let submitted: TimeInterval
}

struct PacketReceipt: Sendable {
    let arrived: TimeInterval
    let decoded: TimeInterval
    var probe: ProbeSend?
}

/// Only the active channel owns a collector. Old completions cannot contribute
/// to a new route's window. Input can arrive much faster than the display clock.
final class TimingMetrics: Sendable {
    enum Stage: String, CaseIterable, Sendable {
        case queue = "发送排队"
        case encoding = "编码"
        case exchange = "提交至回包"
        case decoding = "解码"
        case dispatch = "等待主线程"
        case capture = "本机采集至提交"
        case merged = "合并移动首帧至提交"
        case post = "本机收包至投递"
    }
    struct Summary: Equatable, Sendable {
        let count: Int
        let median: Double
        let p95: Double
    }

    // Fixed one-second slots. Durations use 0.01 ms bins up to 10 ms,
    // 0.1 ms to 100 ms, then whole milliseconds (overflow at 4 seconds).
    private struct Bucket: Sendable {
        var second = -1
        var bins: [Stage: [Int: Int]] = [:]
    }
    private let buckets = Mutex(Array(repeating: Bucket(), count: 60))

    func record(_ stage: Stage, from: TimeInterval, to: TimeInterval) {
        guard to >= from, from >= 0, to.isFinite else { return }
        let ms = min(4000, (to - from) * 1000)
        let step = ms < 10 ? 1 : ms < 100 ? 10 : 100
        let bin = Int((ms * 100 / Double(step)).rounded()) * step
        let second = Int(to)
        let slot = second % 60
        buckets.withLock { storage in
            if storage[slot].second < second { storage[slot] = Bucket(second: second) }
            guard storage[slot].second == second else { return }
            storage[slot].bins[stage, default: [:]][bin, default: 0] += 1
        }
    }

    func probe(_ send: ProbeSend, receipt: PacketReceipt, handled: TimeInterval) {
        record(.queue, from: send.start, to: send.encoding)
        record(.encoding, from: send.encoding, to: send.submitted)
        record(.exchange, from: send.submitted, to: receipt.arrived)
        record(.decoding, from: receipt.arrived, to: receipt.decoded)
        record(.dispatch, from: receipt.decoded, to: handled)
    }

    func summary(now: TimeInterval) -> [Stage: Summary] {
        let recent = buckets.withLock { $0 }
        var totals: [Stage: [Int: Int]] = [:]
        for bucket in recent where bucket.second > Int(now) - 60 && bucket.second <= Int(now) {
            for (stage, bins) in bucket.bins {
                for (bin, hits) in bins { totals[stage, default: [:]][bin, default: 0] += hits }
            }
        }
        return totals.mapValues { bins in
            let count = bins.values.reduce(0, +)
            let ordered = bins.sorted { $0.key < $1.key }
            func value(_ rank: Int) -> Double {
                var remaining = rank
                for (bin, hits) in ordered {
                    remaining -= hits
                    if remaining <= 0 { return Double(bin) / 100 }
                }
                return 0
            }
            return Summary(count: count, median: (value((count + 1) / 2) + value(count / 2 + 1)) / 2,
                           p95: value((95 * count + 99) / 100))
        }
    }
}
