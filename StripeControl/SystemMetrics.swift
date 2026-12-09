import Darwin
import Foundation
import IOKit.ps
import SystemConfiguration

enum SystemMetric: String, CaseIterable, Codable, Sendable {
    case cpu, memory, battery, disk, externalDisk, focusTimer, network, codex

    var title: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "Memory"
        case .battery: "Battery"
        case .disk: "Disk"
        case .externalDisk: "External Disk"
        case .focusTimer: "Focus"
        case .network: "Network"
        case .codex: "Codex · Weekly"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .battery: "battery.100"
        case .disk: "internaldrive"
        case .externalDisk: "externaldrive"
        case .focusTimer: "timer"
        case .network: "arrow.up.arrow.down"
        case .codex: "chevron.left.forwardslash.chevron.right"
        }
    }

    var interval: Duration {
        switch self {
        case .cpu, .memory, .network, .focusTimer: .seconds(1)
        case .battery: .seconds(10)
        case .disk: .seconds(30)
        case .externalDisk: .seconds(5)
        case .codex: .seconds(300)
        }
    }

    var valueWidthSample: String {
        switch self {
        case .cpu, .codex: "100%"
        case .memory, .disk: "9999.9 GB"
        case .externalDisk: "9999.9 GB"
        case .battery: "100% ⚡︎"
        case .focusTimer: "25:00"
        case .network: "↓999 M  ↑999 M"
        }
    }

    var hasGraph: Bool { self == .cpu || self == .network }
}

struct MetricHistory: Equatable, Sendable {
    var primary: [Double] = []
    var secondary: [Double] = []
    var ceiling: Double?
}

struct MetricReading: Equatable, Sendable {
    var value: String
    var fraction: Double?
    var isCharging = false
    var history: MetricHistory?
    var openedURL: URL?
    var availableBytes: UInt64?
    var onBatteryPower: Bool?

    static let unavailable = MetricReading(value: "—")

    var displayValue: String {
        isCharging ? "\(value) ⚡︎" : value
    }
}

struct ExternalVolume: Codable, Equatable, Sendable {
    var name: String
    var path: String
    var uuid: String?

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    static func mounted() -> [Self] {
        let root = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isVolumeKey, .volumeNameKey, .volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsInternalKey]
        var urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: []) ?? []
        if urls.isEmpty {
            urls = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )) ?? []
        }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isVolume == true,
                  values.volumeIsLocal == true, values.volumeIsInternal == false else { return nil }
            return Self(name: values.volumeName ?? url.lastPathComponent,
                        path: url.standardizedFileURL.path, uuid: values.volumeUUIDString)
        }
    }
}

enum MemoryUsageLevel: Equatable {
    case low, moderate, high, veryHigh, critical

    init(fraction: Double) {
        if fraction > 0.95 {
            self = .critical
        } else if fraction >= 0.90 {
            self = .veryHigh
        } else if fraction >= 0.70 {
            self = .high
        } else if fraction >= 0.20 {
            self = .moderate
        } else {
            self = .low
        }
    }
}

