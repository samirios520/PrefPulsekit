import Foundation

enum Stats {
    /// `sorted` must be ascending. `p` in 0...1.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = Int((Double(sorted.count - 1) * p).rounded(.up))
        return sorted[min(max(idx, 0), sorted.count - 1)]
    }
}

/// Flags read from arbitrary threads (URLProtocol, lifecycle).
enum PerfFlags {
    private static let lock = NSLock()
    private static var _networkActive = false
    private static var _ignoredHosts = Set<String>()

    static var networkActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _networkActive }
        set { lock.lock(); _networkActive = newValue; lock.unlock() }
    }
    static var ignoredHosts: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return _ignoredHosts }
        set { lock.lock(); _ignoredHosts = newValue; lock.unlock() }
    }
}

struct NetworkSummary {
    var count = 0, failed = 0, backgroundCount = 0
    var avgMs = 0.0, p95Ms = 0.0, maxMs = 0.0, avgTTFBMs = 0.0
    var bytesIn: Int64 = 0

    init(_ records: [NetworkRecord]) {
        count = records.count
        guard count > 0 else { return }
        failed = records.filter { $0.isFailure }.count
        backgroundCount = records.filter { $0.inBackground }.count
        let d = records.map { $0.duration * 1000 }.sorted()
        avgMs = d.reduce(0, +) / Double(d.count)
        p95Ms = Stats.percentile(d, 0.95)
        maxMs = d.last ?? 0
        let t = records.compactMap { $0.ttfb }.map { $0 * 1000 }
        avgTTFBMs = t.isEmpty ? 0 : t.reduce(0, +) / Double(t.count)
        bytesIn = records.reduce(0) { $0 + $1.bytesIn }
    }
}

/// Thread-safe in-memory ring buffers. Posts `didChange` on the main queue.
final class PerfStore {
    static let shared = PerfStore()
    static let didChange = Notification.Name("PerfPulse.didChange")

    private let lock = NSLock()
    private var _samples: [SystemSample] = []
    private var _records: [NetworkRecord] = []
    private var _events: [PerfEvent] = []
    private var _results: [ScenarioResult] = []
    private var _verdicts: [String] = []
    private var _peakMemory = 0.0
    private var _alerts = 0
    var maxRecords = 500

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: PerfStore.didChange, object: nil) }
    }

    // MARK: Write
    func addSample(_ s: SystemSample) {
        locked {
            _samples.append(s)
            if _samples.count > 900 { _samples.removeFirst(_samples.count - 900) }
            _peakMemory = max(_peakMemory, s.memoryMB)
        }
        notify()
    }
    func addRecord(_ r: NetworkRecord) {
        locked {
            _records.append(r)
            if _records.count > maxRecords { _records.removeFirst(_records.count - maxRecords) }
        }
        notify()
    }
    func addEvent(_ e: PerfEvent) {
        locked {
            _events.append(e)
            if _events.count > 500 { _events.removeFirst(_events.count - 500) }
        }
        notify()
    }
    func addResults(_ r: [ScenarioResult], verdict: String) {
        locked { _results.append(contentsOf: r); _verdicts.append(verdict) }
        notify()
    }
    func ping() { notify() }
    func setAlerts(_ n: Int) { locked { _alerts = n }; notify() }
    func clear() {
        locked { _samples = []; _records = []; _events = []; _results = []; _verdicts = []; _peakMemory = 0 }
        notify()
    }

    // MARK: Read
    var samples: [SystemSample] { locked { _samples } }
    var records: [NetworkRecord] { locked { _records } }
    var events: [PerfEvent] { locked { _events } }
    var results: [ScenarioResult] { locked { _results } }
    var verdicts: [String] { locked { _verdicts } }
    var peakMemoryMB: Double { locked { _peakMemory } }
    var alertCount: Int { locked { _alerts } }
    var latest: SystemSample? { locked { _samples.last } }

    /// Battery drain in %/hour, or nil if not enough data / charging / Simulator.
    func batteryDrainPerHour() -> Double? {
        let s = samples.filter { $0.batteryLevel >= 0 }
        guard let first = s.first, let last = s.last, !last.charging else { return nil }
        let hours = last.date.timeIntervalSince(first.date) / 3600
        guard hours > 2.0 / 60.0, first.batteryLevel > last.batteryLevel else { return nil }
        return Double(first.batteryLevel - last.batteryLevel) * 100 / hours
    }
}
