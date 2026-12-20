import AppKit
import SwiftUI
import WidgetKit

// MARK: - macOS Appearance Accent Color Support

/// Mirrors System Settings → Appearance → Accent color (`NSGlobalDomain.AppleAccentColor`).
/// - When set to **Multicolor** (`nil`), battery rings stay native macOS green (`systemGreen`)
///   and switch to red (`systemRed`) at `<= 20%` when not charging.
/// - When set to any explicit accent color (Blue, Purple, Pink, Red, Orange, Yellow, Green,
///   Graphite), normal battery rings follow that accent color while preserving the low-battery
///   color switch (red for all non-red schemes; high-contrast Low Power amber-yellow for the
///   red accent scheme so low battery remains unmistakable).
public enum SequoiaSystemAccent: Equatable, Sendable {
    case multicolor
    case graphite   // -1
    case red        // 0
    case orange     // 1
    case yellow     // 2
    case green      // 3
    case blue       // 4
    case purple     // 5
    case pink       // 6
    case custom

    public static func fromPreferenceValue(_ rawValue: Int?) -> SequoiaSystemAccent {
        guard let rawValue else { return .multicolor }
        switch rawValue {
        case -1: return .graphite
        case 0:  return .red
        case 1:  return .orange
        case 2:  return .yellow
        case 3:  return .green
        case 4:  return .blue
        case 5:  return .purple
        case 6:  return .pink
        default: return .custom
        }
    }

    public static func current() -> SequoiaSystemAccent {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if let raw = CFPreferencesCopyAppValue("AppleAccentColor" as CFString, kCFPreferencesAnyApplication) as? NSNumber {
            return fromPreferenceValue(raw.intValue)
        }
        if let variant = CFPreferencesCopyAppValue("AppleAquaColorVariant" as CFString, kCFPreferencesAnyApplication) as? NSNumber,
           variant.intValue == 6 {
            return .graphite
        }
        return .multicolor
    }

    public var normalBatteryColor: Color {
        switch self {
        case .multicolor, .green:
            return Color(nsColor: .systemGreen)
        case .blue:
            return Color(nsColor: .systemBlue)
        case .purple:
            return Color(nsColor: .systemPurple)
        case .pink:
            return Color(nsColor: .systemPink)
        case .red:
            return Color(nsColor: .systemRed)
        case .orange:
            return Color(nsColor: .systemOrange)
        case .yellow:
            return Color(nsColor: .systemYellow)
        case .graphite:
            return Color(nsColor: .systemGray)
        case .custom:
            return Color(nsColor: .controlAccentColor)
        }
    }

    public var lowBatteryColor: Color {
        switch self {
        case .red:
            // High-contrast Low Power amber-yellow so low battery stays unmistakably
            // distinct when the normal ring color is already system red.
            return Color(nsColor: .systemYellow)
        default:
            return Color(nsColor: .systemRed)
        }
    }

    public func ringColor(percentage: Int, isCharging: Bool) -> Color {
        if percentage <= 20 && !isCharging {
            return lowBatteryColor
        }
        return normalBatteryColor
    }
}

private struct SequoiaAccentOverrideKey: EnvironmentKey {
    static let defaultValue: SequoiaSystemAccent? = nil
}

extension EnvironmentValues {
    public var sequoiaAccentOverride: SequoiaSystemAccent? {
        get { self[SequoiaAccentOverrideKey.self] }
        set { self[SequoiaAccentOverrideKey.self] = newValue }
    }
}

@MainActor
public final class SequoiaAccentColorObserver: ObservableObject {
    public static let shared = SequoiaAccentColorObserver()
    @Published public private(set) var accent: SequoiaSystemAccent = .current()

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.accent = .current()
            }
        }
    }
}

// MARK: - 1:1 macOS Sequoia Circular Battery Ring Cell

public struct SequoiaBatteryRingView: View {
    public let item: SequoiaBatteryRingItem
    public var ringDiameter: CGFloat = 54
    public var lineWidth: CGFloat = 5.2
    public var showPercentageLabel: Bool = true
    public var showSubtitle: Bool = false

    @Environment(\.widgetRenderingMode) private var widgetRenderingMode
    @Environment(\.sequoiaAccentOverride) private var accentOverride
    @ObservedObject private var accentObserver = SequoiaAccentColorObserver.shared

