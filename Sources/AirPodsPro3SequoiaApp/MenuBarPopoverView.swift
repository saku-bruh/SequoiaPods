import AirPodsPro3Core
import AppKit
import SwiftUI

public struct MenuBarPopoverView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @ObservedObject private var spatialController = SpatialAudioController.shared
    @ObservedObject private var stereoHFP = StereoHFPController.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    public init(manager: AirPodsPro3BluetoothManager) {
        self.manager = manager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Header
            HStack(spacing: 10) {
                AirPodsPro3CombinedSymbolView(primaryColor: .primary)
                    .frame(width: 28, height: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.state.deviceName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(manager.state.placementSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .transaction { $0.animation = nil }
                }

                Spacer()
            }

            // Centered AirPods & Case Battery Rings Strip
            HStack(spacing: 0) {
                let ringItems = manager.state.buildSequoiaWidgetRingItems().filter {
                    $0.glyph != .emptySlot && $0.glyph != .macBookPro
                }
                if ringItems.isEmpty {
                    Text("No AirPods Pro 3 Nearby")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                } else {
                    ForEach(ringItems) { item in
                        SequoiaBatteryRingView(
                            item: item,
                            ringDiameter: 50,
                            lineWidth: 4.8,
                            showPercentageLabel: true,
                            showSubtitle: true
                        )
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            // Rings bleed half a stroke above their frame while the labels carry line-height below,
            // so equal padding looked bottom-heavy; trim the bottom to balance it visually.
            .padding(.top, 12)
            .padding(.bottom, 7)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            if (!manager.state.isConnected || manager.routedElsewhere) && !manager.state.macAddress.isEmpty {
                Button(manager.connecting ? "Connecting…" : manager.connectionFailure ? "Retry Connection" : manager.routedElsewhere ? "Use on This Mac" : "Connect AirPods") {
                    manager.connectCachedDeviceDirectly()
                }
                .disabled(manager.connecting || manager.aacpSessionPhase.isInFlight)
            }

            // 1. Sound (Volume)
            SequoiaVolumeSlider(airPodsAddress: manager.state.isConnected && !manager.routedElsewhere
                && manager.aacpSessionPhase != .restoring ? manager.state.macAddress : nil)

            // 2. Spatial Audio (Dolby Atmos / Multichannel & Spatialize Stereo: Off / Fixed / Head Tracked)
            // Controlled natively via CoreAudio HAL (BTAudioHALPlugin) — zero AACP takeover, works alongside Handoff.
            SequoiaSpatialAudioCard(
                status: spatialController.status,
                isConnected: manager.state.isConnected,
                isPausedByStereoHFP: stereoHFP.state.isActivelyHighStereo,
                isAACPSessionActive: manager.advancedSessionActive,
                trackingWarning: spatialController.trackingWarning,
                isTrackingInactive: spatialController.isTrackingInactive,
                onSelectMode: { mode in
                    spatialController.setMode(mode)
                },
                onOpenAccessibilitySettings: {
                    SpatialAudioController.openHeadTrackingAccessibilitySettings()
                },
                onEndAACPSession: {
                    manager.endAdvancedSession(reconnect: true)
                }
            )

            // 3. Sound Modes (Off / Transparency / Adaptive / ANC) — Unified Single-Bar Slider
            // Goes through CBClassicPeer, which bluetoothd owns, so Handoff and Control Center keep working.
            // When Adaptive is active with AACP on, Off smoothly collapses away and the same single bar
            // expands into a 3-station continuous Adaptive Audio slider (Transparency · Adaptive · ANC).
            SequoiaListeningModeSlider(
                listeningMode: manager.state.listeningMode,
                allowOffMode: manager.state.allowOffListeningMode,
                isEnabled: manager.state.canControlListeningMode,
                isAACPActive: manager.aacpSessionPhase.isActive,
                adaptiveNoiseStrength: manager.state.adaptiveNoiseStrength,
                onSelectMode: { mode in
                    manager.setListeningMode(mode)
                },
                onChangeAdaptiveNoiseStrength: { strength, immediate in
                    manager.setAdaptiveNoiseStrength(strength, immediate: immediate)
                }
            )

            // 4. Adaptive Audio (AACP) — Session Control, Conversational Awareness, Adaptive Volume & Charge Limit
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    popoverAACPIndicator
                    VStack(alignment: .leading, spacing: 1) {
                        Text(popoverAACPTitle)
                            .font(.system(size: 12, weight: manager.aacpSessionPhase.isActive ? .semibold : .regular))
                            .foregroundStyle(popoverAACPTitleColor)
                            .lineLimit(1)
                        Text(popoverAACPSubtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)

                    if case .failed = manager.aacpSessionPhase {
                        Button("Retry") {
                            manager.retryAdvancedSession()
                        }
                        .controlSize(.mini)
                    } else if case .rejected = manager.aacpSessionPhase {
                        Button("Retry") {
                            manager.retryAdvancedSession()
                        }
                        .controlSize(.mini)
                    }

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

                Divider()
                    .padding(.vertical, 8)

                // Conversational Awareness toggle — always visible in popover; auto-starts zero-drop AACP if toggled while off.
                HStack(spacing: 6) {
                    Text("Conversational Awareness")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if manager.aacpSessionPhase.isActive && manager.state.isConversationDuckingActive {
                        Text("Ducking")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
                    } else if !manager.aacpSessionPhase.isActive {
                        Text("AACP")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Spacer(minLength: 4)
                    Toggle("", isOn: Binding(
                        get: { manager.state.conversationalAwarenessEnabled },
                        set: { manager.setConversationalAwareness($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring)
                }

                Divider()
                    .padding(.vertical, 8)

                // These settings persist on the AirPods after the control session ends.
                HStack(spacing: 6) {
                    Text("Adaptive Volume")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if manager.pendingSetting == .adaptiveVolumeConfig {
                        Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                    } else if manager.unconfirmedSetting == .adaptiveVolumeConfig {
                        Text("Unconfirmed").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Toggle("", isOn: Binding(
                        get: { manager.state.personalizedVolumeEnabled },
                        set: { manager.setPersonalizedVolume($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring || manager.pendingSetting != nil)
                }
                .help("Personalized Volume — automatically adjusts media volume based on your environment")

                Divider()
                    .padding(.vertical, 8)

                // Hearing Protection (PPE, AACP 0x37 / 0x38) — audio/hearing health; auto-starts zero-drop AACP if toggled while off.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Hearing Protection")
                            .font(.system(size: 12))
                            .lineLimit(1)
                        if manager.state.hearingHealth.ppeHearingProtectionEnabled, let limit = manager.reportedPPELimit {
                            Text("\(limit) dBA")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .systemGreen))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { manager.state.hearingHealth.ppeHearingProtectionEnabled },
                            set: { manager.setPPEHearingProtection($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring || manager.pendingSetting != nil)
                    }
                    .help("Uses a temporary control session to change the setting on your AirPods.")
                    if manager.pendingSetting == .ppeToggleConfig {
                        Text(manager.checkingSetting ? "Checking Hearing Protection…" : "Updating Hearing Protection…").font(.caption).foregroundStyle(.secondary)
                    } else if manager.unchangedSetting == .ppeToggleConfig {
                        Text("AirPods reported no change.").font(.caption).foregroundStyle(.secondary)
                    } else if manager.unconfirmedSetting == .ppeToggleConfig {
                        Text("Couldn’t read the setting from AirPods.").font(.caption).foregroundStyle(.secondary)
                    }
                    if manager.state.hearingHealth.ppeHearingProtectionEnabled && manager.reportedPPELimit == 82 {
                        Text("Media limit reported by AirPods")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()
                    .padding(.vertical, 8)

                // Heart Rate Monitor (RTBuddy) — health sensor; auto-starts zero-drop AACP if toggled while off.
                HStack(spacing: 6) {
                    Text("Heart Rate Monitor")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if manager.state.heartRateMonitoringEnabled {
                        if let hr = manager.state.latestHeartRate {
                            HStack(spacing: 3) {
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color(nsColor: .systemRed))
                                Text("\(hr.bpm) BPM")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color(nsColor: .systemRed).opacity(0.16)))
                        } else if !(manager.state.isLeftInEar || manager.state.isRightInEar) {
                            Text("Put in Ear")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        } else {
                            HStack(spacing: 3) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.55)
                                    .frame(width: 8, height: 8)
                                Text("Measuring…")
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                    } else if let hrErr = manager.heartRateErrorStatus {
                        Text(hrErr)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color(nsColor: .systemOrange).opacity(0.16)))
                    } else if !manager.aacpSessionPhase.isActive {
                        Text("AACP")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Spacer(minLength: 4)
                    Toggle("", isOn: Binding(
                        get: { manager.state.heartRateMonitoringEnabled },
                        set: { manager.setHeartRateMonitoring($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring)
                }
                .help("Wear at least one AirPod. The first reading can take several seconds while the sensor locks on.")

                Divider()
                    .padding(.vertical, 8)

                // Auto-Pause on Ear Removal (AACP 0x06) — mirrors native ear-removal pause/resume while AACP is active.
                HStack(spacing: 6) {
                    Text("Auto-Pause on Ear Removal")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if !manager.aacpSessionPhase.isActive {
                        Text("AACP")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Spacer(minLength: 4)
                    Toggle("", isOn: $manager.autoPauseOnEarRemoval)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Pauses playback when you remove an AirPod and resumes when you put it back in while Adaptive Audio (AACP) is active. macOS handles this natively when AACP is off.")

                Divider()
                    .padding(.vertical, 8)

                // Optimized Charge Limit (80% DEOC, AACP 0x3B) — battery; auto-starts zero-drop AACP if toggled while off.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Optimized Charge Limit (80%)")
                            .font(.system(size: 12))
                            .lineLimit(1)
                        if manager.state.isOptimizedChargeLimitTempDisabled {
                            Text("Until 6 AM")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .systemOrange))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(nsColor: .systemOrange).opacity(0.16)))
                        } else if manager.state.isAnyComponentPausedAt80 {
                            Text("80% Hold")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .systemGreen))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
                        } else if !manager.aacpSessionPhase.isActive {
                            Text("AACP")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { manager.state.effectiveOptimizedChargeLimitEnabled },
                            set: { manager.setOptimizedChargeLimit($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring)
                    }
                    .help("Optimized Charge Limit (AACP 0x3B) — holds charging around 80% to reduce battery aging")

                    if manager.state.isAnyComponentPausedAt80
                        && manager.state.effectiveOptimizedChargeLimitEnabled
                        && !manager.state.isOptimizedChargeLimitTempDisabled
                        && manager.state.isConnected {
                        Button {
                            manager.chargeToFullUntilTomorrow()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("Charge to Full Until Tomorrow")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(manager.aacpSessionPhase == .restoring)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            // 5. Audio Transport & Latency Controls

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text("Use MacBook Mic")
                        .font(.system(size: 12))
                    Spacer(minLength: 4)
                    Toggle("Use MacBook Mic", isOn: $stereoHFP.useMacBookMic)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .disabled(stereoHFP.lidClosed)
                .opacity(stereoHFP.lidClosed ? 0.5 : 1)
                .help(stereoHFP.lidClosed ? "Open the lid to use the MacBook microphone." : "Use the built-in mic with AirPods output. Stereo Call Audio resumes when the lid closes or this override is off.")

                Divider()
                    .padding(.vertical, 8)

                HStack(spacing: 6) {
                    Text("Instant AirPods Mic")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if stereoHFP.prewarmMic {
                        if stereoHFP.isEnabled && (stereoHFP.isKeeperHolding || stereoHFP.state.isActivelyHighStereo) {
                            Text("<100 ms")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .systemGreen))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
                        } else if stereoHFP.macMicActive {
                            Text("Off (Mac Mic)")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        } else if !stereoHFP.isEnabled {
                            Text("Needs Stereo")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(Color(nsColor: .systemOrange))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(nsColor: .systemOrange).opacity(0.16)))
                        } else {
                            Text("Standby")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                    }
                    Spacer(minLength: 4)
                    if stereoHFP.prewarmMic && stereoHFP.micAuthStatus == .denied {
                        Button("Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.mini)
                    }
                    Toggle("", isOn: Binding(
                        get: { stereoHFP.prewarmMic },
                        set: { stereoHFP.prewarmMic = $0 }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                .help("Keeps the Stereo Call Audio mic transport warm for <100 ms mic wake — zero recording and no orange mic dot. Active while Stereo Call Audio is on.")

                Divider()
                    .padding(.vertical, 8)

                HStack(spacing: 6) {
                    Text("Stereo Call Audio")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    stereoHFPStatusBadge
                    Spacer(minLength: 4)
                    Toggle("", isOn: Binding(
                        get: { stereoHFP.isEnabled },
                        set: { stereoHFP.isEnabled = $0 }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(stereoHFP.macMicActive || ((!manager.state.isConnected || !stereoHFP.isSupported) && !stereoHFP.isEnabled))
                }
                .help("\(stereoHFP.state.detailText). Note: holds AirPods in HFP call transport (tsco) while on so calls stay at 48 kHz; toggle off for A2DP music & Spatial Audio.")

                Divider()
                    .padding(.vertical, 8)

                LowLatencyGameModePopoverRow(
                    isConnected: manager.state.isConnected,
                    macAddress: manager.state.macAddress
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            HStack {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "studio")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("Settings…")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)

                Spacer()

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
            .padding(.top, 1)
        }
        .padding(14)
        .frame(width: 356, alignment: .top)
        .onAppear {
            manager.pollLiveHardwareState()
            spatialController.configure(macAddress: manager.state.macAddress)
            stereoHFP.configure(macAddress: manager.state.macAddress)
            stereoHFP.refreshDevices()
            LowLatencyGameModeController.shared.configure(macAddress: manager.state.macAddress)
            LowLatencyGameModeController.shared.refresh()
        }
    }

    private var yellowBadgeColor: Color {
        colorScheme == .dark
            ? Color(nsColor: .systemYellow)
            : Color(red: 0.72, green: 0.50, blue: 0.0)
    }

    @ViewBuilder
    private var stereoHFPStatusBadge: some View {
        switch stereoHFP.state {
        case .activeHighStereo:
            Text("48 kHz")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color(nsColor: .systemGreen).opacity(0.16)))
        case .off:
            Text("24 kHz")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(yellowBadgeColor)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color(nsColor: .systemYellow).opacity(0.16)))
        case .enabling, .disabling:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.65)
                .frame(width: 10, height: 10)
        case .blockedByBluetoothHID, .pendingAudioPause, .pendingMicReset, .activeLowOrDegraded:
            Text(stereoHFP.state.badgeText)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color(nsColor: .systemOrange).opacity(0.16)))
        case .waitingForOtherDevice, .pausedForIdleOrLock:
            Text(stereoHFP.state.badgeText)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        case .unavailable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var popoverAACPIndicator: some View {
        switch manager.aacpSessionPhase {
        case .takingOver, .verifying, .restoring:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.72)
                .frame(width: 9, height: 9)
        case .active:
            Circle()
                .fill(Color(nsColor: .systemGreen))
                .frame(width: 7, height: 7)
        case .failed, .rejected:
            Circle()
                .fill(Color(nsColor: .systemRed))
                .frame(width: 7, height: 7)
        case .inactive:
            EmptyView()
        }
    }

    private var popoverAACPTitle: String {
        switch manager.aacpSessionPhase {
        case .inactive:
            return "Adaptive Audio (AACP)"
        case .takingOver(let detail):
            return detail
        case .verifying:
            return "Connecting to AirPods…"
        case .active:
            return "Adaptive Audio (AACP)"
        case .restoring:
            return "Restoring macOS Handoff…"
        case .rejected, .failed:
            return "AACP Takeover Failed"
        }
    }

    private var popoverAACPSubtitle: String {
        switch manager.aacpSessionPhase {
        case .inactive:
            return "Adaptive noise, Conversational Awareness & Volume"
        case .takingOver, .verifying:
            return "Zero-drop L2CAP claim in progress…"
        case .active:
            return "Head Tracking & Handoff paused.\nTurn off Adaptive Audio to resume."
        case .restoring:
            return "Reconnecting macOS Bluetooth…"
        case .rejected(let detail), .failed(let detail):
            return detail
        }
    }

    private var popoverAACPTitleColor: Color {
        switch manager.aacpSessionPhase {
        case .failed, .rejected:
            return Color(nsColor: .systemRed)
        default:
            return .primary
        }
    }
}

// MARK: - Native Control Center Private SF Symbol Loader (`CoreGlyphsPrivate`)

struct PrivateSystemSymbolView: View {
    let name: String
    let size: CGFloat

    var body: some View {
        if let nsImg = Self.loadSymbol(named: name, size: size) {
            Image(nsImage: nsImg)
                .renderingMode(.template)
        } else {
            Image(systemName: "person.fill")
                .font(.system(size: size, weight: .semibold))
        }
    }

    private static func loadSymbol(named name: String, size: CGFloat) -> NSImage? {
        let sel = NSSelectorFromString("_imageWithSystemSymbolName:")
        let rawImg: NSImage? = {
            if let pub = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
                return pub
            }
            if NSImage.responds(to: sel),
               let priv = NSImage.perform(sel, with: name as NSString)?.takeUnretainedValue() as? NSImage {
                return priv
            }
            return nil
        }()
        guard let img = rawImg else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        let configured = img.withSymbolConfiguration(config) ?? img
        configured.isTemplate = true
        return configured
    }
}

// MARK: - Unified Single-Bar Listening Mode + Adaptive Audio Slider
//
// Discrete state (Off / Transparency / Adaptive / ANC, or Adaptive without AACP):
//   • Crisp Sequoia sliding capsule with balanced weighted segments & hairline dividers.
//   • Vibrates once (.alignment) ONLY when reaching a new mode (click or drag).
//
// Adaptive + AACP state:
//   • `Off` smoothly collapses away (120Hz Animatable interpolation) and the SAME single bar
//     expands into 3 equal stations: Transparency (left) · Adaptive (middle) · ANC (right).
//   • Scrubbing inside the Adaptive zone smoothly sweeps AACP 0x2E (0...100, center 50 = Default)
//     using the velocity-gated `SliderScratchHapticEngine` with center/edge major detents.
//   • Clicking Transparency/ANC or dragging all the way to either edge switches back to that mode
//     with a single mode-reached haptic, smoothly re-expanding `Off` on the left.

public struct SequoiaListeningModeSlider: View {
    public let listeningMode: ListeningMode
    public let allowOffMode: Bool
    public let isEnabled: Bool
    public let isAACPActive: Bool
    public let adaptiveNoiseStrength: Int
    public let showCardBackground: Bool
    public let onSelectMode: (ListeningMode) -> Void
    public let onChangeAdaptiveNoiseStrength: ((Int, Bool) -> Void)?

    @State private var pendingMode: ListeningMode? = nil
    @State private var pendingClearWorkItem: DispatchWorkItem? = nil
    @State private var isDragging: Bool = false
    @State private var dragBeganInAdaptive: Bool = false
    @State private var discreteDragOffset: CGFloat? = nil
    @State private var discreteDragWidth: CGFloat? = nil
    @State private var discreteDragPreviewMode: ListeningMode? = nil
    @State private var lastDiscreteHapticMode: ListeningMode? = nil
    @State private var localAdaptiveStrength: Double? = nil
    @State private var dragInitialStrength: Double = 50
    @State private var adaptiveDragExitMode: ListeningMode? = nil
    @State private var adaptiveHapticEngine = SliderScratchHapticEngine(
        slowScratchStep: 0.15,
        fastScratchStep: 0.018,
        slowVelocityThreshold: 0.35,
        fastVelocityThreshold: 2.20,
        minScratchInterval: 0.016,
        majorDetents: [0.0, 0.5, 1.0],
        detentTolerance: 0.004
    )

    public init(
        listeningMode: ListeningMode,
        allowOffMode: Bool = true,
        isEnabled: Bool = true,
        isAACPActive: Bool = false,
        adaptiveNoiseStrength: Int = 50,
        showCardBackground: Bool = true,
        onSelectMode: @escaping (ListeningMode) -> Void,
        onChangeAdaptiveNoiseStrength: ((Int, Bool) -> Void)? = nil
    ) {
        self.listeningMode = listeningMode
        self.allowOffMode = allowOffMode
        self.isEnabled = isEnabled
        self.isAACPActive = isAACPActive
        self.adaptiveNoiseStrength = adaptiveNoiseStrength
        self.showCardBackground = showCardBackground
        self.onSelectMode = onSelectMode
        self.onChangeAdaptiveNoiseStrength = onChangeAdaptiveNoiseStrength
    }

    private var effectiveMode: ListeningMode {
        pendingMode ?? listeningMode
    }

    /// True whenever the unified bar is in 3-station continuous Adaptive Audio fine-tune mode.
    private var isAdaptiveContinuous: Bool {
        isEnabled && isAACPActive && effectiveMode == .adaptive && onChangeAdaptiveNoiseStrength != nil
    }

    private var shouldShowOff: Bool {
        allowOffMode && !isAdaptiveContinuous
    }

    private var displayedStrength: Double {
        let raw = localAdaptiveStrength ?? Double(adaptiveNoiseStrength)
        return max(0, min(100, raw))
    }

    private func commitMode(_ chosen: ListeningMode, fireHaptic: Bool) {
        guard chosen != effectiveMode else { return }
        if fireHaptic {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        pendingMode = chosen
        pendingClearWorkItem?.cancel()
        let work = DispatchWorkItem {
            pendingMode = nil
        }
        pendingClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        onSelectMode(chosen)
    }

    private func resetDragState() {
        isDragging = false
        dragBeganInAdaptive = false
        discreteDragOffset = nil
        discreteDragWidth = nil
        discreteDragPreviewMode = nil
        lastDiscreteHapticMode = nil
        adaptiveDragExitMode = nil
        adaptiveHapticEngine.end()
    }

    public var body: some View {
        let track = ListeningModeUnifiedTrack(
            offVisibility: shouldShowOff ? 1.0 : 0.0,
            adaptiveProgress: isAdaptiveContinuous ? 1.0 : 0.0,
            isEnabled: isEnabled,
            effectiveMode: effectiveMode,
            isAdaptiveContinuous: isAdaptiveContinuous,
            displayedStrength: displayedStrength,
            isDragging: isDragging,
            dragBeganInAdaptive: dragBeganInAdaptive,
            discreteDragOffset: discreteDragOffset,
            discreteDragWidth: discreteDragWidth,
            discreteDragPreviewMode: discreteDragPreviewMode,
            adaptiveDragExitMode: adaptiveDragExitMode,
            onDragChanged: { locationX, startX, translationX, innerWidth, frames in
                handleDragChanged(
                    locationX: locationX,
                    startX: startX,
                    translationX: translationX,
                    innerWidth: innerWidth,
                    frames: frames
                )
            },
            onDragEnded: { locationX, innerWidth, frames in
                handleDragEnded(
                    locationX: locationX,
                    innerWidth: innerWidth,
                    frames: frames
                )
            }
        )
        .frame(height: 52)
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: shouldShowOff)
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: isAdaptiveContinuous)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onChange(of: listeningMode) { _, _ in
            pendingClearWorkItem?.cancel()
            pendingClearWorkItem = nil
            pendingMode = nil
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                resetDragState()
                localAdaptiveStrength = nil
                pendingClearWorkItem?.cancel()
                pendingClearWorkItem = nil
                pendingMode = nil
            }
        }
        .onChange(of: isAdaptiveContinuous) { _, active in
            if !active {
                localAdaptiveStrength = nil
                adaptiveDragExitMode = nil
            }
        }

        if showCardBackground {
            track
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.09), lineWidth: 0.7)
                        )
                )
        } else {
            track
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.7)
                        )
                )
        }
    }

    // MARK: - Unified Gesture Handling (Discrete Mode-Reached vs. Adaptive Scratch Haptics)

    private func snapAdaptiveStrength(_ raw: Double) -> Double {
        let clamped = max(0, min(100, raw))
        if abs(clamped - 50.0) <= 3.0 {
            return 50.0
        }
        return clamped.rounded()
    }

    private func adaptiveStrength(forPointerX pointerX: CGFloat, frames: ListeningModeTrackFrames) -> Double {
        let range = frames.adaptivePillCenterRange
        let span = max(1, range.upperBound - range.lowerBound)
        let frac = Double((pointerX - range.lowerBound) / span)
        return snapAdaptiveStrength(frac * 100.0)
    }

    private func handleDragChanged(
        locationX: CGFloat,
        startX: CGFloat,
        translationX: CGFloat,
        innerWidth: CGFloat,
        frames: ListeningModeTrackFrames
    ) {
        guard isEnabled else { return }

        if !isDragging && abs(translationX) >= 4 {
            isDragging = true
            dragBeganInAdaptive = isAdaptiveContinuous
            if dragBeganInAdaptive {
                dragInitialStrength = displayedStrength
                adaptiveDragExitMode = nil
                adaptiveHapticEngine.end()
            } else {
                let initial = effectiveMode
                discreteDragPreviewMode = initial
                lastDiscreteHapticMode = initial
            }
        }

        guard isDragging else { return }
        let pointerX = max(0, min(innerWidth, locationX))

        if dragBeganInAdaptive {
            // Crossing cleanly into the left Transparency or right ANC station locks onto that mode
            // with ONE crisp haptic (and 6pt hysteresis so the boundary never chatters).
            let leftEnter = frames.transparency.maxX - 4
            let leftLeave = frames.transparency.maxX + 4
            let rightEnter = frames.anc.x + 4
            let rightLeave = frames.anc.x - 4

            if pointerX <= leftEnter || (adaptiveDragExitMode == .transparency && pointerX < leftLeave) {
                if adaptiveDragExitMode != .transparency {
                    adaptiveDragExitMode = .transparency
                    adaptiveHapticEngine.end()
                    performSliderScratchHaptic(.majorDetent)
                }
                return
            }
            if pointerX >= rightEnter || (adaptiveDragExitMode == .anc && pointerX > rightLeave) {
                if adaptiveDragExitMode != .anc {
                    adaptiveDragExitMode = .anc
                    adaptiveHapticEngine.end()
                    performSliderScratchHaptic(.majorDetent)
                }
                return
            }

            if adaptiveDragExitMode != nil {
                adaptiveDragExitMode = nil
                dragInitialStrength = displayedStrength
                adaptiveHapticEngine.end()
            }

            let nextStrength = adaptiveStrength(forPointerX: pointerX, frames: frames)
            let haptic = adaptiveHapticEngine.update(
                value: nextStrength / 100.0,
                initialValue: dragInitialStrength / 100.0,
                timestamp: ProcessInfo.processInfo.systemUptime
            )
            performSliderScratchHaptic(haptic)
            localAdaptiveStrength = nextStrength
            onChangeAdaptiveNoiseStrength?(Int(nextStrength), false)
        } else {
            let thumb = frames.interpolatedDiscreteThumb(for: pointerX, includeOff: shouldShowOff)
            discreteDragOffset = thumb.x
            discreteDragWidth = thumb.width

            let targetMode = frames.mode(at: pointerX, includeOff: shouldShowOff)
            if discreteDragPreviewMode != targetMode {
                discreteDragPreviewMode = targetMode
            }
            if lastDiscreteHapticMode != targetMode {
                lastDiscreteHapticMode = targetMode
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
    }

    private func handleDragEnded(
        locationX: CGFloat,
        innerWidth: CGFloat,
        frames: ListeningModeTrackFrames
    ) {
        guard isEnabled else {
            resetDragState()
            return
        }

        let pointerX = max(0, min(innerWidth, locationX))
        let wasDragging = isDragging
        let wasAdaptiveDrag = dragBeganInAdaptive
        let exitMode = adaptiveDragExitMode
        let previewMode = discreteDragPreviewMode

        resetDragState()

        if wasDragging {
            if wasAdaptiveDrag {
                if let exitMode {
                    localAdaptiveStrength = nil
                    commitMode(exitMode, fireHaptic: false)
                } else {
                    let finalStrength = Int(adaptiveStrength(forPointerX: pointerX, frames: frames))
                    localAdaptiveStrength = nil
                    onChangeAdaptiveNoiseStrength?(finalStrength, true)
                }
            } else {
                let finalMode = previewMode ?? frames.mode(at: pointerX, includeOff: shouldShowOff)
                commitMode(finalMode, fireHaptic: false)
            }
        } else {
            // Simple click (no drag)
            if isAdaptiveContinuous {
                if pointerX < frames.transparency.maxX {
                    localAdaptiveStrength = nil
                    commitMode(.transparency, fireHaptic: true)
                } else if pointerX > frames.anc.x {
                    localAdaptiveStrength = nil
                    commitMode(.anc, fireHaptic: true)
                } else {
                    let centerX = frames.adaptive.midX
                    if abs(pointerX - centerX) <= 14 {
                        if Int(displayedStrength.rounded()) != 50 {
                            performSliderScratchHaptic(.majorDetent)
                        }
                        localAdaptiveStrength = nil
                        onChangeAdaptiveNoiseStrength?(50, true)
                    } else {
                        let clickedStrength = Int(adaptiveStrength(forPointerX: pointerX, frames: frames))
                        if clickedStrength != Int(displayedStrength.rounded()) {
                            let isDetent = (clickedStrength == 0 || clickedStrength == 50 || clickedStrength == 100)
                            performSliderScratchHaptic(isDetent ? .majorDetent : .scratchTick)
                        }
                        localAdaptiveStrength = nil
                        onChangeAdaptiveNoiseStrength?(clickedStrength, true)
                    }
                }
            } else {
                let clickedMode = frames.mode(at: pointerX, includeOff: shouldShowOff)
                commitMode(clickedMode, fireHaptic: true)
            }
        }
    }
}

// MARK: - 120Hz Animatable Track Geometry & Floating Adaptive Pill Rendering

private struct ListeningModeTrackFrames {
    struct Segment {
        let mode: ListeningMode
        let x: CGFloat
        let width: CGFloat
        var midX: CGFloat { x + width * 0.5 }
        var maxX: CGFloat { x + width }
    }

    let off: Segment
    let transparency: Segment
    let adaptive: Segment
    let anc: Segment
    let innerWidth: CGFloat

    /// Width of the floating Adaptive capsule inside the open middle track (`Transparency` ... `ANC`).
    var adaptivePillWidth: CGFloat {
        min(70, max(58, adaptive.width * 0.42))
    }

    /// Horizontal center range (`0...100`) that the floating Adaptive capsule travels cleanly
    /// between the `Transparency` and `ANC` stations without ever overlapping either label.
    var adaptivePillCenterRange: ClosedRange<CGFloat> {
        let half = adaptivePillWidth * 0.5
        let lo = adaptive.x + half
        let hi = max(lo, adaptive.maxX - half)
        return lo...hi
    }

    init(innerWidth: CGFloat, offVisibility: CGFloat, adaptiveProgress: CGFloat) {
        self.innerWidth = innerWidth
        let v = max(0, min(1, offVisibility))
        let a = max(0, min(1, adaptiveProgress))

        // Discrete weights (interpolated smoothly between 4-mode and 3-mode when Off is hidden)
        let dOff   = 0.82 * v
        let dTrans = 1.20 + (1.26 - 1.20) * v
        let dAdapt = 1.00 + (1.05 - 1.00) * v
        let dANC   = 0.80 + (0.87 - 0.80) * v
        let dSum   = max(0.0001, dOff + dTrans + dAdapt + dANC)

        let dOffF   = dOff / dSum
        let dTransF = dTrans / dSum
        let dAdaptF = dAdapt / dSum
        let dANCF   = dANC / dSum

        // Continuous Adaptive + AACP fractions: symmetric left/right endpoints (`24%` each = ~77pt)
        // framing a wide unobstructed `52%` (~168pt) center track where the floating Adaptive pill glides.
        let aOffF: CGFloat   = 0.0
        let aTransF: CGFloat = 0.24
        let aAdaptF: CGFloat = 0.52
        let aANCF: CGFloat   = 0.24

        let offW   = innerWidth * (dOffF   + (aOffF   - dOffF)   * a)
        let transW = innerWidth * (dTransF + (aTransF - dTransF) * a)
        let adaptW = innerWidth * (dAdaptF + (aAdaptF - dAdaptF) * a)
        let ancW   = innerWidth * (dANCF   + (aANCF   - dANCF)   * a)

        self.off          = Segment(mode: .off, x: 0, width: offW)
        self.transparency = Segment(mode: .transparency, x: offW, width: transW)
        self.adaptive     = Segment(mode: .adaptive, x: offW + transW, width: adaptW)
        self.anc          = Segment(mode: .anc, x: offW + transW + adaptW, width: ancW)
    }

    func visibleSegments(includeOff: Bool) -> [Segment] {
        includeOff ? [off, transparency, adaptive, anc] : [transparency, adaptive, anc]
    }

    func segment(for mode: ListeningMode) -> Segment {
        switch mode {
        case .off: return off
        case .transparency: return transparency
        case .adaptive: return adaptive
        case .anc: return anc
        }
    }

    func mode(at pointerX: CGFloat, includeOff: Bool) -> ListeningMode {
        let segs = visibleSegments(includeOff: includeOff)
        for seg in segs where pointerX < seg.maxX {
            return seg.mode
        }
        return segs.last?.mode ?? .anc
    }

    func interpolatedDiscreteThumb(for pointerX: CGFloat, includeOff: Bool) -> (x: CGFloat, width: CGFloat) {
        let segs = visibleSegments(includeOff: includeOff)
        guard let first = segs.first, let last = segs.last else { return (0, 0) }
        let clampedX = max(first.midX, min(last.midX, pointerX))
        for i in 0..<(segs.count - 1) {
            let left = segs[i]
            let right = segs[i + 1]
            if clampedX <= right.midX || i == segs.count - 2 {
                let span = max(0.0001, right.midX - left.midX)
                let t = max(0, min(1, (clampedX - left.midX) / span))
                return (
                    x: left.x + (right.x - left.x) * t,
                    width: left.width + (right.width - left.width) * t
                )
            }
        }
        return (last.x, last.width)
    }

    /// Maps Adaptive Noise Strength (`0...100`, where `50` = dead center) onto the floating
    /// Adaptive capsule's `(x, width)` strictly inside the open middle track (`adaptive.x ... adaptive.maxX`).
    func adaptivePill(forStrength strength: Double) -> (x: CGFloat, width: CGFloat) {
        let w = adaptivePillWidth
        let range = adaptivePillCenterRange
        let frac = CGFloat(max(0, min(100, strength)) / 100.0)
        let centerX = range.lowerBound + (range.upperBound - range.lowerBound) * frac
        return (x: centerX - w * 0.5, width: w)
    }
}

private struct ListeningModeUnifiedTrack: View, Animatable {
    var offVisibility: CGFloat
    var adaptiveProgress: CGFloat
    let isEnabled: Bool
    let effectiveMode: ListeningMode
    let isAdaptiveContinuous: Bool
    let displayedStrength: Double
    let isDragging: Bool
    let dragBeganInAdaptive: Bool
    let discreteDragOffset: CGFloat?
    let discreteDragWidth: CGFloat?
    let discreteDragPreviewMode: ListeningMode?
    let adaptiveDragExitMode: ListeningMode?
    let onDragChanged: (CGFloat, CGFloat, CGFloat, CGFloat, ListeningModeTrackFrames) -> Void
    let onDragEnded: (CGFloat, CGFloat, ListeningModeTrackFrames) -> Void

    private let inset: CGFloat = 3.0

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(offVisibility, adaptiveProgress) }
        set {
            offVisibility = newValue.first
            adaptiveProgress = newValue.second
        }
    }

    private func pillGeometry(frames: ListeningModeTrackFrames) -> (x: CGFloat, width: CGFloat) {
        if isDragging {
            if dragBeganInAdaptive {
                if let exitMode = adaptiveDragExitMode {
                    let seg = frames.segment(for: exitMode)
                    return (seg.x, seg.width)
                }
                return frames.adaptivePill(forStrength: displayedStrength)
            } else if let x = discreteDragOffset, let w = discreteDragWidth {
                return (x, w)
            }
        }

        if isAdaptiveContinuous || adaptiveProgress > 0.5 {
            if isAdaptiveContinuous {
                return frames.adaptivePill(forStrength: displayedStrength)
            }
        }
        let seg = frames.segment(for: effectiveMode)
        return (seg.x, seg.width)
    }

    private var highlightedDiscreteMode: ListeningMode? {
        if isDragging && !dragBeganInAdaptive {
            return discreteDragPreviewMode ?? effectiveMode
        }
        if isAdaptiveContinuous {
            return adaptiveDragExitMode
        }
        return effectiveMode
    }

    private var floatingAdaptiveLabel: String {
        if isDragging && dragBeganInAdaptive && adaptiveDragExitMode == nil {
            let s = Int(displayedStrength.rounded())
            if s == 50 { return "Default" }
            return s < 50 ? "More Noise" : "Less Noise"
        }
        return "Adaptive"
    }

    var body: some View {
        GeometryReader { geo in
            let innerWidth = max(1, geo.size.width - inset * 2)
            let thumbHeight = max(1, geo.size.height - inset * 2)
            let frames = ListeningModeTrackFrames(
                innerWidth: innerWidth,
                offVisibility: offVisibility,
                adaptiveProgress: adaptiveProgress
            )
            let pill = pillGeometry(frames: frames)
            let offOpacity = Double(max(0, min(1, (offVisibility - 0.15) / 0.85)))
            let railOpacity = Double(max(0, min(1, (adaptiveProgress - 0.25) / 0.75)))
            let discreteLayerOpacity = Double(max(0, min(1, 1.0 - adaptiveProgress * 1.35)))
            let isFloatingAdaptivePill = isEnabled && isAdaptiveContinuous && adaptiveDragExitMode == nil

            ZStack(alignment: .topLeading) {
                // 1. Subtle hairline dividers (discrete mode only; fade out cleanly in Adaptive continuous mode)
                if discreteLayerOpacity > 0.01 {
                    let dividerHeight = max(12, thumbHeight * 0.46)
                    let dividerY = inset + (thumbHeight - dividerHeight) * 0.5
                    let boundaries: [(x: CGFloat, left: ListeningMode, right: ListeningMode, vis: Double)] = [
                        (frames.transparency.x, .off, .transparency, offOpacity),
                        (frames.adaptive.x, .transparency, .adaptive, 1.0),
                        (frames.anc.x, .adaptive, .anc, 1.0)
                    ]
                    ForEach(0..<boundaries.count, id: \.self) { idx in
                        let b = boundaries[idx]
                        let adjacent = isEnabled && (highlightedDiscreteMode == b.left || highlightedDiscreteMode == b.right)
                        Capsule()
                            .fill(Color.primary.opacity(0.10))
                            .frame(width: 1, height: dividerHeight)
                            .offset(x: inset + b.x - 0.5, y: dividerY)
                            .opacity(adjacent ? 0 : b.vis * discreteLayerOpacity)
                            .animation(.easeInOut(duration: 0.14), value: highlightedDiscreteMode)
                    }
                }

                // 2. macOS Sequoia recessed capsule slider track with soft center-to-pill accent fill
                if railOpacity > 0.01 {
                    let railHeight: CGFloat = 14
                    let railY = inset + (thumbHeight - railHeight) * 0.5
                    let railLeft = inset + frames.adaptive.x + 6
                    let railRight = inset + frames.adaptive.maxX - 6
                    let railWidth = max(1, railRight - railLeft)
                    let centerX = inset + frames.adaptive.midX
                    let pillCenterX = inset + pill.x + pill.width * 0.5

                    ZStack(alignment: .leading) {
                        // Recessed Sequoia capsule groove (echoing Control Center Sound/Display sliders)
                        Capsule()
                            .fill(Color.primary.opacity(0.09))

                        // Smooth accent fill from exact center Default (50%) into the floating Adaptive pill
                        if isFloatingAdaptivePill {
                            let localCenter = centerX - railLeft
                            let localPillCenter = max(0, min(railWidth, pillCenterX - railLeft))
                            let beamStart = min(localCenter, localPillCenter)
                            let beamWidth = abs(localPillCenter - localCenter)
                            let towardRight = localPillCenter >= localCenter
                            if beamWidth > 1 {
                                Rectangle()
                                    .fill(
                                        LinearGradient(
                                            colors: towardRight
                                                ? [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.78)]
                                                : [Color.accentColor.opacity(0.78), Color.accentColor.opacity(0.28)],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: beamWidth, height: railHeight)
                                    .offset(x: beamStart)
                                    .animation(
                                        isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                                        value: displayedStrength
                                    )
                            }
                        }

                        // Single crisp center Default detent marker tucked neatly inside the capsule
                        Capsule()
                            .fill(Color.primary.opacity(0.32))
                            .frame(width: 1.75, height: 8)
                            .offset(x: (centerX - railLeft) - 0.875)
                    }
                    .frame(width: railWidth, height: railHeight)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(Color.primary.opacity(0.10), lineWidth: 0.6)
                    )
                    .offset(x: railLeft, y: railY)
                    .opacity(railOpacity)
                    .allowsHitTesting(false)
                }

                // 3. Unselected icons + labels layer (Adaptive base label fades away once floating pill takes over)
                labelsLayer(
                    frames: frames,
                    thumbHeight: thumbHeight,
                    offOpacity: offOpacity,
                    adaptiveStaticOpacity: discreteLayerOpacity,
                    isWhiteMask: false
                )
                .padding(inset)

                // 4. Solid macOS Sequoia accent sliding capsule
                if isEnabled {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor)
                        .shadow(
                            color: isFloatingAdaptivePill ? Color.black.opacity(0.22) : .clear,
                            radius: isFloatingAdaptivePill ? 3 : 0,
                            y: isFloatingAdaptivePill ? 1 : 0
                        )
                        .frame(width: max(1, pill.width), height: thumbHeight)
                        .offset(x: inset + pill.x, y: inset)
                        .animation(
                            isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                            value: effectiveMode
                        )
                        .animation(
                            isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                            value: displayedStrength
                        )
                        .animation(
                            .spring(response: 0.16, dampingFraction: 0.90),
                            value: adaptiveDragExitMode
                        )
                }

                // 5a. Floating Adaptive pill's own crisp white icon + label (moves WITH the pill — zero clipped letters!)
                if isFloatingAdaptivePill {
                    VStack(spacing: 4) {
                        glyph(for: .adaptive)
                            .frame(height: 19)
                            .foregroundStyle(Color.white)
                        Text(floatingAdaptiveLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(height: 13)
                    }
                    .padding(.horizontal, 3)
                    .offset(y: 1.5)
                    .frame(width: max(1, pill.width), height: thumbHeight)
                    .offset(x: inset + pill.x, y: inset)
                    .opacity(railOpacity)
                    .allowsHitTesting(false)
                    .animation(
                        isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                        value: displayedStrength
                    )
                    .animation(
                        isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                        value: effectiveMode
                    )
                }

                // 5b. Pure-white masked top icons + labels for discrete segments (Off / Transparency / ANC,
                //     and Adaptive in discrete non-AACP mode, plus Transparency/ANC snap-exit during Adaptive drag)
                if isEnabled && (!isFloatingAdaptivePill || discreteLayerOpacity > 0.01) {
                    labelsLayer(
                        frames: frames,
                        thumbHeight: thumbHeight,
                        offOpacity: offOpacity,
                        adaptiveStaticOpacity: discreteLayerOpacity,
                        isWhiteMask: true
                    )
                    .padding(inset)
                    .allowsHitTesting(false)
                    .mask(
                        ZStack(alignment: .topLeading) {
                            Color.clear
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .frame(width: max(1, pill.width), height: thumbHeight)
                                .offset(x: inset + pill.x, y: inset)
                                .animation(
                                    isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                                    value: effectiveMode
                                )
                                .animation(
                                    isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                                    value: displayedStrength
                                )
                                .animation(
                                    .spring(response: 0.16, dampingFraction: 0.90),
                                    value: adaptiveDragExitMode
                                )
                        }
                    )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        onDragChanged(
                            value.location.x - inset,
                            value.startLocation.x - inset,
                            value.translation.width,
                            innerWidth,
                            frames
                        )
                    }
                    .onEnded { value in
                        onDragEnded(
                            value.location.x - inset,
                            innerWidth,
                            frames
                        )
                    }
            )
        }
    }

    private func labelsLayer(
        frames: ListeningModeTrackFrames,
        thumbHeight: CGFloat,
        offOpacity: Double,
        adaptiveStaticOpacity: Double,
        isWhiteMask: Bool
    ) -> some View {
        HStack(spacing: 0) {
            // Off segment collapses width smoothly to 0 while keeping fixed inner layout so text never squishes
            segmentLabel(for: .off, isWhiteMask: isWhiteMask)
                .frame(width: 60, height: thumbHeight)
                .frame(width: frames.off.width, height: thumbHeight)
                .clipped()
                .opacity(offOpacity)

            segmentLabel(for: .transparency, isWhiteMask: isWhiteMask)
                .frame(width: frames.transparency.width, height: thumbHeight)

            segmentLabel(for: .adaptive, isWhiteMask: isWhiteMask)
                .frame(width: frames.adaptive.width, height: thumbHeight)
                .opacity(adaptiveStaticOpacity)

            segmentLabel(for: .anc, isWhiteMask: isWhiteMask)
                .frame(width: frames.anc.width, height: thumbHeight)
        }
    }

    private func segmentLabel(for mode: ListeningMode, isWhiteMask: Bool) -> some View {
        VStack(spacing: 4) {
            glyph(for: mode)
                .frame(height: 19)
                .foregroundStyle(isWhiteMask ? Color.white : Color.primary.opacity(0.80))
            Text(title(for: mode))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isWhiteMask ? Color.white : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(height: 13)
        }
        .padding(.horizontal, 2)
        .offset(y: 1.5)
        .help(helpText(for: mode))
    }

    private func title(for mode: ListeningMode) -> String {
        switch mode {
        case .off: return "Off"
        case .transparency: return "Transparency"
        case .adaptive: return "Adaptive"
        case .anc: return "ANC"
        }
    }

    private func helpText(for mode: ListeningMode) -> String {
        if isAdaptiveContinuous && mode == .adaptive {
            return "Drag left toward Transparency (More Noise) or right toward ANC (Less Noise) · Click center for Default"
        }
        return title(for: mode)
    }

    @ViewBuilder
    private func glyph(for mode: ListeningMode) -> some View {
        switch mode {
        case .off: PrivateSystemSymbolView(name: "person.open.fill", size: 17.0)
        case .transparency: PrivateSystemSymbolView(name: "person.and.background.dotted", size: 17.0)
        case .adaptive: PrivateSystemSymbolView(name: "person.and.sparkles.fill", size: 17.0)
        case .anc: PrivateSystemSymbolView(name: "person.closed.fill", size: 17.0)
        }
    }
}

