//
//  main.swift
//  VolterHelper - Privileged helper daemon (runs as root)
//
//  Apple Silicon and Intel helpers share the socket protocol, request loop,
//  and sleep/stealth policy; only the platform-specific operations are
//  selected at compile time by architecture.
//

import Foundation
import Dispatch
import IOKit
import IOKit.pwr_mgt
import Darwin

// MARK: - JSON Protocol

struct ApplyRequest: Codable {
    let token: String
    let op: String?
    let enabled: Bool?
    let cpuDomain: String?
    let cpuMHz: Int64?
    let turbo: Bool?
    let powerLimit: Double?
    let fanSpeed: Double?
}

struct ApplyResponse: Codable {
    let success: Bool
    let message: String
    let sleepDisabled: Bool?
    let stealthEnabled: Bool?
    let clusterPowerdownSuspended: Bool?
}

#if arch(arm64)
// MARK: - Core Parking (kern.suspend_cluster_powerdown)

/// Reads kern.suspend_cluster_powerdown. 1 means cluster power-down is
/// suspended (core parking disabled), which is required before writing
/// ApplePMGR%sFixedFreq. Writing FixedFreq while a cluster is in DOWN panics.
func readSuspendClusterPowerdown() -> Int32? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname("kern.suspend_cluster_powerdown", &value, &size, nil, 0) == 0 else {
        return nil
    }
    return value
}

func setSuspendClusterPowerdown(_ value: Int32) -> Bool {
    var v = value
    let result = sysctlbyname(
        "kern.suspend_cluster_powerdown",
        nil,
        nil,
        &v,
        MemoryLayout<Int32>.size
    )
    guard result == 0 else {
        fputs("[helper] kern.suspend_cluster_powerdown write \(value) failed: \(String(cString: strerror(errno)))\n", stderr)
        return false
    }
    guard readSuspendClusterPowerdown() == value else {
        fputs("[helper] kern.suspend_cluster_powerdown verify failed for \(value)\n", stderr)
        return false
    }
    return true
}

// MARK: - CPU Fixed Frequency (ApplePMGR)

struct CPUDomainInfo {
    let name: String
    let id: UInt8
    let states: [Int64]
}

struct CPUClusterInfo {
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

func cpuClusters() -> [CPUClusterInfo] {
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

func cpuDomainOnline(name: String, clusters: [CPUClusterInfo]) -> Bool? {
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

func cpuDomainInfos() -> [CPUDomainInfo] {
    var result: [CPUDomainInfo] = []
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
            result.append(CPUDomainInfo(name: name, id: id, states: states))
        }
    }
    return result
}

private func cpuFixedFreqKey(_ domain: String) -> String {
    "ApplePMGR\(domain)FixedFreq"
}

func cpuReadFixedFreq(domain: String) -> Int64? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ApplePMGR"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }
    guard let unmanaged = IORegistryEntryCreateCFProperty(
        svc, cpuFixedFreqKey(domain) as CFString, kCFAllocatorDefault, 0
    ) else { return nil }
    let raw = unmanaged.takeRetainedValue()
    guard CFGetTypeID(raw) == CFNumberGetTypeID() else { return nil }
    var value: Int64 = 0
    guard CFNumberGetValue(raw as! CFNumber, .sInt64Type, &value) else { return nil }
    return value
}

func cpuSetFixedFreq(domain: String, mhz: Int64) -> (Bool, String) {
    guard readSuspendClusterPowerdown() == 1 else {
        return (false, "core parking is enabled; refusing to write \(domain) FixedFreq")
    }
    guard let info = cpuDomainInfos().first(where: { $0.name == domain }) else {
        return (false, "unknown CPU domain \(domain)")
    }
    guard !info.states.isEmpty else {
        return (false, "no P-state table for \(domain)")
    }
    let minMHz = info.states.first!
    let maxMHz = info.states.last!
    if mhz != 0 && (mhz < minMHz || mhz > maxMHz) {
        return (false, "\(mhz) MHz outside \(domain) range \(minMHz)...\(maxMHz)")
    }
    let selected: Int64
    if mhz == 0 {
        selected = 0
    } else {
        selected = info.states.first(where: { $0 >= mhz }) ?? maxMHz
    }
    let clusters = cpuClusters()
    guard let online = cpuDomainOnline(name: domain, clusters: clusters) else {
        return (false, "\(domain) cluster state unknown; refusing to write")
    }
    guard online else {
        return (false, "\(domain) cluster is offline; refusing to write")
    }
    guard let down = IOReportCPU.isDomainDown(domain) else {
        return (false, "\(domain) IOReport state unknown; refusing to write")
    }
    guard !down else {
        return (false, "\(domain) cluster is in DOWN; refusing to write")
    }
    guard readSuspendClusterPowerdown() == 1 else {
        return (false, "core parking was re-enabled; refusing to write \(domain) FixedFreq")
    }
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ApplePMGR"))
    guard svc != 0 else { return (false, "no ApplePMGR service") }
    defer { IOObjectRelease(svc) }
    let key = cpuFixedFreqKey(domain)
    let dict: [String: Any] = [key: mhz]
    let kr = IORegistryEntrySetCFProperties(svc, dict as CFDictionary)
    guard kr == KERN_SUCCESS else {
        return (false, "\(key) write failed 0x\(String(kr, radix: 16))")
    }
    let back = cpuReadFixedFreq(domain: domain)
    if mhz == 0 {
        if back == nil || back == 0 {
            return (true, "\(domain) auto")
        }
        return (false, "\(domain) restore mismatch: reads \(back ?? -1) MHz")
    }
    guard let back, back == selected else {
        let readback = back.map { String($0) } ?? "absent"
        return (false, "\(key) verify mismatch: wrote \(mhz) MHz, selected \(selected), reads \(readback)")
    }
    return (true, "\(domain) pinned \(selected) MHz")
}

