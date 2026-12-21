import AirPodsPro3Core
import AppKit
import SwiftUI

// MARK: - Popover Row (matches MenuBarPopoverView's Stereo Call Audio row)

public struct LowLatencyGameModePopoverRow: View {
    @ObservedObject private var controller = LowLatencyGameModeController.shared
    @Environment(\.colorScheme) private var colorScheme

    public let isConnected: Bool
    public let macAddress: String

    public init(isConnected: Bool, macAddress: String = "") {
        self.isConnected = isConnected
        self.macAddress = macAddress
    }

    public var body: some View {
        HStack(spacing: 6) {
            Text("Low Latency")
                .font(.system(size: 12))
                .lineLimit(1)

            statusBadge

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { controller.isEnabled },
                set: { controller.isEnabled = $0 }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled((!isConnected || !controller.isSupported) && !controller.isEnabled)
        }
        .help(controller.detailText)
        .onAppear {
            if !macAddress.isEmpty {
                controller.configure(macAddress: macAddress)
            }
            controller.refresh()
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch controller.state {
        case .activeA2DPLowLatency:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemGreen))
        case .transitioning:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemOrange))
        case .pausedByStereoHFP:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemBlue))
        case .off(let ms):
            if isConnected && controller.isSupported {
                let label = (ms.map { $0 > 0 ? "\(Int($0.rounded())) ms" : "150 ms" }) ?? "150 ms"
                capsuleBadge(label, color: secondaryAmberColor)
            }
        case .unavailable, .unsupported:
            EmptyView()
        }
    }

    private var secondaryAmberColor: Color {
        colorScheme == .dark
            ? Color(nsColor: .systemYellow)
            : Color(red: 0.72, green: 0.50, blue: 0.0)
    }

    private func capsuleBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.16)))
            .lineLimit(1)
    }
}

// MARK: - Settings Card (matches MainDashboardView's compactSection style)

public struct LowLatencyGameModeSettingsCard: View {
    @ObservedObject private var controller = LowLatencyGameModeController.shared
    @ObservedObject private var stereoHFP = StereoHFPController.shared
    @Environment(\.colorScheme) private var colorScheme

    public let isConnected: Bool
    public let macAddress: String

    public init(isConnected: Bool, macAddress: String = "") {
        self.isConnected = isConnected
        self.macAddress = macAddress
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Low Latency")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 10) {
                // Compact non-interactive status readout (toggle lives in Menu Bar popover)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Status")
                            .font(.system(size: 12, weight: .medium))
                        statusBadge
                        Spacer()
                    }
                    Text(controller.detailText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                HStack(spacing: 10) {
                    metricRow(
                        label: "Live Latency",
                        value: liveLatencyText
                    )
                    Spacer()
                    metricRow(
                        label: "Stereo Call Audio",
                        value: coexistenceText
                    )
                }
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.7)
                    )
            )
        }
        .onAppear {
            if !macAddress.isEmpty {
                controller.configure(macAddress: macAddress)
            }
            controller.refresh()
        }
    }

    private var liveLatencyText: String {
        switch controller.state {
        case .activeA2DPLowLatency(let jitterMs, _):
            return jitterMs <= 35 ? "\(jitterMs) ms (AoS)" : "\(jitterMs) ms (LLM)"
        case .pausedByStereoHFP:
            return "48 kHz 20 ms (Stereo Call)"
        case .off(let ms):
            if let ms, ms > 0 {
                return "\(Int(ms.rounded())) ms (A2DP)"
            }
            return "—"
        default:
            return "—"
        }
    }

    private var coexistenceText: String {
        if case .pausedByStereoHFP = controller.state {
            return "Paused (Stereo Call 20 ms)"
        }
        if stereoHFP.state.isActivelyHighStereo {
            return "Active (48 kHz 20 ms)"
        }
        return "Separate (avoids 10 ms HAoS)"
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch controller.state {
        case .activeA2DPLowLatency:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemGreen))
        case .transitioning:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemOrange))
        case .pausedByStereoHFP:
            capsuleBadge(controller.badgeText, color: Color(nsColor: .systemBlue))
        case .off(let ms):
            if isConnected && controller.isSupported {
                let label = (ms.map { $0 > 0 ? "\(Int($0.rounded())) ms" : "150 ms" }) ?? "150 ms"
                capsuleBadge(label, color: secondaryAmberColor)
            }
        case .unavailable, .unsupported:
            EmptyView()
        }
    }

    private var secondaryAmberColor: Color {
        colorScheme == .dark
            ? Color(nsColor: .systemYellow)
            : Color(red: 0.72, green: 0.50, blue: 0.0)
    }

    private func capsuleBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.16)))
            .lineLimit(1)
    }

    private func metricRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }
}