/// Backwards-compatible wrapper preserving the public `SequoiaListeningModeButtons` API for `MainDashboardView`.
public struct SequoiaListeningModeButtons: View {
    public let listeningMode: ListeningMode
    public let allowOffMode: Bool
    public let isEnabled: Bool
    public let onSelectMode: (ListeningMode) -> Void

    public init(
        listeningMode: ListeningMode,
        allowOffMode: Bool = true,
        isEnabled: Bool = true,
        onSelectMode: @escaping (ListeningMode) -> Void
    ) {
        self.listeningMode = listeningMode
        self.allowOffMode = allowOffMode
        self.isEnabled = isEnabled
        self.onSelectMode = onSelectMode
    }

    public var body: some View {
        SequoiaListeningModeSlider(
            listeningMode: listeningMode,
            allowOffMode: allowOffMode,
            isEnabled: isEnabled,
            showCardBackground: false,
            onSelectMode: onSelectMode
        )
    }
}

// MARK: - Native macOS Spatial Audio Card (Dolby Atmos / Multichannel & Spatialize Stereo: Off / Fixed / Head Tracked)

/// Geometric lettering measured from the Music reference at 2x.
/// Keep the y descender below the emblem's baseline.
private struct DolbyAtmosLettering: View {
    private static let outlines = """
    M0 0 L7 0 C20 0 20 20 7 20 L0 20 Z
    M3.1 3 L7 3 C16 3 16 17 7 17 L3.1 17 Z
    M26 5.5 C36 5.5 36 20.5 26 20.5 C16 20.5 16 5.5 26 5.5 Z
    M26 8.4 C32 8.4 32 17.6 26 17.6 C20 17.6 20 8.4 26 8.4 Z
    M36 0 L39 0 L39 20 L36 20 Z
    M42 0 L45 0 L45 7.3 C49 3.2 57 6 57 13 C57 20 49 22.8 45 18.7 L45 20 L42 20 Z
    M49.5 8.4 C55.5 8.4 55.5 17.6 49.5 17.6 C43.5 17.6 43.5 8.4 49.5 8.4 Z
    M57.5 6 L61 6 L65 15.8 L69 6 L72.3 6 L64 25 L60.7 25 L63.4 19.5 Z
    """