func restoreAllCPUFixedFreq() -> Bool {
    guard readSuspendClusterPowerdown() == 1 else {
        fputs("[helper] skipping CPU restore: core parking is enabled\n", stderr)
        return false
    }
    var ok = true
    for info in cpuDomainInfos() {
        let clusters = cpuClusters()
        guard let online = cpuDomainOnline(name: info.name, clusters: clusters), online else {
            let current = cpuReadFixedFreq(domain: info.name)
            if current != 0 {
                fputs("[helper] cannot restore \(info.name): cluster offline/unknown and FixedFreq=\(current.map(String.init) ?? "unknown")\n", stderr)
                ok = false
            } else {
                fputs("[helper] skipping \(info.name) restore: cluster offline/unknown and FixedFreq=0\n", stderr)
            }
            continue
        }
        let (success, _) = cpuSetFixedFreq(domain: info.name, mhz: 0)
        if !success { ok = false }
    }
    return ok
}

func setCoreParkingDisabled(_ disabled: Bool) -> (Bool, String) {
    if disabled {
        if readSuspendClusterPowerdown() == 1 {
            return (true, "core parking already disabled")
        }
        guard setSuspendClusterPowerdown(1) else {
            return (false, "could not disable core parking")
        }
        return (true, "core parking disabled")
    }
    if readSuspendClusterPowerdown() == 0 {
        let pinned = cpuDomainInfos().filter { (cpuReadFixedFreq(domain: $0.name) ?? 0) != 0 }
        if pinned.isEmpty {
            return (true, "core parking already enabled")
        }
        fputs("[helper] core parking already enabled but FixedFreq remains set for \(pinned.map { $0.name }.joined(separator: ",")); temporarily disabling core parking to restore\n", stderr)
        guard setSuspendClusterPowerdown(1) else {
            return (false, "core parking already enabled but FixedFreq pins remain; could not disable core parking to restore")
        }
        guard restoreAllCPUFixedFreq() else {
            return (false, "could not restore CPU frequency; core parking left disabled")
        }
        guard setSuspendClusterPowerdown(0) else {
            return (false, "could not re-enable core parking")
        }
        return (true, "core parking enabled and CPU frequency restored")
    }
    guard restoreAllCPUFixedFreq() else {
        return (false, "could not restore CPU frequency; core parking left disabled")
    }
    guard setSuspendClusterPowerdown(0) else {
        return (false, "could not enable core parking")
    }
    return (true, "core parking enabled")
}

let originalSuspendClusterPowerdown = readSuspendClusterPowerdown()
var suspendClusterPowerdownChangedByVolter = false

func currentClusterPowerdownSuspended() -> Bool? {
    readSuspendClusterPowerdown().map { $0 != 0 }
}

func platformStartup() {}

func platformCleanup() {
    let restored = restoreAllCPUFixedFreq()
    if suspendClusterPowerdownChangedByVolter, let original = originalSuspendClusterPowerdown {
        if restored || readSuspendClusterPowerdown() != 1 {
            _ = setSuspendClusterPowerdown(original)
        } else {
            fputs("[helper] CPU restore failed; leaving core parking disabled\n", stderr)
        }
    }
}

func handleSpecialArguments() {
    if CommandLine.arguments.contains("--cpu-status") {
        let suspend = readSuspendClusterPowerdown()
        print("suspend_cluster_powerdown=\(suspend.map(String.init) ?? "unknown") coreParkingDisabled=\(suspend == 1)")
        let clusters = cpuClusters()
        let downResidencies = IOReportCPU.downResidencies()
        for info in cpuDomainInfos() {
            let current = cpuReadFixedFreq(domain: info.name) ?? 0
            let states = info.states.map(String.init).joined(separator: ",")
            let online = cpuDomainOnline(name: info.name, clusters: clusters)
            let down = downResidencies?[info.name].map { $0 > 0 }
            let state: String
            if down == true {
                state = "down"
            } else if let online {
                state = online ? "online" : "offline"
            } else {
                state = "unknown"
            }
            print("\(info.name) current=\(current) state=\(state) states=[\(states)]")
        }
        exit(0)
    }
}

