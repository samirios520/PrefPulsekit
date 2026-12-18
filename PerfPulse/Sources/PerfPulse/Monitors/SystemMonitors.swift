import UIKit
import Darwin
import os

// MARK: - Low level probes

enum SystemProbe {
    /// phys_footprint: the number Xcode's memory gauge and jetsam use.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Bytes the app may still allocate before the system kills it (iOS 13+). 0 if unavailable.
    static func availableMemoryMB() -> Double {
        Double(os_proc_available_memory()) / 1_048_576
    }

    /// Sum of CPU usage across all threads of this process (can exceed 100 on multi-core).
    static func cpuPercent() -> Double {
        var threadList: thread_act_array_t?
        var threadCount = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let threads = threadList else { return 0 }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(UInt(bitPattern: threads)),
                          vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride))
        }
        var total = 0.0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            if kr == KERN_SUCCESS, (info.flags & TH_FLAGS_IDLE) == 0 {
                total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
            }
        }
        return total
    }
}

// MARK: - FPS / hitch monitor (main thread)

private final class DisplayLinkProxy: NSObject {
    weak var target: FPSMonitor?
    @objc func step(_ link: CADisplayLink) { target?.step(link) }
}

final class FPSMonitor {
    private var link: CADisplayLink?
    private var windowStart: CFTimeInterval = 0
    private var previous: CFTimeInterval = 0
    private var frames = 0
    private(set) var fps = 60
    private(set) var hitches = 0

    func start() {
        guard link == nil else { return }
        let proxy = DisplayLinkProxy()
        proxy.target = self
        let l = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() { link?.invalidate(); link = nil }

    fileprivate func step(_ l: CADisplayLink) {
        if windowStart == 0 { windowStart = l.timestamp; previous = l.timestamp; return }
        let actual = l.timestamp - previous
        let expected = max(l.targetTimestamp - l.timestamp, 1.0 / 120.0)
        // A frame that took >1.5x its budget is a hitch; ignore long gaps from backgrounding.
        if actual > expected * 1.5 && actual < 1.0 { hitches += 1 }
        previous = l.timestamp
        frames += 1
        let dt = l.timestamp - windowStart
        if dt >= 1 {
            fps = Int((Double(frames) / dt).rounded())
            frames = 0
            windowStart = l.timestamp
        }
    }
}

// MARK: - Sampler

final class SystemSampler {
    private var timer: Timer?
    private let fps = FPSMonitor()
    private var activeAlerts = Set<String>()

    func start(interval: TimeInterval) {
        UIDevice.current.isBatteryMonitoringEnabled = true
        fps.start()
        let t = Timer(timeInterval: max(interval, 0.25), repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        fps.stop()
    }

    private func tick() {
        let device = UIDevice.current
        let state = device.batteryState
        let sample = SystemSample(
            date: Date(),
            memoryMB: SystemProbe.footprintMB(),
            cpuPercent: SystemProbe.cpuPercent(),
            fps: fps.fps,
            hitches: fps.hitches,
            batteryLevel: device.batteryLevel,
            charging: state == .charging || state == .full,
            thermalState: ProcessInfo.processInfo.thermalState.rawValue,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        PerfStore.shared.addSample(sample)
        evaluate(sample)
    }

    /// Log one event when a threshold is crossed (and one when it recovers); never one per sample.
    private func evaluate(_ s: SystemSample) {
        let c = PerfPulse.shared.configuration
        let isBackground = LifecycleMonitor.shared.isBackground
        let checks: [(String, Bool, String)] = [
            ("memory", s.memoryMB > c.memoryWarningMB, String(format: "Memory %.0f MB (limit %.0f)", s.memoryMB, c.memoryWarningMB)),
            ("cpu", s.cpuPercent > c.cpuWarningPercent, String(format: "CPU %.0f%% (limit %.0f%%)", s.cpuPercent, c.cpuWarningPercent)),
            // FPS is meaningless in background and for the first second.
            ("fps", !isBackground && s.fps < c.fpsWarning && s.fps > 0, "Low frame rate: \(s.fps) fps"),
            ("thermal", s.thermalState >= ProcessInfo.ThermalState.serious.rawValue, "Device thermal state is \(thermalName(s.thermalState))")
        ]
        for (key, bad, message) in checks {
            if bad, !activeAlerts.contains(key) {
                activeAlerts.insert(key)
                PerfStore.shared.addEvent(PerfEvent(title: "⚠️ \(message)",
                                                    detail: isBackground ? "App in background" : "App in foreground",
                                                    severity: key == "memory" || key == "thermal" ? .critical : .warning))
            } else if !bad, activeAlerts.contains(key) {
                activeAlerts.remove(key)
                PerfStore.shared.addEvent(PerfEvent(title: "✅ \(key.capitalized) back to normal"))
            }
        }
        if PerfStore.shared.alertCount != activeAlerts.count { PerfStore.shared.setAlerts(activeAlerts.count) }
    }
}

func thermalName(_ raw: Int) -> String {
    switch ProcessInfo.ThermalState(rawValue: raw) ?? .nominal {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}
