import UIKit

// MARK: - Sparkline

final class SparklineView: UIView {
    var values: [Double] = [] { didSet { setNeedsDisplay() } }
    var color: UIColor = .systemGreen
    var threshold: Double?

    override init(frame: CGRect) { super.init(frame: frame); backgroundColor = .clear; isOpaque = false }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func draw(_ rect: CGRect) {
        guard values.count > 1, let lo = values.min(), var hi = values.max() else { return }
        if let t = threshold { hi = max(hi, t) }
        let span = max(hi - lo, 0.0001)
        func y(_ v: Double) -> CGFloat { rect.height - CGFloat((v - lo) / span) * rect.height * 0.9 - rect.height * 0.05 }

        if let t = threshold {
            let line = UIBezierPath()
            line.move(to: CGPoint(x: 0, y: y(t)))
            line.addLine(to: CGPoint(x: rect.width, y: y(t)))
            line.setLineDash([3, 3], count: 2, phase: 0)
            UIColor.systemRed.withAlphaComponent(0.6).setStroke()
            line.lineWidth = 1
            line.stroke()
        }
        let path = UIBezierPath()
        for (i, v) in values.enumerated() {
            let p = CGPoint(x: CGFloat(i) / CGFloat(values.count - 1) * rect.width, y: y(v))
            i == 0 ? path.move(to: p) : path.addLine(to: p)
        }
        path.lineWidth = 1.6
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}

// MARK: - Metric cell

final class MetricCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let subLabel = UILabel()
    private let spark = SparklineView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabel
        valueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 24, weight: .bold)
        subLabel.font = .systemFont(ofSize: 11)
        subLabel.textColor = .secondaryLabel
        subLabel.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [titleLabel, valueLabel, subLabel])
        stack.axis = .vertical
        stack.spacing = 2
        [stack, spark].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview($0) }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            stack.trailingAnchor.constraint(equalTo: spark.leadingAnchor, constant: -12),
            spark.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            spark.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            spark.widthAnchor.constraint(equalTo: contentView.widthAnchor, multiplier: 0.4),
            spark.heightAnchor.constraint(equalToConstant: 50)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func configure(title: String, value: String, sub: String, values: [Double], color: UIColor, threshold: Double?) {
        titleLabel.text = title.uppercased()
        valueLabel.text = value
        valueLabel.textColor = color
        subLabel.text = sub
        spark.values = values
        spark.color = color
        spark.threshold = threshold
    }
}

// MARK: - Panel