func handlePlatformRequest(fd: Int32, req: ApplyRequest) {
    if req.op == "setCoreParkingDisabled" {
        guard let disabled = req.enabled else {
            sendResponse(fd: fd, success: false, message: "missing enabled")
            return
        }
        let (ok, message) = setCoreParkingDisabled(disabled)
        if let original = originalSuspendClusterPowerdown {
            suspendClusterPowerdownChangedByVolter = readSuspendClusterPowerdown() != original
        }
        sendResponse(fd: fd, success: ok, message: message)
        return
    }
    if req.op == "setCPUFixedFreq" {
        guard let domain = req.cpuDomain, let mhz = req.cpuMHz else {
            sendResponse(fd: fd, success: false, message: "missing cpuDomain/cpuMHz")
            return
        }
        let (ok, message) = cpuSetFixedFreq(domain: domain, mhz: mhz)
        sendResponse(fd: fd, success: ok, message: message)
        return
    }
    if req.op == "restoreAllCPUFixedFreq" {
        let ok = restoreAllCPUFixedFreq()
        sendResponse(fd: fd, success: ok, message: ok ? "cpu restored" : "cpu restore failed")
        return
    }
    if req.op != nil {
        sendResponse(fd: fd, success: false, message: "unknown operation")
        return
    }
    sendResponse(fd: fd, success: false, message: "missing operation")
}

#elseif arch(x86_64)
// MARK: - Constants

let kAnVMSRClassName = "VoltageShiftAnVMSR"
let kSecureDir = "/Library/Application Support/Volter"
var didSetupSecureDir = false

// MARK: - IOKit MSR Struct (must match kext)

struct MSRInOut {
    var action: UInt32 = 0
    var msr: UInt32 = 0
    var param: UInt64 = 0
}

let kActionRDMSR: UInt32 = 0
let kActionWRMSR: UInt32 = 1

// MARK: - IOKit Helpers

func getService() -> io_service_t {
    var masterPort: mach_port_t = 0
    // IOMainPort is preferred on 12+, fallback to kIOMainPortDefault
    var ret = IOMainPort(mach_port_t(MACH_PORT_NULL), &masterPort)
    if ret != KERN_SUCCESS {
        ret = IOMainPort(kIOMainPortDefault, &masterPort)
        if ret != KERN_SUCCESS {
            fputs("[helper] IOMainPort failed: \(ret)\n", stderr)
            return 0
        }
    }
    var iter: io_iterator_t = 0
    ret = IOServiceGetMatchingServices(masterPort, IOServiceMatching(kAnVMSRClassName), &iter)
    if ret != KERN_SUCCESS {
        // not running is not an error - caller will load kext
        return 0
    }
    let service = IOIteratorNext(iter)
    IOObjectRelease(iter)
    if service == 0 { return 0 }
    // Optional path check
    var path = [CChar](repeating: 0, count: 512)
    _ = IORegistryEntryGetPath(service, kIOServicePlane, &path)
    return service
}

func kextStatIsLoaded() -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/kextstat")
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = Pipe()
    do {
        try task.run()
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        return out.contains("VoltageShift")
    } catch {
        return false
    }
}

func runProcess(_ path: String, _ args: [String]) -> (Int32, String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    let pipe = Pipe()
    let errPipe = Pipe()
    task.standardOutput = pipe
    task.standardError = errPipe
    do {
        try task.run()
        task.waitUntilExit()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        return (task.terminationStatus, out + err)
    } catch {
        return (-1, "\(error)")
    }
}

func helperResourcesDir() -> String {
    // Helper is at Volter.app/Contents/Resources/VolterHelper
    // Resources dir is parent of helper binary
    let execPath = CommandLine.arguments[0]
    let execURL = URL(fileURLWithPath: execPath)
    let dir = execURL.deletingLastPathComponent().path
    // If launched via xcode build dir (DerivedData), helper's dir may be Products dir, not Resources
    // Fallback: also check Bundle.main
    if FileManager.default.fileExists(atPath: dir + "/VoltageShift.kext") {
        return dir
    }
    if let bundleResources = Bundle.main.resourcePath, FileManager.default.fileExists(atPath: bundleResources + "/VoltageShift.kext") {
        return bundleResources
    }
    // Last fallback: try Volter.app Resources relative to exec
    // Helper in .../Volter.app/Contents/MacOS/VolterHelper? but we put in Resources
    return dir
}

