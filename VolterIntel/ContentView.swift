//
//  ContentView.swift
//  Volter Intel
//

import SwiftUI
import AppKit

struct ContentView: View {
    @State private var turbo = false
    @State private var powerLimit: Double = 14.0
    @State private var fanSpeed: Double = 0
    @State private var disableSleep = false
    @State private var stealth = false

    @State private var baseTurbo = false
    @State private var basePowerLimit: Double = 14.0
    @State private var baseFanSpeed: Double = 0
    @State private var baseDisableSleep = false
    @State private var baseStealth = false

    @State private var showingSettings = false
    @State private var isApplying = false
    @State private var hasPendingChanges = false
    @State private var powerError: String? = nil

    private let mainBodyHeight: CGFloat = 64
    private let settingsBodyHeight: CGFloat = 44

    private var hasChanges: Bool {
        turbo != baseTurbo ||
        abs(powerLimit - basePowerLimit) > 0.001 ||
        abs(fanSpeed - baseFanSpeed) > 0.001 ||
        disableSleep != baseDisableSleep ||
        stealth != baseStealth
    }

    private var contentHeight: CGFloat {
        showingSettings ? 38 + settingsBodyHeight : 38 + mainBodyHeight
    }

    static var defaultContentHeight: CGFloat { 102 }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    if showingSettings {
                        AboutPanel(variant: "Intel")
                            .transition(.opacity)
                    } else {
                        intelHeaderControls
                            .transition(.opacity)
                    }

                    Spacer()