    public init(
        item: SequoiaBatteryRingItem,
        ringDiameter: CGFloat = 54,
        lineWidth: CGFloat = 5.2,
        showPercentageLabel: Bool = true,
        showSubtitle: Bool = false
    ) {
        self.item = item
        self.ringDiameter = ringDiameter
        self.lineWidth = lineWidth
        self.showPercentageLabel = showPercentageLabel
        self.showSubtitle = showSubtitle
    }

    private var isVibrant: Bool {
        widgetRenderingMode == .vibrant
    }

    private var currentAccent: SequoiaSystemAccent {
        if let accentOverride { return accentOverride }
        // Touch accentObserver.accent so SwiftUI redraws live on accent changes,
        // while reading `.current()` so WidgetKit snapshots are always fresh.
        _ = accentObserver.accent
        return SequoiaSystemAccent.current()
    }

    private var isActivelyCharging: Bool {
        item.isCharging && item.percentage < 100 && !item.isPausedAt80
    }

    private var hasTopPowerBadge: Bool {
        isActivelyCharging || item.isPausedAt80
    }

    private var topBadgeSymbolName: String {
        item.isPausedAt80 ? "powerplug.fill" : "bolt.fill"
    }

    private var topBadgeSize: CGSize {
        item.isPausedAt80 ? CGSize(width: 12.0, height: 8.5) : CGSize(width: 9.5, height: 11.5)
    }

    private var topBadgeCenterOffsetY: CGFloat {
        // Exact vertical center of the 12 o'clock ring stroke, independent of icon height.
        -ringDiameter / 2.0
    }

    private var progressColor: Color {
        if isVibrant {
            return .primary
        }
        return currentAccent.ringColor(percentage: item.percentage, isCharging: item.isCharging)
    }

    private var topBadgeColor: Color {
        if isVibrant {
            return .primary
        }
        if item.isPausedAt80 {
            return .primary.opacity(0.88)
        }
        if isActivelyCharging {
            return currentAccent.normalBatteryColor
        }
        return .primary
    }

    private var subtitleText: String {
        if item.glyph == .emptySlot { return " " }
        if item.isPausedAt80 {
            if let side = item.sideBadge {
                return "\(side) · 80% Limit"
            }
            return "80% Limit"
        }
        return item.shortTitle
    }

    public var body: some View {
        VStack(spacing: showSubtitle ? 7 : 7) {
            ZStack {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.16), lineWidth: lineWidth)

                    if item.glyph != .emptySlot {
                        Circle()
                            .trim(from: 0, to: CGFloat(max(0, min(100, item.percentage))) / 100.0)
                            .stroke(
                                progressColor,
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .widgetAccentable()
                    }

                    if item.glyph != .emptySlot && hasTopPowerBadge {
                        Group {
                            if item.isPausedAt80 {
                                // Smooth pill cutout so the plug's thin prongs never create jagged sawtooth edges.
                                Capsule(style: .continuous)
                                    .frame(width: topBadgeSize.width + 4.5, height: max(lineWidth + 3.5, topBadgeSize.height + 2.5))
                            } else {
                                ZStack {
                                    ForEach(0..<16, id: \.self) { angleIdx in
                                        let angle = Double(angleIdx) * (.pi / 8.0)
                                        Image(systemName: topBadgeSymbolName)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: topBadgeSize.width, height: topBadgeSize.height)
                                            .offset(
                                                x: CGFloat(cos(angle)) * 2.0,
                                                y: CGFloat(sin(angle)) * 2.0
                                            )
                                    }
                                }
                            }
                        }
                        .foregroundStyle(.black)
                        .blendMode(.destinationOut)
                        .offset(y: topBadgeCenterOffsetY)
                    }
                }
                .compositingGroup()