    // A separate, lighter stroke keeps Atmos distinct at menu-bar size.
    private static let atmos = """
    M77 20 L85 1 L86 1 L94 20 M79.7 14 L91.3 14
    M95 7 L104 7 M99 2 L99 15 Q99 20 104.5 18.8
    M108 20 L108 6 M108 11 C108 5 117.5 4 117.5 11 L117.5 20
    M117.5 11 C117.5 5 127 4 127 11 L127 20
    M137.5 6.5 C146.2 6.5 146.2 19.5 137.5 19.5 C128.8 19.5 128.8 6.5 137.5 6.5 Z
    M156 9 C153 4.5 147.5 6.7 147.5 9.6 C147.5 13.8 156 11.6 156 16.2 C156 20.1 149.4 20.9 147 16.7
    """

    var body: some View {
        let box = CGSize(width: 157, height: 25)
        ZStack {
            SVGPathShape(svgPath: Self.outlines, viewBox: box)
                .fill(style: FillStyle(eoFill: true))
            SVGPathShape(svgPath: Self.atmos, viewBox: box)
                .stroke(style: StrokeStyle(lineWidth: 0.72, lineJoin: .round))
        }
            .frame(width: 62.8, height: 10)
            .offset(y: 0.5)
            .accessibilityLabel("Dolby Atmos")
    }
}

