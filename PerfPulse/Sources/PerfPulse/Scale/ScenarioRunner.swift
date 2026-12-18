import Foundation

private final class WorkQueue {
    private let lock = NSLock()
    private var next = 0
    private let total: Int
    init(total: Int) { self.total = total }
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard next < total else { return false }
        next += 1
        return true
    }
}

private final class Collector {
    private let lock = NSLock()
    private(set) var latencies: [Double] = []
    private(set) var failures = 0
    func success(_ ms: Double) { lock.lock(); latencies.append(ms); lock.unlock() }
    func failure() { lock.lock(); failures += 1; lock.unlock() }
}

private final class ResourceSampler {
    private let lock = NSLock()
    private var peak = 0.0
    private var cpu: [Double] = []
    private var task: Task<Void, Never>?

    func start() {
        task = Task.detached { [weak self] in
            while !Task.isCancelled {
                let m = SystemProbe.footprintMB()
                let c = SystemProbe.cpuPercent()
                self?.record(m, c)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
    private func record(_ m: Double, _ c: Double) {
        lock.lock(); peak = max(peak, m); cpu.append(c); lock.unlock()
    }
    func stop() -> (peak: Double, avgCPU: Double) {
        task?.cancel()
        lock.lock(); defer { lock.unlock() }
        return (peak, cpu.isEmpty ? 0 : cpu.reduce(0, +) / Double(cpu.count))
    }
}

final class ScenarioRunner {
    static let shared = ScenarioRunner()
    private let lock = NSLock()
    private var _scenarios: [PerfScenario] = []
    private var _running: String?

    var scenarios: [PerfScenario] { lock.lock(); defer { lock.unlock() }; return _scenarios }
    var runningStatus: String? {
        get { lock.lock(); defer { lock.unlock() }; return _running }
        set { lock.lock(); _running = newValue; lock.unlock(); PerfStore.shared.ping() }
    }

    func register(_ s: PerfScenario) {
        lock.lock(); _scenarios.removeAll { $0.name == s.name }; _scenarios.append(s); lock.unlock()
    }

    // MARK: Run

    /// Runs `iterations` operations with at most `concurrency` in flight.
    func run(_ s: PerfScenario, concurrency: Int, iterations: Int) async -> ScenarioResult {
        let queue = WorkQueue(total: iterations)
        let collector = Collector()
        let sampler = ResourceSampler()
        let memBefore = SystemProbe.footprintMB()
        sampler.start()
        let t0 = CFAbsoluteTimeGetCurrent()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<max(concurrency, 1) {
                group.addTask {
                    while queue.take() {
                        let start = CFAbsoluteTimeGetCurrent()
                        do {
                            try await s.work()
                            collector.success((CFAbsoluteTimeGetCurrent() - start) * 1000)
                        } catch {
                            collector.failure()
                        }
                    }
                }
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        let res = sampler.stop()
        let sorted = collector.latencies.sorted()
        let ok = sorted.count
        return ScenarioResult(
            name: s.name, concurrency: concurrency, iterations: iterations,
            successes: ok, failures: collector.failures,
            avgMs: ok == 0 ? 0 : sorted.reduce(0, +) / Double(ok),
            p50Ms: Stats.percentile(sorted, 0.5), p95Ms: Stats.percentile(sorted, 0.95),
            p99Ms: Stats.percentile(sorted, 0.99), maxMs: sorted.last ?? 0,
            throughput: elapsed > 0 ? Double(ok) / elapsed : 0, durationSec: elapsed,
            memoryDeltaMB: SystemProbe.footprintMB() - memBefore,
            peakMemoryMB: max(res.peak, memBefore), avgCPU: res.avgCPU)
    }

    /// Ramps concurrency (default 1 → 5 → 10 → 25) and stores results + verdict.
    func ramp(_ s: PerfScenario, levels: [Int] = [1, 5, 10, 25], iterationsPerLevel: Int = 50) async {
        var results: [ScenarioResult] = []
        for level in levels {
            runningStatus = "\(s.name): concurrency \(level)…"
            results.append(await run(s, concurrency: level, iterations: max(iterationsPerLevel, level * 2)))
        }
        runningStatus = nil
        PerfStore.shared.addResults(results, verdict: "\(s.name): \(Self.verdict(results))")
        PerfStore.shared.addEvent(PerfEvent(title: "Scale test finished: \(s.name)", detail: Self.verdict(results)))
    }

    // MARK: Verdict

    /// Heuristic from a client-side view: does latency stay flat and throughput grow as concurrency grows?
    static func verdict(_ results: [ScenarioResult]) -> String {
        guard let first = results.first, let last = results.last, results.count > 1 else { return "Need at least two levels." }
        let errRate = Double(last.failures) / Double(max(last.iterations, 1))
        let latencyRatio = last.p95Ms / max(first.p95Ms, 0.001)
        let concurrencyRatio = Double(last.concurrency) / Double(max(first.concurrency, 1))
        let efficiency = (last.throughput / max(first.throughput, 0.001)) / concurrencyRatio
        var text: String
        if errRate > 0.05 {
            text = String(format: "❌ Fails under load: %.0f%% errors at %d concurrent.", errRate * 100, last.concurrency)
        } else if latencyRatio < 2, efficiency > 0.6 {
            text = String(format: "✅ Scales well: p95 ×%.1f at ×%.0f load, efficiency %.0f%%.", latencyRatio, concurrencyRatio, efficiency * 100)
        } else if latencyRatio < 5 {
            text = String(format: "⚠️ Degrades under load: p95 ×%.1f at ×%.0f load, efficiency %.0f%%.", latencyRatio, concurrencyRatio, efficiency * 100)
        } else {
            text = String(format: "❌ Bottleneck: p95 ×%.1f at ×%.0f load, efficiency %.0f%%.", latencyRatio, concurrencyRatio, efficiency * 100)
        }
        if last.memoryDeltaMB > 50 { text += String(format: " Memory grew %.0f MB and was not released.", last.memoryDeltaMB) }
        return text
    }

    // MARK: Helpers

    /// iOS 13-compatible async wrapper around URLSession.
    static func perform(_ request: URLRequest) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            URLSession.shared.dataTask(with: request) { _, response, error in
                if let error = error { cont.resume(throwing: error); return }
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    cont.resume(throwing: URLError(.badServerResponse)); return
                }
                cont.resume()
            }.resume()
        }
    }
}

// MARK: - Stress tools used by the Scale tab

final class StressTools {
    static let shared = StressTools()
    private var blocks: [UnsafeMutableRawPointer] = []
    private let blockSize = 50 * 1024 * 1024
    private let lock = NSLock()

    var heldMB: Int { lock.lock(); defer { lock.unlock() }; return blocks.count * 50 }

    func allocate50MB() {
        let p = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 16)
        memset(p, 0x5A, blockSize) // touch pages so they count toward the footprint
        lock.lock(); blocks.append(p); lock.unlock()
        PerfStore.shared.addEvent(PerfEvent(title: "Allocated 50 MB (total \(heldMB) MB held)"))
    }

    func releaseAll() {
        lock.lock(); let all = blocks; blocks = []; lock.unlock()
        all.forEach { $0.deallocate() }
        PerfStore.shared.addEvent(PerfEvent(title: "Released held memory"))
    }

    func burnCPU(seconds: TimeInterval = 3) {
        PerfStore.shared.addEvent(PerfEvent(title: "CPU burn started (\(Int(seconds)) s)"))
        let deadline = Date().addingTimeInterval(seconds)
        for _ in 0..<max(ProcessInfo.processInfo.activeProcessorCount - 1, 1) {
            DispatchQueue.global(qos: .userInitiated).async {
                var x = 1.0001
                while Date() < deadline { for _ in 0..<50_000 { x = x * 1.0000001 + 0.0000001 } }
                if x < 0 { print(x) }
            }
        }
    }
}
