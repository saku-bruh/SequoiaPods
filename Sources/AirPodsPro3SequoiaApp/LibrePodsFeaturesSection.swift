import AirPodsPro3Core
import AppKit
import SwiftUI

/// Dedicated child view for renaming AirPods over AACP so `@State` persists properly inside SwiftUI's view graph.
public struct LibrePodsRenameRow: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    @State private var renameDraft: String = ""
    @State private var didSyncRenameDraft: Bool = false

    public init(manager: AirPodsPro3BluetoothManager) {
        self.manager = manager
    }

    private var aacpReady: Bool {
        manager.aacpSessionPhase.isActive
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text("Name")
                .font(.system(size: 12))
            TextField("AirPods Name", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .disabled(!aacpReady)
                .onSubmit { applyRename() }
            Button("Rename") {
                applyRename()
            }
            .controlSize(.small)
            .disabled(
                !aacpReady
                || renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || renameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == manager.state.deviceName
            )
        }
        .opacity(aacpReady ? 1.0 : 0.65)
        .onAppear {
            if !didSyncRenameDraft {
                renameDraft = manager.state.deviceName
                didSyncRenameDraft = true
            }
        }
        .onChange(of: manager.state.deviceName) { _, newName in
            if renameDraft.isEmpty {
                renameDraft = newName
            }
        }
    }

    private func applyRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, aacpReady else { return }
        manager.renameAirPods(trimmed)
    }
}

/// Composable view sections from LibrePods features so `MainDashboardView` can place each card
/// in its logical Settings group while keeping SwiftUI `@State` strictly owned by real child Views.
public enum LibrePodsSettingsGroup {
    case eqAndSounds
    case controlsAndAccessibility
    case sleepDetectionRow
    case all
}

/// LibrePods-inspired AirPods Pro 3 AACP features section (`0x63` Graphical EQ,
/// Tone & Case Sounds, Stem/Touch/Call Controls, Sleep Detection, & Rename).
/// Styled 1:1 with `MainDashboardView`'s `compactSection` cards.
public struct LibrePodsFeaturesSection: View {
    @ObservedObject var manager: AirPodsPro3BluetoothManager
    public let group: LibrePodsSettingsGroup

    public init(manager: AirPodsPro3BluetoothManager, group: LibrePodsSettingsGroup = .all) {
        self.manager = manager
        self.group = group
    }

    private var aacpReady: Bool {
        manager.aacpSessionPhase.isActive
    }

    private var currentEQ: CustomEQSettings {
        manager.state.effectiveCustomEQ
    }

    public var body: some View {
        switch group {
        case .eqAndSounds:
            VStack(alignment: .leading, spacing: 12) {
                graphicalEQSection
                toneAndCaseSoundsSection
            }
        case .controlsAndAccessibility:
            stemAndCallControlsSection
        case .sleepDetectionRow:
            sleepDetectionRowView
        case .all:
            VStack(alignment: .leading, spacing: 12) {
                graphicalEQSection
                toneAndCaseSoundsSection
                stemAndCallControlsSection
                sleepHearingAndRenameSection
            }
        }
    }

