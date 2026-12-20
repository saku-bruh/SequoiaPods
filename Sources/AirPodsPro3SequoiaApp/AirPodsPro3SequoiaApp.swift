import AirPodsPro3Core
import AppKit
import SwiftUI

@main
struct SequoiaPodsApp: App {
    @StateObject private var btManager = AirPodsPro3BluetoothManager.shared

    init() {
        _ = AirPodsPro3BluetoothManager.shared
        let showInDock = UserDefaults.standard.bool(forKey: "sequoiapods_show_dock_icon")
        DispatchQueue.main.async {
            NSApp?.setActivationPolicy(showInDock ? .regular : .accessory)
        }
    }

    @MainActor
    private static let cachedMenuBarImage: NSImage = {
        let size = NSSize(width: 19, height: 14)
        let img = NSImage(size: size, flipped: true) { rect in
            let primary = SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.combinedPrimaryPath,
                viewBox: AirPodsPro3VectorPaths.combinedViewBox
            ).path(in: rect)
            NSColor.black.withAlphaComponent(0.90).setFill()
            NSBezierPath(cgPath: primary.cgPath).fill()

            let secondary = SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.combinedSecondaryPath,
                viewBox: AirPodsPro3VectorPaths.combinedViewBox
            ).path(in: rect)
            let secBezier = NSBezierPath(cgPath: secondary.cgPath)
            secBezier.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.45).setFill()
            secBezier.fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(manager: btManager)
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: Self.cachedMenuBarImage)
                if shouldShowMenuBarPercentage, let pct = activeEarbudBattery {
                    Text("\(pct)%")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("SequoiaPods", id: "studio") {
            MainDashboardView(manager: btManager)
        }
        .windowResizability(.contentSize)
    }

    /// Hide the menu bar percentage immediately once disconnected OR as soon as both buds
    /// are back inside the charging case, instead of waiting for macOS to tear down Bluetooth.
    private var shouldShowMenuBarPercentage: Bool {
        btManager.state.isConnected && !btManager.state.areBothBudsInCase
    }

    private var activeEarbudBattery: Int? {
        if btManager.state.isLeftInEar && !btManager.state.isRightInEar && btManager.state.leftBattery >= 0 {
            return btManager.state.leftBattery
        }
        if btManager.state.isRightInEar && !btManager.state.isLeftInEar && btManager.state.rightBattery >= 0 {
            return btManager.state.rightBattery
        }
        let combined = btManager.state.combinedBudsBattery
        return combined >= 0 ? combined : nil
    }
}
