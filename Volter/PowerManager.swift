//
//  PowerManager.swift
//  Volter
//
//  Apple Silicon and Intel power managers, selected at compile time by architecture.
//

import Foundation
import IOKit
import Darwin

#if arch(arm64)
class PowerManager {
    static let shared = PowerManager()
    private init() {}

    typealias PowerPolicyStatus = SleepPolicyStatus

    struct CPUDomain: Identifiable {
        let name: String
        let label: String
        let currentMHz: Int64
        let states: [Int64]
        let isOnline: Bool
        let state: String
        var id: String { name }
    }

    /// Reads the system-wide sleep override directly from IOPMrootDomain.
    func readDisableSleep() -> Bool? {
        SleepPolicy.readDisableSleep()
    }

    /// Reads kern.suspend_cluster_powerdown. True means cluster power-down is
    /// suspended (core parking disabled), which is required for FixedFreq writes.
    func readCoreParkingDisabled() -> Bool? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.suspend_cluster_powerdown", &value, &size, nil, 0) == 0 else {
            return nil
        }
        return value != 0
    }

    func setCoreParkingDisabled(_ disabled: Bool) -> Bool? {
        PrivilegedHelperManager.shared.setCoreParkingDisabled(disabled)
    }

    func setDisableSleep(_ enabled: Bool) -> PowerPolicyStatus? {
        SleepPolicy.setDisableSleep(enabled)
    }

    func setStealth(_ enabled: Bool) -> PowerPolicyStatus? {
        SleepPolicy.setStealth(enabled)
    }

    // MARK: - CPU fixed-frequency lock (ApplePMGR%sFixedFreq)

    private struct CPUInfo {
        let name: String
        let id: UInt8
        let states: [Int64]
    }

    private func readU32(_ ptr: UnsafePointer<UInt8>, _ offset: Int) -> UInt32 {
        UInt32(ptr[offset])
            | (UInt32(ptr[offset + 1]) << 8)
            | (UInt32(ptr[offset + 2]) << 16)
            | (UInt32(ptr[offset + 3]) << 24)
    }

    private func cpuStates(for node: io_registry_entry_t, id: UInt8) -> [Int64] {
        let keys = ["voltage-states\(id)", "voltage-states\(id)-sram"]
        for key in keys {
            guard let unmanaged = IORegistryEntryCreateCFProperty(
                node, key as CFString, kCFAllocatorDefault, 0
            ) else { continue }
            let raw = unmanaged.takeRetainedValue()
            guard CFGetTypeID(raw) == CFDataGetTypeID() else { continue }
            let data = raw as! CFData
            let len = CFDataGetLength(data)
            guard len >= 8, let ptr = CFDataGetBytePtr(data) else { continue }
            var states: [Int64] = []
            let count = len / 8
            for i in 0..<count {
                let base = i * 8
                let div = readU32(ptr, base)
                let mhz: UInt32
                if div >= 100_000_000 {
                    mhz = div / 1_000_000
                } else if div > 0 && div < 10_000_000 {
                    mhz = 65_536_000 / div
                } else {
                    mhz = 0
                }
                if mhz >= 200 && mhz <= 8000 {
                    states.append(Int64(mhz))
                }
            }
            if !states.isEmpty { return states }
        }
        return []
    }

    private func cpuDomainInfos() -> [CPUInfo] {
        var result: [CPUInfo] = []
        let arm = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/arm-io")
        guard arm != 0 else { return [] }
        defer { IOObjectRelease(arm) }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(arm, kIODeviceTreePlane, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        while true {
            let child = IOIteratorNext(iter)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            var nameBuf = [CChar](repeating: 0, count: 128)
            let nameResult = nameBuf.withUnsafeMutableBufferPointer { buf in
                IORegistryEntryGetName(child, buf.baseAddress!)
            }
            guard nameResult == KERN_SUCCESS else { continue }
            let nodeName = String(cString: nameBuf)
            guard nodeName.hasPrefix("pmgr") else { continue }
            guard let pdUnmanaged = IORegistryEntryCreateCFProperty(
                child, "perf-domains" as CFString, kCFAllocatorDefault, 0
            ) else { continue }
            let pdRaw = pdUnmanaged.takeRetainedValue()
            guard CFGetTypeID(pdRaw) == CFDataGetTypeID() else { continue }
            let pd = pdRaw as! CFData
            let len = CFDataGetLength(pd)
            guard len >= 28, let ptr = CFDataGetBytePtr(pd) else { continue }
            let count = len / 28
            for i in 0..<count {
                let rec = ptr + i * 28
                guard rec[2] == 1 else { continue }
                let id = rec[0]
                var nameBytes: [UInt8] = []
                for j in 0..<16 {
                    let b = rec[12 + j]
                    if b == 0 { break }
                    nameBytes.append(b)
                }
                guard let name = String(bytes: nameBytes, encoding: .utf8), !name.isEmpty else { continue }
                if result.contains(where: { $0.name == name }) { continue }
                let states = cpuStates(for: child, id: id)
                result.append(CPUInfo(name: name, id: id, states: states))
            }
        }
        return result
    }

    private struct CPUClusterInfo {
        let logicalId: Int
        let type: String
        var cores: Int
        var offline: Int
        var running: Int
        var waiting: Int
    }

    private func readStringProp(_ node: io_registry_entry_t, _ key: String) -> String? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            node, key as CFString, kCFAllocatorDefault, 0
        ) else { return nil }
        let raw = unmanaged.takeRetainedValue()
        if CFGetTypeID(raw) == CFDataGetTypeID() {
            let data = raw as! CFData
            let len = CFDataGetLength(data)
            guard len > 0, let ptr = CFDataGetBytePtr(data) else { return nil }
            var bytes: [UInt8] = []
            for i in 0..<len {
                let b = ptr[i]
                if b == 0 { break }
                bytes.append(b)
            }
            return String(bytes: bytes, encoding: .utf8)
        }
        if CFGetTypeID(raw) == CFStringGetTypeID() {
            return raw as? String
        }
        return nil
    }

    private func readNumberProp(_ node: io_registry_entry_t, _ key: String) -> Int? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            node, key as CFString, kCFAllocatorDefault, 0
        ) else { return nil }
        let raw = unmanaged.takeRetainedValue()
        guard CFGetTypeID(raw) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        guard CFNumberGetValue(raw as! CFNumber, .sInt64Type, &value) else { return nil }
        return Int(value)
    }

    private func cpuClusters() -> [CPUClusterInfo] {
        var result: [CPUClusterInfo] = []
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return [] }
        defer { IOObjectRelease(cpus) }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        while true {
            let child = IOIteratorNext(iter)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            var nameBuf = [CChar](repeating: 0, count: 64)
            let nameResult = nameBuf.withUnsafeMutableBufferPointer { buf in
                IORegistryEntryGetName(child, buf.baseAddress!)
            }
            guard nameResult == KERN_SUCCESS else { continue }
            let nodeName = String(cString: nameBuf)
            guard nodeName.hasPrefix("cpu") else { continue }
            guard let lid = readNumberProp(child, "logical-cluster-id"),
                  let type = readStringProp(child, "cluster-type"),
                  let state = readStringProp(child, "state") else { continue }
            if let idx = result.firstIndex(where: { $0.logicalId == lid }) {
                result[idx].cores += 1
                if state == "offline" { result[idx].offline += 1 }
                else if state == "running" { result[idx].running += 1 }
                else if state == "waiting" { result[idx].waiting += 1 }
            } else {
                var c = CPUClusterInfo(logicalId: lid, type: type, cores: 1, offline: 0, running: 0, waiting: 0)
                if state == "offline" { c.offline = 1 }
                else if state == "running" { c.running = 1 }
                else if state == "waiting" { c.waiting = 1 }
                result.append(c)
            }
        }
        result.sort { $0.logicalId < $1.logicalId }
        return result
    }

    private func cpuDomainOnline(name: String, clusters: [CPUClusterInfo]) -> Bool? {
        if readCoreParkingDisabled() == true { return true }
        if name.hasPrefix("MCPU") {
            let idx = Int(name.dropFirst(4)) ?? -1
            let mClusters = clusters.filter { $0.type == "M" }
            guard idx >= 0, idx < mClusters.count else { return nil }
            return mClusters[idx].offline == 0
        }
        if name == "PCPU" || name == "ECPU" {
            let want = name == "PCPU" ? "P" : "E"
            let matches = clusters.filter { $0.type == want }
            guard !matches.isEmpty else { return nil }
            return matches.allSatisfy { $0.offline == 0 }
        }
        return nil
    }

    private func cpuReadFixedFreq(domain: String) -> Int64? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ApplePMGR"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        let key = "ApplePMGR\(domain)FixedFreq"
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            svc, key as CFString, kCFAllocatorDefault, 0
        ) else { return nil }
        let raw = unmanaged.takeRetainedValue()
        guard CFGetTypeID(raw) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        guard CFNumberGetValue(raw as! CFNumber, .sInt64Type, &value) else { return nil }
        return value
    }

    private func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    private func cpuLabel(name: String, hasMCPU: Bool, perflevel0: String) -> String {
        if name == "ECPU" { return "E-core" }
        if name.hasPrefix("MCPU") { return "P-core" }
        if name == "PCPU" {
            if hasMCPU || perflevel0 == "Super" { return "S-core" }
            return "P-core"
        }
        return name
    }

    /// Read CPU domains and their current fixed-frequency values (unprivileged).
    func readCPUStatus() -> [CPUDomain] {
        let infos = cpuDomainInfos()
        let clusters = cpuClusters()
        let hasMCPU = infos.contains { $0.name.hasPrefix("MCPU") }
        let perflevel0 = sysctlString("hw.perflevel0.name") ?? ""
        return infos.map { info in
            let online = cpuDomainOnline(name: info.name, clusters: clusters)
            let state = online == nil ? "unknown" : (online! ? "online" : "offline")
            return CPUDomain(
                name: info.name,
                label: cpuLabel(name: info.name, hasMCPU: hasMCPU, perflevel0: perflevel0),
                currentMHz: cpuReadFixedFreq(domain: info.name) ?? 0,
                states: info.states,
                isOnline: online ?? false,
                state: state
            )
        }
    }

    func applyCPUFixedFreq(domain: String, mhz: Int64) -> Bool {
        PrivilegedHelperManager.shared.setCPUFixedFreq(domain: domain, mhz: mhz)
    }

    func restoreAllCPUFixedFreq() -> Bool {
        PrivilegedHelperManager.shared.restoreAllCPUFixedFreq()
    }
}

#elseif arch(x86_64)
class PowerManager {
    static let shared = PowerManager()
    private init() {}

    typealias PowerPolicyStatus = SleepPolicyStatus

    func applySettings(turbo: Bool, powerLimit: Double, fanSpeed: Double) -> Bool {
        PrivilegedHelperManager.shared.apply(
            turbo: turbo,
            powerLimit: powerLimit,
            fanSpeed: fanSpeed
        )
    }

    func readDisableSleep() -> Bool? {
        SleepPolicy.readDisableSleep()
    }

    func setDisableSleep(_ enabled: Bool) -> PowerPolicyStatus? {
        SleepPolicy.setDisableSleep(enabled)
    }

    func setStealth(_ enabled: Bool) -> PowerPolicyStatus? {
        SleepPolicy.setStealth(enabled)
    }
}

#endif
