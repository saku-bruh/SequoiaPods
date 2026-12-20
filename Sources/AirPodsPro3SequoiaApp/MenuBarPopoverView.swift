import AirPodsPro3Core
import AppKit
import SwiftUI

public struct MenuBarPopoverView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @ObservedObject private var spatialController = SpatialAudioController.shared
    @ObservedObject private var stereoHFP = StereoHFPController.shared
    @ObservedObject private var systemManager = SystemPermissionsAndLoginManager.shared
    @Environment(\.openWindow) private var openWindow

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

            // 1. Sound (Volume)
            SequoiaVolumeSlider()

            // 2. Spatial Audio (Dolby Atmos / Multichannel & Spatialize Stereo: Off / Fixed / Head Tracked)
            // Controlled natively via CoreAudio HAL (BTAudioHALPlugin) — zero AACP takeover, works alongside Handoff.
            SequoiaSpatialAudioCard(
                status: spatialController.status,
                isConnected: manager.state.isConnected,
                onSelectMode: { mode in
                    spatialController.setMode(mode)
                }
            )

            // 3. Sound Modes (Off / Transparency / Adaptive / Noise Cancellation)
            // Goes through CBClassicPeer, which bluetoothd owns, so Handoff and Control Center keep working.
            // Disabled while both AirPods are in the case or disconnected; enabled as soon as at least one bud is in ear.
            SequoiaListeningModeButtons(
                listeningMode: manager.state.listeningMode,
                allowOffMode: manager.state.allowOffListeningMode,
                isEnabled: manager.state.canControlListeningMode,
                onSelectMode: { mode in
                    manager.setListeningMode(mode)
                }
            )

            // 4. Adaptive Audio (AACP) — Adaptive Noise Slider & Conversational Awareness
            let showAdaptiveSlider = manager.aacpSessionPhase.isActive
                && manager.state.listeningMode == .adaptive
                && manager.state.canControlListeningMode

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
                            .lineLimit(1)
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

                // ProMotion 120Hz frame-stepped drawer: updates MenuBarExtra's real NSWindow height smoothly
                // on every vsync frame (zero SwiftUI-vs-NSWindow fight, zero flying buttons, solid opaque thumb).
                SmoothAdaptiveDrawer(
                    isExpanded: showAdaptiveSlider,
                    ancStrength: manager.state.adaptiveNoiseStrength,
                    onChange: { strength, immediate in
                        manager.setAdaptiveNoiseStrength(strength, immediate: immediate)
                    }
                )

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

                // Adaptive Volume (Personalized Volume, AACP 0x26) — always visible in popover; auto-starts zero-drop AACP if toggled while off.
                HStack(spacing: 6) {
                    Text("Adaptive Volume")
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
                    Toggle("", isOn: Binding(
                        get: { manager.state.personalizedVolumeEnabled },
                        set: { manager.setPersonalizedVolume($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!manager.state.isConnected || manager.aacpSessionPhase == .restoring)
                }
                .help("Personalized Volume — automatically adjusts media volume based on your environment")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            // 5. Rest of the options

            HStack(spacing: 6) {
                Text("High Stereo Mic (48 kHz)")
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
                .disabled((!manager.state.isConnected || !stereoHFP.isSupported) && !stereoHFP.isEnabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .help(stereoHFP.state.detailText)

            cleanToggleRow(
                title: "Noise Cancellation with One AirPod",
                isOn: Binding(
                    get: { manager.state.oneBudANCEnabled },
                    set: { manager.setOneBudANC($0) }
                )
            )

            cleanToggleRow(
                title: "Open at Login",
                isOn: Binding(
                    get: { systemManager.isOpenAtLoginEnabled },
                    set: { systemManager.setOpenAtLogin($0) }
                )
            )

            Divider()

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
        }
        .padding(14)
        .frame(width: 356, alignment: .top)
        .onAppear {
            manager.pollLiveHardwareState()
            spatialController.configure(macAddress: manager.state.macAddress)
            stereoHFP.configure(macAddress: manager.state.macAddress)
            stereoHFP.refreshDevices()
            systemManager.refreshStatus()
        }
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
        case .off, .unavailable:
            EmptyView()
        }
    }

    private func cleanToggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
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
            return "Handoff paused · toggle off to restore"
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

// MARK: - Four-Way Listening-Mode Buttons (Off / Transparency / Adaptive / Noise Cancellation)
//
// Every selection goes through CBClassicPeer.setListeningMode:,
// which bluetoothd owns, so it never opens a competing L2CAP channel. Off collapses away when
// "Allow Off" is disabled in Settings.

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

    private var modes: [ListeningMode] {
        allowOffMode ? [.off, .transparency, .adaptive, .anc] : [.transparency, .adaptive, .anc]
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(modes) { mode in
                modeButton(mode)
            }
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.45)
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func modeButton(_ mode: ListeningMode) -> some View {
        let isSelected = isEnabled && (listeningMode == mode)
        Button {
            guard isEnabled else { return }
            onSelectMode(mode)
        } label: {
            VStack(spacing: 5) {
                glyph(for: mode)
                    .frame(height: 20)
                    .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.80))
                Text(title(for: mode))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(height: 13)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Color.primary.opacity(isSelected ? 0.0 : 0.10), lineWidth: 0.7)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transaction { $0.animation = nil }
        .accessibilityLabel(title(for: mode))
    }

    private func title(for mode: ListeningMode) -> String {
        switch mode {
        case .off: return "Off"
        case .transparency: return "Transparency"
        case .adaptive: return "Adaptive"
        case .anc: return "Noise Cancellation"
        }
    }

    @ViewBuilder
    private func glyph(for mode: ListeningMode) -> some View {
        // The same (private) glyphs Control Center uses, with drawn fallbacks inside the loader.
        switch mode {
        case .off: PrivateSystemSymbolView(name: "person.open.fill", size: 17.0)
        case .transparency: PrivateSystemSymbolView(name: "person.and.background.dotted", size: 17.0)
        case .adaptive: PrivateSystemSymbolView(name: "person.and.sparkles.fill", size: 17.0)
        case .anc: PrivateSystemSymbolView(name: "person.closed.fill", size: 17.0)
        }
    }
}