func ensureSecureDir() -> Bool {
    // Fast path: already set up and kext still loaded + smc present -> no XProtect/kernelmanagerd work
    if didSetupSecureDir && kextStatIsLoaded() && FileManager.default.fileExists(atPath: kSecureDir + "/smc") && FileManager.default.fileExists(atPath: kSecureDir + "/VoltageShift.kext") {
        return true
    }
    let fm = FileManager.default
    let resourcesDir = helperResourcesDir()
    fputs("[helper] resourcesDir: \(resourcesDir)\n", stderr)
    // 1. mkdir -p secureDir
    do {
        try fm.createDirectory(atPath: kSecureDir, withIntermediateDirectories: true, attributes: [FileAttributeKey.posixPermissions: 0o755])
    } catch {
        fputs("[helper] mkdir failed: \(error)\n", stderr)
        return false
    }
    // 2. copy smc and kext only if missing (avoid rewriting kext bundle every Apply which triggers XProtect)
    let items: [(src: String, dst: String)] = [
        (resourcesDir + "/smc", kSecureDir + "/smc"),
        (resourcesDir + "/VoltageShift.kext", kSecureDir + "/VoltageShift.kext"),
    ]
    var didCopy = false
    for item in items {
        if fm.fileExists(atPath: item.dst) {
            // Already there from first setup — skip copy/chown to avoid XProtect scan
            continue
        }
        if fm.fileExists(atPath: item.src) {
            do {
                try fm.copyItem(atPath: item.src, toPath: item.dst)
                didCopy = true
            } catch {
                // cp -Rf for kext directory
                let (_, out) = runProcess("/bin/cp", ["-Rf", item.src, item.dst])
                if fm.fileExists(atPath: item.dst) {
                    didCopy = true
                } else {
                    fputs("[helper] copy \(item.src) -> \(item.dst) failed: \(error) \(out)\n", stderr)
                }
            }
        } else {
            fputs("[helper] source not found: \(item.src)\n", stderr)
            if !fm.fileExists(atPath: item.dst) && item.dst.contains("VoltageShift") {
                fputs("[helper] KEXT missing and source missing\n", stderr)
                return false
            }
        }
    }
    // 3. chown root:wheel and chmod 755 only if we copied something
    if didCopy {
        _ = runProcess("/usr/sbin/chown", ["-R", "root:wheel", kSecureDir])
        _ = runProcess("/bin/chmod", ["-R", "755", kSecureDir])
    }
    // 4. kext load if needed
    if !kextStatIsLoaded() {
        fputs("[helper] kext not loaded, loading...\n", stderr)
        // try kextutil first (more verbose, handles -r)
        let resDir = helperResourcesDir()
        var (status, out) = runProcess("/usr/bin/kextutil", ["-q", "-r", resDir, "-b", "com.sicreative.VoltageShift", kSecureDir + "/VoltageShift.kext"])
        if status != 0 {
            fputs("[helper] kextutil failed \(status) \(out), trying kextload\n", stderr)
            (status, out) = runProcess("/sbin/kextload", [kSecureDir + "/VoltageShift.kext"])
            fputs("[helper] kextload \(status) \(out)\n", stderr)
            if status != 0 {
                // Try fixing perms again and retry
                _ = runProcess("/usr/sbin/chown", ["-R", "root:wheel", kSecureDir + "/VoltageShift.kext"])
                _ = runProcess("/bin/chmod", ["-R", "755", kSecureDir + "/VoltageShift.kext"])
                (status, out) = runProcess("/sbin/kextload", [kSecureDir + "/VoltageShift.kext"])
                if status != 0 {
                    fputs("[helper] kextload retry failed \(status) \(out)\n", stderr)
                    // Don't return false yet - IOService may still appear after a moment
                }
            }
        } else {
            fputs("[helper] kextutil success\n", stderr)
        }
        // Wait a bit for service to appear
        for _ in 0..<10 {
            if getService() != 0 { break }
            usleep(200_000)
        }
    } else {
        fputs("[helper] kext already loaded\n", stderr)
    }
    didSetupSecureDir = true
    return true
}

// MARK: - MSR Operations via IOKit

