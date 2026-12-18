import UIKit

enum ReportBuilder {
    static func build() -> String {
        let store = PerfStore.shared
        let samples = store.samples
        let records = store.records
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out = "# PerfPulse report\n\(df.string(from: Date()))\n"

        let info = Bundle.main.infoDictionary
        let device = UIDevice.current
        out += "\nApp: \(info?["CFBundleName"] ?? "?") \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        out += "\nDevice: \(device.model), iOS \(device.systemVersion), \(ProcessInfo.processInfo.activeProcessorCount) cores"
        out += String(format: ", %.1f GB RAM\n", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)

        if let first = samples.first, let last = samples.last {
            let mem = samples.map { $0.memoryMB }, cpu = samples.map { $0.cpuPercent }
            let fps = samples.map { $0.fps }.filter { $0 > 0 }
            out += String(format: "\n## Session (%.0f s)\n", last.date.timeIntervalSince(first.date))
            out += String(format: "- Memory: now %.0f MB, avg %.0f, peak %.0f, start %.0f (growth %+.0f MB)\n",
                          last.memoryMB, mem.reduce(0, +) / Double(mem.count), mem.max() ?? 0, first.memoryMB, last.memoryMB - first.memoryMB)
            out += String(format: "- CPU: avg %.0f%%, peak %.0f%%\n", cpu.reduce(0, +) / Double(cpu.count), cpu.max() ?? 0)
            if !fps.isEmpty {
                out += "- FPS: avg \(fps.reduce(0, +) / fps.count), min \(fps.min() ?? 0), hitches \(last.hitches - first.hitches)\n"
            }
            if last.batteryLevel >= 0 {
                out += String(format: "- Battery: %.0f%% → %.0f%%", first.batteryLevel * 100, last.batteryLevel * 100)
                out += store.batteryDrainPerHour().map { String(format: " (≈%.1f%%/h)\n", $0) } ?? "\n"
            } else { out += "- Battery: unavailable (Simulator?)\n" }
            out += "- Worst thermal state: \(thermalName(samples.map { $0.thermalState }.max() ?? 0))\n"
        }

        let n = NetworkSummary(records)
        out += "\n## Network\n"
        if n.count == 0 { out += "No requests captured.\n" } else {
            out += String(format: "- %d requests, %d failed, %d in background\n- avg %.0f ms, p95 %.0f ms, max %.0f ms, avg TTFB %.0f ms\n",
                          n.count, n.failed, n.backgroundCount, n.avgMs, n.p95Ms, n.maxMs, n.avgTTFBMs)
            out += "\nSlowest:\n"
            for r in records.sorted(by: { $0.duration > $1.duration }).prefix(5) {
                out += String(format: "- %.0f ms  %@ %@ (%@)\n", r.duration * 1000, r.method, r.url, r.statusCode.map(String.init) ?? "error")
            }
            let failed = records.filter { $0.isFailure }.suffix(5)
            if !failed.isEmpty {
                out += "\nRecent failures:\n"
                for r in failed { out += "- \(r.method) \(r.url) → \(r.statusCode.map(String.init) ?? "-") \(r.error ?? "")\n" }
            }
        }

        if !store.results.isEmpty {
            out += "\n## Scalability\n"
            store.verdicts.forEach { out += "- \($0)\n" }
            for r in store.results {
                out += String(format: "- %@ ×%d: p50 %.0f / p95 %.0f / p99 %.0f ms, %.1f ops/s, %d failed, mem %+.0f MB\n",
                              r.name, r.concurrency, r.p50Ms, r.p95Ms, r.p99Ms, r.throughput, r.failures, r.memoryDeltaMB)
            }
        }

        out += "\n## Events (latest 50)\n"
        for e in store.events.suffix(50) where !e.title.isEmpty {
            out += "- \(df.string(from: e.date))  \(e.title)\(e.detail.isEmpty ? "" : " — \(e.detail)")\n"
        }
        return out
    }
}