                    HeaderActionButton(
                        isApplying: isApplying,
                        showingSettings: showingSettings,
                        hasPendingChanges: hasPendingChanges
                    ) {
                        if showingSettings {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showingSettings = false
                            }
                        } else if hasPendingChanges {
                            applyChanges()
                        } else {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showingSettings = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .frame(width: 290, height: 24)
                .padding(.top, 12)

                HStack(alignment: .top, spacing: 0) {
                    mainBody
                        .frame(width: 290, height: mainBodyHeight)
                        .disabled(isApplying)

                    settingsBody
                        .frame(width: 290, height: settingsBodyHeight)
                }
                .frame(width: 580, height: max(mainBodyHeight, settingsBodyHeight), alignment: .topLeading)
                .offset(x: showingSettings ? -290 : 0)
                .offset(y: 38)
            }
            .frame(width: 290, height: proxy.size.height, alignment: .topLeading)
            .clipped()
        }
        .frame(width: 290)
        .task {
            ClamshellMonitor.shared.start()
            refreshPowerPolicy()
        }
        .onAppear {
            postContentHeight()
        }
        .onChange(of: contentHeight) { _, _ in
            postContentHeight()
        }
        .onChange(of: hasChanges) { _, newValue in
            if newValue { hasPendingChanges = true }
        }
        .onChange(of: turbo) { _, _ in if hasChanges { hasPendingChanges = true } }
        .onChange(of: powerLimit) { _, _ in if hasChanges { hasPendingChanges = true } }
        .onChange(of: fanSpeed) { _, _ in if hasChanges { hasPendingChanges = true } }
        .onChange(of: disableSleep) { _, _ in if hasChanges { hasPendingChanges = true } }
        .onChange(of: stealth) { _, _ in if hasChanges { hasPendingChanges = true } }
        .onReceive(NotificationCenter.default.publisher(for: .volterLidOpened)) { _ in
            if stealth {
                ScreenLock.lock()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            refreshPowerPolicy()
        }
    }

    private var intelHeaderControls: some View {
        HStack(spacing: 4) {
            Toggle("", isOn: Binding(
                get: { turbo },
                set: { setPendingTurbo($0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .frame(width: 32, height: 18, alignment: .leading)
            .accessibilityLabel("Turbo")
            .disabled(isApplying)
            .help("Enable or disable Intel Turbo Boost")

            Text("Turbo")
                .font(.system(size: 11))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            SleepStealthControls(
                disableSleep: disableSleep,
                stealth: stealth,
                isApplying: isApplying,
                labelFont: .system(size: 11),
                labelGap: 4,
                stealthWidth: 44,
                stealthLeading: 4,
                pushStealthRight: false,
                onDisableSleepChange: { setPendingDisableSleep($0) },
                onStealthToggle: { setPendingStealth(!stealth) }
            )
        }
        .help(powerError ?? "Turbo, sleep policy, and Stealth")
    }

    private var mainBody: some View {
        VStack(spacing: 8) {
            HStack(alignment: .center) {
                Text("Power Limit:")
                    .font(.body)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(width: 88, alignment: .leading)

                CustomTickSlider(
                    value: Binding(
                        get: { min(powerLimit, 43.0) },
                        set: { powerLimit = $0 }
                    ),
                    range: 0...43,
                    physicalMax: 24,
                    tickCount: 25,
                    stepSize: 1,
                    allowsOverscroll: true
                )

                Text(Int(powerLimit) == 0 ? "Off" : "\(Int(powerLimit))W")
                    .font(.body)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 45, height: 20, alignment: .trailing)
            }
            .frame(height: 24)

            HStack(alignment: .center) {
                Text("Fan Speed:")
                    .font(.body)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(width: 88, alignment: .leading)

                CustomTickSlider(
                    value: Binding(
                        get: { min(fanSpeed, 9000.0) },
                        set: { fanSpeed = $0 }
                    ),
                    range: 0...9000,
                    physicalMax: 7200,
                    tickCount: 25,
                    stepSize: 300,
                    allowsOverscroll: true
                )

                Text(Int(fanSpeed) == 0 ? "Auto" : "\(Int(fanSpeed))")
                    .font(.body)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 45, height: 20, alignment: .trailing)
            }
            .frame(height: 24)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .frame(width: 290, height: mainBodyHeight, alignment: .top)
    }

    private var settingsBody: some View {
        VStack(spacing: 8) {
            Spacer()
            SettingsQuitButton()
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .frame(width: 290, height: settingsBodyHeight, alignment: .top)
    }

    private func setPendingTurbo(_ enabled: Bool) {
        turbo = enabled
        powerError = nil
    }

    private func setPendingDisableSleep(_ enabled: Bool) {
        disableSleep = enabled
        if !enabled { stealth = false }
        powerError = nil
    }

    private func setPendingStealth(_ enabled: Bool) {
        guard disableSleep else { return }
        stealth = enabled
        powerError = nil
    }

    private func refreshPowerPolicy() {
        DispatchQueue.global(qos: .userInitiated).async {
            let actual = PowerManager.shared.readDisableSleep()
            DispatchQueue.main.async {
                guard let actual, !hasChanges else { return }
                disableSleep = actual
                stealth = false
                baseDisableSleep = actual
                baseStealth = false
                powerError = nil
            }
        }
    }

    private func postContentHeight() {
        NotificationCenter.default.post(
            name: .volterContentHeightChanged,
            object: nil,
            userInfo: ["height": contentHeight]
        )
    }

    private func applyChanges() {
        guard !isApplying else { return }
        isApplying = true

        let targetTurbo = turbo
        let targetPowerLimit = powerLimit
        let targetFanSpeed = fanSpeed
        let targetDisableSleep = disableSleep
        let targetStealth = stealth
        let settingsChanged = targetTurbo != baseTurbo
            || abs(targetPowerLimit - basePowerLimit) > 0.001
            || abs(targetFanSpeed - baseFanSpeed) > 0.001
        let disableChanged = targetDisableSleep != baseDisableSleep
        let stealthChanged = targetStealth != baseStealth

        DispatchQueue.global(qos: .userInitiated).async {
            var settingsOK = true
            if settingsChanged {
                settingsOK = PowerManager.shared.applySettings(
                    turbo: targetTurbo,
                    powerLimit: targetPowerLimit,
                    fanSpeed: targetFanSpeed
                )
            }

            var powerStatus: PowerManager.PowerPolicyStatus?
            var powerFailed = false
            if disableChanged {
                powerStatus = PowerManager.shared.setDisableSleep(targetDisableSleep)
                powerFailed = powerStatus == nil
            }
            if stealthChanged && !powerFailed {
                powerStatus = PowerManager.shared.setStealth(targetStealth)
                powerFailed = powerStatus == nil
            }

            DispatchQueue.main.async {
                isApplying = false
                if settingsOK {
                    baseTurbo = targetTurbo
                    basePowerLimit = targetPowerLimit
                    baseFanSpeed = targetFanSpeed
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        turbo = baseTurbo
                        powerLimit = basePowerLimit
                        fanSpeed = baseFanSpeed
                    }
                }
                if !powerFailed, powerStatus != nil {
                    disableSleep = targetDisableSleep
                    stealth = targetStealth
                    baseDisableSleep = targetDisableSleep
                    baseStealth = targetStealth
                }
                hasPendingChanges = !settingsOK || powerFailed
                if !settingsOK {
                    powerError = "Could not apply settings"
                } else if powerFailed {
                    powerError = "Could not apply sleep policy"
                } else {
                    powerError = nil
                }
            }
        }
    }
}
