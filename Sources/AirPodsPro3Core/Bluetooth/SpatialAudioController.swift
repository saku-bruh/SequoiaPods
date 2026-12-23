import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - 8-Byte CoreAudio HAL Spatial Control Center Payload (`'spcs'` / `'spss'`)

/// Exact 8-byte payload accepted by `BTAudioHALPlugin` for `kBluetoothAudioDevicePropertySpatialCCState` (`'spcs'`)
/// and `kBluetoothAudioDevicePropertySpatializeStereoCCState` (`'spss'`).
/// Must always be paired with a 4-byte `&UInt32(0)` qualifier and a live `'acsc'` client ID while `spav == 1 || spsv == 1`.
public struct SpatialCCPayload: Equatable, Sendable {
    public var clientID: UInt32
    public var headTracked: UInt8
    public var spatialEnabled: UInt8
    public var reserved: UInt16

    public init(clientID: UInt32, mode: SpatialAudioMode) {
        self.clientID = clientID
        switch mode {
        case .off:
            self.headTracked = 0
            self.spatialEnabled = 0
        case .fixed:
            self.headTracked = 0
            self.spatialEnabled = 1
        case .headTracked:
            self.headTracked = 1
            self.spatialEnabled = 1
        }
        self.reserved = 0
    }
}

// MARK: - Native macOS Spatial Audio Controller (Zero Private Entitlements, Zero AACP Takeover)

/// Reads and controls native macOS Spatial Audio (`Off` / `Fixed` / `Head Tracked`, including Dolby Atmos /
/// Multichannel and Spatialize Stereo) directly through `BTAudioHALPlugin`'s CoreAudio HAL properties —
/// the exact mechanism macOS Sequoia Control Center uses.
@MainActor
public final class SpatialAudioController: ObservableObject {
    public static let shared = SpatialAudioController()

    @Published public private(set) var status = SpatialAudioStatus()

    @Published public private(set) var trackingWarning: String?
    @Published public private(set) var isTrackingInactive: Bool = false
    private var motionIssue: MotionUpdate?
    private var motionClient: UInt32?
    private var stallCheck: Task<Void, Never>?

    public enum MotionUpdate: Equatable, Sendable {
        case missingEar, stalled, started, running, stopped
        public init?(line: String) {
            guard line.contains("relatived["), line.contains("[CMMediaSession]") else { return nil }
            if line.contains("Not starting head tracking because one bud is out of ear") {
                self = .missingEar
            } else if line.contains("Tracking stalled") {
                self = .stalled
            } else if line.contains("Starting source DM") {
                self = .started
            } else if line.contains("Tracking stagnation ended") {
                self = .running
            } else if line.contains("Stopping push updates") {
                self = .stopped
            } else if line.contains("CMPose,q.x,") {
                // relatived logs identity (0,0,0,1) when not tracking and a fixed 5° pitch
                // placeholder (0,0.087156,0,0.996195) on startup. Any other CMPose confirms
                // live head-tracking pose updates are flowing (emitted every ~5s).
                let isIdentity = line.contains("CMPose,q.x,0.000000,q.y,0.000000,q.z,0.000000,q.w,1.000000")
                let isStartupPlaceholder = line.contains("CMPose,q.x,0.000000,q.y,0.087156,q.z,0.000000,q.w,0.996195")
                guard !isIdentity && !isStartupPlaceholder else { return nil }
                self = .running
            } else {
                return nil
            }
        }
    }

