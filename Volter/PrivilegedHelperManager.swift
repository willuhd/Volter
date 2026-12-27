//
//  PrivilegedHelperManager.swift
//  Volter
//
//  Shared helper client: socket framing, helper launch, sleep/stealth policy,
//  and platform-specific helper operations.
//

import Foundation
import AppKit
import Darwin

final class PrivilegedHelperManager {
    static let shared = PrivilegedHelperManager()

    private let token: String
    private let socketPath: String
    private let helperLock = NSLock()

    private init() {
        self.token = UUID().uuidString
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.socketPath = "\(home)/Library/Application Support/Volter/helper.sock"
    }

    private var socketDirectory: String {
        (socketPath as NSString).deletingLastPathComponent
    }

    private var tokenFilePath: String {
        (socketDirectory as NSString).appendingPathComponent("token")
    }

    private func ensureSocketDirectory() -> Bool {
        let dir = socketDirectory
        var st = stat()
        let exists = dir.withCString { lstat($0, &st) } == 0
        if exists {
            guard (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid(),
                  (st.st_mode & 0o777) == 0o700 else {
                print("[Volter] socket directory has unexpected owner or permissions: \(dir)")
                return false
            }
            return true
        }
        do {
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = dir.withCString { chmod($0, 0o700) }
            return true
        } catch {
            print("[Volter] could not create socket directory \(dir): \(error)")
            return false
        }
    }

    private func helperPath() -> String? {
        // 1. Inside app bundle Resources (production: after CopyFiles phase)
        if let p = Bundle.main.path(forResource: "VolterHelper", ofType: nil), FileManager.default.fileExists(atPath: p) {
            return p
        }
        // 2. Next to main executable (some configs)
        let exeDir = (Bundle.main.executablePath as NSString?)?.deletingLastPathComponent ?? ""
        let candidate2 = (exeDir as NSString).appendingPathComponent("VolterHelper")
        if FileManager.default.fileExists(atPath: candidate2) { return candidate2 }
        // 3. Resources sibling of executable: .../Volter.app/Contents/Resources/VolterHelper
        let candidate3 = ((exeDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("Resources/VolterHelper")
        if FileManager.default.fileExists(atPath: candidate3) { return candidate3 }
        // 4. DerivedData fallback for Debug (xcodebuild without copy phase)
        // Try to locate via xcode derived data - search common location
        // This lets `xcodebuild -scheme Volter` work even before CopyFiles is added
        if let derivedHelper = findDerivedHelper() { return derivedHelper }
        return nil
    }
    
    private func findDerivedHelper() -> String? {
        let fm = FileManager.default
        let derivedBase = "/Users/\(NSUserName())/Library/Developer/Xcode/DerivedData"
        guard let contents = try? fm.contentsOfDirectory(atPath: derivedBase) else { return nil }
        for entry in contents where entry.hasPrefix("Volter-") {
            let p = "\(derivedBase)/\(entry)/Build/Products/Debug/VolterHelper"
            if fm.fileExists(atPath: p) { return p }
            let p2 = "\(derivedBase)/\(entry)/Build/Products/Release/VolterHelper"
            if fm.fileExists(atPath: p2) { return p2 }
        }
        return nil
    }

    // MARK: - Socket helpers (must match VolterHelper's framing)
    
    private func writeAll(fd: Int32, data: Data) -> Bool {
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
    
    private func readAll(fd: Int32, count: Int) -> Data? {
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
    
    private func writeFrame(fd: Int32, data: Data) -> Bool {
        var lenBE = UInt32(data.count).bigEndian
        let lenData = withUnsafeBytes(of: &lenBE) { Data($0) }
        if !writeAll(fd: fd, data: lenData) { return false }
        if data.count > 0 && !writeAll(fd: fd, data: data) { return false }
        return true
    }
    
    private func readFrame(fd: Int32) -> Data? {
        guard let lenData = readAll(fd: fd, count: 4) else { return nil }
        let len = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        if len > 1024*1024 { return nil }
        if len == 0 { return Data() }
        return readAll(fd: fd, count: Int(len))
    }
    
    private func canConnect() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        strncpy(&addr.sun_path.0, path, MemoryLayout.size(ofValue: addr.sun_path)-1)
        let ret = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ret == 0 else { return false }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else {
            return false
        }
        return true
    }
    
    /// Returns whether the helper is already reachable without starting it.
    func isHelperRunning() -> Bool {
        canConnect()
    }

    private func waitForSocket(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if canConnect() { return true }
            usleep(100_000) // 0.1s
        }
        return false
    }

    private func executeAppleScript(_ source: String) -> String? {
        var errorMessage: String?
        let work = {
            var error: NSDictionary?
            if let appleScript = NSAppleScript(source: source) {
                let result = appleScript.executeAndReturnError(&error)
                if let err = error {
                    errorMessage = "\(err) result: \(result)"
                }
            } else {
                errorMessage = "NSAppleScript init failed"
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
        return errorMessage
    }

    @discardableResult
    func ensureHelper() -> Bool {
        if canConnect() { return true }
        helperLock.lock()
        defer { helperLock.unlock() }
        if canConnect() { return true }
        if FileManager.default.fileExists(atPath: socketPath) {
            try? FileManager.default.removeItem(atPath: socketPath)
        }
        guard ensureSocketDirectory() else { return false }
        guard let helper = helperPath() else {
            print("[Volter] VolterHelper not found in bundle or DerivedData. Add Copy Files phase.")
            return false
        }
        // Ensure helper is executable
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper)

        let ppid = getpid()
        let uid = getuid()
        let gid = getgid()
        let tokenPath = tokenFilePath
        try? FileManager.default.removeItem(atPath: tokenPath)
        guard FileManager.default.createFile(
            atPath: tokenPath,
            contents: Data(token.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            print("[Volter] could not write helper token file")
            return false
        }
        _ = tokenPath.withCString { chmod($0, 0o600) }
        // Escape single quotes in paths
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "'\\''") }
        let helperEsc = esc(helper)
        let sockEsc = esc(socketPath)
        let tokenPathEsc = esc(tokenPath)
        // Launch as root via AppleScript (one Touch ID prompt)
        let shellCommand = "'\(helperEsc)' --daemon --ppid \(ppid) --socket '\(sockEsc)' --token-file '\(tokenPathEsc)' --uid \(uid) --gid \(gid) > /dev/null 2>&1 &"
        let scriptEsc = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(scriptEsc)\" with administrator privileges"
        if let errorMessage = executeAppleScript(script) {
            print("[Volter] AppleScript error: \(errorMessage)")
            try? FileManager.default.removeItem(atPath: tokenPath)
            return false
        }
        // Wait for socket
        return waitForSocket(timeout: 2.0)
    }

    // MARK: - Public API

    struct HelperRequest: Codable {
        let token: String
        let op: String?
        let enabled: Bool?
        let cpuDomain: String?
        let cpuMHz: Int64?
        let turbo: Bool?
        let powerLimit: Double?
        let fanSpeed: Double?
    }

    struct HelperResponse: Codable {
        let success: Bool
        let message: String
        let sleepDisabled: Bool?
        let stealthEnabled: Bool?
        let clusterPowerdownSuspended: Bool?
    }

    struct PowerPolicyStatus {
        let sleepDisabled: Bool
        let stealthEnabled: Bool
    }

    func setDisableSleep(_ enabled: Bool) -> PowerPolicyStatus? {
        guard let resp = sendRequest(op: "setDisableSleep", enabled: enabled),
              resp.success,
              let sleepDisabled = resp.sleepDisabled,
              let stealthEnabled = resp.stealthEnabled else {
            return nil
        }
        return PowerPolicyStatus(
            sleepDisabled: sleepDisabled,
            stealthEnabled: stealthEnabled
        )
    }

    func setStealth(_ enabled: Bool) -> PowerPolicyStatus? {
        guard let resp = sendRequest(op: "setStealth", enabled: enabled),
              resp.success,
              let sleepDisabled = resp.sleepDisabled,
              let stealthEnabled = resp.stealthEnabled else {
            return nil
        }
        return PowerPolicyStatus(
            sleepDisabled: sleepDisabled,
            stealthEnabled: stealthEnabled
        )
    }

    #if arch(arm64)
    func setCoreParkingDisabled(_ disabled: Bool) -> Bool? {
        guard let resp = sendRequest(op: "setCoreParkingDisabled", enabled: disabled),
              resp.success else {
            return nil
        }
        return resp.clusterPowerdownSuspended
    }

    func setCPUFixedFreq(domain: String, mhz: Int64) -> Bool {
        guard let resp = sendRequest(op: "setCPUFixedFreq", cpuDomain: domain, cpuMHz: mhz) else {
            return false
        }
        return resp.success
    }

    func restoreAllCPUFixedFreq() -> Bool {
        guard let resp = sendRequest(op: "restoreAllCPUFixedFreq") else {
            return false
        }
        return resp.success
    }
    #elseif arch(x86_64)
    func apply(turbo: Bool, powerLimit: Double, fanSpeed: Double) -> Bool {
        guard let resp = sendRequest(
            turbo: turbo,
            powerLimit: powerLimit,
            fanSpeed: fanSpeed
        ) else {
            return false
        }
        return resp.success
    }
    #endif

    private func sendRequest(
        op: String? = nil,
        enabled: Bool? = nil,
        cpuDomain: String? = nil,
        cpuMHz: Int64? = nil,
        turbo: Bool? = nil,
        powerLimit: Double? = nil,
        fanSpeed: Double? = nil,
        timeout: TimeInterval = 10,
        ensure: Bool = true
    ) -> HelperResponse? {
        if ensure && !ensureHelper() { return nil }
        let req = HelperRequest(
            token: token,
            op: op,
            enabled: enabled,
            cpuDomain: cpuDomain,
            cpuMHz: cpuMHz,
            turbo: turbo,
            powerLimit: powerLimit,
            fanSpeed: fanSpeed
        )
        guard let reqData = try? JSONEncoder().encode(req) else { return nil }
        return send(reqData: reqData, timeout: timeout)
    }

    func terminateHelper() {
        // Best-effort exit; helper restores Volter-owned state and unlinks socket.
        if canConnect() {
            _ = sendRequest(op: "exit", timeout: 1.0, ensure: false)
        }
        // Clean stale socket and token files (helper will also unlink)
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: tokenFilePath)
    }

    private func send(reqData: Data, timeout: TimeInterval = 10) -> HelperResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        strncpy(&addr.sun_path.0, socketPath, MemoryLayout.size(ofValue: addr.sun_path)-1)
        let ret = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if ret != 0 {
            print("[Volter] connect failed \(String(cString: strerror(errno)))")
            return nil
        }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else {
            print("[Volter] refusing to send token to non-root helper socket")
            return nil
        }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if !writeFrame(fd: fd, data: reqData) {
            print("[Volter] writeFrame failed")
            return nil
        }
        guard let respData = readFrame(fd: fd) else {
            print("[Volter] readFrame failed")
            return nil
        }
        guard let resp = try? JSONDecoder().decode(HelperResponse.self, from: respData) else {
            print("[Volter] decode response failed \(String(data: respData, encoding: .utf8) ?? "")")
            return nil
        }
        if !resp.success {
            print("[Volter] helper error: \(resp.message)")
        }
        return resp
    }

    // For debugging
    func debugInfo() -> String {
        return "socket=\(socketPath) token=*** helper=\(helperPath() ?? "not found") canConnect=\(canConnect())"
    }
}
