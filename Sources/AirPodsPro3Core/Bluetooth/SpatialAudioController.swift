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
        guard let client = trackingClient else { refresh(); return }
        let id = observedDeviceID
        stallCheck?.cancel()
        if event == .stalled {
            // relatived routinely emits "Tracking stalled" ~0.3s after Starting source DM
            // during normal initialization and may never emit "Tracking stagnation ended".
            // Wait longer than its 5s CMPose heartbeat before surfacing a real stall.
            stallCheck = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(6.5)) } catch { return }
                guard let self,
                      self.observedDeviceID == id,
                      self.trackingClient == client else { return }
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

    private nonisolated static let observedDeviceSelectors: [AudioObjectPropertySelector] = [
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
        targetMacAddress = normalized
        refresh()
    }

    private let probe = HardwareProbe("spatial")
    private var trackingClient: UInt32?

    private struct Reading {
        let id: AudioDeviceID
        let values: [UInt32: UInt32]
        let format: String?
        let isDefault: Bool
        let liveClient: Bool
        let disabled: Bool
        let blocker: String?
    }

    private nonisolated func readSpatial(_ target: String) -> Reading? {
        guard let id = resolveAirPodsOutputDeviceID(target) else { return nil }
        var values = [UInt32: UInt32]()
        for key in Self.observedDeviceSelectors + [FourCC.spap] {
            values[key] = getUInt32Property(id, selector: key)
        }
        let uid = getCFStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let isDefault = getUInt32Property(AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice) == id
        let disabled = Self.isAccessibilityHeadTrackingDisabled()
        let client = values[FourCC.acsc] ?? 0
        return Reading(id: id, values: values, format: getCFStringProperty(id, selector: FourCC.spfo),
                       isDefault: isDefault, liveClient: client > 0 && Self.isValidSpatialClientPID(client),
                       disabled: disabled, blocker: disabled ? Self.detectARKHeadTrackingOverrideAppName(
                        airPodsOutputUID: uid, isAirPodsDefaultOutput: isDefault) : nil)
    }

    public func refresh() {
        let target = targetMacAddress
        probe.read({ self.readSpatial(target) }) { [weak self] reading in
            guard let self, self.targetMacAddress == target else { return }
            self.applySpatial(reading)
        }
    }

    private func applySpatial(_ reading: Reading?) {
        guard let reading else {
            trackingClient = nil
            clearMotionIssue()
            if observedDeviceID != kAudioObjectUnknown {
                removeDeviceListeners()
            }
            if status != SpatialAudioStatus() {
                status = SpatialAudioStatus()
            }
            return
        }

        let devID = reading.id
        if devID != observedDeviceID {
            clearMotionIssue()
            rebindDeviceListeners(deviceID: devID)
        }

        let spap = reading.values[FourCC.spap] ?? 0
        let spav = reading.values[FourCC.spav] ?? 0
        let spsv = reading.values[FourCC.spsv] ?? 0
        let spcs = reading.values[FourCC.spcs] ?? 0
        let spss = reading.values[FourCC.spss] ?? 0
        let htav = reading.values[FourCC.htav] ?? 0
        let htac = reading.values[FourCC.htac] ?? 1
        let htst = reading.values[FourCC.htst] ?? 0
        let spnc = Int(reading.values[FourCC.spnc] ?? 0)
        let spfi = reading.values[FourCC.spfi] ?? 0
        let acsc = reading.values[FourCC.acsc] ?? 0

        let isAirPodsDefaultOutput = reading.isDefault
        trackingClient = isAirPodsDefaultOutput && htst == 1 && acsc > 0 ? acsc : nil
        let hasLiveClient = reading.liveClient
        let isAvailable = (spap != 0) && (spav != 0 || spsv != 0) && hasLiveClient
        // The available HAL control can differ from the source channel count.
        let useMultichannelSelector = (spav != 0) && (spsv == 0 || spnc > 2 || spfi == FourCC.qc3 || spfi == FourCC.ec3 || spfi == FourCC.ac3 || spfi == FourCC.apac)
        let axDisabled = reading.disabled
        let arkBlockerName = reading.blocker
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
            if let overrideStr = reading.format, !overrideStr.isEmpty {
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

        probe.queue.async {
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
    }

    private func removeDeviceListeners() {
        guard observedDeviceID != kAudioObjectUnknown, let block = deviceListenerBlock else {
            observedDeviceID = kAudioObjectUnknown
            return
        }
        let devID = observedDeviceID
        probe.queue.async {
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
        }
        observedDeviceID = kAudioObjectUnknown
        deviceListenerBlock = nil
    }

    // MARK: - Device & Client Validation Helpers

    private func resolveAirPodsOutputDeviceID() -> AudioDeviceID? {
        resolveAirPodsOutputDeviceID(targetMacAddress)
    }

    private nonisolated func resolveAirPodsOutputDeviceID(_ targetMacAddress: String) -> AudioDeviceID? {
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

    private nonisolated func getUInt32Property(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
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

    private nonisolated func getCFStringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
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

// MARK: - System volume

/// Keep only the newest drag position while the driver finishes a write.
/// A device change must never redirect a queued write to a different output.
struct VolumeWriteBuffer {
    struct Request: Equatable, Sendable {
        let device: AudioDeviceID
        let level: Float
    }
    private var pending: Request?
    private var last: Request?

    mutating func submit(device: AudioDeviceID, level: Float) {
        let request = Request(device: device, level: level)
        pending = request == last ? nil : request
    }

    mutating func take() -> Request? {
        last = pending
        pending = nil
        return last
    }
}

@MainActor
public final class SystemVolumeObserver: ObservableObject {
    public static let shared = SystemVolumeObserver()

    @Published public private(set) var volume: Double = 0.5
    @Published public private(set) var isMuted: Bool = false

    public var effectiveVolume: Double {
        isMuted ? 0.0 : volume
    }

    @Published public private(set) var canAdjustVolume = false
    private var targetAddress: String?
    private var routeRevision = 0
    private var observedDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?

    private init() {
        installDefaultOutputListener()
    }

    private let probe = HardwareProbe("volume")
    private var writes = VolumeWriteBuffer()
    private var writing = false

    nonisolated static func matchesOutput(uid: String?, address: String?) -> Bool {
        guard let uid, let address, !address.isEmpty else { return false }
        return PlaybackRoute.normalize(uid) == PlaybackRoute.normalize(address) + ":output"
    }

    public func configure(airPodsAddress: String?) {
        if targetAddress != airPodsAddress {
            targetAddress = airPodsAddress
            invalidateRoute()
        }
        refresh()
    }

    private func invalidateRoute() {
        routeRevision += 1
        canAdjustVolume = false
        writes = VolumeWriteBuffer()
        removeVolumeListeners()
    }

    private func refresh() {
        // The last write always requests a fresh reading, including route changes.
        guard !writing, let address = targetAddress, !address.isEmpty else { return }
        let revision = routeRevision
        probe.read({ () -> (AudioDeviceID, Float32, Bool)? in
            guard let id = self.currentDefaultOutputDeviceID(),
                  Self.matchesOutput(uid: StereoHFPHardware.getCFString(id, selector: kAudioDevicePropertyDeviceUID),
                                     address: address),
                  let volume = self.readVolume(deviceID: id) else { return nil }
            return (id, volume, self.readMute(deviceID: id))
        }) { [weak self] result in
            guard let self, !self.writing, self.routeRevision == revision else { return }
            guard let (id, volume, muted) = result else {
                self.invalidateRoute()
                return
            }
            self.rebindVolumeListeners(deviceID: id)
            self.applyVolume(volume, muted: muted)
            if !self.canAdjustVolume { self.canAdjustVolume = true }
        }
    }

    private func applyVolume(_ value: Float32?, muted: Bool) {
        if let v = value {
            let clamped = max(0.0, min(1.0, Double(v)))
            if abs(clamped - volume) > 0.0005 {
                volume = clamped
            }
        }
        if muted != isMuted {
            isMuted = muted
        }
    }

    public func setVolume(_ newVolume: Double) {
        guard canAdjustVolume, observedDeviceID != kAudioObjectUnknown else { return }
        let clamped = max(0.0, min(1.0, newVolume))
        volume = clamped
        writes.submit(device: observedDeviceID, level: Float(clamped))
        guard !writing else { return }
        writing = true
        Task {
            while let request = writes.take() {
                let unmute = request.level > 0.001 && isMuted
                let didUnmute = await withCheckedContinuation { continuation in
                    probe.queue.async {
                        guard self.currentDefaultOutputDeviceID() == request.device else {
                            continuation.resume(returning: false)
                            return
                        }
                        let written = self.writeVolume(request.level, device: request.device)
                        let changed = written && unmute && self.unmute(device: request.device)
                        continuation.resume(returning: changed)
                    }
                }
                if didUnmute { isMuted = false }
                // The slider animates locally. Do not feed every pointer event
                // through the Bluetooth driver's separate left/right controls.
                try? await Task.sleep(for: .milliseconds(120))
            }
            writing = false
            refresh()
        }
    }

    private nonisolated func writeVolume(_ level: Float32, device devID: AudioDeviceID) -> Bool {
        var vol = level
        let size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &addr) {
            return AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &vol) == noErr
        } else {
            var scalarAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            return AudioObjectSetPropertyData(devID, &scalarAddr, 0, nil, size, &vol) == noErr
        }
    }

    private nonisolated func unmute(device devID: AudioDeviceID) -> Bool {
        var val: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(devID, &addr) else { return false }
        return AudioObjectSetPropertyData(devID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) == noErr
    }

    private func installDefaultOutputListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.invalidateRoute()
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
        probe.queue.async {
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
        probe.queue.async {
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
        }
        observedDeviceID = kAudioObjectUnknown
        volumeListenerBlock = nil
    }

    private nonisolated func currentDefaultOutputDeviceID() -> AudioDeviceID? {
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

    private nonisolated func readVolume(deviceID: AudioDeviceID) -> Float32? {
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

    private nonisolated func readMute(deviceID: AudioDeviceID) -> Bool {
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
