import Foundation
import IOKit
import IOKit.pwr_mgt
import Darwin

// MARK: - Power policy

private let clamshellMessageID: UInt32 = 0xe003_4100

func readSleepDisabled() -> Bool? {
    let service = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceNameMatching("IOPMrootDomain")
    )
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }

    guard let unmanaged = IORegistryEntryCreateCFProperty(
        service,
        "SleepDisabled" as CFString,
        kCFAllocatorDefault,
        0
    ) else { return nil }

    let value = unmanaged.takeRetainedValue()
    guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return CFBooleanGetValue(value as! CFBoolean)
}

func readClamshellClosed() -> Bool? {
    let service = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceNameMatching("IOPMrootDomain")
    )
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }

    guard let unmanaged = IORegistryEntryCreateCFProperty(
        service,
        "AppleClamshellState" as CFString,
        kCFAllocatorDefault,
        0
    ) else { return nil }

    let value = unmanaged.takeRetainedValue()
    guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return CFBooleanGetValue(value as! CFBoolean)
}

func runPmset(_ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = arguments

    let output = Pipe()
    process.standardOutput = output
    process.standardError = output

    do {
        try process.run()
    } catch {
        return "failed to launch pmset: \(error.localizedDescription)"
    }

    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "pmset exited with status \(process.terminationStatus)" : text
    }
    return nil
}

final class PowerPolicyController {
    struct Status {
        let disableSleep: Bool
        let stealth: Bool
    }

    private let lock = NSLock()
    private var disableSleepEnabled: Bool
    private var stealthEnabled = false
    private var ownsSleepDisabled = false
    private var clamshellObserverAvailable = false
    private var lastLidClosed: Bool?
    /// Held for the whole disable-sleep session. Prevents the idle display
    /// timer from firing (keeps the compositor/framebuffer alive for UI
    /// work) and, while held, the system cannot idle-sleep either.
    /// Auto-released by the OS if the helper dies — no restore needed.
    private var displayAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    init() {
        disableSleepEnabled = readSleepDisabled() ?? false
    }

    func status() -> Status {
        lock.lock()
        defer { lock.unlock() }
        if let actual = readSleepDisabled(), actual != disableSleepEnabled {
            disableSleepEnabled = actual
        }
        return Status(
            disableSleep: disableSleepEnabled,
            stealth: stealthEnabled
        )
    }

    func setDisableSleep(_ enabled: Bool) -> (Status, String?) {
        lock.lock()
        defer { lock.unlock() }

        if enabled {
            guard let wasAlreadyDisabled = readSleepDisabled() else {
                return (statusLocked(), "Unable to read SleepDisabled")
            }
            if !wasAlreadyDisabled {
                if let error = runPmset(["-a", "disablesleep", "1"]) {
                    return (statusLocked(), error)
                }
            }
            guard readSleepDisabled() == true else {
                return (statusLocked(), "SleepDisabled did not become true")
            }
            disableSleepEnabled = true
            if !wasAlreadyDisabled { ownsSleepDisabled = true }
            // Keep the display (and therefore the compositor) awake for the
            // session. Soft-fail: disablesleep alone still protects system
            // sleep; a missing display assertion is logged, not fatal.
            ensureDisplayAssertionLocked()
        } else {
            stealthEnabled = false
            releaseDisplayAssertionLocked()
            if readSleepDisabled() == false {
                disableSleepEnabled = false
                ownsSleepDisabled = false
                return (statusLocked(), nil)
            }
            if let error = runPmset(["-a", "disablesleep", "0"]) {
                return (statusLocked(), error)
            }
            guard readSleepDisabled() == false else {
                return (statusLocked(), "SleepDisabled did not become false")
            }
            disableSleepEnabled = false
            ownsSleepDisabled = false
        }
        return (statusLocked(), nil)
    }

    func setClamshellObserverAvailable(_ available: Bool) {
        lock.lock()
        clamshellObserverAvailable = available
        if !available { stealthEnabled = false }
        lock.unlock()
    }

    func setStealth(_ enabled: Bool) -> (Status, String?) {
        lock.lock()
        defer { lock.unlock() }

        if enabled {
            guard clamshellObserverAvailable else {
                stealthEnabled = false
                return (statusLocked(), "Clamshell monitoring is unavailable")
            }
            if let actual = readSleepDisabled() {
                disableSleepEnabled = actual
            }
            guard disableSleepEnabled, readSleepDisabled() == true else {
                stealthEnabled = false
                return (statusLocked(), "Disable Sleep must be enabled first")
            }
        }
        stealthEnabled = enabled
        return (statusLocked(), nil)
    }