func withIOConnection<T>(_ body: (io_connect_t) throws -> T) -> T? {
    let service = getService()
    if service == 0 {
        fputs("[helper] getService() returned 0, trying ensureSecureDir+load\n", stderr)
        if !ensureSecureDir() {
            return nil
        }
        // retry
        let service2 = getService()
        if service2 == 0 {
            fputs("[helper] still no service after load\n", stderr)
            return nil
        }
        var connect: io_connect_t = 0
        let ret = IOServiceOpen(service2, mach_task_self_, 0, &connect)
        IOObjectRelease(service2)
        if ret != KERN_SUCCESS {
            fputs("[helper] IOServiceOpen failed \(ret)\n", stderr)
            return nil
        }
        defer { IOServiceClose(connect) }
        do {
            return try body(connect)
        } catch {
            fputs("[helper] body error \(error)\n", stderr)
            return nil
        }
    }
    var connect: io_connect_t = 0
    let ret = IOServiceOpen(service, mach_task_self_, 0, &connect)
    IOObjectRelease(service)
    if ret != KERN_SUCCESS {
        fputs("[helper] IOServiceOpen failed \(ret)\n", stderr)
        return nil
    }
    defer { IOServiceClose(connect) }
    do {
        return try body(connect)
    } catch {
        fputs("[helper] body error \(error)\n", stderr)
        return nil
    }
}

func rdmsr(connect: io_connect_t, msr: UInt32) -> UInt64? {
    var input = MSRInOut(action: kActionRDMSR, msr: msr, param: 0)
    var output = MSRInOut()
    var outSize = MemoryLayout<MSRInOut>.size
    let ret = withUnsafePointer(to: &input) { inPtr in
        withUnsafeMutablePointer(to: &output) { outPtr in
            IOConnectCallStructMethod(connect, UInt32(kActionRDMSR),
                                      inPtr, MemoryLayout<MSRInOut>.size,
                                      outPtr, &outSize)
        }
    }
    if ret != KERN_SUCCESS {
        fputs("[helper] RDMSR 0x\(String(msr, radix:16)) failed \(ret)\n", stderr)
        return nil
    }
    return output.param
}

func wrmsr(connect: io_connect_t, msr: UInt32, value: UInt64) -> Bool {
    var input = MSRInOut(action: kActionWRMSR, msr: msr, param: value)
    var output = MSRInOut()
    var outSize = MemoryLayout<MSRInOut>.size
    let ret = withUnsafePointer(to: &input) { inPtr in
        withUnsafeMutablePointer(to: &output) { outPtr in
            IOConnectCallStructMethod(connect, UInt32(kActionWRMSR),
                                      inPtr, MemoryLayout<MSRInOut>.size,
                                      outPtr, &outSize)
        }
    }
    if ret != KERN_SUCCESS {
        fputs("[helper] WRMSR 0x\(String(msr, radix:16))=0x\(String(value, radix:16)) failed \(ret)\n", stderr)
        return false
    }
    return true
}

func setTurbo(enable: Bool) -> Bool {
    guard let ok = withIOConnection({ connect -> Bool in
        guard let val = rdmsr(connect: connect, msr: 0x1a0) else { return false }
        let isDisabled = ((val >> 38) & 0x1) == 1
        fputs("[helper] current turbo disabled=\(isDisabled) val=0x\(String(val, radix:16))\n", stderr)
        var newVal = val
        if enable {
            newVal &= ~((UInt64(1) << 38))
        } else {
            newVal |= (UInt64(1) << 38)
        }
        if newVal == val {
            fputs("[helper] turbo already \(enable ? "enabled" : "disabled")\n", stderr)
            return true
        }
        return wrmsr(connect: connect, msr: 0x1a0, value: newVal)
    }) else { return false }
    return ok
}

func setPowerLimit(plWatts: Int) -> Bool {
    if plWatts <= 0 { return true } // 0 means don't touch
    guard plWatts >= 5 && plWatts <= 200 else {
        fputs("[helper] power limit out of range: \(plWatts)W\n", stderr)
        return false
    }
    let p1 = plWatts * 8
    let p2 = plWatts * 8 // Volter currently sets PL1=PL2
    guard let ok = withIOConnection({ connect -> Bool in
        guard let cur = rdmsr(connect: connect, msr: 0x610) else { return false }
        let p1cur = (cur & 0x7FFF)
        let p2cur = ((cur >> 32) & 0x7FFF)
        fputs("[helper] current PL1=\(p1cur/8)W PL2=\(p2cur/8)W raw=0x\(String(cur, radix:16))\n", stderr)
        if p1 < 5*8 || p2 < 5*8 {
            fputs("[helper] power too low\n", stderr)
            return false
        }
        var newVal = cur
        // Volter uses bits 0..14 and 32..46
        for i in 0..<15 {
            let bit: UInt64 = UInt64((p1 >> i) & 0x1)
            let mask: UInt64 = UInt64(1) << i
            if bit == 1 { newVal |= mask } else { newVal &= ~mask }
        }
        for i in 32..<47 {
            let p2bit = (p2 >> (i-32)) & 0x1
            let mask: UInt64 = UInt64(1) << i
            if p2bit == 1 { newVal |= mask } else { newVal &= ~mask }
        }
        fputs("[helper] write 0x610 0x\(String(newVal, radix:16)) (was 0x\(String(cur, radix:16)))\n", stderr)
        return wrmsr(connect: connect, msr: 0x610, value: newVal)
    }) else { return false }
    return ok
}

