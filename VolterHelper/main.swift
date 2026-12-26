//
//  main.swift
//  VolterHelper - Privileged helper daemon (runs as root)
//  Apple Silicon edition: CPU core-parking gate and FixedFreq pinning,
//  plus sleep/stealth policy. No kext, no MSR, no SMC writes.
//
//  Communicates via Unix Domain Socket with token auth.
//  One Touch ID per app launch. No Apple Developer certificate required.
//

import Foundation
import Dispatch
import IOKit
import IOKit.pwr_mgt
import Darwin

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
    if readSuspendClusterPowerdown() == 1 { return true }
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
            fputs("[helper] skipping \(info.name) restore: cluster offline/unknown\n", stderr)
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
        return (true, "core parking already enabled")
    }
    guard restoreAllCPUFixedFreq() else {
        return (false, "could not restore CPU frequency; core parking left disabled")
    }
    guard setSuspendClusterPowerdown(0) else {
        return (false, "could not enable core parking")
    }
    return (true, "core parking enabled")
}

// MARK: - JSON Protocol

struct ApplyRequest: Codable {
    let token: String
    let op: String? // "setDisableSleep" | "setStealth" | "setCoreParkingDisabled" | "setCPUFixedFreq" | "restoreAllCPUFixedFreq" | "exit"
    let enabled: Bool?
    let cpuDomain: String?
    let cpuMHz: Int64?
}

struct ApplyResponse: Codable {
    let success: Bool
    let message: String
    let sleepDisabled: Bool?
    let stealthEnabled: Bool?
    let clusterPowerdownSuspended: Bool?
}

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
    var success = false
    let ok = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
        guard let base = raw.baseAddress else { return false }
        while readSoFar < count {
            let n = read(fd, base.advanced(by: readSoFar), count - readSoFar)
            if n <= 0 { return false }
            readSoFar += n
        }
        return true
    }
    success = ok
    return success ? buf : nil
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
    if len > 1024*1024 { return nil }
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
        clusterPowerdownSuspended: readSuspendClusterPowerdown().map { $0 != 0 }
    )
    if let data = try? JSONEncoder().encode(resp) {
        _ = writeFrame(fd: fd, data: data)
    }
    fputs("[helper] done success=\(success) \(message)\n", stderr)
}

// MARK: - Main

func printUsage() {
    fputs("Usage: VolterHelper --daemon --ppid <pid> --socket <path> --token <token>\n", stderr)
}

var socketPath: String?
var ppid: Int32 = 0
var token: String?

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
    default: break
    }
    idx += 1
}

if CommandLine.arguments.contains("--cpu-status") {
    let suspend = readSuspendClusterPowerdown()
    print("suspend_cluster_powerdown=\(suspend.map(String.init) ?? "unknown") coreParkingDisabled=\(suspend == 1)")
    let clusters = cpuClusters()
    for info in cpuDomainInfos() {
        let current = cpuReadFixedFreq(domain: info.name) ?? 0
        let states = info.states.map(String.init).joined(separator: ",")
        let online = cpuDomainOnline(name: info.name, clusters: clusters)
        let state = online == nil ? "unknown" : (online! ? "online" : "offline")
        print("\(info.name) current=\(current) state=\(state) states=[\(states)]")
    }
    exit(0)
}

guard let sockPath = socketPath, !sockPath.isEmpty, let expectedToken = token, !expectedToken.isEmpty else {
    printUsage()
    exit(1)
}
if ppid == 0 { ppid = getppid() }

let originalSuspendClusterPowerdown = readSuspendClusterPowerdown()
var suspendClusterPowerdownChangedByVolter = false
if let original = originalSuspendClusterPowerdown {
    fputs("[helper] kern.suspend_cluster_powerdown=\(original) at startup\n", stderr)
} else {
    fputs("[helper] WARNING: unable to read kern.suspend_cluster_powerdown\n", stderr)
}

// Setup signal handler to clean up socket
var globalSocketPathForCleanup = sockPath
func cleanupAndExit(_ code: Int32) -> Never {
    // Restore every Volter-owned policy before removing the helper endpoint.
    _ = restoreAllCPUFixedFreq()
    if suspendClusterPowerdownChangedByVolter, let original = originalSuspendClusterPowerdown {
        _ = setSuspendClusterPowerdown(original)
    }
    powerPolicy.cleanup()
    unlink(globalSocketPathForCleanup)
    exit(code)
}
// Signal handling via parent watchdog; socket removed in cleanupAndExit
// Keep SIGTERM handler simple using Swift's signal with global var
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

