#if canImport(AirPodsPro3Core)
import AirPodsPro3Core
#endif
import SwiftUI
import WidgetKit

public struct AirPodsPro3BatteryTimelineEntry: TimelineEntry {
    public let date: Date
    public let state: AirPodsPro3State

    public init(date: Date = Date(), state: AirPodsPro3State) {
        self.date = date
        self.state = state
    }
}

public struct AirPodsPro3BatteryTimelineProvider: TimelineProvider {
    public init() {}

    private func readFreshState() -> AirPodsPro3State {
        // loadState(persistLastKnown: false) already overlays live IOKit power sources without
        // attempting file writes from the read-only WidgetKit sandbox.
        SharedBatteryStore.shared.loadState(persistLastKnown: false)
    }

    public func placeholder(in context: Context) -> AirPodsPro3BatteryTimelineEntry {
        AirPodsPro3BatteryTimelineEntry(state: readFreshState())
    }

    public func getSnapshot(
        in context: Context,
        completion: @escaping (AirPodsPro3BatteryTimelineEntry) -> Void
    ) {
        completion(AirPodsPro3BatteryTimelineEntry(state: readFreshState()))
    }

    public func getTimeline(
        in context: Context,
        completion: @escaping (Timeline<AirPodsPro3BatteryTimelineEntry>) -> Void
    ) {
        let state = readFreshState()
        let now = Date()
        let entry = AirPodsPro3BatteryTimelineEntry(date: now, state: state)
        let nextRefresh = now.addingTimeInterval(30)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

public struct AirPodsPro3WidgetEntryView: View {
    public var entry: AirPodsPro3BatteryTimelineProvider.Entry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var systemColorScheme

    public init(entry: AirPodsPro3BatteryTimelineProvider.Entry) {
        self.entry = entry
    }

    private var isAMOLED: Bool {
        entry.state.effectiveWidgetBackgroundStyle == .amoledBlack
    }

    public var body: some View {
        Group {
            switch family {
            case .systemSmall:
                SequoiaBatteriesSmallWidgetView(state: entry.state)
            case .systemMedium:
                SequoiaBatteriesMediumWidgetView(state: entry.state)
            case .systemLarge:
                SequoiaBatteriesLargeWidgetView(state: entry.state)
            default:
                SequoiaBatteriesSmallWidgetView(state: entry.state)
            }
        }
        .environment(\.colorScheme, isAMOLED ? .dark : systemColorScheme)
        .containerBackground(for: .widget) {
            if isAMOLED {
                Color.black
            } else {
                Rectangle().fill(.fill.tertiary)
            }
        }
    }
}

@main
public struct AirPodsPro3BatteriesWidget: Widget {
    public let kind: String = SharedBatteryStore.widgetKind

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: kind,
            provider: AirPodsPro3BatteryTimelineProvider()
        ) { entry in
            AirPodsPro3WidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Batteries")
        .description("Keep track of the battery level of your Mac, AirPods Pro 3, and Charging Case.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}
