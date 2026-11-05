import AppKit
import Darwin
import Foundation
import ServiceManagement

@MainActor
public final class SystemPermissionsAndLoginManager: ObservableObject {
    public static let shared = SystemPermissionsAndLoginManager()

    @Published public var isOpenAtLoginEnabled: Bool = false
    @Published public var isFullDiskAccessGranted: Bool = false

    private static let launchAgentLabel = "com.saku.AirPodsPro3Sequoia"
    private static let fdaPromptDismissedKey = "sequoiapods_fda_prompt_shown_v1"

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
        isOpenAtLoginEnabled = checkOpenAtLoginStatus()
        isFullDiskAccessGranted = Self.checkFullDiskAccess()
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
            try? SMAppService.mainApp.register()
            writeLaunchAgentPlist()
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

    // MARK: - Full Disk Access Check & Prompt

    /// Checks whether Full Disk Access (`kTCCServiceSystemPolicyAllFiles`) is granted
    /// without triggering any cross-app container TCC popups.
    nonisolated public static func checkFullDiskAccess() -> Bool {
        return FileManager.default.isReadableFile(atPath: "/Library/Application Support/com.apple.TCC/TCC.db")
    }

    public func promptForFullDiskAccessOnLaunchIfNeeded() {
        refreshStatus()
        guard !isFullDiskAccessGranted else { return }
        guard !UserDefaults.standard.bool(forKey: Self.fdaPromptDismissedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.fdaPromptDismissedKey)
        presentFullDiskAccessAlert()
    }

    public func presentFullDiskAccessAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Grant Full Disk Access to SequoiaPods"
        alert.informativeText = "Granting Full Disk Access prevents macOS Sequoia from repeatedly asking for permission to access container data across apps and widgets.\n\nClick \"Open System Settings\", then enable SequoiaPods under Privacy & Security → Full Disk Access."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openFullDiskAccessSettings()
        }
    }

    public func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
