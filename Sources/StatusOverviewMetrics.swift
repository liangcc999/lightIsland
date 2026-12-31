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

    static func appMemory(_ applications: [pid_t: String]) -> [StatusMemoryApp] {
        guard !applications.isEmpty else { return [] }
        let expected = proc_listallpids(nil, 0)
        var pids = [pid_t](repeating: 0, count: max(32, Int(expected) + 32))
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        let processes = pids.prefix(max(0, Int(count)))
        var parents: [pid_t: pid_t] = [:]
        for pid in processes where pid > 1 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
                parents[pid] = pid_t(info.pbi_ppid)
            }
        }

        // Assign child processes to the closest running app, so helper memory
        // is included without counting an independently listed app twice.
        var owners = Dictionary(uniqueKeysWithValues: applications.keys.map { ($0, $0) })
        var totals: [pid_t: UInt64] = [:]
        for pid in Set(parents.keys).union(applications.keys) {
            var ancestor = pid
            var chain: [pid_t] = []
            while owners[ancestor] == nil, let parent = parents[ancestor], parent > 1, parent != ancestor {
                if chain.contains(ancestor) { break }
                chain.append(ancestor)
                ancestor = parent
            }
            let owner = owners[ancestor] ?? 0
            for child in chain { owners[child] = owner }
            guard owner != 0, let footprint = processFootprint(pid) else { continue }
            totals[owner, default: 0] += footprint
        }
        return totals.compactMap { pid, bytes in
            applications[pid].map { StatusMemoryApp(id: pid, name: $0, bytes: bytes) }
        }.sorted {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.id < $1.id
        }.prefix(8).map { $0 }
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