                if item.glyph != .emptySlot {
                    if hasTopPowerBadge {
                        Image(systemName: topBadgeSymbolName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: topBadgeSize.width, height: topBadgeSize.height)
                            .foregroundStyle(topBadgeColor)
                            .widgetAccentable()
                            .offset(y: topBadgeCenterOffsetY)
                    }

                    centerGlyphView
                }
            }
            .frame(width: ringDiameter, height: ringDiameter)

            if showPercentageLabel || showSubtitle {
                VStack(spacing: 1.5) {
                    if showPercentageLabel {
                        Text(item.glyph == .emptySlot ? "100%" : "\(item.percentage)%")
                            .font(.system(size: showSubtitle ? 15.0 : 13.5, weight: showSubtitle ? .bold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .opacity(item.glyph == .emptySlot ? 0 : 1)
                    }

                    if showSubtitle {
                        Text(subtitleText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var centerGlyphView: some View {
        switch item.glyph {
        case .macBookPro:
            Image(systemName: "laptopcomputer")
                .resizable()
                .scaledToFit()
                .frame(width: ringDiameter * 0.50, height: ringDiameter * 0.36)
                .foregroundStyle(.primary.opacity(0.92))

        case .airPodsPro3Combined:
            AirPodsPro3CombinedSymbolView(primaryColor: .primary)
                .frame(width: ringDiameter * 0.48, height: ringDiameter * 0.38)

        case .airPodsPro3Left:
            AirPodsPro3LeftSymbolView(primaryColor: .primary)
                .frame(width: ringDiameter * 0.34, height: ringDiameter * 0.40)

        case .airPodsPro3Right:
            AirPodsPro3RightSymbolView(primaryColor: .primary)
                .frame(width: ringDiameter * 0.34, height: ringDiameter * 0.40)

        case .airPodsPro3Case:
            AirPodsPro3CaseFillSymbolView(primaryColor: .primary)
                .frame(width: ringDiameter * 0.44, height: ringDiameter * 0.36)

        case .emptySlot:
            EmptyView()
        }
    }
}

// MARK: - 1:1 `systemSmall` macOS Sequoia Batteries Widget (2×2 Rings Grid)

public struct SequoiaBatteriesSmallWidgetView: View {
    public let state: AirPodsPro3State

    public init(state: AirPodsPro3State) {
        self.state = state
    }

    public var body: some View {
        let items = state.buildSequoiaWidgetRingItems()
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                SequoiaBatteryRingView(
                    item: items[0],
                    ringDiameter: 58,
                    lineWidth: 6.0,
                    showPercentageLabel: false,
                    showSubtitle: false
                )
                SequoiaBatteryRingView(
                    item: items[1],
                    ringDiameter: 58,
                    lineWidth: 6.0,
                    showPercentageLabel: false,
                    showSubtitle: false
                )
            }
            HStack(spacing: 14) {
                SequoiaBatteryRingView(
                    item: items[2],
                    ringDiameter: 58,
                    lineWidth: 6.0,
                    showPercentageLabel: false,
                    showSubtitle: false
                )
                SequoiaBatteryRingView(
                    item: items[3],
                    ringDiameter: 58,
                    lineWidth: 6.0,
                    showPercentageLabel: false,
                    showSubtitle: false
                )
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 1:1 `systemMedium` macOS Sequoia Batteries Widget (1×4 Rings + Percentage Below)

public struct SequoiaBatteriesMediumWidgetView: View {
    public let state: AirPodsPro3State

    public init(state: AirPodsPro3State) {
        self.state = state
    }

    public var body: some View {
        let items = state.buildSequoiaWidgetRingItems()
        HStack(spacing: 16) {
            ForEach(items) { item in
                SequoiaBatteryRingView(
                    item: item,
                    ringDiameter: 60,
                    lineWidth: 6.0,
                    showPercentageLabel: true,
                    showSubtitle: false
                )
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 1:1 `systemLarge` macOS Sequoia Batteries Widget (6 Rows + 6 Inset Dividers + Footer Space)

public struct SequoiaBatteriesLargeWidgetView: View {
    public let state: AirPodsPro3State

    public init(state: AirPodsPro3State) {
        self.state = state
    }

    public var body: some View {
        let activeItems = state.buildSequoiaWidgetRingItems().filter { $0.glyph != .emptySlot }
        VStack(spacing: 0) {
            // 7 vertical slots: slots 0..<6 are the 6 rows (each with a bottom divider),
            // and slot 6 is the empty bottom footer margin below the 6th divider!
            ForEach(0..<7, id: \.self) { idx in
                let item: SequoiaBatteryRingItem? = idx < activeItems.count ? activeItems[idx] : nil

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        if let item {
                            rowGlyph(item.glyph)
                                .frame(width: 18, height: 14)

                            Text(item.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 6)

                            if item.isPausedAt80 {
                                Text("Optimized")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Text("\(item.percentage)%")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)

                            BCUIBatteryGlyphMiniView(item: item)
                        } else {
                            Spacer()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if idx < 6 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.14))
                            .frame(height: 0.7)
                            .padding(.leading, 30)
                    }
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 18)
        .padding(.top, 4)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func rowGlyph(_ kind: SequoiaWidgetGlyphKind) -> some View {
        switch kind {
        case .macBookPro:
            Image(systemName: "laptopcomputer")
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 13)
                .foregroundStyle(.primary.opacity(0.92))
        case .airPodsPro3Combined:
            AirPodsPro3CombinedSymbolView(primaryColor: .primary)
                .frame(width: 18, height: 14)
        case .airPodsPro3Left:
            AirPodsPro3LeftSymbolView(primaryColor: .primary)
                .frame(width: 12.5, height: 15)
        case .airPodsPro3Right:
            AirPodsPro3RightSymbolView(primaryColor: .primary)
                .frame(width: 12.5, height: 15)
        case .airPodsPro3Case:
            AirPodsPro3CaseFillSymbolView(primaryColor: .primary)
                .frame(width: 17, height: 13)
        case .emptySlot:
            EmptyView()
        }
    }
}

// MARK: - 1:1 Horizontal Battery Icon in `systemLarge` Rows (`BCUIBatteryGlyphView`)

private struct BCUIBatteryGlyphMiniView: View {
    let item: SequoiaBatteryRingItem

    @Environment(\.widgetRenderingMode) private var widgetRenderingMode
    @Environment(\.sequoiaAccentOverride) private var accentOverride
    @ObservedObject private var accentObserver = SequoiaAccentColorObserver.shared

    private var isActivelyCharging: Bool {
        item.isCharging && item.percentage < 100 && !item.isPausedAt80
    }

    private var hasOverlayGlyph: Bool {
        isActivelyCharging || item.isPausedAt80
    }

    private var overlaySymbolName: String {
        item.isPausedAt80 ? "powerplug.fill" : "bolt.fill"
    }

    private var overlaySize: CGSize {
        item.isPausedAt80 ? CGSize(width: 9.5, height: 6.5) : CGSize(width: 6.5, height: 9.5)
    }

    private var fillColor: Color {
        if widgetRenderingMode == .vibrant {
            return .primary
        }
        let accent: SequoiaSystemAccent
        if let accentOverride {
            accent = accentOverride
        } else {
            _ = accentObserver.accent
            accent = SequoiaSystemAccent.current()
        }
        return accent.ringColor(percentage: item.percentage, isCharging: item.isCharging)
    }

    var body: some View {
        HStack(spacing: 1.3) {
            ZStack {
                // Battery Body + Fill with Transparent Cutout Around the Power Badge
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .stroke(Color.primary.opacity(0.45), lineWidth: 1.0)
                        .frame(width: 19, height: 9.5)

                    RoundedRectangle(cornerRadius: 1.3, style: .continuous)
                        .fill(fillColor)
                        .frame(
                            width: max(2, 15.4 * CGFloat(max(0, min(100, item.percentage))) / 100.0),
                            height: 6.1
                        )
                        .padding(.leading, 1.8)
                        .widgetAccentable()

                    if hasOverlayGlyph {
                        Group {
                            if item.isPausedAt80 {
                                Capsule(style: .continuous)
                                    .frame(width: overlaySize.width + 2.6, height: overlaySize.height + 2.2)
                            } else {
                                ZStack {
                                    ForEach(0..<16, id: \.self) { angleIdx in
                                        let angle = Double(angleIdx) * (.pi / 8.0)
                                        Image(systemName: overlaySymbolName)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: overlaySize.width, height: overlaySize.height)
                                            .offset(
                                                x: CGFloat(cos(angle)) * 1.3,
                                                y: CGFloat(sin(angle)) * 1.3
                                            )
                                    }
                                }
                            }
                        }
                        .foregroundStyle(.black)
                        .blendMode(.destinationOut)
                        .frame(width: 19, height: 9.5, alignment: .center)
                    }
                }
                .compositingGroup()

                if hasOverlayGlyph {
                    Image(systemName: overlaySymbolName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: overlaySize.width, height: overlaySize.height)
                        .foregroundStyle(.primary)
                        .widgetAccentable()
                }
            }

            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 1.1,
                topTrailingRadius: 1.1
            )
            .fill(Color.primary.opacity(0.45))
            .frame(width: 1.5, height: 3.8)
        }
    }
}
