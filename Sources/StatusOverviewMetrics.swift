import AppKit
import CoreWLAN
import Darwin
import IOKit.ps

struct StatusBattery: Equatable {
    let percent: Int
    let charging: Bool
    var isLow: Bool { percent <= 20 }
}

struct StatusWiFi: Equatable {
    var powered = false
    var connected = false
    var name: String?
    var rssi: Int?

    static func signalBars(_ rssi: Int?) -> Int {
        guard let rssi, rssi < 0 else { return 0 }
        if rssi >= -60 { return 3 }
        if rssi >= -72 { return 2 }
        return 1
    }
}

struct NearbyStatusNetwork: Identifiable, Equatable {
    let name: String
    let rssi: Int
    var id: String { name }
}

struct StatusMemoryApp: Identifiable, Equatable {
    let id: pid_t
    let name: String
    let bytes: UInt64
    var canQuit = false
    var icon: NSImage?

    var displaySize: String {
        let megabyte: UInt64 = 1_048_576
        let gigabyte = 1024 * megabyte
        if bytes >= gigabyte { return String(format: "%.1f G", Double(bytes) / Double(gigabyte)) }
        return "\(max(1, Int((Double(bytes) / Double(megabyte)).rounded()))) M"
    }
}

struct StatusOverviewReading: Equatable {
    var battery: StatusBattery?
    var wifi = StatusWiFi()
    var memoryPressure = 0

    var isMemoryPressureHigh: Bool { memoryPressure > 80 }
}

struct StatusNetworkSample {
    struct Bytes {
        let received: UInt64
        let sent: UInt64
    }

    let timestamp: TimeInterval
    let interfaces: [String: Bytes]

    func rates(since previous: Self?) -> (download: Double, upload: Double)? {
        guard let previous, timestamp > previous.timestamp else { return nil }
        var download = 0.0
        var upload = 0.0
        for (name, bytes) in interfaces {
            guard let old = previous.interfaces[name] else { continue }
            if bytes.received >= old.received { download += Double(bytes.received - old.received) }
            if bytes.sent >= old.sent { upload += Double(bytes.sent - old.sent) }
        }
        let seconds = timestamp - previous.timestamp
        return (download / seconds, upload / seconds)
    }

    static func read() -> Self? {
        var mib = [CTL_NET, AF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, 0, IFDATA_GENERAL]
        var size = 0
        let stride = MemoryLayout<ifmibdata>.stride
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0, size.isMultiple(of: stride) else { return nil }
        var rows = [ifmibdata](repeating: ifmibdata(), count: size / stride)
        guard sysctl(&mib, 6, &rows, &size, nil, 0) == 0 else { return nil }
        var interfaces: [String: Bytes] = [:]
        for row in rows.prefix(size / stride) where row.ifmd_flags & UInt32(IFF_UP) != 0 {
            let name = withUnsafeBytes(of: row.ifmd_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            // Count the physical Wi-Fi, Ethernet and cellular links once, below VPN tunnels.
            guard name.hasPrefix("en") || row.ifmd_data.ifi_type == IFT_CELLULAR else { continue }
            interfaces[name] = Bytes(received: row.ifmd_data.ifi_ibytes, sent: row.ifmd_data.ifi_obytes)
        }
        return Self(timestamp: ProcessInfo.processInfo.systemUptime, interfaces: interfaces)
    }
}

struct StatusDiskUsage {
    let used: Int
    let total: Int

    static func read() -> Self? {
        let root = URL(fileURLWithPath: "/")
        guard let capacity = try? root.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]),
              let total = capacity.volumeTotalCapacity, total > 0 else { return nil }
        // Storage Settings includes space macOS can reclaim on demand.
        if let available = capacity.volumeAvailableCapacityForImportantUsage, (0...Int64(total)).contains(available) {
            return Self(used: total - Int(available), total: total)
        }
        guard let free = capacity.volumeAvailableCapacity, (0...total).contains(free) else { return nil }
        return Self(used: total - free, total: total)
    }
}

enum StatusOverviewMetrics {
    static func indicator() -> StatusOverviewReading {
        let wifi: StatusWiFi
        if let interface = CWWiFiClient.shared().interface(), interface.powerOn() {
            let name = interface.ssid().flatMap { $0.isEmpty ? nil : $0 }
            let rssi = interface.rssiValue()
            wifi = StatusWiFi(powered: true, connected: name != nil || rssi < 0,
                              name: name, rssi: rssi < 0 ? rssi : nil)
        } else {
            wifi = StatusWiFi()
        }
        let pressure: Int
        if let available = kernelValue("kern.memorystatus_level") {
            // This is the percentage of memory the kernel considers available,
            // including reclaimable memory. Invert it for the 0–100 pressure indicator.
            pressure = min(100, max(0, 100 - available))
        } else {
            pressure = kernelValue("kern.memorystatus_vm_pressure_level") == 4 ? 100 : 0
        }
        return StatusOverviewReading(battery: battery(), wifi: wifi, memoryPressure: pressure)
    }

