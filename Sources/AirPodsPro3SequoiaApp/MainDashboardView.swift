import AirPodsPro3Core
import AppKit
import SwiftUI
import WidgetKit

public struct MainDashboardView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @ObservedObject private var spatialController = SpatialAudioController.shared
    @ObservedObject private var stereoHFP = StereoHFPController.shared
    @ObservedObject private var systemManager = SystemPermissionsAndLoginManager.shared
    @ObservedObject private var accentObserver = SequoiaAccentColorObserver.shared
    @AppStorage("sequoiapods_show_dock_icon") private var showDockIcon: Bool = false

    public init(manager: AirPodsPro3BluetoothManager) {
        self.manager = manager
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Device Header Card
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                            .frame(width: 48, height: 48)
                        AirPodsPro3CombinedSymbolView(primaryColor: .primary)
                            .frame(width: 32, height: 24)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(manager.state.deviceName)
                            .font(.system(size: 15, weight: .semibold))
                        Text(manager.state.placementSummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            if manager.state.leftBattery >= 0 {
                                batteryPill(
                                    label: "L",
                                    pct: manager.state.leftBattery,
                                    isCharging: manager.state.isLeftCharging,
                                    isPaused80: manager.state.isLeftPausedAt80
                                )
                            }
                            if manager.state.rightBattery >= 0 {
                                batteryPill(
                                    label: "R",
                                    pct: manager.state.rightBattery,
                                    isCharging: manager.state.isRightCharging,
                                    isPaused80: manager.state.isRightPausedAt80
                                )
                            }
                            if manager.state.caseBattery >= 0 {
                                batteryPill(
                                    label: "Case",
                                    pct: manager.state.caseBattery,
                                    isCharging: manager.state.isCaseCharging,
                                    isPaused80: manager.state.isCasePausedAt80
                                )
                            }
                        }
                        .padding(.top, 2)
                    }

                    Spacer()
                }
                .padding(12)
                .background(cardBackground)

                // Noise Control & Spatial Audio Section
                compactSection("Noise Control & Spatial Audio") {
                    VStack(alignment: .leading, spacing: 10) {
                        SequoiaListeningModeButtons(
                            listeningMode: manager.state.listeningMode,
                            allowOffMode: manager.state.allowOffListeningMode,
                            isEnabled: manager.state.canControlListeningMode,
                            onSelectMode: { mode in manager.setListeningMode(mode) }
                        )

                        SequoiaSpatialAudioCard(
                            status: spatialController.status,
                            isConnected: manager.state.isConnected,
                            onSelectMode: { mode in spatialController.setMode(mode) }
                        )

                        Divider()

                        SequoiaVolumeSlider()

                        Divider()

                        settingToggleRow(
                            "Noise Cancellation with One AirPod",
                            isOn: Binding(
                                get: { manager.state.oneBudANCEnabled },
                                set: { manager.setOneBudANC($0) }
                            )
                        )

                        Divider()

                        settingToggleRow(
                            "Off Listening Mode",
                            isOn: Binding(
                                get: { manager.state.allowOffListeningMode },
                                set: { manager.setAllowOffListeningMode($0) }
                            )
                        )

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Press & Hold Stem Cycle")
                                    .font(.system(size: 12, weight: .medium))
                                Spacer()
                                Text("Min. 2 modes")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 6) {
                                let cycleModes: [ListeningMode] = manager.state.allowOffListeningMode
                                    ? [.off, .transparency, .adaptive, .anc]
                                    : [.transparency, .adaptive, .anc]
                                ForEach(cycleModes) { mode in
                                    let isIncluded = (manager.state.listeningModeConfigsMask & mode.cycleMaskBit) != 0
                                    Button {
                                        if let updated = ListeningMode.toggledCycleMask(manager.state.listeningModeConfigsMask, mode: mode) {
                                            manager.setListeningModeCycleMask(updated)
                                        }
                                    } label: {
                                        Text(mode.shortTitle)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(isIncluded ? Color.white : Color.secondary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 5)
                                            .background(
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(isIncluded ? Color.accentColor : Color.primary.opacity(0.07))
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                // High Stereo Mic (48 kHz Stereo HFP — adapted from Airband, MIT)
                compactSection("High Stereo Mic (Airband)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("48 kHz High Stereo Mic")
                                    .font(.system(size: 12, weight: .medium))
                                Text(stereoHFP.state.detailText)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { stereoHFP.isEnabled },
                                set: { stereoHFP.isEnabled = $0 }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .disabled((!manager.state.isConnected || !stereoHFP.isSupported) && !stereoHFP.isEnabled)
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Power Mode")
                                    .font(.system(size: 12))
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { stereoHFP.preset },
                                    set: { stereoHFP.preset = $0 }
                                )) {
                                    ForEach(StereoHFPPreset.allCases) { preset in
                                        Text(preset.title).tag(preset)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 245)
                            }
                            Text(stereoHFP.preset.summary)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }

                        Divider()

                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Instant Mic (<100 ms)")
                                    .font(.system(size: 12))
                                Text("Keeps mic transport warm with zero recording and no orange dot. Requires Microphone access.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if stereoHFP.prewarmMic && stereoHFP.micAuthStatus == .denied {
                                Button("Settings…") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .controlSize(.small)
                            }
                            Toggle("", isOn: Binding(
                                get: { stereoHFP.prewarmMic },
                                set: { stereoHFP.prewarmMic = $0 }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                        }

                        Divider()

                        settingToggleRow(
                            "Auto-Enable on Connect",
                            isOn: Binding(
                                get: { stereoHFP.autoEnableOnConnect },
                                set: { stereoHFP.autoEnableOnConnect = $0 }
                            )
                        )

                        Divider()

                        settingToggleRow(
                            "Pause on Mac Sleep",
                            isOn: Binding(
                                get: { stereoHFP.pauseOnSleep },
                                set: { stereoHFP.pauseOnSleep = $0 }
                            )
                        )

                        Divider()

                        settingToggleRow(
                            "Keep Active While Audio Plays",
                            isOn: Binding(
                                get: { stereoHFP.deferReleaseWhilePlaying },
                                set: { stereoHFP.deferReleaseWhilePlaying = $0 }
                            )
                        )

                        Text("Engine adapted from Airband (MIT) · Spatial Audio pauses and single stem press mutes calls while High Stereo is active.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }

                // Adaptive Audio & Advanced H2 DSP Controls (Optional AACP Takeover)
                compactSection("Adaptive Audio & Advanced (AACP)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Adaptive Audio (AACP)")
                                    .font(.system(size: 12, weight: .medium))
                                Text("Claims AACP without dropping audio. Handoff & Control Center pause while on (~3s reconnect when turned off).")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { manager.advancedSessionActive },
                                set: { enabled in
                                    if enabled {
                                        manager.startAdvancedSession()
                                    } else {
                                        manager.endAdvancedSession(reconnect: true)
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .disabled(manager.aacpSessionPhase == .restoring || (!manager.advancedSessionActive && !manager.state.isConnected))
                        }

                        // Live Honest Session Status Pill
                        HStack(spacing: 6) {
                            aacpStatusIndicator
                            Text(manager.aacpSessionPhase.statusText)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(aacpStatusColor)
                                .lineLimit(2)

                            Spacer()

                            if manager.aacpSessionPhase.isActive && !manager.aacpTrafficSummary.isEmpty {
                                Text(manager.aacpTrafficSummary)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            } else if case .rejected = manager.aacpSessionPhase {
                                Button("Retry") {
                                    manager.retryAdvancedSession()
                                }
                                .controlSize(.small)
                            } else if case .failed = manager.aacpSessionPhase {
                                Button("Retry") {
                                    manager.retryAdvancedSession()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                        )

                        if manager.aacpSessionPhase.isActive {
                            Divider()

                            // Customize Adaptive Audio Slider (More Noise [0] · Default [50] · Less Noise [100])
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Customize Adaptive Audio")
                                        .font(.system(size: 12, weight: .medium))
                                    Spacer()
                                    if manager.state.listeningMode != .adaptive && manager.state.canControlListeningMode {
                                        Button("Switch to Adaptive") {
                                            manager.setListeningMode(.adaptive)
                                        }
                                        .controlSize(.mini)
                                    }
                                }

                                SequoiaAdaptiveSlider(
                                    ancStrength: manager.state.adaptiveNoiseStrength,
                                    showHeader: false,
                                    isGreyedOut: !manager.state.canControlListeningMode || manager.state.listeningMode != .adaptive,
                                    onChange: { strength, immediate in
                                        manager.setAdaptiveNoiseStrength(strength, immediate: immediate)
                                    }
                                )
                                .disabled(!manager.state.canControlListeningMode)
                            }

                            Divider()

                            HStack {
                                Text("Conversational Awareness")
                                    .font(.system(size: 12))
                                if manager.state.isConversationDuckingActive {
                                    Text("Ducking")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color(nsColor: .systemGreen))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.15)))
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { manager.state.conversationalAwarenessEnabled },
                                    set: { manager.setConversationalAwareness($0) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()
                            }

                            Divider()

                            settingToggleRow(
                                "Adaptive Volume",
                                isOn: Binding(
                                    get: { manager.state.personalizedVolumeEnabled },
                                    set: { manager.setPersonalizedVolume($0) }
                                )
                            )
                            .help("Personalized Volume — automatically adjusts media volume based on your environment")

                            Divider()

                            HStack {
                                Text("Heart Rate Monitor")
                                    .font(.system(size: 12))
                                if manager.state.heartRateMonitoringEnabled,
                                   let hr = manager.state.latestHeartRate {
                                    HStack(spacing: 3) {
                                        Image(systemName: "heart.fill")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(Color(nsColor: .systemRed))
                                        Text("\(hr.bpm) BPM")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color(nsColor: .systemRed).opacity(0.14)))
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { manager.state.heartRateMonitoringEnabled },
                                    set: { manager.setHeartRateMonitoring($0) }
                                ))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()
                            }
                        }
                    }
                }

                // Detection & Routing Section
                compactSection("Detection & Connection") {
                    VStack(alignment: .leading, spacing: 10) {
                        settingToggleRow(
                            "Automatic Ear Detection",
                            isOn: Binding(
                                get: { manager.state.inEarDetectionEnabled },
                                set: { manager.setInEarDetection($0) }
                            )
                        )

                        Divider()

                        settingToggleRow(
                            "Connect to This Mac Automatically",
                            isOn: Binding(
                                get: { manager.state.automaticConnectionEnabled },
                                set: { manager.setAutomaticConnection($0) }
                            )
                        )

                        Divider()

                        HStack {
                            Text("Microphone")
                                .font(.system(size: 12))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { manager.state.microphoneMode },
                                set: { manager.setMicrophoneMode($0) }
                            )) {
                                ForEach(MicrophoneMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 215)
                        }
                        Divider()

                        settingToggleRow(
                            "Open at Login",
                            isOn: Binding(
                                get: { systemManager.isOpenAtLoginEnabled },
                                set: { systemManager.setOpenAtLogin($0) }
                            )
                        )

                        Divider()

                        settingToggleRow(
                            "Show Icon in Dock",
                            isOn: Binding(
                                get: { showDockIcon },
                                set: { enabled in
                                    showDockIcon = enabled
                                    NSApp.setActivationPolicy(enabled ? .regular : .accessory)
                                    if enabled {
                                        NSApp.activate(ignoringOtherApps: true)
                                    }
                                }
                            )
                        )
                    }
                }

                // Desktop & Notification Center Widget Section
                compactSection("Batteries Widget") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Widget Background")
                                .font(.system(size: 12))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { manager.state.effectiveWidgetBackgroundStyle },
                                set: { manager.setWidgetBackgroundStyle($0) }
                            )) {
                                ForEach(WidgetBackgroundStyle.allCases, id: \.self) { style in
                                    Text(style.rawValue).tag(style)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }

                        Divider()

                        HStack {
                            Text("Earbud Ring Grouping")
                                .font(.system(size: 12))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { manager.state.widgetBudGroupingMode },
                                set: { manager.setWidgetBudGroupingMode($0) }
                            )) {
                                ForEach(WidgetBudGroupingMode.allCases, id: \.self) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }

                        Divider()

                        HStack {
                            Text("Right-click Desktop → Edit Widgets… → SequoiaPods")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Reload Widget") {
                                manager.pollLiveHardwareState()
                                WidgetCenter.shared.reloadAllTimelines()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                // About Section
                compactSection("About") {
                    VStack(spacing: 7) {
                        aboutRow("Model Number", "A3063 / A3064 (Case A3122)")
                        Divider()
                        aboutRow("Serial Number", manager.state.serialNumber)
                        Divider()
                        aboutRow("Version", "\(manager.state.firmwareVersion) (Case \(manager.state.caseFirmwareVersion))")
                    }
                }
            }
            .padding(14)
        }
        .frame(width: 440, height: 580)
        .onAppear {
            manager.pollLiveHardwareState()
            spatialController.configure(macAddress: manager.state.macAddress)
            stereoHFP.configure(macAddress: manager.state.macAddress)
            stereoHFP.refreshDevices()
            systemManager.refreshStatus()
        }
    }

    @ViewBuilder
    private var aacpStatusIndicator: some View {
        switch manager.aacpSessionPhase {
        case .takingOver, .verifying, .restoring:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 10, height: 10)
        default:
            Circle()
                .fill(aacpStatusColor)
                .frame(width: 7, height: 7)
        }
    }

    private var aacpStatusColor: Color {
        switch manager.aacpSessionPhase {
        case .inactive:
            return .secondary
        case .takingOver, .verifying, .restoring:
            return Color(nsColor: .systemOrange)
        case .active:
            return Color(nsColor: .systemGreen)
        case .rejected, .failed:
            return Color(nsColor: .systemRed)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.7)
            )
    }

    private func compactSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            content()
                .padding(11)
                .background(cardBackground)
        }
    }

    private func settingToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }

    private func aboutRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
            Spacer()
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private func batteryPill(label: String, pct: Int, isCharging: Bool, isPaused80: Bool) -> some View {
        HStack(spacing: 3.5) {
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            if isCharging && !isPaused80 && pct < 100 {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(accentObserver.accent.normalBatteryColor)
            } else if isPaused80 {
                Image(systemName: "powerplug.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Text("\(max(0, pct))%")
                .font(.system(size: 11, weight: .semibold))
            if isPaused80 {
                Text("Optimized")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule()
                .fill(Color.primary.opacity(0.08))
        )
    }
}
