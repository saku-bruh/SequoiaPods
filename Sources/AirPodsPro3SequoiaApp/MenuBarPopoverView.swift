import AirPodsPro3Core
import SwiftUI

public struct MenuBarPopoverView: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @ObservedObject private var systemManager = SystemPermissionsAndLoginManager.shared
    @Environment(\.openWindow) private var openWindow

    public init(manager: AirPodsPro3BluetoothManager) {
        self.manager = manager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 13) {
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
                }

                Spacer()

                if manager.aacpSessionPhase.isActive {
                    Text("AACP")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color(nsColor: .systemGreen).opacity(0.16))
                        )
                }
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

            // Off / Transparency / Adaptive / Noise Cancellation, through CBClassicPeer, which
            // bluetoothd owns, so handoff and Control Center keep working.
            // Disabled while both AirPods are in the case or disconnected; enabled as soon as at least one bud is in ear.
            SequoiaListeningModeButtons(
                listeningMode: manager.state.listeningMode,
                allowOffMode: manager.state.allowOffListeningMode,
                isEnabled: manager.state.canControlListeningMode,
                onSelectMode: { mode in
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                        manager.setListeningMode(mode)
                    }
                }
            )

            // Quick Adaptive Audio strength slider shown right in the popover ONLY while
            // an Advanced AACP session is confirmed active and Adaptive mode is selected.
            if manager.aacpSessionPhase.isActive
                && manager.state.listeningMode == .adaptive
                && manager.state.canControlListeningMode {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Adaptive Audio")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Text("\(manager.state.adaptiveNoiseStrength)%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(manager.state.adaptiveNoiseStrength) },
                            set: { manager.setAdaptiveNoiseStrength(Int($0.rounded())) }
                        ),
                        in: 0...100,
                        step: 1
                    )
                    .controlSize(.small)
                    HStack {
                        Text("More Noise")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Less Noise")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }

            SequoiaVolumeSlider()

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
        .frame(width: 356)
        .onAppear {
            manager.pollLiveHardwareState()
            systemManager.refreshStatus()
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
        .animation(.snappy(duration: 0.22), value: allowOffMode)
        .animation(.snappy(duration: 0.22), value: isEnabled)
        .animation(.spring(response: 0.34, dampingFraction: 0.80), value: listeningMode)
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
                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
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

// MARK: - Sequoia-style Volume Slider (Control Center "Sound", not Liquid Glass)

public struct SequoiaVolumeSlider: View {
    @State private var volume: Double = Double(AirPodsPro3BluetoothManager.getSystemOutputVolume() ?? 0.5)
    @State private var dragging = false
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    public init() {}

    private var speakerSymbol: String {
        switch volume {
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
                        .frame(width: max(h, w * volume))
                    Image(systemName: speakerSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.black.opacity(0.55))
                        .frame(width: h, height: h, alignment: .center)
                }
                .contentShape(Capsule())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            dragging = true
                            volume = min(1, max(0, Double(g.location.x / max(w, 1))))
                            AirPodsPro3BluetoothManager.setSystemOutputVolume(Float32(volume))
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
        // Follow volume changes made elsewhere (keyboard keys, Control Center).
        .onReceive(timer) { _ in
            guard !dragging, let v = AirPodsPro3BluetoothManager.getSystemOutputVolume() else { return }
            if abs(Double(v) - volume) > 0.005 { volume = Double(v) }
        }
    }
}