// MARK: - SMC / pmset via Process (helper is root, so no sudo needed)

func fanSpeedToHex(_ rpm: Int) -> String {
    let f = Float(rpm)
    let bits = f.bitPattern
    let b0 = UInt8(bits & 0xFF)
    let b1 = UInt8((bits >> 8) & 0xFF)
    let b2 = UInt8((bits >> 16) & 0xFF)
    let b3 = UInt8((bits >> 24) & 0xFF)
    return String(format: "%02x%02x%02x%02x", b0, b1, b2, b3)
}

func setFan(rpm: Int) -> Bool {
    guard rpm >= 0 && rpm <= 9000 else {
        fputs("[helper] fan speed out of range: \(rpm)\n", stderr)
        return false
    }
    let smcPath = kSecureDir + "/smc"
    var path = smcPath
    if !FileManager.default.fileExists(atPath: path) {
        // fallback to bundled smc in resources dir
        path = helperResourcesDir() + "/smc"
    }
    if !FileManager.default.fileExists(atPath: path) {
        fputs("[helper] smc not found at \(path)\n", stderr)
        return false
    }
    if rpm > 0 {
        let hex = fanSpeedToHex(rpm)
        let (s1, o1) = runProcess(path, ["-k", "F0Md", "-w", "01"])
        fputs("[helper] smc F0Md 01 -> \(s1) \(o1)\n", stderr)
        let (s2, o2) = runProcess(path, ["-k", "F0Tg", "-w", hex])
        fputs("[helper] smc F0Tg \(hex) -> \(s2) \(o2)\n", stderr)
        return s1 == 0 && s2 == 0
    } else {
        let (s, o) = runProcess(path, ["-k", "F0Md", "-w", "00"])
        fputs("[helper] smc F0Md 00 -> \(s) \(o)\n", stderr)
        return s == 0
    }
}

func currentClusterPowerdownSuspended() -> Bool? { nil }

func platformStartup() {
    if !ensureSecureDir() {
        fputs("[helper] ensureSecureDir failed at startup (will retry per request)\n", stderr)
    }
}

func platformCleanup() {}

func handleSpecialArguments() {}

func handlePlatformRequest(fd: Int32, req: ApplyRequest) {
    if req.op != nil {
        sendResponse(fd: fd, success: false, message: "unknown operation")
        return
    }
    fputs("[helper] apply turbo=\(String(describing:req.turbo)) power=\(String(describing:req.powerLimit)) fan=\(String(describing:req.fanSpeed))\n", stderr)
    if !ensureSecureDir() {
        sendResponse(fd: fd, success: false, message: "secure dir setup failed")
        return
    }
    var success = true
    var messages: [String] = []
    if let turbo = req.turbo {
        let ok = setTurbo(enable: turbo)
        success = success && ok
        messages.append("turbo=\(ok)")
    }
    if let pl = req.powerLimit, pl > 0 {
        guard pl.isFinite, pl >= 5, pl <= 200 else {
            sendResponse(fd: fd, success: false, message: "power limit out of range")
            return
        }
        let ok = setPowerLimit(plWatts: Int(pl))
        success = success && ok
        messages.append("power=\(ok)")
    }
    if let fan = req.fanSpeed {
        guard fan.isFinite, fan >= 0, fan <= 9000 else {
            sendResponse(fd: fd, success: false, message: "fan speed out of range")
            return
        }
        let ok = setFan(rpm: Int(fan))
        success = success && ok
        messages.append("fan=\(ok)")
    }
    sendResponse(fd: fd, success: success, message: messages.joined(separator: ", "))
}

#endif

// MARK: - Socket helpers

func writeAll(fd: Int32, data: Data) -> Bool {
    var written = 0
    let total = data.count
    if total == 0 { return true }
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
        guard let base = raw.baseAddress else { return false }
        while written < total {
            let n = write(fd, base.advanced(by: written), total - written)
            if n <= 0 { return false }
            written += n
        }
        return true
    }
}

func readAll(fd: Int32, count: Int) -> Data? {
    var buf = Data(count: count)
    var readSoFar = 0
    let ok = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
        guard let base = raw.baseAddress else { return false }
        while readSoFar < count {
            let n = read(fd, base.advanced(by: readSoFar), count - readSoFar)
            if n <= 0 { return false }
            readSoFar += n
        }
        return true
    }
    return ok ? buf : nil
}

func writeFrame(fd: Int32, data: Data) -> Bool {
    var lenBE = UInt32(data.count).bigEndian
    let lenData = withUnsafeBytes(of: &lenBE) { Data($0) }
    if !writeAll(fd: fd, data: lenData) { return false }
    if data.count > 0 && !writeAll(fd: fd, data: data) { return false }
    return true
}