actor SystemMetrics {
    private var previousCPUTicks: CPUTicks?
    private var cpuHistory: [Double] = []
    private var networkHistory = MetricHistory()
    private var networkBaseline: NetworkCounters?

    func read(_ metrics: Set<SystemMetric>, externalVolume: ExternalVolume? = nil,
              includeHistory: Bool = true) -> [SystemMetric: MetricReading] {
        var readings: [SystemMetric: MetricReading] = [:]
        for metric in metrics {
            guard !Task.isCancelled else { break }
            switch metric {
            case .cpu: readings[metric] = cpuUsage(includeHistory: includeHistory)
            case .memory: readings[metric] = memoryUsage()
            case .battery: readings[metric] = batteryCharge()
            case .disk: readings[metric] = diskSpace()
            case .externalDisk: readings[metric] = externalDiskSpace(selection: externalVolume)
            case .network: readings[metric] = networkSpeed()
            case .focusTimer, .codex: break
            }
        }
        return readings
    }

    private func cpuUsage(includeHistory: Bool) -> MetricReading {
        var info = host_cpu_load_info_data_t()
        let capacity = MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            previousCPUTicks = nil
            return .unavailable
        }

        let (user, system, idle, nice) = info.cpu_ticks
        let current = CPUTicks(user: user, system: system, idle: idle, nice: nice)
        defer { previousCPUTicks = current }
        guard let previousCPUTicks else { return .unavailable }
        let busy = UInt64(current.user &- previousCPUTicks.user)
            + UInt64(current.system &- previousCPUTicks.system)
            + UInt64(current.nice &- previousCPUTicks.nice)
        let total = busy + UInt64(current.idle &- previousCPUTicks.idle)
        guard total > 0 else { return .unavailable }
        let fraction = Double(busy) / Double(total)
        if includeHistory { append(fraction, to: &cpuHistory) }
        return MetricReading(value: "\(Int((100 * fraction).rounded()))%", fraction: fraction,
                             history: includeHistory ? MetricHistory(primary: cpuHistory, ceiling: 1) : nil)
    }

    private func memoryUsage() -> MetricReading {
        var info = vm_statistics64_data_t()
        let capacity = MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return .unavailable }

        // Count anonymous, wired and compressed memory, excluding reclaimable purgeable pages.
        let pages = Int64(info.internal_page_count) + Int64(info.wire_count)
            + Int64(info.compressor_page_count) - Int64(info.purgeable_count)
        let bytes = UInt64(max(0, pages)) * UInt64(vm_kernel_page_size)
        let total = ProcessInfo.processInfo.physicalMemory
        return bytesReading(min(bytes, total), total: total)
    }

    private func batteryCharge() -> MetricReading {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject]
        else { return .unavailable }

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int, current >= 0,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            let fraction = Double(min(current, maximum)) / Double(maximum)
            return MetricReading(
                value: "\(Int((100 * fraction).rounded()))%",
                fraction: fraction,
                isCharging: description[kIOPSIsChargingKey] as? Bool == true,
                onBatteryPower: (description[kIOPSPowerSourceStateKey] as? String).map { $0 != kIOPSACPowerValue }
            )
        }
        return .unavailable
    }

    private func diskSpace() -> MetricReading {
        volumeSpace(at: URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true))
    }

    private func externalDiskSpace(selection: ExternalVolume?) -> MetricReading {
        guard let selection else { return MetricReading(value: "Choose a Disk") }
        guard let volume = ExternalVolume.mounted().first(where: {
            if let uuid = selection.uuid { return $0.uuid == uuid }
            return $0.path == selection.path
        }) else { return MetricReading(value: "Disconnected") }
        var reading = volumeSpace(at: volume.url)
        reading.openedURL = volume.url
        return reading
    }

    private func volumeSpace(at volume: URL) -> MetricReading {
        guard let capacity = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let bytes = capacity.volumeAvailableCapacity, bytes >= 0
        else { return .unavailable }
        let total = UInt64(max(0, capacity.volumeTotalCapacity ?? 0))
        var reading = bytesReading(UInt64(bytes), total: total)
        reading.availableBytes = UInt64(bytes)
        return reading
    }

    struct ProcessMemory: Sendable {
        var name: String
        var bytes: UInt64
    }

    func topMemoryProcesses() -> [ProcessMemory] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        var usage: [ProcessMemory] = []
        for pid in pids.prefix(Int(max(0, filled))) where pid > 0 {
            guard !Task.isCancelled else { return [] }
            var info = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard result == 0, info.ri_phys_footprint > 0 else { continue }
            var name = [CChar](repeating: 0, count: 256)
            let size = name.withUnsafeMutableBufferPointer { buf in
                proc_name(pid, buf.baseAddress, UInt32(buf.count))
            }
            guard size > 0 else { continue }
            usage.append(ProcessMemory(name: String(cString: name), bytes: info.ri_phys_footprint))
        }
        return Array(usage.sorted { $0.bytes > $1.bytes }.prefix(3))
    }

    private func networkSpeed() -> MetricReading {
        guard let current = NetworkCounters.read() else {
            networkBaseline = nil
            networkHistory = MetricHistory()
            return .unavailable
        }
        defer { networkBaseline = current }
        guard let previous = networkBaseline, previous.name == current.name,
              current.time > previous.time else {
            networkHistory = MetricHistory()
            return .unavailable
        }
        let elapsed = current.time - previous.time
        let rx = Double(current.received &- previous.received) / elapsed
        let tx = Double(current.sent &- previous.sent) / elapsed
        // Recreated interfaces can reset their counters without changing their name.
        guard rx < 20_000_000_000, tx < 20_000_000_000 else {
            networkHistory = MetricHistory()
            return .unavailable
        }
        append(rx, to: &networkHistory.primary)
        append(tx, to: &networkHistory.secondary)
        return MetricReading(value: "↓\(speed(rx)) ↑\(speed(tx))", history: networkHistory)
    }

    private func speed(_ bytes: Double) -> String {
        if bytes < 1_000_000 { return "\(Int(bytes / 1_000))K" }
        let mb = (bytes / 1_000_000).formatted(.number.grouping(.never).precision(.fractionLength(0...1)))
        return "\(mb)M"
    }

    private func append(_ sample: Double, to series: inout [Double]) {
        series.append(sample)
        if series.count > 60 { series.removeFirst() }
    }

    private struct NetworkCounters {
        var name: String
        var received: UInt32
        var sent: UInt32
        var time: TimeInterval

        static func read() -> Self? {
            let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
            let primary = keys.lazy.compactMap { key in
                (SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any])?["PrimaryInterface"] as? String
            }.first
            guard let primary else { return nil }
            var addresses: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&addresses) == 0, let addresses else { return nil }
            defer { freeifaddrs(addresses) }
            for address in sequence(first: addresses, next: { $0.pointee.ifa_next }) {
                let item = address.pointee
                guard String(cString: item.ifa_name) == primary,
                      item.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                      let data = item.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
                return Self(name: primary, received: data.ifi_ibytes, sent: data.ifi_obytes,
                            time: ProcessInfo.processInfo.systemUptime)
            }
            return nil
        }
    }

    private func bytesReading(_ bytes: UInt64, total: UInt64) -> MetricReading {
        let gigabytes = Double(bytes) / 1_000_000_000
        return MetricReading(
            value: "\(gigabytes.formatted(.number.grouping(.never).precision(.fractionLength(1)))) GB",
            fraction: total > 0 ? min(1, Double(bytes) / Double(total)) : nil
        )
    }

    private struct CPUTicks {
        var user: UInt32
        var system: UInt32
        var idle: UInt32
        var nice: UInt32
    }
}