// MARK: - Native macOS Spatial Audio Card (Dolby Atmos / Multichannel & Spatialize Stereo: Off / Fixed / Head Tracked)

public struct SequoiaSpatialAudioCard: View {
    public let status: SpatialAudioStatus
    public let isConnected: Bool
    public let onSelectMode: (SpatialAudioMode) -> Void

    public init(
        status: SpatialAudioStatus,
        isConnected: Bool,
        onSelectMode: @escaping (SpatialAudioMode) -> Void
    ) {
        self.status = status
        self.isConnected = isConnected
        self.onSelectMode = onSelectMode
    }

    private var isInteractive: Bool {
        isConnected && status.isAvailable
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(status.sectionTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(isConnected ? status.statusSubtitle : "Disconnected")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .transaction { $0.animation = nil }

            HStack(spacing: 6) {
                ForEach(SpatialAudioMode.allCases) { mode in
                    spatialButton(mode)
                }
            }
            .disabled(!isInteractive)
            .opacity(isInteractive ? 1.0 : 0.45)
            .transaction { $0.animation = nil }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    @ViewBuilder
    private func spatialButton(_ mode: SpatialAudioMode) -> some View {
        let isSelected = isInteractive && (status.mode == mode)
        let isHeadTrackDisabled = (mode == .headTracked && !status.isHeadTrackingAvailable)
        Button {
            guard isInteractive && !isHeadTrackDisabled else { return }
            onSelectMode(mode)
        } label: {
            VStack(spacing: 3.5) {
                spatialGlyph(for: mode)
                    .frame(height: 16)
                    .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.80))
                Text(mode.rawValue)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(height: 12)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(isSelected ? 0.0 : 0.10), lineWidth: 0.7)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transaction { $0.animation = nil }
        .disabled(isHeadTrackDisabled)
        .opacity(isHeadTrackDisabled ? 0.5 : 1.0)
        .help(
            isHeadTrackDisabled && status.isHeadTrackingDisabledByAccessibility
                ? "Head Tracking is turned off in System Settings → Accessibility → Audio (Follow Mac)"
                : "\(status.sectionTitle): \(mode.rawValue)"
        )
        .accessibilityLabel("\(status.sectionTitle) \(mode.rawValue)")
    }

    @ViewBuilder
    private func spatialGlyph(for mode: SpatialAudioMode) -> some View {
        switch mode {
        case .off:
            Image(systemName: "person.fill")
                .font(.system(size: 13.5, weight: .medium))
        case .fixed:
            PrivateSystemSymbolView(name: "person.spatialaudio.stereo.fill", size: 14.5)
        case .headTracked:
            PrivateSystemSymbolView(name: "person.spatialaudio.fill", size: 14.5)
        }
    }
}

// MARK: - Sequoia-style Volume Slider (Control Center "Sound", Real-Time CoreAudio Listener + Snappy Spring)

public struct SequoiaVolumeSlider: View {
    @ObservedObject private var volumeObserver = SystemVolumeObserver.shared
    @State private var displayedVolume: Double = SystemVolumeObserver.shared.effectiveVolume
    @State private var dragging = false