func readFrame(fd: Int32) -> Data? {
    guard let lenData = readAll(fd: fd, count: 4) else { return nil }
    let len = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    if len > 1024 * 1024 { return nil }
    if len == 0 { return Data() }
    return readAll(fd: fd, count: Int(len))
}

func sendResponse(fd: Int32, success: Bool, message: String) {
    let power = powerPolicy.status()
    let resp = ApplyResponse(
        success: success,
        message: message,
        sleepDisabled: power.disableSleep,
        stealthEnabled: power.stealth,
        clusterPowerdownSuspended: currentClusterPowerdownSuspended()
    )
    if let data = try? JSONEncoder().encode(resp) {
        _ = writeFrame(fd: fd, data: data)
    }
    fputs("[helper] done success=\(success) \(message)\n", stderr)
}

func handleClient(fd: Int32, req: ApplyRequest) {
    if req.op == "setDisableSleep" {
        guard let enabled = req.enabled else {
            sendResponse(fd: fd, success: false, message: "missing enabled")
            return
        }
        let (status, error) = powerPolicy.setDisableSleep(enabled)
        if let error {
            sendResponse(fd: fd, success: false, message: error)
        } else {
            sendResponse(
                fd: fd,
                success: true,
                message: status.disableSleep ? "sleep disabled" : "sleep enabled"
            )
        }
        return
    }
    if req.op == "setStealth" {
        guard let enabled = req.enabled else {
            sendResponse(fd: fd, success: false, message: "missing enabled")
            return
        }
        let (_, error) = powerPolicy.setStealth(enabled)
        if let error {
            sendResponse(fd: fd, success: false, message: error)
        } else {
            sendResponse(
                fd: fd,
                success: true,
                message: enabled ? "stealth enabled" : "stealth disabled"
            )
        }
        return
    }
    handlePlatformRequest(fd: fd, req: req)
}

// MARK: - Main

func printUsage() {
    fputs("Usage: VolterHelper --daemon --ppid <pid> --socket <path> (--token <token> | --token-file <path>) --uid <uid> --gid <gid>\n", stderr)
}

var socketPath: String?
var ppid: Int32 = 0
var token: String?
var tokenFile: String?
var expectedUID: uid_t = 0
var expectedGID: gid_t = 0
var hasUID = false
var hasGID = false

var idx = 1
while idx < CommandLine.arguments.count {
    let arg = CommandLine.arguments[idx]
    switch arg {
    case "--daemon": break
    case "--ppid":
        idx += 1; if idx < CommandLine.arguments.count { ppid = Int32(CommandLine.arguments[idx]) ?? 0 }
    case "--socket":
        idx += 1; if idx < CommandLine.arguments.count { socketPath = CommandLine.arguments[idx] }
    case "--token":
        idx += 1; if idx < CommandLine.arguments.count { token = CommandLine.arguments[idx] }
    case "--token-file":
        idx += 1; if idx < CommandLine.arguments.count { tokenFile = CommandLine.arguments[idx] }
    case "--uid":
        idx += 1; if idx < CommandLine.arguments.count, let value = UInt32(CommandLine.arguments[idx]) {
            expectedUID = uid_t(value)
            hasUID = true
        }
    case "--gid":
        idx += 1; if idx < CommandLine.arguments.count, let value = UInt32(CommandLine.arguments[idx]) {
            expectedGID = gid_t(value)
            hasGID = true
        }
    default: break
    }
    idx += 1
}

handleSpecialArguments()

guard let sockPath = socketPath, !sockPath.isEmpty, hasUID, hasGID else {
    printUsage()
    exit(1)
}
if ppid == 0 { ppid = getppid() }

let sockDir = (sockPath as NSString).deletingLastPathComponent
let expectedToken: String
if let tokenFile {
    let tokenDir = (tokenFile as NSString).deletingLastPathComponent
    guard tokenDir == sockDir else {
        fputs("[helper] token file must be in socket directory\n", stderr)
        exit(1)
    }
    var tokenStat = stat()
    guard lstat(tokenFile, &tokenStat) == 0,
          (tokenStat.st_mode & S_IFMT) == S_IFREG,
          tokenStat.st_uid == expectedUID,
          (tokenStat.st_mode & 0o777) == 0o600 else {
        fputs("[helper] token file has unexpected owner, type, or permissions\n", stderr)
        exit(1)
    }
    guard let contents = try? String(contentsOfFile: tokenFile, encoding: .utf8) else {
        fputs("[helper] could not read token file\n", stderr)
        exit(1)
    }
    expectedToken = contents.trimmingCharacters(in: .whitespacesAndNewlines)
    unlink(tokenFile)
} else {
    expectedToken = token ?? ""
}
guard !expectedToken.isEmpty else {
    printUsage()
    exit(1)
}

