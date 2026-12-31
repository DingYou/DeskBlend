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
    // Transient input for the current dispatch only. The receiver decides
    // whether the path is safe to collapse. Metrics never store these frames.
    var originalMoves: [InputCommand] = []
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
        case permissions = "权限检查（主线程）"
        case backgroundPermissions = "权限检查（后台）"
        case clipboard = "剪贴板检查"
        case displays = "显示器检查"
    }
    struct Summary: Equatable, Sendable {
        let count: Int
        let median: Double
        let p95: Double
        let p99: Double
        let maximum: Double
        let over50: Int
        let over100: Int
    }

    // Bound the number of bins even across a long session. Count stalls
    // before binning so 50.01 ms and 100.01 ms don't disappear on rounding.
    struct Distribution: Sendable {
        private var bins: [Int: Int] = [:]
        private var maximum = 0.0
        private var over50 = 0
        private var over100 = 0

        mutating func record(seconds: TimeInterval) {
            guard seconds.isFinite, seconds >= 0 else { return }
            let elapsed = (seconds * 1_000_000_000).rounded() / 1_000_000
            maximum = max(maximum, elapsed)
            if elapsed > 50 { over50 += 1 }
            if elapsed > 100 { over100 += 1 }
            let ms = min(4000, elapsed)
            let step = ms < 10 ? 1 : ms < 100 ? 10 : 100
            let bin = Int((ms * 100 / Double(step)).rounded()) * step
            bins[bin, default: 0] += 1
        }

        mutating func merge(_ other: Self) {
            maximum = max(maximum, other.maximum)
            over50 += other.over50
            over100 += other.over100
            for (bin, hits) in other.bins { bins[bin, default: 0] += hits }
        }

        var summary: Summary? {
            guard !bins.isEmpty else { return nil }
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
                           p95: value((95 * count + 99) / 100), p99: value((99 * count + 99) / 100),
                           maximum: maximum, over50: over50, over100: over100)
        }
    }

    private struct Bucket: Sendable {
        var second = -1
        var stages: [Stage: Distribution] = [:]
    }
    private let buckets = Mutex(Array(repeating: Bucket(), count: 60))

    func record(_ stage: Stage, from: TimeInterval, to: TimeInterval) {
        guard to >= from, from >= 0, to < Double(Int.max) else { return }
        let second = Int(to)
        let slot = second % 60
        buckets.withLock { storage in
            if storage[slot].second < second { storage[slot] = Bucket(second: second) }
            guard storage[slot].second == second else { return }
            storage[slot].stages[stage, default: Distribution()].record(seconds: to - from)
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
        var totals: [Stage: Distribution] = [:]
        for bucket in recent where bucket.second > Int(now) - 60 && bucket.second <= Int(now) {
            for (stage, distribution) in bucket.stages {
                totals[stage, default: Distribution()].merge(distribution)
            }
        }
        return totals.compactMapValues(\.summary)
    }
}