/// Crisp vector Dolby Double-D emblem (`D Ɑ`) displayed strictly to the left of Dolby format labels
/// (`Dolby Atmos` / `Dolby Audio`) when a Dolby track is actively playing.
public struct DolbyLogoMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let r = h / 2.0
        let midY = rect.minY + r
        // Classic Dolby Double-D proportions (~1.44:1 aspect ratio, crisp center gap).
        let centerGap = max(0.8, w * 0.055)
        let leftArcMaxX = rect.minX + (w - centerGap) / 2.0
        let leftCx = max(rect.minX, leftArcMaxX - r)
        let rightArcMinX = rect.maxX - (w - centerGap) / 2.0
        let rightCx = min(rect.maxX, rightArcMinX + r)

        var path = Path()

        // Left D: flat vertical spine on far left, semicircular curve facing inward (right)
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: leftCx, y: rect.minY))
        path.addArc(
            center: CGPoint(x: leftCx, y: midY),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()

        // Right D (mirrored): flat vertical spine on far right, semicircular curve facing inward (left)
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rightCx, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rightCx, y: midY),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: true
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()

        return path
    }
}

public struct SequoiaSpatialAudioCard: View {
    public let status: SpatialAudioStatus
    public let isConnected: Bool
    public let isPausedByStereoHFP: Bool
    public let isAACPSessionActive: Bool
    public let trackingWarning: String?
    public let isTrackingInactive: Bool
    public let onSelectMode: (SpatialAudioMode) -> Void
    public let onOpenAccessibilitySettings: () -> Void
    public let onEndAACPSession: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        status: SpatialAudioStatus,
        isConnected: Bool,
        isPausedByStereoHFP: Bool = false,
        isAACPSessionActive: Bool = false,
        trackingWarning: String? = nil,
        isTrackingInactive: Bool = false,
        onSelectMode: @escaping (SpatialAudioMode) -> Void,
        onOpenAccessibilitySettings: @escaping () -> Void = {
            SpatialAudioController.openHeadTrackingAccessibilitySettings()
        },
        onEndAACPSession: (() -> Void)? = nil
    ) {
        self.status = status
        self.isConnected = isConnected
        self.isPausedByStereoHFP = isPausedByStereoHFP
        self.isAACPSessionActive = isAACPSessionActive
        self.trackingWarning = trackingWarning
        self.isTrackingInactive = isTrackingInactive
        self.onSelectMode = onSelectMode
        self.onOpenAccessibilitySettings = onOpenAccessibilitySettings
        self.onEndAACPSession = onEndAACPSession
    }

    private var isInteractive: Bool {
        isConnected && status.isAvailable
    }

    private var subtitleText: String {
        if !isConnected { return "Disconnected" }
        if !status.isAvailable && isPausedByStereoHFP { return "Paused (Stereo HFP)" }
        return status.statusSubtitle
    }

    private var showDolbyLogo: Bool {
        isConnected && status.isDolbyFormat
    }

    @ViewBuilder
    private var spatialSubtitleView: some View {
        if showDolbyLogo {
            let baseLabel = status.formatLabel ?? "Dolby Atmos"
            HStack(spacing: 4) {
                if baseLabel == "Dolby Atmos" {
                    DolbyAtmosLettering()
                } else {
                    Text(baseLabel).font(.system(size: 11, weight: .light))
                }
                if effectiveDisplayedMode == .off {
                    Text("Available").font(.system(size: 10.5, weight: .regular))
                }
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else {
            Text(subtitleText)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var showHeadTrackBanner: Bool {
        isConnected && (trackingWarning != nil || isAACPSessionActive || status.isHeadTrackingDisabledByAccessibility || status.headTrackingBlockedByAppName != nil)
    }

    private var effectiveDisplayedMode: SpatialAudioMode {
        // Override to Fixed only when head tracking is genuinely inactive (AACP holds PSM 0x1001,
        // macOS paused head tracking, or a bud is out of ear). Never hide CoreAudio's true
        // Head Tracked state on a transient stall warning.
        if (isAACPSessionActive || isTrackingInactive) && status.mode == .headTracked {
            return .fixed
        }
        return status.mode
    }

    private var warningTint: Color {
        colorScheme == .dark
            ? Color(nsColor: .systemYellow)
            : Color(red: 0.72, green: 0.50, blue: 0.0)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(status.sectionTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    if showDolbyLogo {
                        DolbyLogoMark()
                            .frame(width: 11.2, height: 8)
                            .offset(y: -0.5)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    spatialSubtitleView
                }
                .fixedSize(horizontal: showDolbyLogo, vertical: true)
            }
            .transaction { $0.animation = nil }

            SequoiaSegmentedSlider(
                options: SpatialAudioMode.allCases,
                selection: effectiveDisplayedMode,
                isEnabled: isInteractive,
                height: 44,
                trackCornerRadius: 10,
                thumbCornerRadius: 8,
                inset: 2.5,
                isOptionSelectable: { mode in
                    !isHeadTrackUnavailable(mode) && !isBlockedByAccessibility(mode)
                },
                isOptionDimmed: { mode in
                    isHeadTrackUnavailable(mode) || isBlockedByAccessibility(mode)
                },
                helpText: { mode in
                    spatialHelpText(for: mode)
                },
                accessibilityLabelText: { mode in
                    "\(status.sectionTitle) \(mode.rawValue)"
                },
                onSelect: { mode in
                    onSelectMode(mode)
                },
                onTapBlockedOption: { mode in
                    if isBlockedByAccessibility(mode) {
                        onOpenAccessibilitySettings()
                    }
                }
            ) { mode, isHighlighted in
                VStack(spacing: 3) {
                    spatialGlyph(for: mode)
                        .frame(height: 16)
                        .foregroundStyle(isHighlighted ? Color.white : Color.primary.opacity(0.80))
                    Text(mode.rawValue)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isHighlighted ? Color.white : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(height: 12)
                }
                .padding(.horizontal, 2)
                .offset(y: 1)
            }

            if showHeadTrackBanner {
                if isAACPSessionActive {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(warningTint)
                        Text("Head Tracking paused on AACP")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let onEndAACPSession {
                            Button("Turn Off") {
                                onEndAACPSession()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(warningTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color(nsColor: .systemYellow).opacity(0.16)))
                        }
                    }
                    .padding(.top, 1)
                    .help("Head Tracking IMU sensors stream over AACP (PSM 0x1001). Your Adaptive Audio settings persist on the AirPods — toggle Adaptive Audio (AACP) off to restore Head Tracking, Handoff, and System Settings battery updates.")
                } else if let blocker = status.headTrackingBlockedByAppName {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(warningTint)
                        Text("Head Tracking paused by \(blocker)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 1)
                    .help(
                        blocker == "SoundSource"
                            ? "SoundSource's Audio Routing Kit (ARK) pauses macOS Head Tracking while processing AirPods audio. Uncheck \"Audio Processing\" under SoundSource → Audio Devices → AirPods → Advanced."
                            : "\(blocker) (Audio Routing Kit) is holding an active route or default-output capture on your AirPods, which pauses macOS Head Tracking. Disable \(blocker) or remove its AirPods / Default Output route to restore Head Tracking."
                    )
                } else if let trackingWarning, !status.isHeadTrackingDisabledByAccessibility {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(warningTint)
                        Text(trackingWarning).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if status.isHeadTrackingAvailable {
                            Button("Retry") { onSelectMode(.headTracked) }
                                .buttonStyle(.plain).foregroundStyle(warningTint)
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(warningTint)
                        Text("Head Tracking is off in Accessibility")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Enable…") {
                            onOpenAccessibilitySettings()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(warningTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(nsColor: .systemYellow).opacity(0.16)))
                    }
                    .padding(.top, 1)
                    .help("Enable \"Spatial audio follows head movements\" in System Settings → Accessibility → Audio")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    private func isBlockedByAACP(_ mode: SpatialAudioMode) -> Bool {
        mode == .headTracked && isAACPSessionActive
    }

    private func isBlockedByARK(_ mode: SpatialAudioMode) -> Bool {
        mode == .headTracked && !isBlockedByAACP(mode) && status.headTrackingBlockedByAppName != nil
    }

    private func isBlockedByAccessibility(_ mode: SpatialAudioMode) -> Bool {
        mode == .headTracked && !isBlockedByAACP(mode) && status.isHeadTrackingDisabledByAccessibility && !isBlockedByARK(mode)
    }

    private func isHeadTrackUnavailable(_ mode: SpatialAudioMode) -> Bool {
        mode == .headTracked && (isBlockedByAACP(mode) || isBlockedByARK(mode) || (!status.isHeadTrackingAvailable && !isBlockedByAccessibility(mode)))
    }

    private func spatialHelpText(for mode: SpatialAudioMode) -> String {
        if isBlockedByAACP(mode) {
            return "Head Tracking requires macOS bluetoothd to hold AACP (PSM 0x1001). Toggle Adaptive Audio (AACP) off to use Head Tracked Spatial Audio."
        }
        if isBlockedByARK(mode) {
            return "Head Tracking is paused by \(status.headTrackingBlockedByAppName ?? "ARK") while processing AirPods audio"
        }
        if isBlockedByAccessibility(mode) {
            return "Click to enable \"Spatial audio follows head movements\" in System Settings → Accessibility → Audio"
        }
        return "\(status.sectionTitle): \(mode.rawValue)"
    }

    @ViewBuilder
    private func spatialGlyph(for mode: SpatialAudioMode) -> some View {
        switch mode {
        case .off:
            Image(systemName: "person.fill")
                .font(.system(size: 13.5, weight: .medium))
        case .fixed:
            PrivateSystemSymbolView(name: "person.spatialaudio.stereo.fill", size: 14.0)
        case .headTracked:
            PrivateSystemSymbolView(name: "person.spatialaudio.fill", size: 13.5)
        }
    }
}

private func performSliderScratchHaptic(_ event: SliderScratchHapticEngine.Event) {
    switch event {
    case .none:
        break
    case .scratchTick:
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    case .majorDetent:
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

// MARK: - Sequoia-style Volume Slider (Control Center "Sound", Real-Time CoreAudio Listener, No Haptics)

public struct SequoiaVolumeSlider: View {
    @ObservedObject private var volumeObserver = SystemVolumeObserver.shared
    @State private var displayedVolume: Double = SystemVolumeObserver.shared.effectiveVolume
    @State private var dragging = false

    private let airPodsAddress: String?

    public init(airPodsAddress: String?) {
        self.airPodsAddress = airPodsAddress
    }

    private var speakerSymbol: String {
        switch displayedVolume {
        case ..<0.001: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sound")
                .font(.system(size: 12, weight: .semibold))
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(h, w * displayedVolume))
                    Image(systemName: speakerSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.55))
                        .frame(width: h, height: h, alignment: .center)
                        .animation(nil, value: speakerSymbol)
                }
                .contentShape(Capsule())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            guard volumeObserver.canAdjustVolume else { return }
                            let raw = min(1, max(0, Double(g.location.x / max(w, 1))))
                            let next = raw <= 0.005 ? 0.0 : (raw >= 0.995 ? 1.0 : raw)
                            dragging = true
                            displayedVolume = next
                            volumeObserver.setVolume(next)
                        }
                        .onEnded { _ in
                            dragging = false
                        }
                )
            }
            .frame(height: 22)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .disabled(!volumeObserver.canAdjustVolume)
        .opacity(volumeObserver.canAdjustVolume ? 1 : 0.5)
        .help(volumeObserver.canAdjustVolume ? "Adjust AirPods volume" : "Select your AirPods as the sound output to adjust volume.")
        .onChange(of: airPodsAddress, initial: true) { _, address in
            volumeObserver.configure(airPodsAddress: address)
        }
        .onChange(of: volumeObserver.canAdjustVolume, initial: true) { _, enabled in
            dragging = false
            displayedVolume = enabled ? volumeObserver.effectiveVolume : 0
        }
        // Real-time CoreAudio listener: animate hardware volume keys & Control Center changes smoothly & snappily.
        .onChange(of: volumeObserver.effectiveVolume) { _, newValue in
            guard volumeObserver.canAdjustVolume, !dragging else { return }
            withAnimation(.interpolatingSpring(stiffness: 420, damping: 34)) {
                displayedVolume = newValue
            }
        }
    }
}

// MARK: - Apple-Style "Customize Adaptive Audio" Slider (More Noise · Default · Less Noise)
//
// Wire byte on AACP 0x2E (`AUTO_ANC_STRENGTH`):
//     0 (0x00) = More Noise (left end, Transparency icon, minimum Auto-ANC)
//    50 (0x32) = Default (center detent)
//   100 (0x64) = Less Noise (right end, ANC icon, maximum Auto-ANC)

public struct SequoiaAdaptiveSlider: View {
    public let ancStrength: Int
    public let showHeader: Bool
    public let isGreyedOut: Bool
    public let onChange: (Int, Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var localStrength: Double? = nil
    @State private var isDragging: Bool = false
    @State private var dragInitialStrength: Double = 50
    @State private var hapticEngine = SliderScratchHapticEngine(
        slowScratchStep: 0.15,
        fastScratchStep: 0.018,
        slowVelocityThreshold: 0.35,
        fastVelocityThreshold: 2.20,
        minScratchInterval: 0.016,
        majorDetents: [0.0, 0.5, 1.0],
        detentTolerance: 0.004
    )

    public init(
        ancStrength: Int,
        showHeader: Bool = true,
        isGreyedOut: Bool = false,
        onChange: @escaping (Int, Bool) -> Void
    ) {
        self.ancStrength = ancStrength
        self.showHeader = showHeader
        self.isGreyedOut = isGreyedOut
        self.onChange = onChange
    }

    /// Solid, 100% opaque thumb color so the track never bleeds through even when greyed out.
    private var thumbFillColor: Color {
        if isGreyedOut {
            return colorScheme == .dark ? Color(white: 0.56) : Color(white: 0.82)
        }
        return Color.white
    }

    private func iconColor(isActive: Bool) -> Color {
        if isGreyedOut {
            return Color.secondary.opacity(0.55)
        }
        return isActive ? Color.primary : Color.secondary
    }

    /// Visual position `0...100`: `0` = More Noise (left), `50` = Default (center), `100` = Less Noise (right).
    private var displayedStrength: Double {
        localStrength ?? Double(max(0, min(100, ancStrength)))
    }

    private var positionLabel: String {
        let strength = Int(displayedStrength.rounded())
        if strength <= 2 { return "More Noise" }
        if (48...52).contains(strength) { return "Default" }
        if strength >= 98 { return "Less Noise" }
        return strength < 50 ? "More Noise (\(strength)%)" : "Less Noise (\(strength)%)"
    }

    private func snapStrength(_ raw: Double) -> Double {
        let clamped = max(0, min(100, raw))
        if clamped <= 3.5 { return 0 }
        if abs(clamped - 50) <= 3.5 { return 50 }
        if clamped >= 96.5 { return 100 }
        return clamped.rounded()
    }

    private func fireDetentHaptic() {
        performSliderScratchHaptic(.majorDetent)
    }

    private func selectPreset(_ targetANC: Int) {
        if ancStrength != targetANC {
            fireDetentHaptic()
        }
        localStrength = nil
        onChange(targetANC, true)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showHeader {
                HStack {
                    Text("Customize Adaptive Audio")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(positionLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                // Left: More Noise (Transparency icon) -> 0x00
                Button {
                    selectPreset(0)
                } label: {
                    PrivateSystemSymbolView(name: "person.and.background.dotted", size: 13.5)
                        .foregroundStyle(iconColor(isActive: displayedStrength <= 2))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .help("More Noise (closer to Transparency)")

                GeometryReader { geo in
                    let thumbDiameter: CGFloat = 15
                    let thumbRadius = thumbDiameter / 2
                    let usableWidth = max(1, geo.size.width - thumbDiameter)
                    let fraction = CGFloat(displayedStrength / 100.0)
                    let thumbX = thumbRadius + usableWidth * fraction
                    let centerX = thumbRadius + usableWidth * 0.5
                    let fillMinX = min(centerX, thumbX)
                    let fillWidth = abs(thumbX - centerX)

                    ZStack(alignment: .leading) {
                        // Base capsule track
                        Capsule()
                            .fill(Color.primary.opacity(isGreyedOut ? 0.11 : 0.15))
                            .frame(width: usableWidth, height: 4.5)
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)

                        // Subtle 3-point detents: More Noise (0), Default (50), Less Noise (100)
                        ForEach([0.0, 0.5, 1.0], id: \.self) { tick in
                            Capsule()
                                .fill(Color.primary.opacity(isGreyedOut ? (tick == 0.5 ? 0.22 : 0.14) : (tick == 0.5 ? 0.35 : 0.22)))
                                .frame(width: 2, height: tick == 0.5 ? 10 : 8)
                                .position(x: thumbRadius + usableWidth * CGFloat(tick), y: geo.size.height / 2)
                        }

                        // Bidirectional highlight from Default center to thumb (muted grey when greyed out)
                        if fillWidth > 1 {
                            Capsule()
                                .fill(isGreyedOut ? Color.primary.opacity(0.24) : Color.accentColor)
                                .frame(width: fillWidth, height: 4.5)
                                .position(x: fillMinX + fillWidth / 2, y: geo.size.height / 2)
                        }

                        // Smooth circular thumb (always 100% opaque so track never bleeds through)
                        Circle()
                            .fill(thumbFillColor)
                            .frame(width: thumbDiameter, height: thumbDiameter)
                            .overlay(
                                Circle()
                                    .stroke(Color.black.opacity(isGreyedOut ? 0.18 : 0.12), lineWidth: 0.5)
                            )
                            .shadow(color: .black.opacity(isGreyedOut ? 0.18 : 0.28), radius: 2, y: 1)
                            .position(x: thumbX, y: geo.size.height / 2)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let rawFraction = (value.location.x - thumbRadius) / usableWidth
                                let snapped = snapStrength(Double(rawFraction) * 100.0)
                                let snappedInt = Int(snapped)

                                if !isDragging {
                                    isDragging = true
                                    dragInitialStrength = snapStrength(Double(ancStrength))
                                }

                                let haptic = hapticEngine.update(
                                    value: snapped / 100.0,
                                    initialValue: dragInitialStrength / 100.0,
                                    timestamp: ProcessInfo.processInfo.systemUptime
                                )
                                performSliderScratchHaptic(haptic)

                                localStrength = snapped
                                onChange(snappedInt, false)
                            }
                            .onEnded { value in
                                let rawFraction = (value.location.x - thumbRadius) / usableWidth
                                let snapped = snapStrength(Double(rawFraction) * 100.0)
                                isDragging = false
                                hapticEngine.end()
                                localStrength = nil
                                onChange(Int(snapped), true)
                            }
                    )
                }
                .frame(height: 20)

                // Right: Less Noise (Noise Cancellation icon) -> 0x64
                Button {
                    selectPreset(100)
                } label: {
                    PrivateSystemSymbolView(name: "person.closed.fill", size: 13.5)
                        .foregroundStyle(iconColor(isActive: displayedStrength >= 98))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .help("Less Noise (closer to Noise Cancellation)")
            }

            // Clickable 3-preset labels matching iOS Adaptive Audio layout (More Noise · Default · Less Noise)
            HStack {
                presetLabel("More Noise", targetANC: 0, isActive: displayedStrength <= 2)
                Spacer()
                presetLabel("Default", targetANC: 50, isActive: (48...52).contains(Int(displayedStrength.rounded())))
                Spacer()
                presetLabel("Less Noise", targetANC: 100, isActive: displayedStrength >= 98)
            }
        }
    }

    private func presetLabel(_ title: String, targetANC: Int, isActive: Bool) -> some View {
        Button {
            selectPreset(targetANC)
        } label: {
            Text(title)
                .font(.system(size: 10, weight: (!isGreyedOut && isActive) ? .semibold : .regular))
                .foregroundStyle(iconColor(isActive: isActive))
        }
        .buttonStyle(.plain)
    }
}