var globalSocketPathForCleanup = sockPath
func cleanupAndExit(_ code: Int32) -> Never {
    platformCleanup()
    powerPolicy.cleanup()
    unlink(globalSocketPathForCleanup)
    exit(code)
}

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

var sockDirStat = stat()
if lstat(sockDir, &sockDirStat) == 0 {
    guard (sockDirStat.st_mode & S_IFMT) == S_IFDIR,
          sockDirStat.st_uid == expectedUID,
          (sockDirStat.st_mode & 0o777) == 0o700 else {
        fputs("[helper] socket directory has unexpected owner or permissions: \(sockDir)\n", stderr)
        exit(1)
    }
} else {
    do {
        try FileManager.default.createDirectory(atPath: sockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
        fputs("[helper] mkdir sockDir failed \(error)\n", stderr)
        exit(1)
    }
    if chmod(sockDir, 0o700) != 0 {
        perror("chmod sockDir")
        exit(1)
    }
    if geteuid() == 0 {
        if chown(sockDir, expectedUID, expectedGID) != 0 {
            perror("chown sockDir")
            exit(1)
        }
    } else if geteuid() != expectedUID {
        fputs("[helper] cannot chown socket directory as non-root\n", stderr)
        exit(1)
    }
}

if FileManager.default.fileExists(atPath: sockPath) {
    let probe = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    strncpy(&addr.sun_path.0, sockPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)
    let ret = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(probe, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    close(probe)
    if ret == 0 {
        fputs("[helper] another helper already running at \(sockPath), exiting\n", stderr)
        exit(0)
    } else {
        fputs("[helper] stale socket found, removing \(sockPath)\n", stderr)
        unlink(sockPath)
    }
}

let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
if listenFD < 0 { perror("socket"); exit(1) }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
strncpy(&addr.sun_path.0, sockPath, MemoryLayout.size(ofValue: addr.sun_path) - 1)
let bindRet = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
if bindRet != 0 { perror("bind"); close(listenFD); exit(1) }
if geteuid() == 0 {
    if chown(sockPath, expectedUID, expectedGID) != 0 {
        perror("chown")
        close(listenFD)
        exit(1)
    }
} else if geteuid() != expectedUID {
    fputs("[helper] cannot chown socket as non-root\n", stderr)
    close(listenFD)
    exit(1)
}
if chmod(sockPath, 0o600) != 0 { perror("chmod"); close(listenFD); exit(1) }
if listen(listenFD, 5) != 0 { perror("listen"); close(listenFD); exit(1) }

fputs("[helper] listening on \(sockPath) ppid=\(ppid) token=***\n", stderr)

let clamshellResult = clamshellObserver.start()
powerPolicy.setClamshellObserverAvailable(clamshellResult == KERN_SUCCESS)
if clamshellResult != KERN_SUCCESS {
    fputs("[helper] clamshell observer unavailable: 0x\(String(clamshellResult, radix: 16))\n", stderr)
}

platformStartup()

DispatchQueue.global(qos: .background).async {
    while true {
        if kill(ppid, 0) != 0 {
            fputs("[helper] parent \(ppid) died, cleaning up\n", stderr)
            cleanupAndExit(0)
        }
        sleep(1)
    }
}

while true {
    let clientFD = accept(listenFD, nil, nil)
    if clientFD < 0 {
        if errno == EINTR { continue }
        perror("accept")
        continue
    }
    var uid: uid_t = 0
    var gid: gid_t = 0
    if getpeereid(clientFD, &uid, &gid) != 0 {
        fputs("[helper] getpeereid failed\n", stderr)
        close(clientFD)
        continue
    }
    if uid != expectedUID && uid != 0 {
        fputs("[helper] rejecting peer uid=\(uid) gid=\(gid)\n", stderr)
        close(clientFD)
        continue
    }
    var tv = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    DispatchQueue.global().async {
        defer { close(clientFD) }
        guard let data = readFrame(fd: clientFD) else {
            fputs("[helper] readFrame failed\n", stderr)
            return
        }
        let decoder = JSONDecoder()
        guard let req = try? decoder.decode(ApplyRequest.self, from: data) else {
            fputs("[helper] decode failed \(String(data: data, encoding: .utf8) ?? "")\n", stderr)
            sendResponse(fd: clientFD, success: false, message: "invalid json")
            return
        }
        if req.token != expectedToken {
            fputs("[helper] token mismatch\n", stderr)
            sendResponse(fd: clientFD, success: false, message: "token mismatch")
            return
        }
        if req.op == "exit" {
            sendResponse(fd: clientFD, success: true, message: "bye")
            fputs("[helper] exit requested\n", stderr)
            cleanupAndExit(0)
        }
        handleClient(fd: clientFD, req: req)
    }
}