    private var sleepDetectionRowView: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Pause Media When Falling Asleep")
                        .font(.system(size: 12))
                    if manager.state.isUserAsleepDetected {
                        Text("Asleep")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemIndigo))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color(nsColor: .systemIndigo).opacity(0.16)))
                    }
                }
                Text("Automatically pauses playback when AirPods detect sleep.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { manager.state.sleepDetectionEnabled },
                set: { manager.setSleepDetection($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled(!aacpReady)
        }
        .opacity(aacpReady ? 1.0 : 0.65)
    }

    // MARK: - 1. Graphical EQ (AACP 0x63 Custom EQ)

    private var graphicalEQSection: some View {
        compactSection("Graphical EQ") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Custom EQ")
                            .font(.system(size: 12, weight: .medium))
                        Text(currentEQ.isEnabled ? "3-band hardware EQ active on AirPods H2 DSP" : "Recommended (Flat) tuning active")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { currentEQ.isEnabled },
                        set: { enabled in
                            var updated = currentEQ
                            updated.isEnabled = enabled
                            manager.setCustomEQ(updated, immediate: true)
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!manager.state.isConnected)
                }

                if !aacpReady {
                    aacpRequirementBanner
                }

                if currentEQ.isEnabled {
                    GraphicalEQCurveCanvas(
                        low: Binding(
                            get: { currentEQ.low },
                            set: { newLow in
                                var updated = currentEQ
                                updated.low = newLow
                                manager.setCustomEQ(updated, immediate: false)
                            }
                        ),
                        mid: Binding(
                            get: { currentEQ.mid },
                            set: { newMid in
                                var updated = currentEQ
                                updated.mid = newMid
                                manager.setCustomEQ(updated, immediate: false)
                            }
                        ),
                        high: Binding(
                            get: { currentEQ.high },
                            set: { newHigh in
                                var updated = currentEQ
                                updated.high = newHigh
                                manager.setCustomEQ(updated, immediate: false)
                            }
                        ),
                        isEnabled: aacpReady,
                        onCommit: {
                            manager.setCustomEQ(currentEQ, immediate: true)
                        }
                    )

                    // Presets & Reset
                    HStack(spacing: 5) {
                        ForEach(CustomEQSettings.Preset.allCases) { preset in
                            let isSelected = currentEQ.matchingPreset == preset
                            Button {
                                manager.setCustomEQ(currentEQ.applying(preset, enabled: true), immediate: true)
                            } label: {
                                Text(preset.rawValue)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07))
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(!aacpReady)
                        }
                    }

                    HStack {
                        Text("Low \(formattedDelta(currentEQ.low)) · Mid \(formattedDelta(currentEQ.mid)) · High \(formattedDelta(currentEQ.high))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") {
                            manager.setCustomEQ(
                                CustomEQSettings(isEnabled: true, low: 50, mid: 50, high: 50),
                                immediate: true
                            )
                        }
                        .controlSize(.small)
                        .disabled(!aacpReady || currentEQ.isFlat)
                    }
                }
            }
        }
    }

    // MARK: - 2. Tone & Case Sounds

    private var toneAndCaseSoundsSection: some View {
        compactSection("Tone & Case Sounds") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Tone Volume")
                            .font(.system(size: 12))
                        Spacer()
                        Text("\(manager.state.effectiveChimeVolume)%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(manager.state.effectiveChimeVolume) },
                            set: { manager.setChimeVolume(Int($0.rounded()), immediate: false) }
                        ),
                        in: 0...100,
                        step: 1,
                        onEditingChanged: { editing in
                            if !editing {
                                manager.setChimeVolume(manager.state.effectiveChimeVolume, immediate: true)
                            }
                        }
                    )
                    .controlSize(.small)
                    .disabled(!aacpReady)
                }

                Divider()

                settingToggleRow(
                    "Charging Case Sounds",
                    isOn: Binding(
                        get: { manager.state.caseChargingSoundsEnabled },
                        set: { manager.setCaseChargingSounds($0) }
                    )
                )
                .disabled(!aacpReady)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Case Tone Volume")
                            .font(.system(size: 12))
                        Spacer()
                        Text("\(manager.state.caseToneVolume)%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(manager.state.caseToneVolume) },
                            set: { manager.setCaseToneVolume(Int($0.rounded()), immediate: false) }
                        ),
                        in: 0...100,
                        step: 1,
                        onEditingChanged: { editing in
                            if !editing {
                                manager.setCaseToneVolume(manager.state.caseToneVolume, immediate: true)
                            }
                        }
                    )
                    .controlSize(.small)
                    .disabled(!aacpReady || !manager.state.caseChargingSoundsEnabled)
                }
            }
            .opacity(aacpReady ? 1.0 : 0.65)
        }
    }

    // MARK: - 3. Controls & Accessibility (Stem, Touch, Call Controls & One-AirPod ANC)

    private var stemAndCallControlsSection: some View {
        compactSection("Controls & Accessibility") {
            VStack(alignment: .leading, spacing: 10) {
                settingToggleRow(
                    "Noise Cancellation with One AirPod",
                    isOn: Binding(
                        get: { manager.state.oneBudANCEnabled },
                        set: { manager.setOneBudANC($0) }
                    )
                )

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    settingToggleRow(
                        "Volume Control Swipe on Stem",
                        isOn: Binding(
                            get: { manager.state.effectiveVolumeSwipeEnabled },
                            set: { manager.setVolumeSwipeEnabled($0) }
                        )
                    )
                    .disabled(!aacpReady)

                    Divider()

                    HStack {
                        Text("Volume Swipe Speed")
                            .font(.system(size: 12))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { manager.state.effectiveVolumeSwipeSpeed },
                            set: { manager.setVolumeSwipeSpeed($0) }
                        )) {
                            ForEach(VolumeSwipeSpeed.allCases) { speed in
                                Text(speed.title).tag(speed)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                        .disabled(!aacpReady || !manager.state.effectiveVolumeSwipeEnabled)
                    }

                    Divider()

                    HStack {
                        Text("Press Speed")
                            .font(.system(size: 12))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { manager.state.effectiveStemPressSpeed },
                            set: { manager.setStemPressSpeed($0) }
                        )) {
                            ForEach(StemPressSpeed.allCases) { speed in
                                Text(speed.title).tag(speed)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                        .disabled(!aacpReady)
                    }

                    Divider()

                    HStack {
                        Text("Press & Hold Duration")
                            .font(.system(size: 12))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { manager.state.effectiveStemPressHoldDuration },
                            set: { manager.setStemPressHoldDuration($0) }
                        )) {
                            ForEach(StemPressHoldDuration.allCases) { duration in
                                Text(duration.title).tag(duration)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                        .disabled(!aacpReady)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Call Controls")
                                .font(.system(size: 12))
                            Spacer()
                            Picker("", selection: Binding(
                                get: { manager.state.effectiveCallControlMapping },
                                set: { manager.setCallControlMapping($0) }
                            )) {
                                ForEach(CallControlPressMapping.allCases) { mapping in
                                    Text(mapping.shortTitle).tag(mapping)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                            .disabled(!aacpReady)
                        }
                        Text("Mute & Unmute: \(manager.state.effectiveCallControlMapping.muteLabel) · End Call: \(manager.state.effectiveCallControlMapping.endCallLabel)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(aacpReady ? 1.0 : 0.65)
            }
        }
    }

    // MARK: - 4. Sleep Detection & Rename

    private var sleepHearingAndRenameSection: some View {
        compactSection("Sleep & Device Name") {
            VStack(alignment: .leading, spacing: 10) {
                sleepDetectionRowView
                Divider()
                LibrePodsRenameRow(manager: manager)
            }
        }
    }

    // MARK: - Helpers

    private func formattedDelta(_ value: Int) -> String {
        let delta = value - 50
        if delta > 0 { return "+\(delta)" }
        return "\(delta)"
    }

    private var aacpRequirementBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("Requires an active Advanced (AACP) session to write H2 DSP settings.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer()
            if manager.state.isConnected && !manager.aacpSessionPhase.isInFlight {
                Button("Connect") {
                    manager.startAdvancedSession()
                }
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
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
}

// MARK: - Interactive Curved 3-Band Graphical EQ Canvas (LibrePods-style)

private struct GraphicalEQCurveCanvas: View {
    @Binding var low: Int
    @Binding var mid: Int
    @Binding var high: Int
    let isEnabled: Bool
    let onCommit: () -> Void

    @State private var activeBand: Int? = nil

    private let canvasHeight: CGFloat = 136
    private let verticalPadding: CGFloat = 14

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = geo.size.width
                let usableHeight = max(1, geo.size.height - verticalPadding * 2)
                let xLow = width * (1.0 / 6.0)
                let xMid = width * 0.5
                let xHigh = width * (5.0 / 6.0)

                let yLow = yPosition(for: low, usableHeight: usableHeight)
                let yMid = yPosition(for: mid, usableHeight: usableHeight)
                let yHigh = yPosition(for: high, usableHeight: usableHeight)
                let yNeutral = yPosition(for: 50, usableHeight: usableHeight)

                ZStack {
                    // Background grid, dashed vertical guides, and smooth cubic Bezier curve
                    Canvas { context, size in
                        // Neutral 0 dB center line
                        var centerLine = Path()
                        centerLine.move(to: CGPoint(x: 0, y: yNeutral))
                        centerLine.addLine(to: CGPoint(x: size.width, y: yNeutral))
                        context.stroke(
                            centerLine,
                            with: .color(Color.primary.opacity(0.10)),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                        )

                        // Vertical band guides
                        for x in [xLow, xMid, xHigh] {
                            var guide = Path()
                            guide.move(to: CGPoint(x: x, y: verticalPadding * 0.5))
                            guide.addLine(to: CGPoint(x: x, y: size.height - verticalPadding * 0.5))
                            context.stroke(
                                guide,
                                with: .color(Color.primary.opacity(0.10)),
                                style: StrokeStyle(lineWidth: 1, dash: [3, 4])
                            )
                        }

                        // Smooth cubic Bezier curve matching LibrePods EqualizerScreen
                        let curve = eqCurvePath(
                            width: size.width,
                            xLow: xLow, yLow: yLow,
                            xMid: xMid, yMid: yMid,
                            xHigh: xHigh, yHigh: yHigh
                        )

                        // Subtle under-curve gradient fill
                        var fillPath = curve
                        fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                        fillPath.addLine(to: CGPoint(x: 0, y: size.height))
                        fillPath.closeSubpath()
                        context.fill(
                            fillPath,
                            with: .linearGradient(
                                Gradient(colors: [
                                    Color(red: 0.0, green: 0.78, blue: 1.0).opacity(0.16),
                                    Color(red: 0.0, green: 0.98, blue: 0.69).opacity(0.03)
                                ]),
                                startPoint: CGPoint(x: 0, y: verticalPadding),
                                endPoint: CGPoint(x: 0, y: size.height)
                            )
                        )

                        // Vibrant LibrePods spectrum stroke
                        context.stroke(
                            curve,
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: spectrumColor(for: low), location: 0.16),
                                    .init(color: spectrumColor(for: mid), location: 0.50),
                                    .init(color: spectrumColor(for: high), location: 0.84)
                                ]),
                                startPoint: CGPoint(x: 0, y: 0),
                                endPoint: CGPoint(x: size.width, y: 0)
                            ),
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)
                        )
                    }

                    // Draggable Nodes
                    eqNode(bandIndex: 0, value: $low, x: xLow, y: yLow, usableHeight: usableHeight)
                    eqNode(bandIndex: 1, value: $mid, x: xMid, y: yMid, usableHeight: usableHeight)
                    eqNode(bandIndex: 2, value: $high, x: xHigh, y: yHigh, usableHeight: usableHeight)
                }
            }
            .frame(height: canvasHeight)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 0.6)
                    )
            )

            // Band labels
            HStack {
                bandLabel("Low", value: low)
                bandLabel("Mid", value: mid)
                bandLabel("High", value: high)
            }
        }
        .opacity(isEnabled ? 1.0 : 0.6)
    }

    private func bandLabel(_ title: String, value: Int) -> some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(value)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    private func eqNode(
        bandIndex: Int,
        value: Binding<Int>,
        x: CGFloat,
        y: CGFloat,
        usableHeight: CGFloat
    ) -> some View {
        let isDragging = (activeBand == bandIndex)
        let nodeColor = spectrumColor(for: value.wrappedValue)

        return Circle()
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                Circle()
                    .stroke(nodeColor, lineWidth: isDragging ? 3.5 : 2.5)
            )
            .shadow(color: nodeColor.opacity(isDragging ? 0.55 : 0.28), radius: isDragging ? 6 : 3)
            .frame(width: isDragging ? 20 : 16, height: isDragging ? 20 : 16)
            .position(x: x, y: y)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        activeBand = bandIndex
                        let normalized = 1.0 - ((drag.location.y - verticalPadding) / usableHeight)
                        let clamped = max(0, min(100, Int((normalized * 100.0).rounded())))
                        // Light magnetic snap to 50 (neutral) within ±2
                        let snapped = abs(clamped - 50) <= 2 ? 50 : clamped
                        if value.wrappedValue != snapped {
                            if snapped == 50 || snapped == 0 || snapped == 100 {
                                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                            }
                            value.wrappedValue = snapped
                        }
                    }
                    .onEnded { _ in
                        activeBand = nil
                        if isEnabled {
                            onCommit()
                        }
                    }
            )
            .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.8), value: isDragging)
    }

    private func yPosition(for value: Int, usableHeight: CGFloat) -> CGFloat {
        let fraction = CGFloat(max(0, min(100, value))) / 100.0
        return verticalPadding + (1.0 - fraction) * usableHeight
    }

    private func eqCurvePath(
        width: CGFloat,
        xLow: CGFloat, yLow: CGFloat,
        xMid: CGFloat, yMid: CGFloat,
        xHigh: CGFloat, yHigh: CGFloat
    ) -> Path {
        let handle = width * 0.14
        var path = Path()
        path.move(to: CGPoint(x: 0, y: yLow))
        path.addLine(to: CGPoint(x: xLow, y: yLow))
        path.addCurve(
            to: CGPoint(x: xMid, y: yMid),
            control1: CGPoint(x: xLow + handle, y: yLow),
            control2: CGPoint(x: xMid - handle, y: yMid)
        )
        path.addCurve(
            to: CGPoint(x: xHigh, y: yHigh),
            control1: CGPoint(x: xMid + handle, y: yMid),
            control2: CGPoint(x: xHigh - handle, y: yHigh)
        )
        path.addLine(to: CGPoint(x: width, y: yHigh))
        return path
    }

    private func spectrumColor(for value: Int) -> Color {
        // Matches LibrePods EqualizerScreen.kt gradient:
        // High boost (100) = warm amber (#FFA300), neutral (50) = mint (#00FAAF), cut (0) = sky blue (#00B5FF)
        let f = 1.0 - Double(max(0, min(100, value))) / 100.0
        let stops: [(Double, (Double, Double, Double))] = [
            (0.00, (1.00, 0.64, 0.00)), // #FFA300
            (0.25, (0.99, 0.90, 0.00)), // #FCE600
            (0.50, (0.00, 0.98, 0.69)), // #00FAAF
            (0.75, (0.00, 0.98, 1.00)), // #00FAFF
            (1.00, (0.00, 0.71, 1.00))  // #00B5FF
        ]
        for i in 0..<(stops.count - 1) {
            let (t0, c0) = stops[i]
            let (t1, c1) = stops[i + 1]
            if f <= t1 {
                let u = (f - t0) / max(0.0001, t1 - t0)
                return Color(
                    red: c0.0 + (c1.0 - c0.0) * u,
                    green: c0.1 + (c1.1 - c0.1) * u,
                    blue: c0.2 + (c1.2 - c0.2) * u
                )
            }
        }
        return Color(red: 0.0, green: 0.71, blue: 1.0)
    }
}
