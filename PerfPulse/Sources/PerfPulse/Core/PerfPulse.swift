import UIKit

// MARK: - Configuration

public struct PerfPulseConfiguration {
    /// Master switch. Wrap `start()` in `#if DEBUG` (or a QA flag) so it never ships to the App Store.
    public var isEnabled = true
    public var showFloatingButton = true
    public var sampleInterval: TimeInterval = 1.0

    /// Capture URLSession traffic (response time, TTFB, size, errors).
    public var captureNetwork = true
    /// Hosts to ignore (e.g. analytics). Exact match on `url.host`.
    public var ignoredHosts: Set<String> = []
    public var maxNetworkRecords = 500

    /// Keep the app alive ~30 s after backgrounding so you can watch background memory/CPU/battery.
    public var extendBackgroundForSampling = true

    // Thresholds that turn the button orange/red and log an event.
    public var memoryWarningMB: Double = 500
    public var cpuWarningPercent: Double = 80
    public var fpsWarning: Int = 45
    public var slowRequestSeconds: TimeInterval = 2.0

    public init() {}
}

// MARK: - Public models

public struct SystemSample {
    public let date: Date
    public let memoryMB: Double
    public let cpuPercent: Double
    public let fps: Int
    public let hitches: Int
    public let batteryLevel: Float      // 0...1, -1 when unknown (Simulator)
    public let charging: Bool
    public let thermalState: Int        // ProcessInfo.ThermalState.rawValue
    public let lowPowerMode: Bool
}

public struct NetworkRecord {
    public let id = UUID()
    public let startedAt: Date
    public let method: String
    public let url: String
    public let host: String
    public let statusCode: Int?
    public let duration: TimeInterval
    public let ttfb: TimeInterval?
    public let bytesIn: Int64
    public let bytesOut: Int64
    public let error: String?
    public let inBackground: Bool
    public var isFailure: Bool { error != nil || (statusCode ?? 200) >= 400 }
}

public struct PerfEvent {
    public enum Severity { case info, warning, critical }
    public let id = UUID()
    public let date = Date()
    public let title: String
    public let detail: String
    public let severity: Severity
    public init(title: String, detail: String = "", severity: Severity = .info) {
        self.title = title; self.detail = detail; self.severity = severity
    }
}

public struct ScenarioResult {
    public let name: String
    public let concurrency: Int
    public let iterations: Int
    public let successes: Int
    public let failures: Int
    public let avgMs: Double
    public let p50Ms: Double
    public let p95Ms: Double
    public let p99Ms: Double
    public let maxMs: Double
    public let throughput: Double       // operations / second
    public let durationSec: Double
    public let memoryDeltaMB: Double    // footprint after run - before run
    public let peakMemoryMB: Double
    public let avgCPU: Double
}

public struct PerfScenario {
    public let name: String
    public let detail: String
    public let work: @Sendable () async throws -> Void
    public init(name: String, detail: String = "", work: @escaping @Sendable () async throws -> Void) {
        self.name = name; self.detail = detail; self.work = work
    }
}

// MARK: - Facade

public final class PerfPulse {
    public static let shared = PerfPulse()
    private init() {}

    public private(set) var configuration = PerfPulseConfiguration()
    public private(set) var isRunning = false
    private let sampler = SystemSampler()

    /// Call once, as early as possible (e.g. `application(_:didFinishLaunchingWithOptions:)`).
    /// Sessions created *after* this call are captured by the network monitor.
    public func start(_ configuration: PerfPulseConfiguration = PerfPulseConfiguration()) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.start(configuration) }
            return
        }
        guard configuration.isEnabled, !isRunning else { return }
        self.configuration = configuration
        isRunning = true

        PerfStore.shared.maxRecords = configuration.maxNetworkRecords
        PerfFlags.ignoredHosts = configuration.ignoredHosts
        sampler.start(interval: configuration.sampleInterval)
        LifecycleMonitor.shared.start(extendBackground: configuration.extendBackgroundForSampling)
        if configuration.captureNetwork { NetworkMonitor.install() }
        if configuration.showFloatingButton { OverlayManager.shared.install() }
        PerfStore.shared.addEvent(PerfEvent(title: "PerfPulse started"))
    }

    public func stop() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.stop() }; return }
        guard isRunning else { return }
        isRunning = false
        sampler.stop()
        LifecycleMonitor.shared.stop()
        NetworkMonitor.uninstall()
        OverlayManager.shared.uninstall()
    }

    // MARK: UI control
    public func showButton() { OverlayManager.shared.install() }
    public func hideButton() { OverlayManager.shared.uninstall() }
    public func showPanel() { OverlayManager.shared.showPanel() }

    // MARK: Custom instrumentation

    /// Drop a labelled marker into the Events tab ("Checkout started").
    public func mark(_ name: String, detail: String = "") {
        PerfStore.shared.addEvent(PerfEvent(title: "📍 \(name)", detail: detail))
    }

    /// Time any block and record wall time + memory delta.
    @discardableResult
    public func measure<T>(_ name: String, _ block: () throws -> T) rethrows -> T {
        let t0 = CFAbsoluteTimeGetCurrent()
        let m0 = SystemProbe.footprintMB()
        defer { logMeasure(name, t0, m0) }
        return try block()
    }

    @discardableResult
    public func measureAsync<T>(_ name: String, _ block: () async throws -> T) async rethrows -> T {
        let t0 = CFAbsoluteTimeGetCurrent()
        let m0 = SystemProbe.footprintMB()
        defer { logMeasure(name, t0, m0) }
        return try await block()
    }

    private func logMeasure(_ name: String, _ t0: CFAbsoluteTime, _ m0: Double) {
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let dm = SystemProbe.footprintMB() - m0
        PerfStore.shared.addEvent(PerfEvent(
            title: "⏱ \(name)",
            detail: String(format: "%.1f ms · memory %+.1f MB", ms, dm),
            severity: ms > 500 ? .warning : .info))
    }

    // MARK: Scalability scenarios

    /// Register any async operation. The Scale tab runs it at 1 → 5 → 10 → 25 concurrency
    /// and reports p50/p95/p99, throughput, errors, memory growth.
    public func registerScenario(_ scenario: PerfScenario) {
        ScenarioRunner.shared.register(scenario)
    }

    public func registerAPIScenario(name: String, request: URLRequest) {
        registerScenario(PerfScenario(name: name, detail: "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")") {
            try await ScenarioRunner.perform(request)
        })
    }

    // MARK: Pinned / custom-delegate sessions

    /// If your own URLSessionDelegate does certificate pinning, turn off `captureNetwork`
    /// and forward metrics from `urlSession(_:task:didFinishCollecting:)` instead.
    public func record(metrics: URLSessionTaskMetrics, task: URLSessionTask) {
        NetworkMonitor.record(task: task, metrics: metrics)
    }

    // MARK: Export

    public func report() -> String { ReportBuilder.build() }

    public func reset() { PerfStore.shared.clear() }
}
