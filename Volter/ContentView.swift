//
//  ContentView.swift
//  Volter
//
//  Shared app shell with platform-specific content selected by architecture.
//

import SwiftUI
import AppKit
import Combine

struct ContentView: View {
    @State private var showingSettings = false
    @State private var isApplying = false
    @State private var disableSleep = false
    @State private var stealth = false
    @State private var baseDisableSleep = false
    @State private var baseStealth = false
    @State private var powerError: String? = nil

    #if arch(arm64)
    @State private var coreParkingDisabled = false
    @State private var baseCoreParkingDisabled = false
    @State private var cpuDomains: [PowerManager.CPUDomain] = []
    @State private var cpuTargets: [String: Int64] = [:]
    @State private var baseCPUTargets: [String: Int64] = [:]
    @State private var expandedCPUType: String? = nil
    #elseif arch(x86_64)
    @State private var turbo = false
    @State private var powerLimit: Double = 14.0
    @State private var fanSpeed: Double = 0
    @State private var baseTurbo = false
    @State private var basePowerLimit: Double = 14.0
    @State private var baseFanSpeed: Double = 0
    #endif

    private let cpuRefreshTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private let horizontalPadding: CGFloat = 16
    private let powerLabelWidth: CGFloat = 44
    private let switchColumnWidth: CGFloat = 32
    private let rowHeight: CGFloat = 22
    private let controlHeight: CGFloat = 18
    private let settingsBodyHeight: CGFloat = 44

    #if arch(arm64)
    private let cpuChevronWidth: CGFloat = 12
    private let cpuLabelWidth: CGFloat = 60
    private let cpuClusterIndent: CGFloat = 10
    private let cpuReadoutWidth: CGFloat = 62
    private let cpuRowHeight: CGFloat = 24
    private let cpuRowSpacing: CGFloat = 3
    private let cpuClusterRowHeight: CGFloat = 20
    private let cpuClusterRowSpacing: CGFloat = 1
    private let cpuClusterSliderInset: CGFloat = 8
    #endif

    private var contentWidth: CGFloat { 290 - horizontalPadding * 2 }

    #if arch(arm64)
    private var cpuSliderWidth: CGFloat { contentWidth - cpuChevronWidth - cpuLabelWidth - cpuReadoutWidth }

    private var hasCoreParkingChanges: Bool {
        coreParkingDisabled != baseCoreParkingDisabled
    }

    private var hasCPUChanges: Bool {
        guard coreParkingDisabled else { return false }
        return cpuDomains.contains { domain in
            guard domain.isOnline else { return false }
            let target = cpuTargets[domain.name] ?? domain.currentMHz
            let base = baseCPUTargets[domain.name] ?? domain.currentMHz
            return target != base
        }
    }

    private var cpuGroups: [CPUGroup] {
        let grouped = Dictionary(grouping: cpuDomains, by: { $0.label })
        let order = ["S-core": 0, "P-core": 1, "E-core": 2]
        return grouped.map { CPUGroup(label: $0.key, domains: $0.value) }
            .sorted { lhs, rhs in
                let l = order[lhs.label] ?? 99
                let r = order[rhs.label] ?? 99
                if l != r { return l < r }
                return lhs.label < rhs.label
            }
    }

    private var cpuRowsHeight: CGFloat {
        guard !cpuGroups.isEmpty else { return cpuRowHeight }
        var height: CGFloat = 0
        for group in cpuGroups {
            let expanded = expandedCPUType == group.label && group.domains.count > 1
            height += cpuRowHeight
            if expanded {
                height += cpuRowSpacing
                height += CGFloat(group.domains.count) * cpuClusterRowHeight
                height += CGFloat(max(0, group.domains.count - 1)) * cpuClusterRowSpacing
            }
        }
        height += CGFloat(max(0, cpuGroups.count - 1)) * cpuRowSpacing
        return height
    }