    static func scanWiFi() throws -> [NearbyStatusNetwork] {
        guard let interface = CWWiFiClient.shared().interface(), interface.powerOn() else { return [] }
        let networks = try interface.scanForNetworks(withSSID: nil).compactMap { network -> NearbyStatusNetwork? in
            guard let name = network.ssid, !name.isEmpty, network.rssiValue < 0 else { return nil }
            return NearbyStatusNetwork(name: name, rssi: network.rssiValue)
        }
        return rankedNetworks(networks)
    }

    static func rankedNetworks(_ networks: [NearbyStatusNetwork]) -> [NearbyStatusNetwork] {
        let strongest = Dictionary(grouping: networks, by: \.name)
            .values.compactMap { $0.max { $0.rssi < $1.rssi } }
        return strongest.sorted {
            if $0.rssi != $1.rssi { return $0.rssi > $1.rssi }
            return $0.name < $1.name
        }
    }

    struct RunningApps {
        var names: [pid_t: String] = [:]
        var owners: [pid_t: pid_t] = [:]
        var regular: Set<pid_t> = []

        init(_ apps: [NSRunningApplication]) {
            var bundles: [URL: [pid_t]] = [:]
            var locations: [pid_t: URL] = [:]
            for app in apps where !app.isTerminated {
                let pid = app.processIdentifier
                names[pid] = app.localizedName
                if app.activationPolicy == .regular { regular.insert(pid) }
                guard let url = app.bundleURL?.standardizedFileURL else { continue }
                locations[pid] = url
                if url.pathExtension == "app" { bundles[url, default: []].append(pid) }
            }
            for (pid, url) in locations {
                // Embedded helpers can be launched separately by launchd.
                var container = url.deletingLastPathComponent()
                var owner: pid_t? = bundles[url] == nil ? nil : pid
                while container.path != "/" && !container.path.isEmpty {
                    if let hosts = bundles[container], hosts.count == 1 { owner = hosts[0] }
                    container.deleteLastPathComponent()
                }
                owners[pid] = owner
            }
        }
    }

    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    static func appMemory(_ apps: RunningApps) -> [StatusMemoryApp] {
        // top can read footprints for system processes such as WindowServer.
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        sample.arguments = ["-l", "1", "-R", "-F", "-stats", "pid,ppid,mem,command"]
        let pipe = Pipe()
        sample.standardOutput = pipe
        guard (try? sample.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        sample.waitUntilExit()
        guard sample.terminationStatus == 0 else { return [] }

        var parents: [pid_t: pid_t] = [:]
        var sizes: [pid_t: UInt64] = [:]
        var names = apps.names
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let columns = line.split(maxSplits: 3, whereSeparator: { $0.isWhitespace })
            guard columns.count == 4, let pid = pid_t(columns[0]), let parent = pid_t(columns[1]),
                  pid != sample.processIdentifier, let bytes = topBytes(columns[2]) else { continue }
            parents[pid] = parent
            sizes[pid] = processFootprint(pid) ?? bytes
            if names[pid] == nil { names[pid] = columns[3].trimmingCharacters(in: .whitespaces) }
        }

        var totals: [pid_t: UInt64] = [:]
        for (pid, bytes) in sizes {
            var ancestor = pid
            var visited: Set<pid_t> = []
            while apps.owners[ancestor] == nil, let parent = parents[ancestor],
                  parent > 1, visited.insert(ancestor).inserted {
                ancestor = parent
            }
            // WebKit and other XPC services may have launchd as their parent.
            let owner = apps.owners[ancestor] ?? (responsiblePID?(pid)).flatMap { apps.owners[$0] } ?? pid
            totals[owner, default: 0] += bytes
        }
        let ranked = totals.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key < $1.key
        }
        return ranked.prefix(15).map { pid, bytes in
            StatusMemoryApp(id: pid, name: names[pid] ?? "PID \(pid)", bytes: bytes,
                            canQuit: apps.regular.contains(pid))
        }
    }

    private static func topBytes(_ value: Substring) -> UInt64? {
        let number = value.prefix { $0.isNumber || $0 == "." }
        guard let amount = Double(number) else { return nil }
        let units = ["": 1, "B": 1, "K": 1024, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40]
        guard let unit = units[String(value.dropFirst(number.count))] else { return nil }
        return UInt64(amount * Double(unit))
    }

    private static func processFootprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 && usage.ri_phys_footprint > 0 ? usage.ri_phys_footprint : nil
    }

    private static func battery() -> StatusBattery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let capacity = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let percentage = Int((100 * Double(capacity) / Double(maximum)).rounded())
            return StatusBattery(percent: min(100, max(0, percentage)), charging: description[kIOPSIsChargingKey] as? Bool == true)
        }
        return nil
    }

    private static func kernelValue(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout.size(ofValue: value) else { return nil }
        return Int(value)
    }
}