// Remove stale socket if present and not in use
if FileManager.default.fileExists(atPath: sockPath) {
    // Try to connect - if success, another helper is alive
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

// Create and bind socket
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
if chmod(sockPath, 0o666) != 0 { perror("chmod") } // 0666 so user can connect (token protects)
if listen(listenFD, 5) != 0 { perror("listen"); close(listenFD); exit(1) }

fputs("[helper] listening on \(sockPath) ppid=\(ppid) token=\(expectedToken.prefix(6))***\n", stderr)

let clamshellResult = clamshellObserver.start()
powerPolicy.setClamshellObserverAvailable(clamshellResult == KERN_SUCCESS)
if clamshellResult != KERN_SUCCESS {
    fputs("[helper] clamshell observer unavailable: 0x\(String(clamshellResult, radix: 16))\n", stderr)
}

// Parent watchdog - exit when parent dies (cleanupAndExit restores the cap first)
DispatchQueue.global(qos: .background).async {
    while true {
        if kill(ppid, 0) != 0 {
            fputs("[helper] parent \(ppid) died, cleaning up\n", stderr)
            cleanupAndExit(0)
        }
        sleep(1)
    }
}

// Accept loop
while true {
    let clientFD = accept(listenFD, nil, nil)
    if clientFD < 0 {
        if errno == EINTR { continue }
        perror("accept")
        continue
    }
    // Peer credential check
    var uid: uid_t = 0
    var gid: gid_t = 0
    if getpeereid(clientFD, &uid, &gid) == 0 {
        if uid != getuid() && uid != 0 {
            fputs("[helper] peer uid=\(uid) gid=\(gid) (expected Volter user)\n", stderr)
        }
    }
    // Use timeout for read - set SO_RCVTIMEO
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
        // Token check
        if req.token != expectedToken {
            fputs("[helper] token mismatch\n", stderr)
            sendResponse(fd: clientFD, success: false, message: "token mismatch")
            return
        }
        // Exit command (restores CPU policy and core parking via cleanupAndExit)
        if req.op == "exit" {
            sendResponse(fd: clientFD, success: true, message: "bye")
            fputs("[helper] exit requested\n", stderr)
            cleanupAndExit(0)
        }
        // Core parking gate (kern.suspend_cluster_powerdown)
        if req.op == "setCoreParkingDisabled" {
            guard let disabled = req.enabled else {
                sendResponse(fd: clientFD, success: false, message: "missing enabled")
                return
            }
            let (ok, message) = setCoreParkingDisabled(disabled)
            if ok, let original = originalSuspendClusterPowerdown {
                suspendClusterPowerdownChangedByVolter = readSuspendClusterPowerdown() != original
            }
            sendResponse(fd: clientFD, success: ok, message: message)
            return
        }
        // CPU fixed-frequency lock (ApplePMGR%sFixedFreq)
        if req.op == "setCPUFixedFreq" {
            guard let domain = req.cpuDomain, let mhz = req.cpuMHz else {
                sendResponse(fd: clientFD, success: false, message: "missing cpuDomain/cpuMHz")
                return
            }
            let (ok, message) = cpuSetFixedFreq(domain: domain, mhz: mhz)
            sendResponse(fd: clientFD, success: ok, message: message)
            return
        }
        if req.op == "restoreAllCPUFixedFreq" {
            let ok = restoreAllCPUFixedFreq()
            sendResponse(fd: clientFD, success: ok, message: ok ? "cpu restored" : "cpu restore failed")
            return
        }
        // Disable Sleep policy
        if req.op == "setDisableSleep" {
            guard let enabled = req.enabled else {
                sendResponse(fd: clientFD, success: false, message: "missing enabled")
                return
            }
            let (status, error) = powerPolicy.setDisableSleep(enabled)
            if let error {
                sendResponse(fd: clientFD, success: false, message: error)
            } else {
                sendResponse(
                    fd: clientFD,
                    success: true,
                    message: status.disableSleep ? "sleep disabled" : "sleep enabled"
                )
            }
            return
        }
        // Stealth auto-sleep on lid reopen
        if req.op == "setStealth" {
            guard let enabled = req.enabled else {
                sendResponse(fd: clientFD, success: false, message: "missing enabled")
                return
            }
            let (_, error) = powerPolicy.setStealth(enabled)
            if let error {
                sendResponse(fd: clientFD, success: false, message: error)
            } else {
                sendResponse(
                    fd: clientFD,
                    success: true,
                    message: enabled ? "stealth enabled" : "stealth disabled"
                )
            }
            return
        }
        if req.op != nil {
            sendResponse(fd: clientFD, success: false, message: "unknown operation")
            return
        }
        sendResponse(fd: clientFD, success: false, message: "missing operation")
    }
}