    private var bodyHeight: CGFloat {
        if coreParkingDisabled {
            return 24 + 8 + cpuRowsHeight + 12
        }
        return 24 + 8 + 12
    }
    #elseif arch(x86_64)
    private var hasChanges: Bool {
        turbo != baseTurbo ||
        abs(powerLimit - basePowerLimit) > 0.001 ||
        abs(fanSpeed - baseFanSpeed) > 0.001 ||
        disableSleep != baseDisableSleep ||
        stealth != baseStealth
    }
    #endif

    private var hasPowerChanges: Bool {
        disableSleep != baseDisableSleep || stealth != baseStealth
    }

    private var hasPendingChanges: Bool {
        #if arch(arm64)
        return hasPowerChanges || hasCoreParkingChanges || hasCPUChanges
        #elseif arch(x86_64)
        return hasChanges
        #endif
    }

    private var mainBodyHeight: CGFloat {
        #if arch(arm64)
        return bodyHeight
        #elseif arch(x86_64)
        return 64
        #endif
    }

    private var contentHeight: CGFloat {
        showingSettings ? 38 + settingsBodyHeight : 38 + mainBodyHeight
    }

    private var headerSpacing: CGFloat {
        #if arch(arm64)
        return 8
        #elseif arch(x86_64)
        return 0
        #endif
    }

    static var defaultContentHeight: CGFloat {
        #if arch(arm64)
        return 82
        #elseif arch(x86_64)
        return 102
        #endif
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                HStack(spacing: headerSpacing) {
                    if showingSettings {
                        aboutPanel
                            .transition(.opacity)
                        Spacer()
                    } else {
                        #if arch(arm64)
                        powerHeaderControls
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.opacity)
                        #elseif arch(x86_64)
                        intelHeaderControls
                            .transition(.opacity)
                        Spacer(minLength: 0)
                        #endif
                    }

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
                .padding(.horizontal, horizontalPadding)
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
            #if arch(arm64)
            refreshCoreParking()
            refreshCPUStatus()
            #endif
        }
        .onAppear {
            postContentHeight()
        }
        .onChange(of: contentHeight) { _, _ in
            postContentHeight()
        }
        .onReceive(NotificationCenter.default.publisher(for: .volterLidOpened)) { _ in
            if stealth {
                ScreenLock.lock()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            refreshPowerPolicy()
            #if arch(arm64)
            refreshCoreParking()
            refreshCPUStatus()
            #endif
        }
        .onReceive(cpuRefreshTimer) { _ in
            #if arch(arm64)
            if coreParkingDisabled {
                refreshCPUStatus()
            }
            #endif
        }
    }

    private var aboutPanel: some View {
        #if arch(arm64)
        return AboutPanel()
        #elseif arch(x86_64)
        return AboutPanel(variant: "Intel")
        #endif
    }

#if arch(arm64)
    private var powerHeaderControls: some View {
        SleepStealthControls(
            disableSleep: disableSleep,
            stealth: stealth,
            isApplying: isApplying,
            labelFont: .body,
            labelGap: powerLabelWidth - switchColumnWidth,
            stealthWidth: 64,
            stealthLeading: 8,
            pushStealthRight: true,
            onDisableSleepChange: { setPendingDisableSleep($0) },
            onStealthToggle: { setPendingStealth(!stealth) }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: rowHeight, alignment: .leading)
        .help(powerError ?? "Disable sleep, then optionally enable Stealth")
    }

    // MARK: - Main Panel View

