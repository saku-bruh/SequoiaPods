import SwiftUI
import WidgetKit

// MARK: - 1:1 macOS Sequoia Circular Battery Ring Cell

public struct SequoiaBatteryRingView: View {
    public let item: SequoiaBatteryRingItem
    public var ringDiameter: CGFloat = 54
    public var lineWidth: CGFloat = 5.2
    public var showPercentageLabel: Bool = true
    public var showSubtitle: Bool = false

    @Environment(\.widgetRenderingMode) private var widgetRenderingMode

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

    private var hasTopPowerBadge: Bool {
        item.isCharging || item.isPausedAt80 || item.isOnACPower
    }

    private var topBadgeSymbolName: String {
        if showSubtitle && !item.isCharging {
            return "powerplug.fill"
        }
        return "bolt.fill"
    }

    private var progressColor: Color {
        if isVibrant {
            return .primary
        }
        if item.percentage <= 20 && !item.isCharging {
            return Color(nsColor: .systemRed)
        }
        return Color(nsColor: .systemGreen)
    }

    private var topBadgeColor: Color {
        if isVibrant {
            return .primary
        }
        if item.isCharging && item.percentage < 100 {
            return Color(nsColor: .systemGreen)
        }
        return .primary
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
                        VStack {
                            ZStack {
                                ForEach(0..<8, id: \.self) { angleIdx in
                                    let angle = Double(angleIdx) * (.pi / 4.0)
                                    Image(systemName: topBadgeSymbolName)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 9.5, height: 11.5)
                                        .offset(
                                            x: CGFloat(cos(angle)) * 2.2,
                                            y: CGFloat(sin(angle)) * 2.2
                                        )
                                }
                            }
                            .foregroundStyle(.black)
                            .blendMode(.destinationOut)
                            Spacer()
                        }
                        .offset(y: -lineWidth * 0.55)
                    }
                }
                .compositingGroup()

                if item.glyph != .emptySlot {
                    if hasTopPowerBadge {
                        VStack {
                            Image(systemName: topBadgeSymbolName)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 9.5, height: 11.5)
                                .foregroundStyle(topBadgeColor)
                                .widgetAccentable()
                            Spacer()
                        }
                        .offset(y: -lineWidth * 0.55)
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
                        Text(item.glyph == .emptySlot ? " " : (item.isPausedAt80 ? "80% Limit" : item.shortTitle))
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

    private var hasBolt: Bool {
        item.isCharging || item.isPausedAt80 || item.isOnACPower
    }

    private var fillColor: Color {
        if widgetRenderingMode == .vibrant {
            return .primary
        }
        if item.percentage <= 20 && !item.isCharging {
            return Color(nsColor: .systemRed)
        }
        return Color(nsColor: .systemGreen)
    }

    var body: some View {
        HStack(spacing: 1.3) {
            ZStack {
                // Battery Body + Fill with Transparent Cutout Around the Charging Bolt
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

                    if hasBolt {
                        ZStack {
                            ForEach(0..<8, id: \.self) { angleIdx in
                                let angle = Double(angleIdx) * (.pi / 4.0)
                                Image(systemName: "bolt.fill")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 6.5, height: 9.5)
                                    .offset(
                                        x: CGFloat(cos(angle)) * 1.4,
                                        y: CGFloat(sin(angle)) * 1.4
                                    )
                            }
                        }
                        .foregroundStyle(.black)
                        .blendMode(.destinationOut)
                        .frame(width: 19, height: 9.5, alignment: .center)
                    }
                }
                .compositingGroup()

                if hasBolt {
                    Image(systemName: "bolt.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 6.5, height: 9.5)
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