    func primeClamshellState(_ closed: Bool) {
        lock.lock()
        lastLidClosed = closed
        lock.unlock()
    }

    func handleClamshellClosed(_ closed: Bool) {
        lock.lock()
        defer { lock.unlock() }

        let wasClosed = lastLidClosed ?? false
        lastLidClosed = closed
        guard stealthEnabled else { return }

        if closed {
            // Steady-state: keep the existing policy armed. The app locks
            // the screen on the next open event; the helper must NOT toggle
            // disablesleep here — that cycle destabilizes wake on Apple Silicon.
            guard !wasClosed else { return }
            if readSleepDisabled() != true {
                fputs("[helper] stealth sleep override lost on lid close\n", stderr)
            }
            ensureDisplayAssertionLocked()
            return
        }

        // Lid opened: the app performs the screen lock (private SAC API with
        // displaysleepnow fallback). The system stays awake so remote
        // sessions survive — no disablesleep toggle, no sleepnow.
        guard wasClosed else { return }
        fputs("[helper] stealth lid opened, lock handled app-side\n", stderr)
    }

    func cleanup() {
        lock.lock()
        defer { lock.unlock() }

        stealthEnabled = false
        releaseDisplayAssertionLocked()
        if ownsSleepDisabled {
            if let error = runPmset(["-a", "disablesleep", "0"]) {
                fputs("[helper] cleanup failed to re-enable sleep: \(error)\n", stderr)
            }
        }
        ownsSleepDisabled = false
        disableSleepEnabled = readSleepDisabled() ?? false
    }

    /// Take the display assertion if not already held. Lock must be held.
    private func ensureDisplayAssertionLocked() {
        guard displayAssertionID == IOPMAssertionID(kIOPMNullAssertionID) else { return }
        var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Volter keep display awake for UI testing" as CFString,
            &assertionID
        )
        guard result == kIOReturnSuccess else {
            fputs("[helper] display assertion failed: 0x\(String(result, radix: 16))\n", stderr)
            return
        }
        displayAssertionID = assertionID
        fputs("[helper] display assertion held\n", stderr)
    }

    /// Release the display assertion if held. Lock must be held.
    private func releaseDisplayAssertionLocked() {
        guard displayAssertionID != IOPMAssertionID(kIOPMNullAssertionID) else { return }
        let result = IOPMAssertionRelease(displayAssertionID)
        if result != kIOReturnSuccess {
            fputs("[helper] display assertion release failed: 0x\(String(result, radix: 16))\n", stderr)
        }
        displayAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    }

    private func statusLocked() -> Status {
        Status(
            disableSleep: disableSleepEnabled,
            stealth: stealthEnabled
        )
    }
}

final class ClamshellObserver {
    private let policy: PowerPolicyController
    private let queue = DispatchQueue(label: "VolterHelper.Clamshell", qos: .userInitiated)
    private var port: OpaquePointer?
    private var notification: io_object_t = IO_OBJECT_NULL

    private let callback: IOServiceInterestCallback = { refCon, _, messageType, messageArgument in
        guard messageType == clamshellMessageID, let refCon else { return }
        let observer = Unmanaged<ClamshellObserver>
            .fromOpaque(refCon)
            .takeUnretainedValue()
        let bits = messageArgument.map { UInt(bitPattern: $0) } ?? 0
        observer.policy.handleClamshellClosed(
            (bits & UInt(kClamshellStateBit)) != 0
        )
    }

    init(policy: PowerPolicyController) {
        self.policy = policy
    }

    func start() -> IOReturn {
        guard port == nil else { return KERN_ALREADY_IN_SET }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            return kIOReturnNoMemory
        }
        self.port = port
        IONotificationPortSetDispatchQueue(port, queue)

        let root = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPMrootDomain")
        )
        guard root != IO_OBJECT_NULL else {
            IONotificationPortDestroy(port)
            self.port = nil
            return kIOReturnNotFound
        }
        defer { IOObjectRelease(root) }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = IOServiceAddInterestNotification(
            port,
            root,
            kIOGeneralInterest,
            callback,
            context,
            &notification
        )
        if result != KERN_SUCCESS {
            IONotificationPortDestroy(port)
            self.port = nil
            return result
        }

        // Register first, then take one snapshot on the same delivery queue.
        queue.sync {
            if let initialClosed = readClamshellClosed() {
                self.policy.primeClamshellState(initialClosed)
            }
        }
        return result
    }
}

let powerPolicy = PowerPolicyController()
let clamshellObserver = ClamshellObserver(policy: powerPolicy)

