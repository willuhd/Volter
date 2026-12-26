//
//  PowerManager.swift
//  Volter Intel
//

import Foundation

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