final class PanelViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onClose: (() -> Void)?
    var onShare: (() -> Void)?

    enum Tab: Int { case overview, network, events, scale }
    private var selectedTab: Tab = .overview

    private let segmented = UISegmentedControl(items: ["Overview", "Network", "Events", "Scale"])
    private let table = UITableView(frame: .zero, style: .plain)
    private var observer: NSObjectProtocol?
    private var refreshScheduled = false
    private let timeFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.layer.cornerRadius = 18
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.layer.shadowOpacity = 0.25
        view.layer.shadowRadius = 10

        let title = UILabel()
        title.text = "PerfPulse"
        title.font = .systemFont(ofSize: 17, weight: .bold)

        func barButton(_ symbolFallback: String, _ action: Selector) -> UIButton {
            let b = UIButton(type: .system)
            b.setTitle(symbolFallback, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
            b.addTarget(self, action: action, for: .touchUpInside)
            return b
        }
        let share = barButton("Share", #selector(shareTapped))
        let clear = barButton("Clear", #selector(clearTapped))
        let close = barButton("Close", #selector(closeTapped))
        let header = UIStackView(arrangedSubviews: [title, UIView(), share, clear, close])
        header.spacing = 14
        header.alignment = .center

        segmented.selectedSegmentIndex = 0
        segmented.addTarget(self, action: #selector(tabChanged), for: .valueChanged)

        table.dataSource = self
        table.delegate = self
        table.separatorInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 0)
        table.tableFooterView = UIView()
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 64

        [header, segmented, table].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; view.addSubview($0) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            segmented.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            segmented.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            segmented.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            table.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        observer = NotificationCenter.default.addObserver(forName: PerfStore.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleReload()
        }
    }

    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    // MARK: Actions

    @objc private func shareTapped() { onShare?() }
    @objc private func closeTapped() { onClose?() }
    @objc private func clearTapped() { PerfStore.shared.clear() }
    @objc private func tabChanged() { selectedTab = Tab(rawValue: segmented.selectedSegmentIndex) ?? .overview; table.reloadData() }

    private func scheduleReload() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshScheduled = false
            self?.table.reloadData()
        }
    }

    // MARK: Data

    private var records: [NetworkRecord] { PerfStore.shared.records.reversed() }
    private var events: [PerfEvent] { PerfStore.shared.events.reversed().filter { !$0.title.isEmpty } }

    func numberOfSections(in tableView: UITableView) -> Int { selectedTab == .scale ? 3 : 1 }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard selectedTab == .scale else { return nil }
        return ["Scenarios — tap to run a 1→5→10→25 concurrency ramp", "Stress tools", "Results"][section]
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch selectedTab {
        case .overview: return 5
        case .network: return records.count + 1
        case .events: return max(events.count, 1)
        case .scale:
            switch section {
            case 0: return max(ScenarioRunner.shared.scenarios.count, 1) + (ScenarioRunner.shared.runningStatus == nil ? 0 : 1)
            case 1: return 3
            default: return PerfStore.shared.verdicts.count + PerfStore.shared.results.count
            }
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch selectedTab {
        case .overview: return overviewCell(indexPath.row)
        case .network: return networkCell(indexPath.row)
        case .events: return eventCell(indexPath.row)
        case .scale: return scaleCell(indexPath)
        }
    }

    private func textCell(_ title: String, _ detail: String?, color: UIColor = .label, mono: Bool = false) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.textLabel?.text = title
        cell.textLabel?.numberOfLines = 0
        cell.textLabel?.textColor = color
        cell.textLabel?.font = mono ? .monospacedSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 14, weight: .semibold)
        cell.detailTextLabel?.text = detail
        cell.detailTextLabel?.numberOfLines = 0
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.font = .systemFont(ofSize: 12)
        return cell
    }

    // MARK: Overview

    private func overviewCell(_ row: Int) -> UITableViewCell {
        let cell = MetricCell(style: .default, reuseIdentifier: nil)
        let samples = Array(PerfStore.shared.samples.suffix(90))
        guard let s = samples.last else {
            cell.configure(title: "Waiting", value: "…", sub: "Collecting first sample", values: [], color: .secondaryLabel, threshold: nil)
            return cell
        }
        let c = PerfPulse.shared.configuration
        switch row {
        case 0:
            let avail = SystemProbe.availableMemoryMB()
            cell.configure(title: "Memory (footprint)", value: String(format: "%.0f MB", s.memoryMB),
                           sub: String(format: "peak %.0f MB · headroom before kill %@", PerfStore.shared.peakMemoryMB,
                                       avail > 0 ? String(format: "%.0f MB", avail) : "n/a"),
                           values: samples.map { $0.memoryMB }, color: s.memoryMB > c.memoryWarningMB ? .systemRed : .systemGreen,
                           threshold: c.memoryWarningMB)
        case 1:
            let avg = samples.map { $0.cpuPercent }.reduce(0, +) / Double(samples.count)
            cell.configure(title: "CPU", value: String(format: "%.0f%%", s.cpuPercent),
                           sub: String(format: "avg %.0f%% · peak %.0f%% (all cores summed)", avg, samples.map { $0.cpuPercent }.max() ?? 0),
                           values: samples.map { $0.cpuPercent }, color: s.cpuPercent > c.cpuWarningPercent ? .systemRed : .systemBlue,
                           threshold: c.cpuWarningPercent)
        case 2:
            let first = samples.first?.hitches ?? 0
            cell.configure(title: "Frame rate", value: LifecycleMonitor.shared.isBackground ? "bg" : "\(s.fps) fps",
                           sub: "\(s.hitches - first) dropped-frame hitches in this window",
                           values: samples.map { Double($0.fps) }, color: s.fps < c.fpsWarning ? .systemOrange : .systemGreen,
                           threshold: Double(c.fpsWarning))
        case 3:
            let level = s.batteryLevel >= 0 ? String(format: "%.0f%%", s.batteryLevel * 100) : "n/a"
            let drain = PerfStore.shared.batteryDrainPerHour().map { String(format: "drain %.1f%%/h", $0) } ?? (s.charging ? "charging" : "drain: need ≥2 min of data")
            cell.configure(title: "Battery", value: level,
                           sub: "\(drain) · thermal \(thermalName(s.thermalState)) · Low Power \(s.lowPowerMode ? "on" : "off")",
                           values: samples.map { Double($0.batteryLevel) }.filter { $0 >= 0 }, color: .systemPurple, threshold: nil)
        default:
            let sum = NetworkSummary(PerfStore.shared.records)
            cell.configure(title: "API response time", value: sum.count == 0 ? "—" : String(format: "%.0f ms", sum.avgMs),
                           sub: String(format: "%d calls · p95 %.0f ms · %d failed · %d in background", sum.count, sum.p95Ms, sum.failed, sum.backgroundCount),
                           values: PerfStore.shared.records.suffix(60).map { $0.duration * 1000 },
                           color: sum.failed > 0 ? .systemOrange : .systemTeal,
                           threshold: PerfPulse.shared.configuration.slowRequestSeconds * 1000)
        }
        return cell
    }

    // MARK: Network

    private func networkCell(_ row: Int) -> UITableViewCell {
        if row == 0 {
            let s = NetworkSummary(PerfStore.shared.records)
            let text = s.count == 0
                ? "No requests captured yet. Sessions created before PerfPulse.start() are not captured."
                : String(format: "Requests %d · Failed %d (%.1f%%) · Background %d\nAvg %.0f ms · p95 %.0f ms · Max %.0f ms\nAvg TTFB %.0f ms · Downloaded %@",
                         s.count, s.failed, Double(s.failed) / Double(s.count) * 100, s.backgroundCount,
                         s.avgMs, s.p95Ms, s.maxMs, s.avgTTFBMs,
                         ByteCountFormatter.string(fromByteCount: s.bytesIn, countStyle: .file))
            return textCell(text, nil, mono: true)
        }
        let r = records[row - 1]
        let path = URL(string: r.url)?.path ?? r.url
        let status = r.statusCode.map(String.init) ?? "ERR"
        let color: UIColor = r.isFailure ? .systemRed : (r.duration > PerfPulse.shared.configuration.slowRequestSeconds ? .systemOrange : .label)
        var detail = "\(status) · \(Int(r.duration * 1000)) ms"
        if let t = r.ttfb { detail += " · TTFB \(Int(t * 1000)) ms" }
        detail += " · ↓\(ByteCountFormatter.string(fromByteCount: r.bytesIn, countStyle: .file))"
        detail += " · \(r.host) · \(timeFormat.string(from: r.startedAt))\(r.inBackground ? " · BG" : "")"
        if let e = r.error { detail += "\n\(e)" }
        return textCell("\(r.method) \(path.isEmpty ? "/" : path)", detail, color: color)
    }

    // MARK: Events

    private func eventCell(_ row: Int) -> UITableViewCell {
        guard !events.isEmpty else { return textCell("No events yet", "Background/foreground, memory warnings, thermal and slow-API alerts appear here.") }
        let e = events[row]
        let color: UIColor = e.severity == .critical ? .systemRed : (e.severity == .warning ? .systemOrange : .label)
        return textCell("\(timeFormat.string(from: e.date))  \(e.title)", e.detail, color: color)
    }

    // MARK: Scale

    private func scaleCell(_ ip: IndexPath) -> UITableViewCell {
        let runner = ScenarioRunner.shared
        switch ip.section {
        case 0:
            if let status = runner.runningStatus, ip.row == 0 { return textCell("⏳ Running", status, color: .systemBlue) }
            let idx = ip.row - (runner.runningStatus == nil ? 0 : 1)
            guard runner.scenarios.indices.contains(idx) else {
                return textCell("No scenarios registered",
                                "PerfPulse.shared.registerAPIScenario(name:request:) or registerScenario(_:) in your app.")
            }
            let s = runner.scenarios[idx]
            return textCell("▶︎ \(s.name)", s.detail.isEmpty ? nil : s.detail, color: .systemBlue)
        case 1:
            let titles = ["Allocate 50 MB (hold it)", "Release held memory (\(StressTools.shared.heldMB) MB held)", "Burn CPU for 3 s"]
            return textCell(titles[ip.row], nil, color: .systemBlue)
        default:
            let verdicts = PerfStore.shared.verdicts
            if ip.row < verdicts.count { return textCell(verdicts[ip.row], nil) }
            let r = PerfStore.shared.results[ip.row - verdicts.count]
            let line1 = "\(r.name) ×\(r.concurrency)"
            let line2 = String(format: "p50 %.0f · p95 %.0f · p99 %.0f · max %.0f ms\n%.1f ops/s · %d ok / %d failed · mem %+.0f MB (peak %.0f) · cpu %.0f%%",
                               r.p50Ms, r.p95Ms, r.p99Ms, r.maxMs, r.throughput, r.successes, r.failures, r.memoryDeltaMB, r.peakMemoryMB, r.avgCPU)
            return textCell(line1, line2, color: r.failures > 0 ? .systemOrange : .label)
        }
    }

    // MARK: Selection

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch selectedTab {
        case .network:
            guard indexPath.row > 0 else { return }
            let r = records[indexPath.row - 1]
            let msg = "\(r.method) \(r.url)\n\nStatus: \(r.statusCode.map(String.init) ?? "none")\nDuration: \(Int(r.duration * 1000)) ms\nTTFB: \(r.ttfb.map { "\(Int($0 * 1000)) ms" } ?? "n/a")\nIn: \(r.bytesIn) B · Out: \(r.bytesOut) B\nBackground: \(r.inBackground)\n\(r.error ?? "")"
            let a = UIAlertController(title: "Request", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Copy URL", style: .default) { _ in UIPasteboard.general.string = r.url })
            a.addAction(UIAlertAction(title: "OK", style: .cancel))
            present(a, animated: true)
        case .scale:
            let runner = ScenarioRunner.shared
            if indexPath.section == 0 {
                guard runner.runningStatus == nil, runner.scenarios.indices.contains(indexPath.row) else { return }
                let scenario = runner.scenarios[indexPath.row]
                Task { await runner.ramp(scenario) }
            } else if indexPath.section == 1 {
                switch indexPath.row {
                case 0: StressTools.shared.allocate50MB()
                case 1: StressTools.shared.releaseAll()
                default: StressTools.shared.burnCPU()
                }
                table.reloadData()
            }
        default: break
        }
    }
}
