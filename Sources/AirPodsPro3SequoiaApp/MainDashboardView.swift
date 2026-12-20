import AirPodsPro3Core
import AppKit
import SwiftUI
import WidgetKit

public struct MainDashboardView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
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

                // Noise Control & Adaptive Audio Section
                compactSection("Noise Control") {
                    VStack(alignment: .leading, spacing: 10) {
                        SequoiaListeningModeButtons(
                            listeningMode: manager.state.listeningMode,
                            allowOffMode: manager.state.allowOffListeningMode,
                            isEnabled: manager.state.canControlListeningMode,
                            onSelectMode: { mode in manager.setListeningMode(mode) }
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
        .frame(width: 440, height: 520)
        .onAppear {
            manager.pollLiveHardwareState()
            systemManager.refreshStatus()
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