    private var mainBody: some View {
        VStack(spacing: 0) {
            coreParkingRow
                .frame(height: 24)
            Color.clear.frame(height: 8)
            if coreParkingDisabled {
                cpuSection
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, 12)
        .frame(width: 290, height: bodyHeight, alignment: .top)
    }

    @ViewBuilder
    private var coreParkingRow: some View {
        HStack(spacing: 0) {
            Toggle(
                "",
                isOn: Binding(
                    get: { coreParkingDisabled },
                    set: { setPendingCoreParkingDisabled($0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .frame(width: switchColumnWidth, height: controlHeight, alignment: .leading)
            .accessibilityLabel("Disable core parking")
            .disabled(isApplying)
            .help("Keeps CPU clusters out of the DOWN state so FixedFreq pinning is safe")

            Color.clear
                .frame(width: powerLabelWidth - switchColumnWidth, height: controlHeight)

            Text("Disable Core Parking")
                .font(.body)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: controlHeight, alignment: .leading)

            Spacer(minLength: 0)
        }
        .frame(height: 24)
    }
    
    // MARK: - CPU Frequency Section

    @ViewBuilder
    private var cpuSection: some View {
        if cpuDomains.isEmpty {
            HStack(spacing: 0) {
                Color.clear.frame(width: cpuChevronWidth + cpuLabelWidth, height: cpuRowHeight)
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .frame(width: cpuSliderWidth, height: cpuRowHeight)
                Color.clear.frame(width: cpuReadoutWidth, height: cpuRowHeight)
            }
            .frame(height: cpuRowHeight)
        } else {
            VStack(spacing: cpuRowSpacing) {
                ForEach(cpuGroups) { group in
                    VStack(spacing: cpuRowSpacing) {
                        cpuTypeRow(group)
                        if expandedCPUType == group.label && group.domains.count > 1 {
                            expandedCPUGroup(group)
                        }
                    }
                }
            }
        }
    }

    private func referenceStates(for group: CPUGroup) -> [Int64] {
        ((onlineDomains(group).first ?? group.domains.first)?.states ?? []).sorted()
    }

    private func sliderTicks(for states: [Int64]) -> [Double] {
        [0.0] + states.map(Double.init)
    }

    private func cpuTypeRow(_ group: CPUGroup) -> some View {
        let hasMultiple = group.domains.count > 1
        let isExpanded = expandedCPUType == group.label
        let isOffline = groupIsOffline(group)
        let isCustom = groupIsCustom(group)
        let readout = groupReadout(group)
        let states = referenceStates(for: group)
        let maxMHz = max(Double(states.last ?? 1), 1)
        let ticks = sliderTicks(for: states)
        return HStack(spacing: 0) {
            if hasMultiple {
                Button(action: { toggleCPUExpanded(group.label) }) {
                    HStack(spacing: 0) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: cpuChevronWidth, height: cpuRowHeight, alignment: .leading)
                        Text(group.label)
                            .font(.system(size: 12))
                            .foregroundColor(isOffline ? .secondary : .primary)
                            .lineLimit(1)
                            .frame(width: cpuLabelWidth, height: cpuRowHeight, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Collapse \(group.label) clusters" : "Expand \(group.label) clusters")
            } else {
                Color.clear.frame(width: cpuChevronWidth, height: cpuRowHeight)
                Text(group.label)
                    .font(.system(size: 12))
                    .foregroundColor(isOffline ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(width: cpuLabelWidth, height: cpuRowHeight, alignment: .leading)
            }
            CustomTickSlider(
                value: groupSliderBinding(group),
                range: 0...maxMHz,
                physicalMax: maxMHz,
                tickValues: ticks,
                snapValues: ticks
            )
            .frame(width: cpuSliderWidth, height: cpuRowHeight)
            .disabled(isOffline)
            Text(readout)
                .font(.system(size: 12))
                .foregroundColor((isOffline || isCustom) ? .secondary : .primary)
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
                .frame(width: cpuReadoutWidth, height: cpuRowHeight, alignment: .trailing)
                .help(groupHelp(group))
        }
        .frame(height: cpuRowHeight)
    }

    private func expandedCPUGroup(_ group: CPUGroup) -> some View {
        VStack(spacing: cpuClusterRowSpacing) {
            ForEach(group.domains) { domain in
                cpuClusterRow(domain)
            }
        }
    }

    private func cpuClusterRow(_ domain: PowerManager.CPUDomain) -> some View {
        let states = domain.states.sorted()
        let maxMHz = max(Double(states.last ?? 1), 1)
        let ticks = sliderTicks(for: states)
        let isOffline = !domain.isOnline
        return HStack(spacing: 0) {
            Color.clear.frame(width: cpuChevronWidth + cpuClusterIndent, height: cpuClusterRowHeight)
            Text(domain.name)
                .font(.system(size: 11))
                .foregroundColor(isOffline ? .secondary : .primary)
                .lineLimit(1)
                .frame(width: cpuLabelWidth - cpuClusterIndent, height: cpuClusterRowHeight, alignment: .leading)
            CustomTickSlider(
                value: domainSliderBinding(domain),
                range: 0...maxMHz,
                physicalMax: maxMHz,
                tickValues: ticks,
                snapValues: ticks,
                compact: true
            )
            .frame(width: cpuSliderWidth - cpuClusterSliderInset, height: cpuClusterRowHeight)
            .disabled(isOffline)
            Color.clear.frame(width: cpuClusterSliderInset, height: cpuClusterRowHeight)
            Text(domainReadout(domain))
                .font(.system(size: 11))
                .foregroundColor(isOffline ? .secondary : .primary)
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
                .frame(width: cpuReadoutWidth, height: cpuClusterRowHeight, alignment: .trailing)
        }
        .frame(height: cpuClusterRowHeight)
    }

    private func onlineDomains(_ group: CPUGroup) -> [PowerManager.CPUDomain] {
        group.domains.filter { $0.isOnline }
    }

    private func groupIsOffline(_ group: CPUGroup) -> Bool {
        onlineDomains(group).isEmpty
    }

    private func groupTarget(_ group: CPUGroup) -> Int64? {
        let domains = onlineDomains(group)
        guard let first = domains.first else { return nil }
        let firstTarget = cpuTargets[first.name] ?? first.currentMHz
        for domain in domains.dropFirst() {
            let target = cpuTargets[domain.name] ?? domain.currentMHz
            if target != firstTarget { return nil }
        }
        return firstTarget
    }

    private func groupIsCustom(_ group: CPUGroup) -> Bool {
        !onlineDomains(group).isEmpty && groupTarget(group) == nil
    }

    private func groupReadout(_ group: CPUGroup) -> String {
        if groupIsOffline(group) {
            return group.domains.allSatisfy { $0.state == "down" } ? "Down" : "Offline"
        }
        guard let target = groupTarget(group) else { return "Custom" }
        return target <= 0 ? "Auto" : formatGHz(target)
    }

    private func groupHelp(_ group: CPUGroup) -> String {
        if groupIsOffline(group) {
            let allDown = group.domains.allSatisfy { $0.state == "down" }
            return "\(group.label): \(allDown ? "down" : "offline")"
        }
        if let target = groupTarget(group) {
            return target <= 0 ? "\(group.label): Auto" : "\(group.label): \(formatGHz(target))"
        }
        var parts = onlineDomains(group).map { domain -> String in
            let target = cpuTargets[domain.name] ?? domain.currentMHz
            return "\(domain.name) \(target <= 0 ? "Auto" : formatGHz(target))"
        }
        parts += group.domains.filter { !$0.isOnline }.map { "\($0.name) \($0.state == "down" ? "down" : "offline")" }
        return parts.joined(separator: " / ")
    }

    private func domainReadout(_ domain: PowerManager.CPUDomain) -> String {
        if !domain.isOnline {
            switch domain.state {
            case "offline": return "Offline"
            case "down": return "Down"
            default: return "Unknown"
            }
        }
        let target = cpuTargets[domain.name] ?? domain.currentMHz
        return target <= 0 ? "Auto" : formatGHz(target)
    }

    private func formatGHz(_ mhz: Int64) -> String {
        String(format: "%.2f GHz", Double(mhz) / 1000.0)
    }

    private func snapToState(_ value: Double, states: [Int64]) -> Int64 {
        guard value > 0, !states.isEmpty else { return 0 }
        let sorted = states.sorted()
        var best = sorted[0]
        var bestDiff = abs(Double(best) - value)
        for state in sorted.dropFirst() {
            let diff = abs(Double(state) - value)
            if diff < bestDiff {
                best = state
                bestDiff = diff
            }
        }
        return best
    }

    private func groupSliderBinding(_ group: CPUGroup) -> Binding<Double> {
        let domains = onlineDomains(group)
        let referenceStates = referenceStates(for: group)
        return Binding(
            get: {
                if domains.isEmpty { return 0 }
                if let target = groupTarget(group) {
                    return Double(max(target, 0))
                }
                let targets = domains.map { domain in
                    Double(max(cpuTargets[domain.name] ?? domain.currentMHz, 0))
                }
                guard !targets.isEmpty else { return 0 }
                return targets.reduce(0, +) / Double(targets.count)
            },
            set: { newValue in
                guard !referenceStates.isEmpty else { return }
                let target = snapToState(newValue, states: referenceStates)
                for domain in domains {
                    cpuTargets[domain.name] = target
                }
            }
        )
    }

    private func domainSliderBinding(_ domain: PowerManager.CPUDomain) -> Binding<Double> {
        Binding(
            get: {
                guard domain.isOnline else { return 0 }
                let target = cpuTargets[domain.name] ?? domain.currentMHz
                return Double(max(target, 0))
            },
            set: { newValue in
                guard domain.isOnline, !domain.states.isEmpty else { return }
                cpuTargets[domain.name] = snapToState(newValue, states: domain.states)
            }
        )
    }

    private func toggleCPUExpanded(_ label: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            expandedCPUType = (expandedCPUType == label) ? nil : label
        }
    }

    private func refreshCoreParking() {
        DispatchQueue.global(qos: .userInitiated).async {
            let actual = PowerManager.shared.readCoreParkingDisabled()
            DispatchQueue.main.async {
                guard let actual, !hasCoreParkingChanges else { return }
                coreParkingDisabled = actual
                baseCoreParkingDisabled = actual
                if actual {
                    refreshCPUStatus()
                }
            }
        }
    }

    private func setPendingCoreParkingDisabled(_ disabled: Bool) {
        coreParkingDisabled = disabled
        if !disabled {
            cpuTargets = baseCPUTargets
            expandedCPUType = nil
        } else {
            refreshCPUStatus()
        }
        powerError = nil
    }

    private func refreshCPUStatus() {
        DispatchQueue.global(qos: .userInitiated).async {
            let domains = PowerManager.shared.readCPUStatus()
            DispatchQueue.main.async {
                if hasCPUChanges { return }
                cpuDomains = domains
                var targets: [String: Int64] = [:]
                for domain in domains {
                    targets[domain.name] = domain.currentMHz
                }
                cpuTargets = targets
                baseCPUTargets = targets
                if let expanded = expandedCPUType,
                   !domains.contains(where: { $0.label == expanded }) {
                    expandedCPUType = nil
                }
            }
        }
    }

#elseif arch(x86_64)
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

    private func setPendingTurbo(_ enabled: Bool) {
        turbo = enabled
        powerError = nil
    }

#endif

    private var settingsBody: some View {
        VStack(spacing: 8) {
            Spacer()
            SettingsQuitButton()
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func refreshPowerPolicy() {
        DispatchQueue.global(qos: .userInitiated).async {
            let actual = PowerManager.shared.readDisableSleep()
            DispatchQueue.main.async {
                guard let actual, !hasPowerChanges else { return }
                disableSleep = actual
                stealth = false
                baseDisableSleep = actual
                baseStealth = false
                powerError = nil
            }
        }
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

    private func postContentHeight() {
        NotificationCenter.default.post(
            name: .volterContentHeightChanged,
            object: nil,
            userInfo: ["height": contentHeight]
        )
    }

    // MARK: - Settings Panel View

    private func applyChanges() {
        guard !isApplying else { return }
        guard hasPendingChanges else { return }

        isApplying = true
        let targetDisableSleep = disableSleep
        let targetStealth = stealth
        let disableChanged = targetDisableSleep != baseDisableSleep
        let stealthChanged = targetStealth != baseStealth

        #if arch(arm64)
        let targetCoreParkingDisabled = coreParkingDisabled
        let coreParkingChanged = targetCoreParkingDisabled != baseCoreParkingDisabled
        let cpuChanges: [(domain: String, mhz: Int64)] = targetCoreParkingDisabled ? cpuDomains.compactMap { domain in
            guard domain.isOnline else { return nil }
            let target = cpuTargets[domain.name] ?? domain.currentMHz
            let base = baseCPUTargets[domain.name] ?? domain.currentMHz
            return target != base ? (domain.name, target) : nil
        } : []
        #elseif arch(x86_64)
        let targetTurbo = turbo
        let targetPowerLimit = powerLimit
        let targetFanSpeed = fanSpeed
        let settingsChanged = targetTurbo != baseTurbo
            || abs(targetPowerLimit - basePowerLimit) > 0.001
            || abs(targetFanSpeed - baseFanSpeed) > 0.001
        #endif

        DispatchQueue.global(qos: .userInitiated).async {
            #if arch(arm64)
            var coreParkingFailed = false
            var cpuFailed = false
            if coreParkingChanged {
                if PowerManager.shared.setCoreParkingDisabled(targetCoreParkingDisabled) != targetCoreParkingDisabled {
                    coreParkingFailed = true
                }
            }
            if targetCoreParkingDisabled && !coreParkingFailed {
                for change in cpuChanges {
                    if !PowerManager.shared.applyCPUFixedFreq(domain: change.domain, mhz: change.mhz) {
                        cpuFailed = true
                        break
                    }
                }
            }
            let updatedCPU = (coreParkingFailed || (!coreParkingChanged && cpuChanges.isEmpty))
                ? nil
                : PowerManager.shared.readCPUStatus()
            #elseif arch(x86_64)
            var settingsOK = true
            if settingsChanged {
                settingsOK = PowerManager.shared.applySettings(
                    turbo: targetTurbo,
                    powerLimit: targetPowerLimit,
                    fanSpeed: targetFanSpeed
                )
            }
            #endif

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

                #if arch(arm64)
                if coreParkingChanged {
                    if coreParkingFailed {
                        coreParkingDisabled = baseCoreParkingDisabled
                    } else {
                        baseCoreParkingDisabled = targetCoreParkingDisabled
                        coreParkingDisabled = targetCoreParkingDisabled
                    }
                }
                if !targetCoreParkingDisabled {
                    cpuTargets = baseCPUTargets
                    expandedCPUType = nil
                }
                if let updatedCPU {
                    cpuDomains = updatedCPU
                    var targets: [String: Int64] = [:]
                    for domain in updatedCPU {
                        targets[domain.name] = domain.currentMHz
                    }
                    cpuTargets = targets
                    baseCPUTargets = targets
                }
                #elseif arch(x86_64)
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
                #endif

                if !powerFailed, powerStatus != nil {
                    disableSleep = targetDisableSleep
                    stealth = targetStealth
                    baseDisableSleep = targetDisableSleep
                    baseStealth = targetStealth
                }

                #if arch(arm64)
                if coreParkingFailed {
                    powerError = "Could not change core parking"
                } else if cpuFailed {
                    powerError = "Could not apply CPU frequency"
                } else if powerFailed {
                    powerError = "Could not apply sleep policy"
                } else {
                    powerError = nil
                }
                #elseif arch(x86_64)
                if !settingsOK {
                    powerError = "Could not apply settings"
                } else if powerFailed {
                    powerError = "Could not apply sleep policy"
                } else {
                    powerError = nil
                }
                #endif
            }
        }
    }
}

#if arch(arm64)
struct CPUGroup: Identifiable {
    let label: String
    let domains: [PowerManager.CPUDomain]
    var id: String { label }
}
#endif
