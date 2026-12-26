import Foundation
import IOKit
import Darwin

struct SleepPolicyStatus {
    let disableSleep: Bool
    let stealth: Bool
}

enum SleepPolicy {
    static func readDisableSleep() -> Bool? {
        let svc = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceNameMatching("IOPMrootDomain")
        )
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            svc,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        ) else { return nil }
        let value = unmanaged.takeRetainedValue()
        guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue(value as! CFBoolean)
    }

    static func setDisableSleep(_ enabled: Bool) -> SleepPolicyStatus? {
        if !enabled && readDisableSleep() == false
            && !PrivilegedHelperManager.shared.isHelperRunning() {
            return SleepPolicyStatus(disableSleep: false, stealth: false)
        }
        guard let status = PrivilegedHelperManager.shared.setDisableSleep(enabled) else {
            return nil
        }
        return SleepPolicyStatus(
            disableSleep: status.sleepDisabled,
            stealth: status.stealthEnabled
        )
    }

    static func setStealth(_ enabled: Bool) -> SleepPolicyStatus? {
        if !enabled && readDisableSleep() == false
            && !PrivilegedHelperManager.shared.isHelperRunning() {
            return SleepPolicyStatus(disableSleep: false, stealth: false)
        }
        guard let status = PrivilegedHelperManager.shared.setStealth(enabled) else {
            return nil
        }
        return SleepPolicyStatus(
            disableSleep: status.sleepDisabled,
            stealth: status.stealthEnabled
        )
    }
}
