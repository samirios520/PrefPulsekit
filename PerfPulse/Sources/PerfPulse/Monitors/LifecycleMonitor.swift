import UIKit

/// Tracks foreground/background transitions, memory warnings, thermal and Low Power Mode changes,
/// and reports what happened to memory, battery and network while the app was in the background.
final class LifecycleMonitor {
    static let shared = LifecycleMonitor()
    private init() {}

    private let lock = NSLock()
    private var _background = false
    var isBackground: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _background }
        set { lock.lock(); _background = newValue; lock.unlock() }
    }

    private var tokens: [NSObjectProtocol] = []
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var extendBackground = true
    private var enteredAt: Date?
    private var enteredMemory = 0.0
    private var enteredBattery: Float = -1
    private var enteredRecordCount = 0

    func start(extendBackground: Bool) {
        guard tokens.isEmpty else { return }
        self.extendBackground = extendBackground
        isBackground = UIApplication.shared.applicationState == .background

        let nc = NotificationCenter.default
        func on(_ name: Notification.Name, _ handler: @escaping (Notification) -> Void) {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main, using: handler))
        }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] _ in self?.didEnterBackground() }
        on(UIApplication.willEnterForegroundNotification) { [weak self] _ in self?.willEnterForeground() }
        on(UIApplication.didBecomeActiveNotification) { _ in
            PerfStore.shared.addEvent(PerfEvent(title: "App became active", detail: Self.snapshot()))
        }
        on(UIApplication.willResignActiveNotification) { _ in
            PerfStore.shared.addEvent(PerfEvent(title: "App will resign active", detail: Self.snapshot()))
        }
        on(UIApplication.didReceiveMemoryWarningNotification) { _ in
            PerfStore.shared.addEvent(PerfEvent(title: "🚨 Memory warning received",
                                                detail: Self.snapshot(), severity: .critical))
        }
        on(UIApplication.willTerminateNotification) { _ in
            PerfStore.shared.addEvent(PerfEvent(title: "App will terminate", detail: Self.snapshot()))
        }
        on(ProcessInfo.thermalStateDidChangeNotification) { _ in
            let raw = ProcessInfo.processInfo.thermalState.rawValue
            PerfStore.shared.addEvent(PerfEvent(title: "Thermal state → \(thermalName(raw))",
                                                detail: Self.snapshot(),
                                                severity: raw >= ProcessInfo.ThermalState.serious.rawValue ? .critical : .info))
        }
        on(Notification.Name.NSProcessInfoPowerStateDidChange) { _ in
            let on = ProcessInfo.processInfo.isLowPowerModeEnabled
            PerfStore.shared.addEvent(PerfEvent(title: "Low Power Mode \(on ? "ON" : "OFF")"))
        }
        on(UIDevice.batteryStateDidChangeNotification) { _ in
            PerfStore.shared.addEvent(PerfEvent(title: "Battery state → \(Self.batteryStateName(UIDevice.current.batteryState))",
                                                detail: Self.snapshot()))
        }
    }

    func stop() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        endBackgroundTask()
    }

    // MARK: Transitions

    private func didEnterBackground() {
        isBackground = true
        enteredAt = Date()
        enteredMemory = SystemProbe.footprintMB()
        enteredBattery = UIDevice.current.batteryLevel
        enteredRecordCount = PerfStore.shared.records.count

        if extendBackground, bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "PerfPulse.sampling") { [weak self] in
                PerfStore.shared.addEvent(PerfEvent(title: "Background time expired",
                                                    detail: "iOS ended the extra background time. " + Self.snapshot(),
                                                    severity: .warning))
                self?.endBackgroundTask()
            }
        }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let remainingText = remaining > 10_000 ? "unlimited" : String(format: "%.0f s", remaining)
        PerfStore.shared.addEvent(PerfEvent(title: "➡️ Entered background",
                                            detail: "\(Self.snapshot()) · bg time left: \(remainingText)"))
    }

    private func willEnterForeground() {
        isBackground = false
        endBackgroundTask()
        guard let entered = enteredAt else { return }
        let secs = Date().timeIntervalSince(entered)
        let memDelta = SystemProbe.footprintMB() - enteredMemory
        var batteryText = "battery n/a"
        let now = UIDevice.current.batteryLevel
        if now >= 0, enteredBattery >= 0 {
            batteryText = String(format: "battery %+.0f%%", Double(now - enteredBattery) * 100)
        }
        let bgRequests = max(PerfStore.shared.records.count - enteredRecordCount, 0)
        PerfStore.shared.addEvent(PerfEvent(
            title: "⬅️ Back in foreground",
            detail: String(format: "away %.0f s · memory %+.1f MB · %@ · %d network calls while away",
                           secs, memDelta, batteryText, bgRequests),
            severity: memDelta > 50 ? .warning : .info))
        enteredAt = nil
    }

    private func endBackgroundTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    // MARK: Helpers

    static func snapshot() -> String {
        let level = UIDevice.current.batteryLevel
        let battery = level >= 0 ? String(format: "%.0f%%", level * 100) : "n/a"
        return String(format: "mem %.0f MB · cpu %.0f%% · battery %@", SystemProbe.footprintMB(), SystemProbe.cpuPercent(), battery)
    }

    static func batteryStateName(_ s: UIDevice.BatteryState) -> String {
        switch s {
        case .unknown: return "unknown"
        case .unplugged: return "unplugged"
        case .charging: return "charging"
        case .full: return "full"
        @unknown default: return "unknown"
        }
    }
}
