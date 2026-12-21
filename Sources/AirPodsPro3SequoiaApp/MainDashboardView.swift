import AirPodsPro3Core
import AppKit
import SwiftUI
import WidgetKit

public struct MainDashboardView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @ObservedObject private var stereoHFP = StereoHFPController.shared
    @ObservedObject private var systemManager = SystemPermissionsAndLoginManager.shared
    @Environment(\.colorScheme) private var colorScheme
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
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                            .frame(width: 42, height: 42)
                        AirPodsPro3CombinedSymbolView(primaryColor: .primary)
                            .frame(width: 28, height: 21)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(manager.state.deviceName)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                        Text(manager.state.placementSummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if !manager.state.firmwareVersion.isEmpty {
                        Text("FW \(manager.state.firmwareVersion)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(Color.primary.opacity(0.07))
                            )
                    }
                }
                .padding(11)
                .background(cardBackground)

                // 1. General (App Behavior — Open at Login right at the top)
                compactSection("General") {
                    VStack(alignment: .leading, spacing: 10) {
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

                // 2. Listening Modes
                compactSection("Listening Modes") {
                    VStack(alignment: .leading, spacing: 10) {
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

                // 3. Graphical EQ & Tone / Case Sounds (AACP H2 DSP)
                LibrePodsFeaturesSection(manager: manager, group: .eqAndSounds)

                // 4. Stereo Call Audio Preferences (48 kHz Stereo HFP — adapted from Airband, MIT)
                compactSection("Stereo Call Audio") {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("Status")
                                    .font(.system(size: 12, weight: .medium))
                                stereoHFPStatusBadge
                                Spacer()
                            }
                            Text(stereoHFP.state.detailText)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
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

                // 5. Controls & Accessibility (One-AirPod ANC, Stem Swipe, Press Speed, Call Controls)
                LibrePodsFeaturesSection(manager: manager, group: .controlsAndAccessibility)

                // 6. Detection, Connection & Charging
                compactSection("Detection, Connection & Charging") {
                    VStack(alignment: .leading, spacing: 10) {
                        settingToggleRow(
                            "Automatic Ear Detection",
                            isOn: Binding(
                                get: { manager.state.inEarDetectionEnabled },
                                set: { manager.setInEarDetection($0) }
                            )
                        )

                        Divider()

                        LibrePodsFeaturesSection(manager: manager, group: .sleepDetectionRow)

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

                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Charge to Full Until Tomorrow")
                                    .font(.system(size: 12))
                                Text(chargeOverrideSubtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(
                                        manager.state.isOptimizedChargeLimitTempDisabled
                                            ? Color(nsColor: .systemOrange)
                                            : .secondary
                                    )
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("Charge to Full") {
                                manager.chargeToFullUntilTomorrow()
                            }
                            .controlSize(.small)
                            .disabled(
                                !manager.state.isConnected
                                    || !manager.state.effectiveOptimizedChargeLimitEnabled
                                    || manager.aacpSessionPhase == .restoring
                            )
                        }
                    }
                }

                // 7. Batteries Widget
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

                // 8. About & Device Name
                compactSection("About") {
                    VStack(spacing: 8) {
                        LibrePodsRenameRow(manager: manager)
                        Divider()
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
            stereoHFP.configure(macAddress: manager.state.macAddress)
            stereoHFP.refreshDevices()
            systemManager.refreshStatus()
        }
    }

    private var chargeOverrideSubtitle: String {
        if manager.state.isOptimizedChargeLimitTempDisabled {
            return "Temporarily overridden — charging to 100% until 6:00 AM tomorrow."
        } else if !manager.state.effectiveOptimizedChargeLimitEnabled {
            return "Optimized Charge Limit (80%) is off. Enable it in the menu bar to use this override."
        } else {
            return "Override the 80% hold for a full 100% charge until 6:00 AM tomorrow (AACP 0x59)."
        }
    }

    @ViewBuilder
    private var stereoHFPStatusBadge: some View {
        switch stereoHFP.state {
        case .activeHighStereo:
            Text("48 kHz Active")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
        case .off:
            Text("24 kHz Auto")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(colorScheme == .dark ? Color(nsColor: .systemYellow) : Color(red: 0.72, green: 0.50, blue: 0.0))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color(nsColor: .systemYellow).opacity(0.16)))
        case .enabling, .disabling:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                    .frame(width: 10, height: 10)
                Text(stereoHFP.state.badgeText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        case .blockedByBluetoothHID, .pendingAudioPause, .pendingMicReset, .activeLowOrDegraded:
            Text(stereoHFP.state.badgeText)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color(nsColor: .systemOrange).opacity(0.16)))
        case .waitingForOtherDevice, .pausedForIdleOrLock, .unavailable:
            Text(stereoHFP.state.badgeText)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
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
}