    func handleMotionUpdate(_ event: MotionUpdate) {
        if event == .stopped {
            clearMotionIssue()
            refresh()
            return
        }
        guard let id = resolveAirPodsOutputDeviceID(),
              getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) == id,
              let client = getUInt32Property(id, selector: FourCC.acsc), client > 0,
              getUInt32Property(id, selector: FourCC.htst) == 1 else { return }
        stallCheck?.cancel()
        if event == .stalled {
            // relatived routinely emits "Tracking stalled" ~0.3s after Starting source DM
            // during normal initialization and may never emit "Tracking stagnation ended".
            // Wait longer than its 5s CMPose heartbeat before surfacing a real stall.
            stallCheck = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(6.5)) } catch { return }
                guard let self,
                      self.observedDeviceID == id,
                      self.getUInt32Property(id, selector: FourCC.acsc) == client,
                      self.getUInt32Property(id, selector: FourCC.htst) == 1 else { return }
                self.motionClient = client
                self.motionIssue = .stalled
                self.refresh()
            }
        } else {
            motionClient = client
            motionIssue = (event == .running || event == .started) ? nil : event
            refresh()
        }
    }

    private func clearMotionIssue() {
        stallCheck?.cancel()
        motionIssue = nil
        motionClient = nil
        if trackingWarning != nil { trackingWarning = nil }
        if isTrackingInactive { isTrackingInactive = false }
    }

    private enum FourCC {
        static let spap: UInt32 = 0x73706170 // 'spap' SpatialAudioSupported
        static let spav: UInt32 = 0x73706176 // 'spav' SpatialCCIsAvailable (Dolby Atmos / Multichannel)
        static let spcs: UInt32 = 0x73706373 // 'spcs' SpatialCCState
        static let spsv: UInt32 = 0x73707376 // 'spsv' SpatializeStereoCCIsAvail
        static let spss: UInt32 = 0x73707373 // 'spss' SpatializeStereoCCState
        static let htav: UInt32 = 0x68746176 // 'htav' HeadTrackingAvailable
        static let htac: UInt32 = 0x68746163 // 'htac' HeadTrackingAccessibility ("Follow Mac" enabled)
        static let htst: UInt32 = 0x68747374 // 'htst' HeadTrackingStatus (0 = Fixed, 1 = Head Tracked)
        static let spnc: UInt32 = 0x73706E63 // 'spnc' SpatialNumChannels
        static let spfi: UInt32 = 0x73706669 // 'spfi' SpatialFormatId ('ec-3', 'ac-3', 'apac', etc.)
        static let spfo: UInt32 = 0x7370666F // 'spfo' SpatialFormatOverride (CFString?)
        static let acsc: UInt32 = 0x61637363 // 'acsc' ActiveContentSpatial (active spatial client PID/ID)

        // Format FourCCs returned by 'spfi'
        static let qc3: UInt32  = 0x71632B33 // 'qc+3' Enhanced AC-3 JOC (Apple Music Dolby Atmos 12ch)
        static let ec3: UInt32  = 0x65632D33 // 'ec-3' Enhanced AC-3 (Dolby Digital Plus / Dolby Atmos)
        static let ac3: UInt32  = 0x61632D33 // 'ac-3' AC-3 (Dolby Digital)
        static let apac: UInt32 = 0x61706163 // 'apac' Apple Positional Audio Codec
    }

    private static let observedDeviceSelectors: [AudioObjectPropertySelector] = [
        FourCC.spav, FourCC.spcs, FourCC.spsv, FourCC.spss,
        FourCC.htav, FourCC.htac, FourCC.htst, FourCC.acsc, FourCC.spnc, FourCC.spfi
    ]

    private var targetMacAddress: String = ""
    private var observedDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var systemListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var optimisticMode: SpatialAudioMode?
    private var optimisticBaseStatus: SpatialAudioStatus?
    private var optimisticHoldUntil: Date = .distantPast
    private var pendingConfirmWorkItem: DispatchWorkItem?
    private var lastModeWriteMode: SpatialAudioMode?
    private var lastModeWriteUptime: TimeInterval = -.infinity
    private var appActiveObserver: NSObjectProtocol?
    private var reconnectRecovery: Task<Void, Never>?

    /// Preserve an enabled preference only over our own Bluetooth reset. A
    /// normal refresh or a deliberate Settings change must never enable it.
    func prepareForControlChannelReset() {
        reconnectRecovery?.cancel()
        guard !targetMacAddress.isEmpty, !Self.isAccessibilityHeadTrackingDisabled(),
              let device = resolveAirPodsOutputDeviceID(),
              getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) == device,
              let uid = getCFStringProperty(device, selector: kAudioDevicePropertyDeviceUID) else { return }
        let target = targetMacAddress
        reconnectRecovery = Task { @MainActor [weak self] in
            for _ in 0..<12 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.targetMacAddress == target else { return }
                guard AirPodsHardwareSwitchController.shared.sessionPhase == .inactive,
                      let current = self.resolveAirPodsOutputDeviceID(),
                      self.getCFStringProperty(current, selector: kAudioDevicePropertyDeviceUID) == uid,
                      self.getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) == current else { continue }
                // Give the routing service time to restore its saved preference first.
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard self.targetMacAddress == target, AirPodsHardwareSwitchController.shared.sessionPhase == .inactive,
                      self.resolveAirPodsOutputDeviceID() == current,
                      self.getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice) == current,
                      Self.isAccessibilityHeadTrackingDisabled(), Self.doesARKRememberHeadTrackingEnabled(),
                      Self.detectARKHeadTrackingOverrideAppName(airPodsOutputUID: uid, isAirPodsDefaultOutput: true) == nil else { return }
                Self.setAccessibilityHeadTrackingEnabled(true)
                self.refresh()
                return
            }
        }
    }

    private static var lastSettingsOpenUptime: TimeInterval = -.infinity

    private init() {
        installSystemListeners()
        installAccessibilityHeadTrackingObserver()
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    private func installAccessibilityHeadTrackingObserver() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let controller = Unmanaged<SpatialAudioController>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    controller.refresh()
                }
            },
            "com.apple.accessibility.SpatialAudioHeadTracking.notification" as CFString,
            nil,
            .deliverImmediately
        )
    }

    /// Reads macOS Accessibility's "Spatial audio follows head movements" toggle (`AXSSpatialAudioHeadTracking`)
    /// directly via `/usr/lib/libAccessibility.dylib` (`0` = Off, `3` = On), synchronizing `cfprefsd` first
    /// so external writes (e.g. System Settings or `arkaudiod`) are reflected immediately.
    public nonisolated static func isAccessibilityHeadTrackingDisabled() -> Bool {
        CFPreferencesAppSynchronize("com.apple.Accessibility" as CFString)
        // libAccessibility can retain the old value across a route rebuild.
        if let saved = CFPreferencesCopyAppValue("AXSSpatialAudioHeadTracking" as CFString,
                                                 "com.apple.Accessibility" as CFString) as? NSNumber {
            return saved.intValue == 0
        }
        typealias GetterFn = @convention(c) () -> UInt8
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY | RTLD_NOLOAD)
                ?? dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
              let sym = dlsym(handle, "_AXSSpatialAudioHeadTracking") else {
            return false
        }
        let getter = unsafeBitCast(sym, to: GetterFn.self)
        return getter() == 0
    }

    /// Updates macOS Accessibility's "Spatial audio follows head movements" toggle via
    /// `/usr/lib/libAccessibility.dylib` (`3` = On, `0` = Off). Used only to recover a stuck `0`
    /// left behind when `arkaudiod` saved `ecUserSpatialPreferenceKey = 1` and no ARK client or
    /// virtual device is actively using the AirPods.
    @discardableResult
    public nonisolated static func setAccessibilityHeadTrackingEnabled(_ enabled: Bool) -> Bool {
        typealias SetterFn = @convention(c) (UInt8) -> Void
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY | RTLD_NOLOAD)
                ?? dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
              let sym = dlsym(handle, "_AXSSetSpatialAudioHeadTracking") else {
            return false
        }
        let setter = unsafeBitCast(sym, to: SetterFn.self)
        setter(enabled ? 3 : 0)
        CFPreferencesAppSynchronize("com.apple.Accessibility" as CFString)
        return true
    }

    /// Pure parser for Rogue Amoeba `com.rogueamoeba.arkaudiod`'s persistent `virtual-devices`
    /// dictionary (e.g. Loopback virtual devices). Returns the human-readable virtual device name
    /// if any persistent player or source references the AirPods output UID directly (`"uid":"..."`)
    /// or captures the system Default Output (`"od":true`) while AirPods are the active default output.
    public nonisolated static func detectBlockingARKVirtualDeviceName(
        virtualDevices: [String: Any],
        airPodsOutputUID: String,
        isAirPodsDefaultOutput: Bool
    ) -> String? {
        let uidNeedle = "\"uid\":\"\(airPodsOutputUID.lowercased())\""
        for (_, rawEntry) in virtualDevices.sorted(by: { $0.key < $1.key }) {
            guard let dev = rawEntry as? [String: Any] else { continue }
            let name = (dev["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Loopback"
            for listKey in ["players", "sources"] {
                guard let items = dev[listKey] as? [[String: Any]] else { continue }
                for item in items {
                    guard let dref = (item["dref"] as? String)?.lowercased() else { continue }
                    if !airPodsOutputUID.isEmpty && dref.contains(uidNeedle) {
                        return name
                    }
                    if isAirPodsDefaultOutput && dref.contains("\"od\":true") {
                        return name
                    }
                }
            }
        }
        return nil
    }

    /// Returns whether `arkaudiod` remembers that the user's real Accessibility Head Tracking
    /// preference (`ecUserSpatialPreferenceKey`) is ON.
    public nonisolated static func doesARKRememberHeadTrackingEnabled() -> Bool {
        CFPreferencesAppSynchronize("com.rogueamoeba.arkaudiod" as CFString)
        guard let rawPref = CFPreferencesCopyAppValue(
            "ecUserSpatialPreferenceKey" as CFString,
            "com.rogueamoeba.arkaudiod" as CFString
        ) else {
            return false
        }
        if let num = rawPref as? NSNumber { return num.intValue != 0 }
        if let flag = rawPref as? Bool { return flag }
        return false
    }

    /// Returns `true` when SoundSource's "Audio Processing" checkbox is unchecked for this output
    /// device (`SSAudioDeviceIgnoredOverrideKey == true` in `com.rogueamoeba.device-overrides`).
    public nonisolated static func isSoundSourceAudioProcessingDisabled(forOutputUID outputUID: String) -> Bool {
        guard !outputUID.isEmpty else { return false }
        let domain = "com.rogueamoeba.device-overrides" as CFString
        CFPreferencesAppSynchronize(domain)
        let directKey = "{\"i\":false,\"uid\":\"\(outputUID)\"}" as CFString
        if let dict = CFPreferencesCopyAppValue(directKey, domain) as? [String: Any],
           let flag = dict["SSAudioDeviceIgnoredOverrideKey"] as? NSNumber {
            return flag.boolValue
        }
        return false
    }

    /// Detects whether Rogue Amoeba's Audio Routing Kit (`arkaudiod`, used by SoundSource, Loopback,
    /// and Audio Hijack) is currently forcing `AXSSpatialAudioHeadTracking = 0` even though the user's
    /// real Accessibility preference (`ecUserSpatialPreferenceKey`) is ON.
    ///
    /// Returns the specific blocking virtual device (e.g. `"Loopback Audio"`) or running client app
    /// (`"SoundSource"`, `"Audio Hijack"`, `"Loopback"`), or `nil` if nothing known is holding an
    /// active ARK route to the AirPods (allowing one-shot recovery of a stuck `0` preference).
    public nonisolated static func detectARKHeadTrackingOverrideAppName(
        airPodsOutputUID: String = "",
        isAirPodsDefaultOutput: Bool = false
    ) -> String? {
        guard isProcessRunning(named: "arkaudiod") else { return nil }
        guard doesARKRememberHeadTrackingEnabled() else { return nil }

        // 1. Persistent ARK virtual devices (e.g. Loopback Audio) stay active in `arkaudiod`
        //    even when Loopback, SoundSource, and SoundProfile are all quit.
        if let vds = CFPreferencesCopyAppValue(
            "virtual-devices" as CFString,
            "com.rogueamoeba.arkaudiod" as CFString
        ) as? [String: Any],
           let blockingVD = detectBlockingARKVirtualDeviceName(
               virtualDevices: vds,
               airPodsOutputUID: airPodsOutputUID,
               isAirPodsDefaultOutput: isAirPodsDefaultOutput
           ) {
            return blockingVD
        }

        // 2. Running ARK host apps. Prioritize non-excluded SoundSource, then Audio Hijack / Loopback,
        //    without blaming an excluded SoundSource output.
        let ssRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.rogueamoeba.soundsource").isEmpty
        if ssRunning && !isSoundSourceAudioProcessingDisabled(forOutputUID: airPodsOutputUID) {
            return "SoundSource"
        }
        let otherClients: [(bundleID: String, displayName: String)] = [
            ("com.rogueamoeba.audiohijack", "Audio Hijack"),
            ("com.rogueamoeba.Loopback", "Loopback")
        ]
        for client in otherClients {
            if !NSRunningApplication.runningApplications(withBundleIdentifier: client.bundleID).isEmpty {
                return client.displayName
            }
        }
        // An excluded SoundSource output alone is not evidence of capture.
        return nil
    }

    private nonisolated static func isProcessRunning(named targetName: String) -> Bool {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return false }
        let actual = Int(bytes) / MemoryLayout<pid_t>.size
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for i in 0..<actual where pids[i] > 0 {
            let len = proc_name(pids[i], &buf, UInt32(buf.count))
            if len > 0, String(cString: buf) == targetName {
                return true
            }
        }
        return false
    }

    /// Opens System Settings directly to Accessibility → Audio → "Spatial audio follows head movements"
    /// using macOS Sequoia's official `AX_SPATIAL_AUDIO_FOLLOWS_HEAD` / `AX_FEATURE_AUDIO` deep links
    /// (debounced so rapid clicks never hammer System Settings or Hearing Devices).
    public nonisolated static func openHeadTrackingAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?AX_SPATIAL_AUDIO_FOLLOWS_HEAD",
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?AX_FEATURE_AUDIO",
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension"
        ]
        Task { @MainActor in
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastSettingsOpenUptime >= 1.0 else { return }
            lastSettingsOpenUptime = now
            for raw in candidates {
                if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                    return
                }
            }
        }
    }

    // htac may be zero while a route is being rebuilt. Only the Accessibility
    // preference can justify sending the user to System Settings.
    public nonisolated static func trackingState(accessibilityOff: Bool, blockedByApp: Bool,
        available: Bool, driverAllowed: Bool) -> (available: Bool, showSettings: Bool) {
        (!accessibilityOff && !blockedByApp && available && driverAllowed,
         accessibilityOff && !blockedByApp)
    }

    public func configure(macAddress: String) {
        let normalized = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        let changed = (normalized != targetMacAddress)
        targetMacAddress = normalized
        if changed || observedDeviceID == kAudioObjectUnknown {
            rebindDeviceListeners()
        }
        refresh()
    }

    public func refresh() {
        guard let devID = resolveAirPodsOutputDeviceID() else {
            clearMotionIssue()
            if observedDeviceID != kAudioObjectUnknown {
                removeDeviceListeners()
            }
            if status != SpatialAudioStatus() {
                status = SpatialAudioStatus()
            }
            return
        }

        if devID != observedDeviceID {
            clearMotionIssue()
            rebindDeviceListeners(deviceID: devID)
        }

        let spap = getUInt32Property(devID, selector: FourCC.spap) ?? 0
        let spav = getUInt32Property(devID, selector: FourCC.spav) ?? 0
        let spsv = getUInt32Property(devID, selector: FourCC.spsv) ?? 0
        let spcs = getUInt32Property(devID, selector: FourCC.spcs) ?? 0
        let spss = getUInt32Property(devID, selector: FourCC.spss) ?? 0
        let htav = getUInt32Property(devID, selector: FourCC.htav) ?? 0
        let htac = getUInt32Property(devID, selector: FourCC.htac) ?? 1
        let htst = getUInt32Property(devID, selector: FourCC.htst) ?? 0
        let spnc = Int(getUInt32Property(devID, selector: FourCC.spnc) ?? 0)
        let spfi = getUInt32Property(devID, selector: FourCC.spfi) ?? 0
        let acsc = getUInt32Property(devID, selector: FourCC.acsc) ?? 0

        let airPodsOutputUID = getCFStringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let defaultOutputID = getUInt32Property(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice)
        let isAirPodsDefaultOutput = (defaultOutputID == devID)

        let hasLiveClient = acsc > 0 && Self.isValidSpatialClientPID(acsc)
        let isAvailable = (spap != 0) && (spav != 0 || spsv != 0) && hasLiveClient
        // The available HAL control can differ from the source channel count.
        let useMultichannelSelector = (spav != 0) && (spsv == 0 || spnc > 2 || spfi == FourCC.qc3 || spfi == FourCC.ec3 || spfi == FourCC.ac3 || spfi == FourCC.apac)
        let axDisabled = Self.isAccessibilityHeadTrackingDisabled()
        let arkBlockerName = axDisabled ? Self.detectARKHeadTrackingOverrideAppName(
            airPodsOutputUID: airPodsOutputUID, isAirPodsDefaultOutput: isAirPodsDefaultOutput
        ) : nil

        let tracking = Self.trackingState(accessibilityOff: axDisabled, blockedByApp: arkBlockerName != nil,
                                          available: htav != 0, driverAllowed: htac != 0)
        let headTrackingEnabled = tracking.available
        let headTrackingBlocked = tracking.showSettings

        let spatialEnabled: Bool = {
            if !isAvailable { return false }
            return useMultichannelSelector ? (spcs != 0) : (spss != 0 || spcs != 0)
        }()

        if !isAirPodsDefaultOutput || !isAvailable || !spatialEnabled || htst == 0 || (motionClient != nil && motionClient != acsc) {
            clearMotionIssue()
        }
        let warning: String?
        let inactive: Bool
        if isAirPodsDefaultOutput && isAvailable && !axDisabled && htac == 0 {
            warning = "Head Tracking paused by macOS"
            inactive = true
        } else if motionIssue == .missingEar {
            warning = "Head Tracking needs both AirPods detected in ear"
            inactive = true
        } else if motionIssue == .stalled {
            warning = "Head Tracking stopped receiving motion data"
            inactive = false
        } else {
            warning = nil
            inactive = false
        }
        if trackingWarning != warning { trackingWarning = warning }
        if isTrackingInactive != inactive { isTrackingInactive = inactive }

        let resolvedMode: SpatialAudioMode = {
            if let held = optimisticMode, Date() < optimisticHoldUntil, isAvailable, held != .headTracked || headTrackingEnabled {
                return held
            }
            guard spatialEnabled else { return .off }
            return (headTrackingEnabled && htst != 0) ? .headTracked : .fixed
        }()

        let formatLabel: String? = {
            guard isAvailable else { return nil }
            if spfi == FourCC.qc3 || spfi == FourCC.ec3 {
                return "Dolby Atmos"
            }
            if spfi == FourCC.ac3 {
                return "Dolby Audio"
            }
            if let overrideStr = getCFStringProperty(devID, selector: FourCC.spfo), !overrideStr.isEmpty {
                return overrideStr
            }
            return nil
        }()

        let next = SpatialAudioStatus(
            isSupported: spap != 0,
            isAvailable: isAvailable,
            isMultichannel: spnc > 2,
            isHeadTrackingAvailable: headTrackingEnabled,
            isHeadTrackingDisabledByAccessibility: headTrackingBlocked,
            headTrackingBlockedByAppName: arkBlockerName,
            mode: resolvedMode,
            channelCount: spnc,
            formatLabel: formatLabel
        )

        // When toggling Spatial Audio (especially Off -> Fixed/Head Tracked on a Dolby Atmos track),
        // Apple Music / CoreAudio tears down and reopens the audio stream for ~150-400 ms, briefly
        // reporting `isAvailable == false` (flashing "Paused (Stereo HFP)" / "Not Playing") or a
        // transient non-Dolby Stereo stream before the Atmos decoder re-attaches. Hold the
        // optimistic status across that brief renegotiation window so the UI never flickers.
        if Date() < optimisticHoldUntil, let held = optimisticBaseStatus, !headTrackingBlocked, trackingWarning == nil {
            if !next.isAvailable {
                return
            }
            if held.isDolbyFormat && !next.isDolbyFormat {
                return
            }
        }

        if next != status {
            status = next
        }
    }

    @discardableResult
    public func setMode(_ mode: SpatialAudioMode) -> Bool {
        // Retry only on an explicit click. Restart the same player's motion
        // session without resetting Bluetooth or changing the system preference.
        if mode == .headTracked, motionIssue != nil, status.mode == .headTracked,
           let device = resolveAirPodsOutputDeviceID(), let client = motionClient {
            guard setMode(.fixed) else { return false }
            clearMotionIssue()
            let request = lastModeWriteUptime
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, self.lastModeWriteUptime == request,
                      self.resolveAirPodsOutputDeviceID() == device,
                      self.getUInt32Property(device, selector: FourCC.acsc) == client,
                      !AirPodsHardwareSwitchController.shared.aacpSessionEnabled else { return }
                _ = self.setMode(.headTracked)
            }
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        if mode == lastModeWriteMode && (now - lastModeWriteUptime) < 0.12 {
            return true
        }
        guard let devID = resolveAirPodsOutputDeviceID() else { return false }

        // Always re-verify live HAL state right before AudioObjectSetPropertyData so we NEVER
        // pass an invalid/stale clientID into BTAudioHALPlugin.
        let spav = getUInt32Property(devID, selector: FourCC.spav) ?? 0
        let spsv = getUInt32Property(devID, selector: FourCC.spsv) ?? 0
        let spnc = Int(getUInt32Property(devID, selector: FourCC.spnc) ?? 0)
        let spfi = getUInt32Property(devID, selector: FourCC.spfi) ?? 0
        let acsc = getUInt32Property(devID, selector: FourCC.acsc) ?? 0

        guard (spav != 0 || spsv != 0), acsc > 0, Self.isValidSpatialClientPID(acsc) else {
            refresh()
            return false
        }

        if mode == .headTracked {
            let htav = getUInt32Property(devID, selector: FourCC.htav) ?? 0
            let htac = getUInt32Property(devID, selector: FourCC.htac) ?? 1
            guard Self.trackingState(accessibilityOff: Self.isAccessibilityHeadTrackingDisabled(),
                blockedByApp: false, available: htav != 0, driverAllowed: htac != 0).available else {
                refresh()
                return false
            }
        }

        let useMultichannelSelector = (spav != 0) && (spsv == 0 || spnc > 2 || spfi == FourCC.qc3 || spfi == FourCC.ec3 || spfi == FourCC.ac3 || spfi == FourCC.apac)
        let selector: AudioObjectPropertySelector = useMultichannelSelector ? FourCC.spcs : FourCC.spss

        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier: UInt32 = 0
        var payload = SpatialCCPayload(clientID: acsc, mode: mode)

        let err = AudioObjectSetPropertyData(
            devID,
            &address,
            UInt32(MemoryLayout<UInt32>.size),
            &qualifier,
            UInt32(MemoryLayout<SpatialCCPayload>.size),
            &payload
        )
        guard err == noErr else {
            NSLog("SequoiaPods Spatial: SetProperty(0x%08X) failed with OSStatus %d", selector, err)
            refresh()
            return false
        }

        // BTAudioHALPlugin debounces UI readback by ~250ms (`delaySpatialUIUpdate`) and Apple Music
        // may take ~300-500ms to swap decoders between stereo downmix and Dolby Atmos; hold optimistic
        // UI across that brief stream renegotiation so "Stereo" / "Paused (Stereo HFP)" never flashes.
        lastModeWriteMode = mode
        lastModeWriteUptime = now
        optimisticMode = mode
        optimisticHoldUntil = Date().addingTimeInterval(0.90)
        var updated = status
        updated.mode = mode
        optimisticBaseStatus = updated
        status = updated

        pendingConfirmWorkItem?.cancel()
        let confirm = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.optimisticMode = nil
            self.optimisticBaseStatus = nil
            self.optimisticHoldUntil = .distantPast
            self.refresh()
        }
        pendingConfirmWorkItem = confirm
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95, execute: confirm)
        return true
    }

    // MARK: - CoreAudio Listeners

    private func installSystemListeners() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rebindDeviceListeners()
                self.refresh()
            }
        }
        systemListenerBlock = block

        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        }
    }

    private func rebindDeviceListeners(deviceID explicitID: AudioDeviceID? = nil) {
        let devID = explicitID ?? resolveAirPodsOutputDeviceID() ?? kAudioObjectUnknown
        if devID == observedDeviceID { return }
        clearMotionIssue()
        removeDeviceListeners()
        guard devID != kAudioObjectUnknown else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        deviceListenerBlock = block
        observedDeviceID = devID

        for sel in Self.observedDeviceSelectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectAddPropertyListenerBlock(devID, &addr, DispatchQueue.main, block)
            }
        }
    }

    private func removeDeviceListeners() {
        guard observedDeviceID != kAudioObjectUnknown, let block = deviceListenerBlock else {
            observedDeviceID = kAudioObjectUnknown
            return
        }
        let devID = observedDeviceID
        for sel in Self.observedDeviceSelectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectRemovePropertyListenerBlock(devID, &addr, DispatchQueue.main, block)
            }
        }
        observedDeviceID = kAudioObjectUnknown
        deviceListenerBlock = nil
    }

    // MARK: - Device & Client Validation Helpers

    private func resolveAirPodsOutputDeviceID() -> AudioDeviceID? {
        guard !targetMacAddress.isEmpty else { return nil }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
            return nil
        }

        let colonAddr = targetMacAddress
        let dashAddr = targetMacAddress.replacingOccurrences(of: ":", with: "-")

        for id in devices {
            guard let uid = getCFStringProperty(id, selector: kAudioDevicePropertyDeviceUID)?.lowercased() else {
                continue
            }
            if (uid.contains(colonAddr) || uid.contains(dashAddr)) && uid.hasSuffix(":output") {
                return id
            }
        }
        return nil
    }

    /// Verifies (with zero private entitlements) that the `'acsc'` client PID is alive AND belongs
    /// to a real bundled app / XPC service / extension (`.app`, `.xpc`, `.appex`) with a non-empty
    /// bundle identifier.
    ///
    /// Note: `RBSProcessHandle` cannot be called from an unentitled third-party app (RunningBoard
    /// returns `RBSServiceErrorDomain Code=1 "Client not entitled"` for every PID other than `getpid()`).
    /// Instead we check `NSRunningApplication` (covers Apple Music, TV, Safari, Spotify, QuickTime, etc.)
    /// and CoreAudio's public `kAudioHardwarePropertyProcessObjectList` + `proc_pidpath` (covers bundled
    /// Chromium/WebKit/audio helpers while rejecting raw unbundled CLI tools like `afplay` so
    /// `BTAudioHALPlugin` inside `coreaudiod` never dereferences a NULL bundle ID).
    public nonisolated static func isValidSpatialClientPID(_ rawPID: UInt32) -> Bool {
        guard rawPID > 0, rawPID <= UInt32(Int32.max) else { return false }
        let pid = pid_t(rawPID)
        if kill(pid, 0) != 0 && errno != EPERM {
            return false
        }

        // 1. Fast path: any LaunchServices / GUI application or WebKit XPC known to NSRunningApplication
        //    (e.g. com.apple.Music, com.apple.TV, com.apple.WebKit.GPU, com.spotify.client).
        if let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, !bundleID.isEmpty {
            return true
        }

        // 2. Bundled helper/XPC processes (e.g. Chrome/Helium/Electron audio helpers, arke/HAL app bundles):
        //    require both a non-empty CoreAudio process bundle ID AND a real bundle container path.
        if let caBundleID = coreAudioBundleID(forPID: pid), !caBundleID.isEmpty,
           let execPath = executablePath(forPID: pid),
           (execPath.contains(".app/") || execPath.contains(".xpc/") || execPath.contains(".appex/")) {
            return true
        }

        return false
    }

    private nonisolated static func coreAudioBundleID(forPID targetPID: pid_t) -> String? {
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size, &objects) == noErr else {
            return nil
        }

        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        for obj in objects {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(obj, &pidAddr, 0, nil, &pidSize, &pid) == noErr,
                  pid == targetPID else {
                continue
            }
            var cfBid: Unmanaged<CFString>?
            var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(obj, &bidAddr, 0, nil, &bidSize, &cfBid) == noErr,
                  let str = cfBid?.takeRetainedValue() else {
                return nil
            }
            return str as String
        }
        return nil
    }

    private nonisolated static func executablePath(forPID pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private func getUInt32Property(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func getCFStringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() else {
            return nil
        }
        return str as String
    }
}

