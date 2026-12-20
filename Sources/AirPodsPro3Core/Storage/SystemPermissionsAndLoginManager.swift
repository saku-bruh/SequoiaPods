import AppKit
import Darwin
import Foundation
import ServiceManagement

@MainActor
public final class SystemPermissionsAndLoginManager: ObservableObject {
    public static let shared = SystemPermissionsAndLoginManager()

    @Published public var isOpenAtLoginEnabled: Bool = false

    private static let launchAgentLabel = "com.saku.AirPodsPro3Sequoia"

    private var realUserHomeDirectory: String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    private var launchAgentPlistURL: URL {
        let agentsDir = URL(fileURLWithPath: realUserHomeDirectory)
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try? FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        return agentsDir.appendingPathComponent("\(Self.launchAgentLabel).plist")
    }

    private init() {
        refreshStatus()
    }

    public func refreshStatus() {
        if SMAppService.mainApp.status == .enabled {
            // Remove any leftover legacy LaunchAgent plist so macOS only tracks the SequoiaPods app bundle
            // and never pops up duplicate "AirPodsPro3Sequoia" Background Items notifications.
            try? FileManager.default.removeItem(at: launchAgentPlistURL)
        }
        isOpenAtLoginEnabled = checkOpenAtLoginStatus()
    }

    // MARK: - Open at Login (`SMAppService.mainApp` + LaunchAgent Plist Fallback)

    private func checkOpenAtLoginStatus() -> Bool {
        if SMAppService.mainApp.status == .enabled {
            return true
        }
        return FileManager.default.fileExists(atPath: launchAgentPlistURL.path)
    }

    public func setOpenAtLogin(_ enabled: Bool) {
        if enabled {
            do {
                try SMAppService.mainApp.register()
                // Remove any legacy LaunchAgent plist so macOS never spawns two instances at login.
                try? FileManager.default.removeItem(at: launchAgentPlistURL)
            } catch {
                // Ad-hoc signed builds may fail SMAppService registration; fall back to LaunchAgent.
                writeLaunchAgentPlist()
            }
        } else {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(at: launchAgentPlistURL)
        }
        refreshStatus()
    }

    private func writeLaunchAgentPlist() {
        let executablePath: String = {
            let installedPath = "/Applications/SequoiaPods.app/Contents/MacOS/AirPodsPro3Sequoia"
            if FileManager.default.isExecutableFile(atPath: installedPath) {
                return installedPath
            }
            return Bundle.main.executablePath ?? installedPath
        }()

        let plistDict: [String: Any] = [
            "Label": Self.launchAgentLabel,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]

        if let data = try? PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        ) {
            try? data.write(to: launchAgentPlistURL, options: .atomic)
        }
    }
}