    public init() {}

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
                            dragging = true
                            let next = min(1, max(0, Double(g.location.x / max(w, 1))))
                            displayedVolume = next
                            volumeObserver.setVolume(next)
                        }
                        .onEnded { _ in dragging = false }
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
        .onAppear {
            volumeObserver.refresh()
            displayedVolume = volumeObserver.effectiveVolume
        }
        // Real-time CoreAudio listener: animate hardware volume keys & Control Center changes smoothly & snappily.
        .onChange(of: volumeObserver.effectiveVolume) { _, newValue in
            guard !dragging else { return }
            withAnimation(.interpolatingSpring(stiffness: 420, damping: 34)) {
                displayedVolume = newValue
            }
        }
    }
}

/// Frame-stepped ProMotion drawer that smoothly interpolates its real SwiftUI layout height
/// (`0 <-> 58`) on every display vsync so `MenuBarExtra`'s `NSWindow` glides open/closed in
/// exact lockstep with zero content squash, zero flying buttons, and a composited 100%-opaque thumb.
private struct SmoothAdaptiveDrawer: View {
    let isExpanded: Bool
    let ancStrength: Int
    let onChange: (Int, Bool) -> Void

    private static let expandedHeight: CGFloat = 58
    private static let duration: TimeInterval = 0.18

    @State private var fromHeight: CGFloat = 0
    @State private var toHeight: CGFloat = 0
    @State private var startDate: Date = .distantPast
    @State private var isAnimating: Bool = false
    @State private var didInitialize: Bool = false

    private func height(at date: Date) -> CGFloat {
        guard isAnimating else { return toHeight }
        let elapsed = date.timeIntervalSince(startDate)
        let t = max(0.0, min(1.0, elapsed / Self.duration))
        // Smooth cubic ease-out: snappy launch, crisp settle with zero overshoot.
        let eased = 1.0 - pow(1.0 - t, 3.0)
        return fromHeight + (toHeight - fromHeight) * CGFloat(eased)
    }

    var body: some View {
        TimelineView(.animation(paused: !isAnimating)) { timeline in
            let currentH = didInitialize ? height(at: timeline.date) : (isExpanded ? Self.expandedHeight : 0)
            let progress = max(0.0, min(1.0, Double(currentH / Self.expandedHeight)))
            let isDone = isAnimating && timeline.date.timeIntervalSince(startDate) >= Self.duration

            Group {
                if currentH > 0.5 {
                    VStack(alignment: .leading, spacing: 8) {
                        Divider()
                            .padding(.top, 8)
                        SequoiaAdaptiveSlider(
                            ancStrength: ancStrength,
                            showHeader: false,
                            isGreyedOut: false,
                            onChange: onChange
                        )
                    }
                    .frame(height: Self.expandedHeight, alignment: .top)
                    // Composite into a single layer BEFORE fading opacity so the white circular
                    // thumb stays 100% solid opaque (the red track never bleeds through it).
                    .compositingGroup()
                    .opacity(progress)
                }
            }
            .frame(height: currentH, alignment: .top)
            .clipped()
            .allowsHitTesting(isExpanded && progress > 0.85)
            .transaction { $0.animation = nil }
            .onChange(of: isDone) { _, done in
                if done {
                    fromHeight = toHeight
                    isAnimating = false
                }
            }
        }
        .onAppear {
            let initial: CGFloat = isExpanded ? Self.expandedHeight : 0
            fromHeight = initial
            toHeight = initial
            isAnimating = false
            didInitialize = true
        }
        .onChange(of: isExpanded) { _, expanded in
            let now = Date()
            let current = didInitialize ? height(at: now) : (expanded ? 0 : Self.expandedHeight)
            let target: CGFloat = expanded ? Self.expandedHeight : 0
            didInitialize = true
            guard abs(current - target) > 0.5 else {
                fromHeight = target
                toHeight = target
                isAnimating = false
                return
            }
            fromHeight = current
            toHeight = target
            startDate = now
            isAnimating = true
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
    @State private var lastHapticDetent: Int? = nil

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

    private func detentFor(_ value: Int) -> Int? {
        if value == 0 || value == 50 || value == 100 {
            return value
        }
        return nil
    }

    private func fireDetentHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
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
                                let detent = detentFor(snappedInt)

                                if !isDragging {
                                    isDragging = true
                                    // Don't buzz on grabbing the thumb where it already sits;
                                    // do fire a single haptic click if clicking directly onto a new detent.
                                    let initialDetent = detentFor(Int(snapStrength(Double(ancStrength))))
                                    if let detent, detent != initialDetent {
                                        fireDetentHaptic()
                                    }
                                    lastHapticDetent = detent
                                } else if detent != lastHapticDetent {
                                    if detent != nil {
                                        fireDetentHaptic()
                                    }
                                    lastHapticDetent = detent
                                }

                                localStrength = snapped
                                onChange(snappedInt, false)
                            }
                            .onEnded { value in
                                let rawFraction = (value.location.x - thumbRadius) / usableWidth
                                let snapped = snapStrength(Double(rawFraction) * 100.0)
                                isDragging = false
                                lastHapticDetent = nil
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