// MARK: - Real-Time Hardware System Volume Observer (0ms Latency for Smooth HW Volume Key Animation)

@MainActor
public final class SystemVolumeObserver: ObservableObject {
    public static let shared = SystemVolumeObserver()

    @Published public private(set) var volume: Double = 0.5
    @Published public private(set) var isMuted: Bool = false

    public var effectiveVolume: Double {
        isMuted ? 0.0 : volume
    }

    private var observedDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?

    private init() {
        installDefaultOutputListener()
        rebindVolumeListeners()
        refresh()
    }

    public func refresh() {
        guard let devID = currentDefaultOutputDeviceID() else { return }
        if devID != observedDeviceID {
            rebindVolumeListeners(deviceID: devID)
        }
        if let v = readVolume(deviceID: devID) {
            let clamped = max(0.0, min(1.0, Double(v)))
            if abs(clamped - volume) > 0.0005 {
                volume = clamped
            }
        }
        let muted = readMute(deviceID: devID)
        if muted != isMuted {
            isMuted = muted
        }
    }

    public func setVolume(_ newVolume: Double) {
        let clamped = max(0.0, min(1.0, newVolume))
        volume = clamped
        if clamped > 0.001 && isMuted {
            isMuted = false
            setMute(false)
        }
        guard let devID = currentDefaultOutputDeviceID() else { return }
        var vol = Float32(clamped)
        let size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &addr) {
            _ = AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &vol)
        } else {
            var scalarAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectSetPropertyData(devID, &scalarAddr, 0, nil, size, &vol)
        }
    }

    private func setMute(_ muted: Bool) {
        guard let devID = currentDefaultOutputDeviceID() else { return }
        var val: UInt32 = muted ? 1 : 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &addr) {
            _ = AudioObjectSetPropertyData(devID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
        }
    }

    private func installDefaultOutputListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rebindVolumeListeners()
                self.refresh()
            }
        }
        defaultDeviceListenerBlock = block
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
    }

    private func rebindVolumeListeners(deviceID explicitID: AudioDeviceID? = nil) {
        let devID = explicitID ?? currentDefaultOutputDeviceID() ?? kAudioObjectUnknown
        if devID == observedDeviceID { return }
        removeVolumeListeners()
        guard devID != kAudioObjectUnknown else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        volumeListenerBlock = block
        observedDeviceID = devID

        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyMute
        ]
        for sel in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectAddPropertyListenerBlock(devID, &addr, DispatchQueue.main, block)
            }
        }
    }

    private func removeVolumeListeners() {
        guard observedDeviceID != kAudioObjectUnknown, let block = volumeListenerBlock else {
            observedDeviceID = kAudioObjectUnknown
            return
        }
        let devID = observedDeviceID
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyMute
        ]
        for sel in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectRemovePropertyListenerBlock(devID, &addr, DispatchQueue.main, block)
            }
        }
        observedDeviceID = kAudioObjectUnknown
        volumeListenerBlock = nil
    }

    private func currentDefaultOutputDeviceID() -> AudioDeviceID? {
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else {
            return nil
        }
        return devID
    }

    private func readVolume(deviceID: AudioDeviceID) -> Float32? {
        var vol = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &addr),
           AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        for elem: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var scalarAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: elem
            )
            if AudioObjectHasProperty(deviceID, &scalarAddr),
               AudioObjectGetPropertyData(deviceID, &scalarAddr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
        return nil
    }

    private func readMute(deviceID: AudioDeviceID) -> Bool {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr else {
            return false
        }
        return muted != 0
    }
}
