import Foundation

struct MetricAlert {
    let button: BarButton
    let reading: MetricReading
}

struct AlertEpisodes {
    private var consecutive: [SystemMetric: Int] = [:]
    private var active: Set<SystemMetric> = []
    private var pending: Set<SystemMetric> = []

    mutating func observe(_ readings: [SystemMetric: MetricReading]) {
        for (metric, reading) in readings {
            guard let signal = Self.signal(for: metric, reading: reading) else {
                consecutive[metric] = nil
                continue
            }
            if active.contains(metric) {
                if signal.recovered {
                    active.remove(metric)
                    pending.remove(metric)
                }
                continue
            }
            guard signal.critical else {
                consecutive[metric] = nil
                continue
            }
            let count = consecutive[metric, default: 0] + 1
            if count >= signal.samples {
                consecutive[metric] = nil
                active.insert(metric)
                pending.insert(metric)
            } else {
                consecutive[metric] = count
            }
        }
    }

    func isPending(_ metric: SystemMetric, reading: MetricReading) -> Bool {
        pending.contains(metric) && Self.signal(for: metric, reading: reading)?.critical == true
    }

    mutating func markShown(_ alerts: [MetricAlert]) {
        pending.subtract(alerts.compactMap(\.button.action.metric))
    }

    mutating func keepOnly(_ metrics: Set<SystemMetric>) {
        active.formIntersection(metrics)
        pending.formIntersection(metrics)
        consecutive = consecutive.filter { metrics.contains($0.key) }
    }

    mutating func pause() {
        consecutive.removeAll()
    }

    static func interval(for metric: SystemMetric) -> Duration? {
        switch metric {
        case .cpu, .memory: .seconds(2)
        case .battery: .seconds(8)
        case .disk, .externalDisk: .seconds(15)
        case .network, .codex, .focusTimer: nil
        }
    }

    private static func signal(
        for metric: SystemMetric, reading: MetricReading
    ) -> (critical: Bool, recovered: Bool, samples: Int)? {
        switch metric {
        case .memory:
            guard let fraction = reading.fraction else { return nil }
            return (fraction >= 0.90, fraction < 0.85, 2)
        case .cpu:
            guard let fraction = reading.fraction else { return nil }
            return (fraction >= 0.95, fraction < 0.85, 5)
        case .battery:
            guard let fraction = reading.fraction, let onBattery = reading.onBatteryPower else { return nil }
            return (onBattery && fraction <= 0.15, !onBattery || fraction >= 0.20, 1)
        case .disk, .externalDisk:
            guard let bytes = reading.availableBytes else { return nil }
            return (bytes <= 5_000_000_000, bytes >= 8_000_000_000, 1)
        case .network, .codex, .focusTimer:
            return nil
        }
    }
}

@MainActor
final class MetricAlertMonitor {
    var present: (([MetricAlert]) -> Bool)?

    private var widgets: [BarButton] = []
    private var externalVolume: ExternalVolume?
    private var episodes = AlertEpisodes()
    private var readings: [SystemMetric: MetricReading] = [:]
    private var task: Task<Void, Never>?
    private var enabled = true
    private var available = false

    func configure(layout: PanelLayout) {
        let allButtons = layout.buttons + (layout.profiles ?? []).flatMap(\.buttons)
        var metrics: Set<SystemMetric> = []
        let monitored = allButtons.filter { button in
            guard let metric = button.action.metric, AlertEpisodes.interval(for: metric) != nil,
                  metric != .externalDisk || layout.externalVolume != nil else { return false }
            return metrics.insert(metric).inserted
        }
        guard widgets != monitored || externalVolume != layout.externalVolume else { return }
        if externalVolume != layout.externalVolume {
            episodes.keepOnly(metrics.subtracting([.externalDisk]))
        } else {
            episodes.keepOnly(metrics)
        }
        widgets = monitored
        externalVolume = layout.externalVolume
        stop()
        startIfNeeded()
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if enabled {
            startIfNeeded()
        } else {
            stop()
            episodes = AlertEpisodes()
        }
    }

    func setAvailable(_ available: Bool) {
        guard self.available != available else { return }
        self.available = available
        if available { startIfNeeded() } else { stop() }
    }

    private func stop() {
        task?.cancel()
        task = nil
        readings.removeAll()
        episodes.pause()
    }

    private func startIfNeeded() {
        guard enabled, available, task == nil, !widgets.isEmpty else { return }
        let sampler = SystemMetrics()
        let clock = ContinuousClock()
        let start = clock.now
        let externalVolume = externalVolume
        let intervals = Dictionary(uniqueKeysWithValues: widgets.compactMap { button -> (SystemMetric, Duration)? in
            guard let metric = button.action.metric, let interval = AlertEpisodes.interval(for: metric) else { return nil }
            return (metric, interval)
        })
        task = Task { [weak self] in
            var dueAt = intervals.mapValues { _ in start }
            while !Task.isCancelled, let nearest = dueAt.values.min() {
                do { try await clock.sleep(until: nearest, tolerance: .milliseconds(150)) }
                catch { return }
                let now = clock.now
                let due = Set(dueAt.filter { $0.value <= now }.keys)
                for metric in due {
                    if let interval = intervals[metric] { dueAt[metric] = now.advanced(by: interval) }
                }
                let snapshot = await sampler.read(due, externalVolume: externalVolume, includeHistory: false)
                guard !Task.isCancelled, let self else { return }
                self.evaluate(snapshot)
            }
        }
    }

    private func evaluate(_ snapshot: [SystemMetric: MetricReading]) {
        readings.merge(snapshot) { _, latest in latest }
        episodes.observe(snapshot)
        let alerts = widgets.compactMap { button -> MetricAlert? in
            guard let metric = button.action.metric, let reading = readings[metric],
                  episodes.isPending(metric, reading: reading) else { return nil }
            return MetricAlert(button: button, reading: reading)
        }
        if !alerts.isEmpty, present?(alerts) == true {
            episodes.markShown(alerts)
        }
    }
}
