import AppKit
import AudioToolbox
import Combine
import CoreAudio
@preconcurrency import CoreBluetooth
import Foundation
import IOBluetooth
import IOKit.ps

public struct AACPPacketLogEntry: Identifiable, Sendable, Equatable {
    public enum Direction: String, Sendable {
        case tx = "TX →"
        case rx = "← RX"
    }

    public let id: UUID
    public let timestamp: Date
    public let direction: Direction
    public let summary: String
    public let hexString: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        direction: Direction,
        summary: String,
        data: Data
    ) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.summary = summary
        self.hexString = data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

@MainActor
public final class AirPodsPro3BluetoothManager: NSObject, ObservableObject {
    public static let shared = AirPodsPro3BluetoothManager()

    @Published public var state: AirPodsPro3State
    @Published public var packetLog: [AACPPacketLogEntry] = []
    @Published public var lastDetectedHeadGesture: HeadGestureType?
    @Published public var lastStemPress: (type: StemPressType, side: EarSide)?
    @Published public var connectionStatusDescription: String = "Connected"
    /// True while SequoiaPods holds (or is taking over) the AirPods' AACP channel (Advanced controls).
    /// Handoff to iPhone/iPad and Control Center noise control pause while this session is active.
    @Published public private(set) var advancedSessionActive: Bool = false
    @Published public private(set) var aacpSessionPhase: AACPSessionPhase = .inactive
    @Published public private(set) var aacpTrafficSummary: String = ""
    @Published public private(set) var heartRateErrorStatus: String? = nil
    @Published public var autoPauseOnEarRemoval: Bool = (UserDefaults.standard.object(forKey: "SequoiaPods.autoPauseOnEarRemoval") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoPauseOnEarRemoval, forKey: "SequoiaPods.autoPauseOnEarRemoval")
            if !autoPauseOnEarRemoval { resetEarPlayback() }
        }
    }
    private let earProbe = HardwareProbe("earPause")
    private var earRevision = 0
    private var didAutoPauseForEarRemoval = false
    private var earPlacement: EarPlacement?
    private var knownPlayerIsPlaying: [String: Bool] = [:]
    private var mediaStateObservers: [NSObjectProtocol] = []

    // Bluetooth & Sensor Handles
    private var aacpChannel: IOBluetoothL2CAPChannel?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotification: IOBluetoothUserNotification?
    private var disconnectNotifiedAddress: String = ""
    private var powerSourceRunLoopSource: CFRunLoopSource?

    // Protocol State Machines & Keys
    private var hrMachine = RTBuddyHeartRateMachine()
    private var irkKey: Data?
    private var encKey: Data?
    private var preDuckVolume: Float32?
    private var pollTimer: Timer?
    private var lastUserModeChangeTime: Date = .distantPast
    private var lastUserCycleMaskChangeTime: Date = .distantPast
    private var lastUserConversationalChangeTime: Date = .distantPast
    private var lastUserOptimizedChargeLimitChangeTime: Date = .distantPast
    private var lastUserCustomEQChangeTime: Date = .distantPast
    private var lastUserChimeVolumeChangeTime: Date = .distantPast
    private var lastUserCaseToneVolumeChangeTime: Date = .distantPast
    private var lastWidgetReloadSignature: String = ""
    private var hasReceivedLiveL2CAPBattery: Bool = false
    private var lastBLELidClosedTime: Date = .distantPast
    private var pendingAdaptiveSendWorkItem: DispatchWorkItem?
    private var pendingAdaptivePersistWorkItem: DispatchWorkItem?
    private var pendingCustomEQSendWorkItem: DispatchWorkItem?
    private var pendingCustomEQPersistWorkItem: DispatchWorkItem?
    private var pendingChimeVolumeSendWorkItem: DispatchWorkItem?
    private var pendingCaseToneVolumeSendWorkItem: DispatchWorkItem?
    public var reportedPPELimit: Int? { state.reportedPPELimit }
    private var hrGeneration = 0
    private var hrRetried = false
    private var pendingConversationalAwareness: Bool?
    private var pendingOptimizedChargeLimit: Bool?
    private var pendingDEOCTempDisableUntil: Date?
    private var pendingCustomEQ: CustomEQSettings?
    private var pendingHeartRateMonitoring: Bool?
    @Published private var settingChange: DeviceSettingChange?
    public var pendingSetting: AACPControlCommandID? { settingChange?.id }
    @Published public private(set) var unconfirmedSetting: AACPControlCommandID?
    private var temporarySession: Bool { settingChange?.temporary == true }
    private var settingTimeout: Task<Void, Never>?
    private var settingStep: Task<Void, Never>?
    @Published public private(set) var unchangedSetting: AACPControlCommandID?
    public var checkingSetting: Bool { settingChange?.stage == .readingBack }
    private var heartRateTimeoutWorkItem: DispatchWorkItem?
    private var blePeekCentral: CBCentralManager?
    private var awaitingBluetoothDecision = false

    public func requestStartupPermissions() {
        awaitingBluetoothDecision = true
        if CBManager.authorization == .notDetermined {
            // Use the existing central so the prompt also works with no paired buds.
            triggerOneShotBLECasePeekIfNeeded()
        }
        finishStartupPermissionsIfReady()
    }

    private func finishStartupPermissionsIfReady() {
        guard awaitingBluetoothDecision, CBManager.authorization != .notDetermined else { return }
        awaitingBluetoothDecision = false
        StereoHFPController.shared.requestMicrophonePermission()
    }

    private var lastBLEPeekTime: Date = .distantPast
    private var logStreamProcess: Process?
    private var logStreamPipe: Pipe?
    private var didRefreshHardwareMetadata: Bool = false
    private var accentObserverToken: NSObjectProtocol?
    private var terminateObserverToken: NSObjectProtocol?

    private typealias MRMediaRemoteSendCommandFunc = @convention(c) (UInt32, AnyObject?) -> Bool
    private static let mediaRemoteSendCommand: MRMediaRemoteSendCommandFunc? = {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_LAZY),
              let sym = dlsym(handle, "MRMediaRemoteSendCommand") else {
            return nil
        }
        return unsafeBitCast(sym, to: MRMediaRemoteSendCommandFunc.self)
    }()

    private override init() {
        var initialState = SharedBatteryStore.shared.loadState()
        // Always keep Heart Rate Monitoring OFF by default on launch so it never runs 24/7
        initialState.heartRateMonitoringEnabled = false
        initialState.latestHeartRate = nil
        // Reset transient audio-ducking flag across launches
        initialState.isConversationDuckingActive = false
        if let enabled = UserDefaults.standard.object(forKey: "SequoiaPods.automaticConnection") as? Bool {
            initialState.automaticConnectionEnabled = enabled
        }
        self.state = initialState
        super.init()

        let keys = SharedBatteryStore.shared.loadMagicKeys()
        self.irkKey = keys.irk
        self.encKey = keys.encKey

        terminateObserverToken = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.advancedSessionActive {
                    // Close our L2CAP socket cleanly on quit without dropping active audio right before exit.
                    self.endAdvancedSession(reconnect: false, resetLink: false)
                }
                StereoHFPController.shared.shutdownForTermination()
                LowLatencyGameModeController.shared.shutdownForTermination()
                self.stopBluetoothdLogStream()
            }
        }

        accentObserverToken = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Force widget timelines to redraw with the new macOS Appearance Accent color.
                SharedBatteryStore.shared.saveState(self.state, reloadWidget: true)
            }
        }

        startMonitoring()
        SharedBatteryStore.shared.saveState(self.state, reloadWidget: true)
    }

    deinit {
        if let pipe = logStreamPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        if let proc = logStreamProcess, proc.isRunning {
            proc.terminate()
        }
    }

    private func stopBluetoothdLogStream() {
        logStreamPipe?.fileHandleForReading.readabilityHandler = nil
        logStreamPipe = nil
        if let proc = logStreamProcess, proc.isRunning {
            proc.terminate()
        }
        logStreamProcess = nil
    }

    // MARK: - Lifecycle & Fast Direct Connection (<1s)

    public func startMonitoring() {
        AirPodsHardwareSwitchController.shared.onPacketWritten = { [weak self] data in
            guard let self, self.settingChange?.didWrite(data) == true else { return }
            NSLog("SequoiaPods AACP: setting written, awaiting device report")
            self.settingStep?.cancel()
            self.settingStep = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard let self, self.settingChange?.beginReadback() == true else { return }
                let allowReclaim = !self.temporarySession
                let hardware = AirPodsHardwareSwitchController.shared
                guard hardware.refreshSettings(
                    keepHeartRateOff: !self.state.heartRateMonitoringEnabled,
                    allowReclaim: allowReclaim
                ) else {
                    self.finishSettingChange(confirmed: false)
                    return
                }
                // Happy path finishes in ~0.5-0.7s; allow room for one reclaim retry on persistent sessions.
                let wait: Duration = allowReclaim ? .seconds(6) : .seconds(3)
                do { try await Task.sleep(for: wait) } catch { return }
                self.finishSettingChange(confirmed: false)
            }
        }
        AirPodsHardwareSwitchController.shared.onAACPPacketReceived = { [weak self] frame in
            self?.handleIncomingL2CAPData(frame)
        }
        AirPodsHardwareSwitchController.shared.onPhaseChanged = { [weak self] phase in
            guard let self else { return }
            // The installer must never kill a process that owns the control channel.
            let owner = "SequoiaPods.AACPOwnerPID"
            if phase.isActive || phase.isInFlight || phase == .restoring {
                UserDefaults.standard.set(ProcessInfo.processInfo.processIdentifier, forKey: owner)
            } else {
                UserDefaults.standard.removeObject(forKey: owner)
            }
            if phase != self.aacpSessionPhase { self.resetEarPlayback() }
            self.aacpSessionPhase = phase
            self.advancedSessionActive = phase.isActive || (phase.isInFlight && phase != .restoring)
            if phase.isActive {
                if self.pendingConversationalAwareness != nil ||
                    self.pendingHeartRateMonitoring != nil || self.pendingCustomEQ != nil ||
                    self.pendingOptimizedChargeLimit != nil || self.pendingDEOCTempDisableUntil != nil {
                    self.settingChange?.temporary = false
                }
                if !self.temporarySession && self.state.oneBudANCEnabled && self.settingChange?.stage != .readingBack {
                    self.sendAACPFrame(AACPPacketBuilder.setOneBudANC(enabled: true), summary: "Sync One-Bud ANC (0x1B = 1)")
                }
                if let pendingCA = self.pendingConversationalAwareness {
                    self.pendingConversationalAwareness = nil
                    self.setConversationalAwareness(pendingCA)
                }
                if let pendingOCL = self.pendingOptimizedChargeLimit {
                    self.pendingOptimizedChargeLimit = nil
                    self.setOptimizedChargeLimit(pendingOCL)
                }
                if let pendingUntil = self.pendingDEOCTempDisableUntil {
                    self.pendingDEOCTempDisableUntil = nil
                    self.sendDEOCTempDisable(until: pendingUntil)
                }
                if let pendingEQ = self.pendingCustomEQ {
                    self.pendingCustomEQ = nil
                    self.setCustomEQ(pendingEQ, immediate: true)
                }
                if let pendingHRM = self.pendingHeartRateMonitoring {
                    self.pendingHeartRateMonitoring = nil
                    self.setHeartRateMonitoring(pendingHRM)
                }
                if self.settingChange?.stage == .opening {
                    // Let the initial settings burst finish before deciding whether to write.
                    self.settingStep = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                        self?.sendPendingSetting()
                    }
                }
            } else if !phase.isInFlight {
                self.pendingConversationalAwareness = nil
                self.pendingOptimizedChargeLimit = nil
                self.pendingDEOCTempDisableUntil = nil
                self.pendingCustomEQ = nil
                self.pendingHeartRateMonitoring = nil
                self.clearSettingChange(confirmed: false)
            }
            if !phase.isActive && !phase.isInFlight && self.state.heartRateMonitoringEnabled {
                self.hrGeneration += 1
                self.heartRateTimeoutWorkItem?.cancel()
                self.heartRateErrorStatus = "Disconnected"
                self.state.heartRateMonitoringEnabled = false
                self.state.latestHeartRate = nil
            }
            if !phase.isActive {
                self.hasReceivedLiveL2CAPBattery = false
            }
            if phase == .inactive || phase.isActive {
                SpatialAudioController.shared.refresh()
            }
            if phase == .inactive {
                self.pollLiveHardwareState()
            }
        }
        AirPodsHardwareSwitchController.shared.onTrafficUpdated = { [weak self] in
            self?.aacpTrafficSummary = AirPodsHardwareSwitchController.shared.trafficSummary
        }

        // 1. Register for Classic Bluetooth connections off the main thread so macOS Sequoia's
        // +[IOBluetoothCoreBluetoothCoordinator sharedInstance] semaphore wait cannot stall the UI.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let note = IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(self.handleBluetoothDeviceConnected(_:device:))
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.connectNotification == nil {
                    self.connectNotification = note
                } else {
                    note?.unregister()
                }
            }
        }

        // 2. Register for IOKit Power Source notifications (instant 1% battery & charging updates)
        registerPowerSourceNotifications()

        // 3. Direct fast lookup by cached MAC address once the run loop is active
        DispatchQueue.main.async { [weak self] in
            self?.pollLiveHardwareState()
        }

        // 4. Start 1.0s live hardware synchronization timer
        startLiveHardwarePollTimer()

        // 5. Subscribe to bluetoothd's iCloud-decrypted 0x2029 (Closed U2 Case) & 0x2027 BLE logs
        startBluetoothdMagicPairingLogStream()

        // 6. Observe Music & Spotify distributed playback-state notifications (zero entitlements/prompts)
        installMediaPlaybackStateObservers()
    }

    private func registerPowerSourceNotifications() {
        guard powerSourceRunLoopSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let mgr = Unmanaged<AirPodsPro3BluetoothManager>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in
                mgr.pollLiveHardwareState()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSourceRunLoopSource = source
        }
    }

    private var audioTarget: String?
    private var nextAudioRetry: TimeInterval = 0
    private let hardwareProbe = HardwareProbe("classic")
    private let playbackProbe = HardwareProbe("playback")
    private let connectionProbe = HardwareProbe("connection")
    private var linkRevision = 0 { didSet { resetEarPlayback() } }
    private var routeWindow = RouteWindow()
    private var radioUnavailable = false
    private func radioChanged(_ radio: CBManagerState) {
        finishStartupPermissionsIfReady()
        switch radio {
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            radioUnavailable = true
            linkRevision += 1
            routeWindow.clear()
            lastDevice = nil
            disconnectNotification?.unregister()
            disconnectNotification = nil
            disconnectNotifiedAddress = ""
            if advancedSessionActive { endAdvancedSession(reconnect: false, resetLink: false) }
            state.isConnected = false
            persistAndReloadWidgets()
        case .poweredOn:
            radioUnavailable = false
            pollLiveHardwareState()
        default: break
        }
    }

    @Published public private(set) var routedElsewhere = false
    private var needsRoute: Bool {
        !state.isConnected || routedElsewhere || routeWindow.active(at: ProcessInfo.processInfo.systemUptime)
    }
    private var lastDevice: IOBluetoothDevice?
    private var reconnectGate = PlaybackReconnectGate()
    private var playbackBeforeDisconnect: Bool {
        knownPlayerIsPlaying.values.contains(true) || StereoHFPController.shared.headset?.isOutputRunning == true
    }
    private var playbackCooldown = CallCooldown()
    @Published public private(set) var connecting = false
    @Published public private(set) var connectionFailure = false

    public func connectCachedDeviceDirectly() {
        connect(automatic: false)
    }

    private func connect(automatic: Bool) {
        guard !radioUnavailable, !connecting, !advancedSessionActive, aacpSessionPhase != .restoring, needsRoute else { return }
        guard let device = lastDevice else {
            connectionFailure = true
            pollLiveHardwareState()
            return
        }
        let address = state.macAddress
        connecting = true
        connectionFailure = false
        let routeOnly = state.isConnected
        connectionProbe.read({ PlaybackRoute.connect(device, address: address, automatic: automatic, routeOnly: routeOnly) }) { [weak self] ok in
            guard let self else { return }
            self.connecting = false
            if ok { self.routeWindow.clear() }
            self.connectionFailure = !ok && self.needsRoute
            self.pollLiveHardwareState()
        }
    }

    private func checkPlayback() {
        guard needsRoute, !radioUnavailable, state.automaticConnectionEnabled, lastDevice != nil,
              !advancedSessionActive, aacpSessionPhase != .restoring else { return }
        let revision = linkRevision
        let windowOnly = state.isConnected && !routedElsewhere
        let output = StereoHFPController.shared.headset?.outputDeviceID
        playbackProbe.read({
            if windowOnly, let output, StereoHFPHardware.getUInt32(AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice) == output { return nil as (Bool, Bool)? }
            guard PlaybackRoute.builtInPlayback() else { return (false, false) }
            let mic = StereoHFPHardware.isExternalMicActive(excludingPID: getpid())
            return (mic, !mic)
        }) { [weak self] result in
            guard let self, revision == self.linkRevision else { return }
            guard let (mic, playing) = result else { self.routeWindow.clear(); return }
            let now = ProcessInfo.processInfo.systemUptime
            if mic { self.playbackCooldown.recordActivity(at: now) }
            guard self.needsRoute else { return }
            let eligible = self.state.automaticConnectionEnabled && !self.connecting && !self.playbackCooldown.busy(at: now) &&
                Date().timeIntervalSince(self.lastBLELidClosedTime) > 5
            if self.reconnectGate.observe(playing: playing, eligible: eligible, now: ProcessInfo.processInfo.systemUptime) {
                self.connect(automatic: true)
            }
        }
    }

    /// Invoked by IOBluetooth on `com.apple.bluetooth.iobluetooth.coordinatorQueue`.
    /// MUST be `nonisolated` and hop to `@MainActor` to prevent background-thread SwiftUI/ImageRenderer crashes!
    @objc nonisolated private func handleBluetoothDeviceConnected(
        _ notification: IOBluetoothUserNotification?,
        device: IOBluetoothDevice?
    ) {
        guard let device else { return }
        let addr = device.addressString ?? ""
        let name = device.name ?? ""

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Strictly ignore non-AirPods Pro 3 devices (mice, keyboards, AirPods 1/2/3/4, Pro 1/2, Max, etc.)
            guard AirPodsHardwareSwitchController.isAirPodsPro3Device(device) else { return }

            AirPodsHardwareSwitchController.shared.bindDevice(device)
            self.registerDisconnectNotification(for: device)
            if !addr.isEmpty { self.state.macAddress = addr }
            if !name.isEmpty { self.state.deviceName = name }
            if self.state.areBothBudsInCase && Date().timeIntervalSince(self.lastBLELidClosedTime) > 3.0 {
                // Connecting over Classic Bluetooth with both buds docked means the case lid was just opened.
                self.state.isCaseLidOpen = true
            }
            self.didRefreshHardwareMetadata = false
            self.refreshHardwareMetadataIfNeeded()
            let resolvedAddr = addr.isEmpty ? self.state.macAddress : addr
            SpatialAudioController.shared.configure(macAddress: resolvedAddr)
            StereoHFPController.shared.configure(macAddress: resolvedAddr)
            self.linkRevision += 1
            self.lastDevice = device
            if !self.connecting && !self.advancedSessionActive && self.aacpSessionPhase != .restoring {
                self.routeWindow.opened(at: ProcessInfo.processInfo.systemUptime)
                self.reconnectGate = PlaybackReconnectGate()
            }
            self.connectionFailure = false
            self.pollLiveHardwareState()
        }
    }

    private func registerDisconnectNotification(for device: IOBluetoothDevice) {
        let normalized = (device.addressString ?? "")
            .replacingOccurrences(of: "-", with: ":")
            .lowercased()
        guard !normalized.isEmpty else { return }
        if disconnectNotification != nil && disconnectNotifiedAddress == normalized {
            return
        }
        disconnectNotification?.unregister()
        disconnectNotification = device.register(
            forDisconnectNotification: self,
            selector: #selector(handleBluetoothDeviceDisconnected(_:device:))
        )
        disconnectNotifiedAddress = normalized
    }

    @objc nonisolated private func handleBluetoothDeviceDisconnected(
        _ notification: IOBluetoothUserNotification?,
        device: IOBluetoothDevice?
    ) {
        // Immediately wake any full-ACL-release wait in AirPodsHardwareSwitchController (0ms latency).
        AirPodsHardwareSwitchController.notifyClassicDeviceDisconnected()
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Do not flicker UI or cancel an intentional disconnect while restoring bluetoothd.
            if AirPodsHardwareSwitchController.shared.isExpectingTakeoverDisconnect {
                return
            }
            if self.advancedSessionActive {
                self.endAdvancedSession(reconnect: false, resetLink: false)
            }
            self.linkRevision += 1
            self.routeWindow.clear()
            self.reconnectGate.disconnected(duringPlayback: self.playbackBeforeDisconnect)
            self.hasReceivedLiveL2CAPBattery = false
            self.preDuckVolume = nil
            self.state.isConnected = false
            self.state.isCaseLidOpen = false
            self.state.isLeftInEar = false
            self.state.isRightInEar = false
            self.state.isConversationDuckingActive = false
            self.state.latestHeartRate = nil
            self.audioTarget = nil
            SpatialAudioController.shared.refresh()
            self.connectionStatusDescription = self.state.placementSummary
            self.persistAndReloadWidgets()
        }
    }

    public enum EarRemovalPlaybackAction: Equatable, Sendable {
        case none, pause, resume
    }

    public nonisolated static func earRemovalPlaybackAction(
        enabled: Bool,
        prevInEarCount: Int,
        nowInEarCount: Int,
        nowInCaseCount: Int,
        didAutoPause: Bool
    ) -> EarRemovalPlaybackAction {
        guard enabled else { return .none }
        // Pause whenever a bud leaves your ear (2→1, 2→0, or 1→0).
        // Taking the second bud out of the case while wearing one (1→1) never pauses.
        if nowInEarCount < prevInEarCount { return .pause }
        // Resume only if SequoiaPods performed the pause AND either both buds are back in ear
        // or one bud is in ear while the other is docked in the case (1:1 non-AACP behavior).
        if didAutoPause && (nowInEarCount == 2 || (nowInEarCount == 1 && nowInCaseCount == 1)) {
            return .resume
        }
        return .none
    }

    public nonisolated static func shouldAutoPause(
        activeBundleIDs: Set<String>,
        knownPlayerIsPlaying: [String: Bool],
        ignoredHelperBundleIDs: Set<String> = ["com.t3tools.t3code.helper"]
    ) -> Bool {
        let candidates = activeBundleIDs.subtracting(ignoredHelperBundleIDs).filter {
            PlaybackReconnectGate.isMedia($0) && !$0.lowercased().contains("streamkeeper") && $0 != "iordv.Droppy"
        }
        guard !candidates.isEmpty else { return false }
        // If any candidate is explicitly known to be playing, pause immediately.
        for bid in candidates where knownPlayerIsPlaying[bid] == true {
            return true
        }
        // Otherwise, pause if there is any candidate whose player state isn't known to be paused
        // (covers browsers, VLC, Podcasts, etc.).
        return candidates.contains { knownPlayerIsPlaying[$0] != false }
    }

    private func installMediaPlaybackStateObservers() {
        guard mediaStateObservers.isEmpty else { return }
        let dnc = DistributedNotificationCenter.default()
        let mappings: [(NSNotification.Name, String)] = [
            (NSNotification.Name("com.apple.Music.playerInfo"), "com.apple.Music"),
            (NSNotification.Name("com.spotify.client.PlaybackStateChanged"), "com.spotify.client")
        ]
        for (name, bundleID) in mappings {
            let obs = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let rawState = (note.userInfo?["Player State"] as? String)?.lowercased()
                guard let rawState else { return }
                let isPlaying = (rawState == "playing")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.knownPlayerIsPlaying[bundleID] = isPlaying
                    // If the user manually resumed while we thought we were auto-paused, clear the flag.
                    if isPlaying && self.didAutoPauseForEarRemoval {
                        self.didAutoPauseForEarRemoval = false
                    }
                }
            }
            mediaStateObservers.append(obs)
        }
    }

    struct EarPlacement: Equatable {
        let worn: Int
        let docked: Int

        init(worn: Int, docked: Int) {
            self.worn = worn
            self.docked = docked
        }

        init?(primary: UInt8, secondary: UInt8) {
            // CBClassicPeer uses 0 for worn. Unknown samples and primary swaps are not removals.
            guard primary <= 2, secondary <= 2 else { return nil }
            self.init(worn: (primary == 0 ? 1 : 0) + (secondary == 0 ? 1 : 0),
                      docked: (primary == 2 ? 1 : 0) + (secondary == 2 ? 1 : 0))
        }
    }

    private func resetEarPlayback() {
        earRevision += 1
        earPlacement = nil
        didAutoPauseForEarRemoval = false
    }

    private func observeEarPlacement(_ placement: EarPlacement) {
        guard state.isConnected, autoPauseOnEarRemoval, state.inEarDetectionEnabled, !temporarySession else {
            if earPlacement != nil { resetEarPlayback() }
            return
        }
        guard placement != earPlacement else { return }
        let previous = earPlacement
        earPlacement = placement
        guard let previous else { return }
        // A case-only change must not cancel a pending pause.
        if placement.worn != previous.worn { earRevision += 1 }
        let action = Self.earRemovalPlaybackAction(
            enabled: true, prevInEarCount: previous.worn, nowInEarCount: placement.worn,
            nowInCaseCount: placement.docked, didAutoPause: didAutoPauseForEarRemoval
        )
        guard action != .none, !(action == .pause && didAutoPauseForEarRemoval) else { return }
        let revision = earRevision
        let address = state.macAddress
        let aacp = aacpSessionPhase.isActive
        // Give native ear detection first chance. Only issue explicit pause/play, never a toggle.
        DispatchQueue.main.asyncAfter(deadline: .now() + (aacp ? 0 : 0.25)) { [weak self] in
            guard let self, revision == self.earRevision else { return }
            self.earProbe.read({ () -> Set<String>? in
                guard let output = StereoHFPHardware.getUInt32(AudioObjectID(kAudioObjectSystemObject),
                                                              selector: kAudioHardwarePropertyDefaultOutputDevice),
                      SystemVolumeObserver.matchesOutput(
                        uid: StereoHFPHardware.getCFString(output, selector: kAudioDevicePropertyDeviceUID),
                        address: address),
                      StereoHFPHardware.externalMicClient(excludingPID: getpid(),
                                                          ignoringBundleIDs: ["iordv.Droppy"]) == nil else { return nil }
                return MediaRemotePlaybackRecovery.activeOutputBundleIDs()
            }) { [weak self] active in
                guard let self, revision == self.earRevision, self.state.macAddress == address,
                      self.state.isConnected, self.state.inEarDetectionEnabled, self.autoPauseOnEarRemoval,
                      !self.temporarySession, self.aacpSessionPhase.isActive == aacp else { return }
                let shouldResume = self.didAutoPauseForEarRemoval
                if action == .resume { self.didAutoPauseForEarRemoval = false }
                guard let active else { return }
                let playing = Self.shouldAutoPause(activeBundleIDs: active, knownPlayerIsPlaying: self.knownPlayerIsPlaying)
                if action == .pause && playing {
                    self.didAutoPauseForEarRemoval = MediaRemotePlaybackRecovery.sendPause()
                    NSLog("SequoiaPods EarPause: pause=%d aacp=%d", self.didAutoPauseForEarRemoval ? 1 : 0, aacp ? 1 : 0)
                } else if action == .resume && shouldResume && !playing && self.earPlacement == placement {
                    NSLog("SequoiaPods EarPause: resume=%d", MediaRemotePlaybackRecovery.sendPlay() ? 1 : 0)
                }
            }
        }
    }

    // MARK: - Live `CBClassicPeer` & `IOPowerSources` Synchronization

    public func pollLiveHardwareState() {
        guard !radioUnavailable else { return }
        // Avoid flickering to Disconnected during the intentional 1.5s reconnect of an AACP takeover.
        if AirPodsHardwareSwitchController.shared.isExpectingTakeoverDisconnect {
            return
        }
        let base = state
        let revision = linkRevision
        let cached = lastDevice
        let includeAccessories = !(AirPodsHardwareSwitchController.shared.hasActiveAACPSocket && hasReceivedLiveL2CAPBattery)
        hardwareProbe.read({
            var power = base
            let iokit = SharedBatteryStore.applyLiveIOKitPowerSources(to: &power, includeAccessories: includeAccessories)
            let address = PlaybackRoute.normalize(power.macAddress)
            let device: IOBluetoothDevice?
            if let cached, PlaybackRoute.normalize(cached.addressString ?? "") == address {
                device = cached
            } else {
                let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [])
                    .filter(AirPodsHardwareSwitchController.isAirPodsPro3Device)
                device = paired.first { PlaybackRoute.normalize($0.addressString ?? "") == address }
                    ?? paired.first { $0.isConnected() } ?? (address.isEmpty ? paired.first : nil)
            }
            let connected = device?.isConnected() ?? false
            if let device, let addr = device.addressString {
                power.macAddress = addr
                if let name = device.name { power.deviceName = name }
            }
            var fields: [String: Any] = [:]
            if connected, let device, device.responds(to: NSSelectorFromString("classicPeer")),
               let peer = device.value(forKey: "classicPeer") as? NSObject {
                for key in ["name", "productID", "serialNumber", "batteryPercentLeft", "batteryPercentRight",
                            "batteryPercentCase", "listeningMode", "listeningModeConfigs", "oneBudANCMode",
                            "inEarDetectionEnabled", "micMode", "smartRoutingEnabled", "primaryInEarStatus",
                            "secondaryInEarStatus"] where peer.responds(to: NSSelectorFromString(key)) {
                    fields[key] = peer.value(forKey: key)
                }
            }
            return (power, iokit, device, connected, fields)
        }) { [weak self] result in
            guard let self, self.linkRevision == revision, !AirPodsHardwareSwitchController.shared.isExpectingTakeoverDisconnect else { return }
            let (power, iokit, device, connected, fields) = result
            self.applyPoll(base: base, power: power, iokitConnected: iokit, boundDevice: device, classicConnected: connected, fields: fields)
        }
    }

    private func applyPoll(base: AirPodsPro3State, power: AirPodsPro3State, iokitConnected: Bool,
                           boundDevice: IOBluetoothDevice?, classicConnected: Bool, fields: [String: Any]) {
        let before = state
        let wasConnected = state.isConnected
        let wasBothInCase = state.areBothBudsInCase
        let hasAACP = AirPodsHardwareSwitchController.shared.hasActiveAACPSocket
        // Never replace a setting, BLE event or telemetry frame received during a slow probe.
        if state == base && !(hasAACP && hasReceivedLiveL2CAPBattery) {
            if power != state { state = power }
        } else {
            if state.macBattery != power.macBattery { state.macBattery = power.macBattery }
            if state.isMacCharging != power.isMacCharging { state.isMacCharging = power.isMacCharging }
            if state.isMacOnACPower != power.isMacOnACPower { state.isMacOnACPower = power.isMacOnACPower }
            if state.isMacPausedAt80 != power.isMacPausedAt80 { state.isMacPausedAt80 = power.isMacPausedAt80 }
        }
        if let boundDevice, boundDevice !== lastDevice {
            lastDevice = boundDevice
            AirPodsHardwareSwitchController.shared.bindDevice(boundDevice)
            registerDisconnectNotification(for: boundDevice)
            refreshHardwareMetadataIfNeeded()
        }
        if hasAACP {
            state.isConnected = true
        } else if boundDevice != nil {
            // Trust the live Classic Bluetooth link state over IOKit's cached Accessory Source
            // (powerd keeps stale accessory entries for 10-30s after the case is closed).
            if classicConnected {
                state.isConnected = true
            } else {
                hasReceivedLiveL2CAPBattery = false
                state.isConnected = false
                state.isLeftInEar = false
                state.isRightInEar = false
                state.isConversationDuckingActive = false
                state.latestHeartRate = nil
            }
        } else if iokitConnected {
            state.isConnected = true
        } else {
            hasReceivedLiveL2CAPBattery = false
            state.isConnected = false
            state.isLeftInEar = false
            state.isRightInEar = false
            state.isConversationDuckingActive = false
            state.latestHeartRate = nil
        }

        if state.isConnected {
            if !routedElsewhere { connectionFailure = false }
            syncFromClassicPeer(fields)
            // The battery poll runs every second. CoreAudio has its own listeners.
            // Retry a missing endpoint slowly in case HAL published it late.
            let now = ProcessInfo.processInfo.systemUptime
            if !wasConnected || audioTarget != state.macAddress ||
                (now >= nextAudioRetry && StereoHFPController.shared.headset == nil) {
                audioTarget = state.macAddress
                nextAudioRetry = now + 15
                SpatialAudioController.shared.configure(macAddress: state.macAddress)
                StereoHFPController.shared.configure(macAddress: state.macAddress)
            }
            // If Classic Bluetooth just connected with both buds in case, or both buds were just placed
            // into the case while connected, the lid is open unless BLE just reported LidClosed.
            if Date().timeIntervalSince(lastBLELidClosedTime) > 3.0
                && ((!wasConnected && state.areBothBudsInCase) || (!wasBothInCase && state.areBothBudsInCase)) {
                state.isCaseLidOpen = true
            }
        } else {
            if wasConnected {
                resetEarPlayback()
                reconnectGate.disconnected(duringPlayback: playbackBeforeDisconnect)
            }
            state.isCaseLidOpen = false
            if wasConnected || audioTarget != nil {
                audioTarget = nil
                SpatialAudioController.shared.refresh()
            }
            triggerOneShotBLECasePeekIfNeeded()
        }
        let headset = StereoHFPController.shared.headset
        let away = state.isConnected && headset?.isRoutedElsewhere == true &&
            !state.macAddress.isEmpty && PlaybackRoute.normalize(headset?.outputUID ?? "").contains(PlaybackRoute.normalize(state.macAddress))
        if away != routedElsewhere {
            routedElsewhere = away
            if away { reconnectGate.disconnected(duringPlayback: false) }
        }
        checkPlayback()
        connectionStatusDescription = state.placementSummary

        if state != before {
            persistAndReloadWidgets()
        }
    }

    private func syncFromClassicPeer(_ peer: [String: Any]) {
        if let name = peer["name"] as? String, !name.isEmpty {
            state.deviceName = name
        }
        if let pid = peer["productID"] as? UInt16, AirPodsPro3Hardware.isAirPodsPro3(productID: pid) {
            state.productID = pid
        }
        if let serial = peer["serialNumber"] as? String, !serial.isEmpty {
            state.serialNumber = serial
        }

        // Only fall back to CBClassicPeer battery when no reading is available at all yet
        // (`0` on CBClassicPeer means unavailable). CBClassicPeer can retain stale cached
        // percentages (e.g. 79/78) for hours when AACP disconnects; never overwrite live BLE
        // or persisted readings with it.
        if !hasReceivedLiveL2CAPBattery && !AirPodsHardwareSwitchController.shared.hasActiveAACPSocket {
            if state.leftBattery < 0, let left = peer["batteryPercentLeft"] as? Int, (1...100).contains(left) {
                state.leftBattery = left
            }
            if state.rightBattery < 0, let right = peer["batteryPercentRight"] as? Int, (1...100).contains(right) {
                state.rightBattery = right
            }
            if let caseBatt = peer["batteryPercentCase"] as? Int, (1...100).contains(caseBatt) {
                state.caseBattery = caseBatt
                state.isCaseBeaconActive = true
                SharedBatteryStore.shared.saveLastCaseBattery(caseBatt)
            }
        }
        triggerOneShotBLECasePeekIfNeeded()

        if !AirPodsHardwareSwitchController.shared.hasActiveAACPSocket && Date().timeIntervalSince(lastUserModeChangeTime) >= 1.5 {
            if let rawMode = peer["listeningMode"] as? UInt8,
               let mode = ListeningMode(rawValue: rawMode) {
                state.listeningMode = mode
            }
        }

        // Listening Mode Configs Mask (stem Press-and-Hold cycle)
        if Date().timeIntervalSince(lastUserCycleMaskChangeTime) >= 1.5,
           let mask = peer["listeningModeConfigs"] as? UInt32, mask > 0 {
            state.listeningModeConfigsMask = mask & 0x0F
        }

        // One-Bud ANC Mode (1 = Enabled, 2 = Disabled)
        if let oneBud = peer["oneBudANCMode"] as? UInt8, oneBud > 0 {
            state.oneBudANCEnabled = (oneBud == 1)
        }

        // Automatic Ear Detection
        if let inEarDet = peer["inEarDetectionEnabled"] as? Bool {
            state.inEarDetectionEnabled = inEarDet
        } else if let inEarDetInt = peer["inEarDetectionEnabled"] as? Int {
            state.inEarDetectionEnabled = (inEarDetInt != 0)
        }

        // Microphone Mode (0 = Automatic, 1 = Always Left, 2 = Always Right)
        if let rawMic = peer["micMode"] as? UInt8,
           let mic = MicrophoneMode(rawValue: rawMic) {
            state.microphoneMode = mic
        }

        // Smart Routing / Automatic Connection
        if UserDefaults.standard.object(forKey: "SequoiaPods.automaticConnection") == nil,
           let smartRouting = peer["smartRoutingEnabled"] as? UInt8, smartRouting > 0 {
            state.automaticConnectionEnabled = (smartRouting == 1)
        }

        // In-Ear / In-Case Placement from primaryInEarStatus & secondaryInEarStatus
        // 0 = inEar, 1 = outOfEar, 2 = inCase, 3 = notDetected / unknown
        if let pStatus = peer["primaryInEarStatus"] as? UInt8,
           let sStatus = peer["secondaryInEarStatus"] as? UInt8,
           (pStatus <= 2 || sStatus <= 2) {
            if !advancedSessionActive, aacpSessionPhase != .restoring,
               let placement = EarPlacement(primary: pStatus, secondary: sStatus) {
                observeEarPlacement(placement)
            }
            if pStatus == 0 && sStatus == 0 {
                // Both buds in ears
                state.isLeftInEar = true
                state.isRightInEar = true
                state.isLeftInCase = false
                state.isRightInCase = false
                state.isLeftPausedAt80 = false
                state.isRightPausedAt80 = false
            } else if pStatus == 2 && sStatus == 2 {
                // Both buds in case (lid open or closing)
                state.isLeftInEar = false
                state.isRightInEar = false
                state.isLeftInCase = true
                state.isRightInCase = true
            } else if pStatus != 0 && sStatus != 0 {
                // Neither bud in ear (at least one out-of-ear or in-case)
                state.isLeftInEar = false
                state.isRightInEar = false
                if pStatus == 1 && sStatus == 1 {
                    state.isLeftInCase = false
                    state.isRightInCase = false
                } else if pStatus == 2 || sStatus == 2 {
                    // One bud in case and one out-of-ear (or disconnected): preserve whichever side is known in-case
                    if !state.isLeftInCase && !state.isRightInCase {
                        state.isLeftInCase = state.isLeftCharging || state.isLeftPausedAt80
                        state.isRightInCase = state.isRightCharging || state.isRightPausedAt80
                    }
                }
            } else {
                // Exactly ONE bud is in ear (`pStatus == 0` XOR `sStatus == 0`) — allow Noise Control immediately!
                let otherIsInCase = (pStatus == 2 || sStatus == 2)
                if state.isRightCharging || state.isRightPausedAt80 || (state.isRightInCase && !state.isLeftInCase) {
                    state.isLeftInEar = true
                    state.isLeftInCase = false
                    state.isLeftPausedAt80 = false
                    state.isRightInEar = false
                    state.isRightInCase = otherIsInCase || state.isRightCharging || state.isRightPausedAt80
                } else if state.isLeftCharging || state.isLeftPausedAt80 || (state.isLeftInCase && !state.isRightInCase) {
                    state.isRightInEar = true
                    state.isRightInCase = false
                    state.isRightPausedAt80 = false
                    state.isLeftInEar = false
                    state.isLeftInCase = otherIsInCase || state.isLeftCharging || state.isLeftPausedAt80
                } else {
                    // Side disambiguation not yet received from BLE/IOKit (e.g. both were 100% in case and one was just put in ear).
                    // Mark one bud in ear right away so Noise Control unlocks immediately when one AirPod is worn with the case open.
                    state.isLeftInEar = true
                    state.isLeftInCase = false
                    state.isLeftPausedAt80 = false
                    state.isRightInEar = false
                    state.isRightInCase = otherIsInCase
                }
            }
        }
    }

    /// Reads real firmware version, case firmware version, and serial numbers for the paired AirPods Pro 3
    /// from macOS's Bluetooth device cache asynchronously so About never shows stale hardcoded versions.
    private func refreshHardwareMetadataIfNeeded() {
        guard !didRefreshHardwareMetadata else { return }
        didRefreshHardwareMetadata = true
        let targetAddr = state.macAddress.replacingOccurrences(of: "-", with: ":").lowercased()

        Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            proc.arguments = ["SPBluetoothDataType", "-json"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = root["SPBluetoothDataType"] as? [[String: Any]],
                  let bt = entries.first else {
                return
            }

            let connected = (bt["device_connected"] as? [[String: Any]]) ?? []
            let notConnected = (bt["device_not_connected"] as? [[String: Any]]) ?? []
            let allDevices = connected + notConnected

            var matchedInfo: [String: Any]?
            for entry in allDevices {
                for (_, rawVal) in entry {
                    guard let info = rawVal as? [String: Any],
                          let pidStr = info["device_productID"] as? String,
                          let pidVal = UInt16(pidStr.replacingOccurrences(of: "0x", with: ""), radix: 16),
                          AirPodsPro3Hardware.isAirPodsPro3(productID: pidVal) else {
                        continue
                    }
                    let addr = (info["device_address"] as? String ?? "")
                        .replacingOccurrences(of: "-", with: ":")
                        .lowercased()
                    if !targetAddr.isEmpty && addr == targetAddr {
                        matchedInfo = info
                        break
                    }
                    if matchedInfo == nil {
                        matchedInfo = info
                    }
                }
                if matchedInfo != nil && !targetAddr.isEmpty {
                    let addr = (matchedInfo?["device_address"] as? String ?? "")
                        .replacingOccurrences(of: "-", with: ":")
                        .lowercased()
                    if addr == targetAddr { break }
                }
            }

            guard let info = matchedInfo else { return }
            let fw = info["device_firmwareVersion"] as? String
            let caseFW = info["device_caseVersion"] as? String
            let serial = info["device_serialNumber"] as? String
            let leftSerial = info["device_serialNumberLeft"] as? String
            let rightSerial = info["device_serialNumberRight"] as? String

            await MainActor.run {
                let mgr = AirPodsPro3BluetoothManager.shared
                let before = mgr.state
                if let fw, !fw.isEmpty { mgr.state.firmwareVersion = fw }
                if let caseFW, !caseFW.isEmpty { mgr.state.caseFirmwareVersion = caseFW }
                if let serial, !serial.isEmpty { mgr.state.serialNumber = serial }
                if let leftSerial, !leftSerial.isEmpty { mgr.state.leftSerialNumber = leftSerial }
                if let rightSerial, !rightSerial.isEmpty { mgr.state.rightSerialNumber = rightSerial }
                if mgr.state != before {
                    mgr.persistAndReloadWidgets()
                }
            }
        }
    }

    // MARK: - Isolated Hardware Controls (Delegated to AirPodsHardwareSwitchController)

    public func setListeningMode(_ mode: ListeningMode) {
        guard state.canControlListeningMode else { return }
        lastUserModeChangeTime = Date()
        let onlyOneBudInEar = (state.isLeftInEar != state.isRightInEar) || (state.isLeftCharging != state.isRightCharging)

        state.listeningMode = mode
        AirPodsHardwareSwitchController.shared.setHardwareListeningMode(
            mode,
            macAddress: state.macAddress,
            onlyOneBudInEar: onlyOneBudInEar,
            oneBudANCEnabled: &state.oneBudANCEnabled,
            allowOffListeningMode: state.allowOffListeningMode
        )
        recordPacket(
            .tx,
            summary: "Set Listening Mode → \(mode.title)",
            data: AACPPacketBuilder.setListeningMode(mode)
        )
        connectionStatusDescription = state.placementSummary
        persistAndReloadWidgets()
    }

    public func setOneBudANC(_ enabled: Bool) {
        state.oneBudANCEnabled = enabled
        AirPodsHardwareSwitchController.shared.invokeUInt8Setter(
            "setOneBudANCMode:",
            value: enabled ? 1 : 2,
            macAddress: state.macAddress
        )
        sendAACPFrame(
            AACPPacketBuilder.setOneBudANC(enabled: enabled),
            summary: "One-Bud ANC → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setInEarDetection(_ enabled: Bool) {
        state.inEarDetectionEnabled = enabled
        AirPodsHardwareSwitchController.shared.invokeUInt8Setter(
            "setInEarDetectionEnabled:",
            value: enabled ? 1 : 0,
            macAddress: state.macAddress
        )
        AirPodsHardwareSwitchController.shared.invokeUInt8Setter(
            "setInEarDetect:",
            value: enabled ? 1 : 0,
            macAddress: state.macAddress
        )
        persistAndReloadWidgets()
    }

    public func setMicrophoneMode(_ mode: MicrophoneMode) {
        state.microphoneMode = mode
        AirPodsHardwareSwitchController.shared.invokeUInt8Setter(
            "setMicMode:",
            value: mode.rawValue,
            macAddress: state.macAddress
        )
        persistAndReloadWidgets()
    }

    public func setAutomaticConnection(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "SequoiaPods.automaticConnection")
        state.automaticConnectionEnabled = enabled
        AirPodsHardwareSwitchController.shared.invokeUInt8Setter(
            "setSmartRoutingEnabled:",
            value: enabled ? 1 : 2,
            macAddress: state.macAddress
        )
        persistAndReloadWidgets()
    }

    public func setAllowOffListeningMode(_ enabled: Bool) {
        state.allowOffListeningMode = enabled
        sendAACPFrame(
            AACPPacketBuilder.setAllowOffListeningMode(enabled: enabled),
            summary: "Allow 'Off' Listening Mode → \(enabled ? "ON" : "OFF")"
        )
        // Preserve the user's stem Press-and-Hold cycle! Only strip the `Off` bit (`0x01`)
        // when disabling Off mode; never turn on ANC/Transparency/Adaptive bits they didn't choose.
        if !enabled && (state.listeningModeConfigsMask & ListeningMode.off.cycleMaskBit) != 0 {
            let updatedMask = ListeningMode.cycleMaskClearingOff(state.listeningModeConfigsMask)
            setListeningModeCycleMask(updatedMask)
        }
        if !enabled && state.listeningMode == .off {
            setListeningMode(.adaptive)
        }
        persistAndReloadWidgets()
    }

    public func setListeningModeCycleMask(_ mask: UInt32) {
        let clamped = mask & 0x0F
        guard clamped.nonzeroBitCount >= 2 else { return }
        lastUserCycleMaskChangeTime = Date()
        state.listeningModeConfigsMask = clamped
        AirPodsHardwareSwitchController.shared.invokeUInt32Setter(
            "setListeningModeConfigs:",
            value: clamped,
            macAddress: state.macAddress
        )
        sendAACPFrame(
            AACPPacketBuilder.controlCommand(.listeningModeCycleMask, d0: UInt8(clamped)),
            summary: "Stem Cycle Mask → \(String(format: "0x%02X", clamped))"
        )
        persistAndReloadWidgets()
    }

    public func setAdaptiveNoiseStrength(_ strength: Int, immediate: Bool = false) {
        guard aacpSessionPhase.isActive else { return }
        let clamped = max(0, min(100, strength))
        if state.listeningMode != .adaptive && state.canControlListeningMode {
            setListeningMode(.adaptive)
        }
        if clamped == state.adaptiveNoiseStrength && !immediate { return }
        lastUserModeChangeTime = Date()
        state.adaptiveNoiseStrength = clamped

        pendingAdaptiveSendWorkItem?.cancel()
        let sendNow: () -> Void = { [weak self] in
            guard let self, self.aacpSessionPhase.isActive else { return }
            self.sendAACPFrame(
                AACPPacketBuilder.setAdaptiveANCStrength(clamped),
                summary: "Adaptive ANC Strength → \(clamped) (\(clamped >= 98 ? "Less Noise" : clamped <= 2 ? "More Noise" : clamped == 50 ? "Default" : "\(clamped)%"))"
            )
        }

        if immediate {
            sendNow()
        } else {
            let work = DispatchWorkItem(block: sendNow)
            pendingAdaptiveSendWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
        }

        // Debounce disk persistence while dragging the slider so 0x2E stays fluid at 60fps.
        pendingAdaptivePersistWorkItem?.cancel()
        let persistWork = DispatchWorkItem { [weak self] in
            self?.persistAndReloadWidgets()
        }
        pendingAdaptivePersistWorkItem = persistWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: persistWork)
    }

    public func setConversationalAwareness(_ enabled: Bool) {
        lastUserConversationalChangeTime = Date()
        state.conversationalAwarenessEnabled = enabled
        if !enabled {
            state.isConversationDuckingActive = false
            if let restore = preDuckVolume {
                Self.setSystemOutputVolume(restore)
                preDuckVolume = nil
            }
        }
        if aacpSessionPhase.isActive {
            sendAACPFrame(
                AACPPacketBuilder.setConversationalAwareness(enabled: enabled),
                summary: "Conversational Awareness → \(enabled ? "ON" : "OFF")"
            )
        } else if state.isConnected {
            pendingConversationalAwareness = enabled
            if !aacpSessionPhase.isInFlight {
                startAdvancedSession()
            }
        }
        persistAndReloadWidgets()
    }

    public func setPersonalizedVolume(_ enabled: Bool) {
        changeSetting(.adaptiveVolumeConfig, enabled: enabled)
    }

    public func setOptimizedChargeLimit(_ enabled: Bool) {
        lastUserOptimizedChargeLimitChangeTime = Date()
        state.optimizedChargeLimitEnabled = enabled
        state.optimizedChargeLimitTempDisabledUntil = nil
        pendingDEOCTempDisableUntil = nil
        if aacpSessionPhase.isActive {
            sendAACPFrame(
                AACPPacketBuilder.setOptimizedChargeLimit(enabled: enabled),
                summary: "Optimized Charge Limit (80%) → \(enabled ? "ON" : "OFF")"
            )
        } else if state.isConnected {
            pendingOptimizedChargeLimit = enabled
            if !aacpSessionPhase.isInFlight {
                startAdvancedSession()
            }
        }
        persistAndReloadWidgets()
    }

    /// Sends Apple's AACP `0x0059` temporary-disable interval (`now` → tomorrow 6:00 AM) so
    /// AirPods charge past the 80% Optimized Charge Limit to 100% until tomorrow morning.
    public func chargeToFullUntilTomorrow() {
        let now = Date()
        let until = AACPPacketBuilder.tomorrowAt6AM(from: now)
        state.optimizedChargeLimitTempDisabledUntil = until
        if aacpSessionPhase.isActive {
            sendDEOCTempDisable(from: now, until: until)
        } else if state.isConnected {
            pendingDEOCTempDisableUntil = until
            if !aacpSessionPhase.isInFlight {
                startAdvancedSession()
            }
        }
        persistAndReloadWidgets()
    }

    private func sendDEOCTempDisable(from startDate: Date = Date(), until endDate: Date) {
        sendAACPFrame(
            AACPPacketBuilder.setOptimizedChargeLimitTempDisable(from: startDate, until: endDate),
            summary: "Charge to Full Until Tomorrow (DEOC 0x59)"
        )
    }

    public func setSleepDetection(_ enabled: Bool) {
        guard aacpSessionPhase.isActive else { return }
        state.sleepDetectionEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setSleepDetection(enabled: enabled),
            summary: "Sleep Detection → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    // MARK: - Advanced (AACP) Session

    public func startAdvancedSession() {
        guard !aacpSessionPhase.isInFlight && !aacpSessionPhase.isActive else { return }
        advancedSessionActive = true
        AirPodsHardwareSwitchController.shared.beginAACPSession(
            macAddress: state.macAddress,
            keepHeartRateOff: !state.heartRateMonitoringEnabled,
            allowOffListeningMode: state.allowOffListeningMode
        )
    }

    public func retryAdvancedSession() {
        guard !aacpSessionPhase.isInFlight else { return }
        advancedSessionActive = true
        AirPodsHardwareSwitchController.shared.beginAACPSession(
            macAddress: state.macAddress,
            keepHeartRateOff: !state.heartRateMonitoringEnabled,
            allowOffListeningMode: state.allowOffListeningMode
        )
    }

    /// `reconnect: true` closes our L2CAP channel and resets Classic Bluetooth (waiting for true ACL
    /// release before reconnecting) so macOS `bluetoothd` restores native Handoff & Control Center cleanly.
    public func endAdvancedSession(reconnect: Bool, resetLink: Bool = true) {
        pendingAdaptiveSendWorkItem?.cancel()
        pendingAdaptiveSendWorkItem = nil
        pendingCustomEQSendWorkItem?.cancel()
        pendingCustomEQSendWorkItem = nil
        pendingChimeVolumeSendWorkItem?.cancel()
        pendingChimeVolumeSendWorkItem = nil
        pendingCaseToneVolumeSendWorkItem?.cancel()
        pendingCaseToneVolumeSendWorkItem = nil
        pendingConversationalAwareness = nil
        pendingOptimizedChargeLimit = nil
        pendingDEOCTempDisableUntil = nil
        pendingCustomEQ = nil
        pendingHeartRateMonitoring = nil
        clearSettingChange(confirmed: false)
        if state.isConversationDuckingActive || preDuckVolume != nil {
            state.isConversationDuckingActive = false
            if let restore = preDuckVolume {
                Self.setSystemOutputVolume(restore)
                preDuckVolume = nil
            }
        }
        let needsHRMFlush = state.heartRateMonitoringEnabled && aacpSessionPhase.isActive
        if needsHRMFlush {
            stopHeartRateSession()
        }
        hrGeneration += 1
        heartRateTimeoutWorkItem?.cancel()
        state.heartRateMonitoringEnabled = false
        state.latestHeartRate = nil
        advancedSessionActive = false
        resetEarPlayback()
        hasReceivedLiveL2CAPBattery = false
        if !reconnect || !resetLink {
            aacpSessionPhase = .inactive
        }
        aacpTrafficSummary = ""
        if reconnect && resetLink && aacpSessionPhase.isActive {
            SpatialAudioController.shared.prepareForControlChannelReset()
        }
        AirPodsHardwareSwitchController.shared.endAACPSession(
            macAddress: state.macAddress,
            reconnect: reconnect,
            resetLink: resetLink,
            flushDelay: needsHRMFlush ? 0.30 : 0
        )
        persistAndReloadWidgets()
    }

    public func setHeartRateMonitoring(_ enabled: Bool) {
        heartRateErrorStatus = nil
        heartRateTimeoutWorkItem?.cancel()
        heartRateTimeoutWorkItem = nil

        if enabled && !aacpSessionPhase.isActive {
            guard state.isConnected else { return }
            state.heartRateMonitoringEnabled = true
            state.latestHeartRate = nil
            pendingHeartRateMonitoring = true
            if !aacpSessionPhase.isInFlight {
                startAdvancedSession()
            }
            persistAndReloadWidgets()
            return
        }
        pendingHeartRateMonitoring = nil
        state.heartRateMonitoringEnabled = enabled
        if enabled {
            startHeartRateSession()
        } else {
            stopHeartRateSession()
        }
        persistAndReloadWidgets()
    }

    public func startHeartRateSession() {
        hrRetried = false
        beginHeartRateAttempt()
    }

    private func beginHeartRateAttempt() {
        hrGeneration += 1
        let generation = hrGeneration
        heartRateErrorStatus = nil
        state.latestHeartRate = nil
        for (delay, frame) in hrMachine.activation() {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self, self.hrGeneration == generation, self.state.heartRateMonitoringEnabled,
                      self.aacpSessionPhase.isActive else { return }
                self.sendAACPFrame(frame, summary: "HRM activation")
            }
        }
        armHeartRateTimeout(seconds: 14)
    }

    private func armHeartRateTimeout(seconds: Double) {
        heartRateTimeoutWorkItem?.cancel()
        let generation = hrGeneration
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.hrGeneration == generation, self.state.heartRateMonitoringEnabled else { return }
            let low = (0...20).contains(self.state.combinedBudsBattery)
            let worn = self.state.isLeftInEar || self.state.isRightInEar
            if !low && worn && !self.hrRetried && self.aacpSessionPhase.isActive {
                self.hrRetried = true
                for frame in self.hrMachine.stopActivation() { self.sendAACPFrame(frame, summary: "HRM retry cleanup") }
                self.beginHeartRateAttempt()
                return
            }
            self.stopHeartRateSession()
            self.heartRateErrorStatus = low ? "Low Battery" : (worn ? "No Signal" : "Put in Ear")
            self.persistAndReloadWidgets()
        }
        heartRateTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    public func stopHeartRateSession() {
        hrGeneration += 1
        heartRateTimeoutWorkItem?.cancel()
        heartRateTimeoutWorkItem = nil
        state.heartRateMonitoringEnabled = false
        state.latestHeartRate = nil
        let cleanupFrames = hrMachine.stopActivation()
        for frame in cleanupFrames {
            sendAACPFrame(frame, summary: "Stop Heart Rate Session")
        }
    }

    public func setPPEHearingProtection(_ enabled: Bool) {
        changeSetting(.ppeToggleConfig, enabled: enabled)
    }

    private func changeSetting(_ id: AACPControlCommandID, enabled: Bool) {
        guard state.isConnected, aacpSessionPhase != .restoring, settingChange == nil else { return }
        let change = DeviceSettingChange(id: id, enabled: enabled,
            temporary: !aacpSessionPhase.isActive && !aacpSessionPhase.isInFlight)
        unconfirmedSetting = nil
        unchangedSetting = nil
        settingChange = change
        settingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.finishSettingChange(confirmed: false)
        }
        if aacpSessionPhase.isActive {
            sendPendingSetting()
        } else if change.temporary {
            startAdvancedSession()
        }
    }

    private func sendPendingSetting() {
        guard aacpSessionPhase.isActive, let packet = settingChange?.enqueue() else { return }
        sendAACPFrame(packet, summary: "Change AirPods setting")
    }

    private func clearSettingChange(confirmed: Bool) {
        guard let change = settingChange else { return }
        settingStep?.cancel()
        settingStep = nil
        settingTimeout?.cancel()
        settingTimeout = nil
        unconfirmedSetting = confirmed ? nil : change.id
        settingChange = nil
    }

    private func finishSettingChange(confirmed: Bool) {
        let release = temporarySession
        clearSettingChange(confirmed: confirmed)
        if release {
            // Release only the control channel. Never cycle the audio link for a setting.
            endAdvancedSession(reconnect: false, resetLink: false)
        }
    }

    public func applyHearingHealthConfiguration(_ config: HearingHealthConfiguration) {
        state.hearingHealth = config
        sendAACPFrame(AACPPacketBuilder.regionalHearingUnlockPacket, summary: "Hearing Health Unlock")
        sendAACPFrame(AACPPacketBuilder.setHearingAid(enabled: config.hearingAidEnabled), summary: "Hearing Aid Mode")
        sendAACPFrame(AACPPacketBuilder.buildAudiogramPacket(config), summary: "Apply Audiogram")
        persistAndReloadWidgets()
    }

    public func setCaseChargingSounds(_ enabled: Bool) {
        state.caseChargingSoundsEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setCaseChargingSounds(enabled: enabled),
            summary: "Case Charging Sounds → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setCaseToneVolume(_ volume: Int, immediate: Bool = true) {
        let clamped = max(0, min(100, volume))
        lastUserCaseToneVolumeChangeTime = Date()
        state.caseToneVolume = clamped

        pendingCaseToneVolumeSendWorkItem?.cancel()
        let sendNow: () -> Void = { [weak self] in
            guard let self else { return }
            self.sendAACPFrame(
                AACPPacketBuilder.setCaseToneVolume(clamped),
                summary: "Case Tone Volume → \(clamped)%"
            )
        }
        if immediate {
            sendNow()
            persistAndReloadWidgets()
        } else {
            let work = DispatchWorkItem { [weak self] in
                sendNow()
                self?.persistAndReloadWidgets()
            }
            pendingCaseToneVolumeSendWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
        }
    }

    // MARK: - LibrePods Graphical EQ (0x63) & Extended AACP Controls

    public func setCustomEQ(_ settings: CustomEQSettings, immediate: Bool = false) {
        let normalized = CustomEQSettings(
            isEnabled: settings.isEnabled,
            low: settings.low,
            mid: settings.mid,
            high: settings.high
        )
        lastUserCustomEQChangeTime = Date()
        state.customEQ = normalized

        if !aacpSessionPhase.isActive {
            if immediate && state.isConnected {
                pendingCustomEQ = normalized
                if !aacpSessionPhase.isInFlight {
                    startAdvancedSession()
                }
            }
            persistAndReloadWidgets()
            return
        }

        pendingCustomEQSendWorkItem?.cancel()
        let sendNow: () -> Void = { [weak self] in
            guard let self, self.aacpSessionPhase.isActive else { return }
            self.sendAACPFrame(
                AACPPacketBuilder.setCustomEQ(normalized),
                summary: "Custom EQ (0x63) → \(normalized.isEnabled ? "ON" : "OFF") [L:\(normalized.low) M:\(normalized.mid) H:\(normalized.high)]"
            )
        }

        if immediate {
            sendNow()
        } else {
            let work = DispatchWorkItem(block: sendNow)
            pendingCustomEQSendWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
        }

        pendingCustomEQPersistWorkItem?.cancel()
        let persistWork = DispatchWorkItem { [weak self] in
            self?.persistAndReloadWidgets()
        }
        pendingCustomEQPersistWorkItem = persistWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: persistWork)
    }

    public func setChimeVolume(_ volume: Int, immediate: Bool = false) {
        let clamped = max(0, min(100, volume))
        lastUserChimeVolumeChangeTime = Date()
        state.chimeVolume = clamped

        pendingChimeVolumeSendWorkItem?.cancel()
        let sendNow: () -> Void = { [weak self] in
            guard let self else { return }
            self.sendAACPFrame(
                AACPPacketBuilder.setChimeVolume(clamped),
                summary: "Tone Volume (0x1F) → \(clamped)%"
            )
        }

        if immediate {
            sendNow()
            persistAndReloadWidgets()
        } else {
            let work = DispatchWorkItem { [weak self] in
                sendNow()
                self?.persistAndReloadWidgets()
            }
            pendingChimeVolumeSendWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
        }
    }

    public func setVolumeSwipeEnabled(_ enabled: Bool) {
        state.volumeSwipeEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setVolumeSwipeEnabled(enabled),
            summary: "Volume Control Swipe (0x25) → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setVolumeSwipeSpeed(_ speed: VolumeSwipeSpeed) {
        state.volumeSwipeSpeed = speed
        sendAACPFrame(
            AACPPacketBuilder.setVolumeSwipeSpeed(speed),
            summary: "Volume Swipe Speed (0x23) → \(speed.title)"
        )
        persistAndReloadWidgets()
    }

    public func setStemPressSpeed(_ speed: StemPressSpeed) {
        state.stemPressSpeed = speed
        sendAACPFrame(
            AACPPacketBuilder.setStemPressSpeed(speed),
            summary: "Stem Press Speed (0x17) → \(speed.title)"
        )
        persistAndReloadWidgets()
    }

    public func setStemPressHoldDuration(_ duration: StemPressHoldDuration) {
        state.stemPressHoldDuration = duration
        sendAACPFrame(
            AACPPacketBuilder.setStemPressHoldDuration(duration),
            summary: "Press & Hold Duration (0x18) → \(duration.title)"
        )
        persistAndReloadWidgets()
    }

    public func setCallControlMapping(_ mapping: CallControlPressMapping) {
        state.callControlMapping = mapping
        sendAACPFrame(
            AACPPacketBuilder.setCallControlMapping(mapping),
            summary: "Call Controls (0x24) → \(mapping.shortTitle)"
        )
        persistAndReloadWidgets()
    }

    public func renameAirPods(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.deviceName = trimmed
        sendAACPFrame(
            AACPPacketBuilder.renameDevice(trimmed),
            summary: "Rename AirPods (0x1A) → \(trimmed)"
        )
        persistAndReloadWidgets()
    }

    public func setWidgetBudGroupingMode(_ mode: WidgetBudGroupingMode) {
        state.widgetBudGroupingMode = mode
        persistAndReloadWidgets()
    }

    public func setWidgetBackgroundStyle(_ style: WidgetBackgroundStyle) {
        state.widgetBackgroundStyle = style
        persistAndReloadWidgets()
    }

    // MARK: - L2CAP Transmit & Receive

    public func sendAACPFrame(_ data: Data, summary: String) {
        if temporarySession && data != settingChange?.packet {
            settingChange?.temporary = false
        }
        if AirPodsHardwareSwitchController.shared.writeRawAACP(data, macAddress: state.macAddress) {
            recordPacket(.tx, summary: summary, data: data)
        }
    }

    public func handleIncomingL2CAPData(_ data: Data) {
        guard let event = AACPPacketParser.parse(data) else { return }

        switch event {
        case .handshakeAck, .connect4Ack, .rtBuddyServiceAck:
            break

        case .rtBuddyServiceError(let serviceID, let code):
            guard [19,20,84].contains(serviceID), state.heartRateMonitoringEnabled else { return }
            NSLog("SequoiaPods HRM service %d returned 0x%08X", serviceID, code)
            // One service can reject a request while the other returns valid reports.
            if (0...20).contains(state.combinedBudsBattery) {
                stopHeartRateSession()
                heartRateErrorStatus = "Low Battery"
                persistAndReloadWidgets()
            }

        case .heartRateStatus(let code):
            guard state.heartRateMonitoringEnabled, code != 0 else { return }
            if (0...20).contains(state.combinedBudsBattery) {
                stopHeartRateSession()
                heartRateErrorStatus = "Low Battery"
                persistAndReloadWidgets()
            }

        case .batteryUpdate(let readings):
            hasReceivedLiveL2CAPBattery = true
            for reading in readings {
                switch reading.component {
                case .leftBud, .singleHeadphone:
                    if reading.status != .disconnected {
                        state.leftBattery = reading.level
                        let rawCharging = (reading.status == .charging) && reading.level < 100
                        let paused80 = reading.status.isOptimizedHold
                            || (!rawCharging && state.isLeftInCase && (78...82).contains(reading.level) && state.caseBattery >= 10)
                        state.isLeftPausedAt80 = paused80
                        state.isLeftCharging = rawCharging && !paused80
                        if state.isLeftCharging || paused80 {
                            state.isLeftInCase = true
                            state.isLeftInEar = false
                        }
                        SharedBatteryStore.shared.saveLastBudBattery(left: reading.level)
                    }
                case .rightBud:
                    if reading.status != .disconnected {
                        state.rightBattery = reading.level
                        let rawCharging = (reading.status == .charging) && reading.level < 100
                        let paused80 = reading.status.isOptimizedHold
                            || (!rawCharging && state.isRightInCase && (78...82).contains(reading.level) && state.caseBattery >= 10)
                        state.isRightPausedAt80 = paused80
                        state.isRightCharging = rawCharging && !paused80
                        if state.isRightCharging || paused80 {
                            state.isRightInCase = true
                            state.isRightInEar = false
                        }
                        SharedBatteryStore.shared.saveLastBudBattery(right: reading.level)
                    }
                case .chargingCase:
                    if reading.status != .disconnected {
                        state.caseBattery = reading.level
                        if reading.status.isOptimizedHold {
                            state.isCasePausedAt80 = true
                            state.isCaseCharging = false
                        } else {
                            state.isCaseCharging = (reading.status == .charging) && reading.level < 100
                            if state.isCaseCharging || !(78...82).contains(reading.level) {
                                state.isCasePausedAt80 = false
                            }
                        }
                        state.isCaseBeaconActive = true
                        SharedBatteryStore.shared.saveLastCaseBattery(reading.level)
                    }
                }
            }
            if !state.isLeftInEar && !state.isRightInEar {
                state.latestHeartRate = nil
            }
            connectionStatusDescription = state.placementSummary
            persistAndReloadWidgets()

        case .earDetection(let primary, let secondary):
            if state.isLeftCharging && !state.isRightCharging {
                state.isLeftInEar = false
                state.isLeftInCase = true
                state.isRightInEar = (primary == .inEar || secondary == .inEar)
                state.isRightInCase = (primary == .inCase && secondary == .inCase)
            } else if state.isRightCharging && !state.isLeftCharging {
                state.isRightInEar = false
                state.isRightInCase = true
                state.isLeftInEar = (primary == .inEar || secondary == .inEar)
                state.isLeftInCase = (primary == .inCase && secondary == .inCase)
            } else {
                state.isLeftInEar = (primary == .inEar)
                state.isLeftInCase = (primary == .inCase)
                state.isRightInEar = (secondary == .inEar)
                state.isRightInCase = (secondary == .inCase)
            }
            if !state.isLeftInEar && !state.isRightInEar {
                state.latestHeartRate = nil
            }
            let nowInEarCount = (state.isLeftInEar ? 1 : 0) + (state.isRightInEar ? 1 : 0)
            let nowInCaseCount = (state.isLeftInCase ? 1 : 0) + (state.isRightInCase ? 1 : 0)
            let onlyOneBudInEar = (nowInEarCount == 1)
            if onlyOneBudInEar && state.oneBudANCEnabled && aacpSessionPhase.isActive && !temporarySession {
                sendAACPFrame(AACPPacketBuilder.setOneBudANC(enabled: true), summary: "Keep One-Bud ANC (0x1B = 1)")
            }
            if aacpSessionPhase.isActive {
                observeEarPlacement(EarPlacement(worn: nowInEarCount, docked: nowInCaseCount))
            }
            connectionStatusDescription = state.placementSummary
            persistAndReloadWidgets()

        case .controlCommandUpdate(let cmdID, let values):
            guard let first = values.first else { break }
            switch cmdID {
            case .listeningMode:
                if Date().timeIntervalSince(lastUserModeChangeTime) >= 1.0,
                   let mode = ListeningMode(rawValue: first) {
                    state.listeningMode = mode
                }
            case .autoANCStrength:
                if Date().timeIntervalSince(lastUserModeChangeTime) >= 1.5 && first <= 100 {
                    state.adaptiveNoiseStrength = Int(first)
                }
            case .conversationDetectConfig:
                if Date().timeIntervalSince(lastUserConversationalChangeTime) >= 1.5 {
                    state.conversationalAwarenessEnabled = (first == 0x01)
                }
            case .adaptiveVolumeConfig, .ppeToggleConfig:
                guard first == 1 || first == 2 else { break }
                if cmdID == .adaptiveVolumeConfig {
                    state.personalizedVolumeEnabled = first == 1
                } else {
                    state.hearingHealth.ppeHearingProtectionEnabled = first == 1
                }
                if let change = settingChange {
                    let result = change.report(cmdID, value: first)
                    NSLog("SequoiaPods AACP: setting %02x report %@", cmdID.rawValue, String(describing: result))
                    switch result {
                    case .pending: break
                    case .confirmed, .alreadySet: finishSettingChange(confirmed: true)
                    case .unchanged:
                        unchangedSetting = cmdID
                        finishSettingChange(confirmed: false)
                    }
                }
            case .listeningModeCycleMask:
                if Date().timeIntervalSince(lastUserCycleMaskChangeTime) >= 1.5, first > 0 {
                    state.listeningModeConfigsMask = UInt32(first & 0x0F)
                }
            case .allowOffListeningMode:
                state.allowOffListeningMode = (first == 0x01)
            case .sleepDetectionConfig:
                state.sleepDetectionEnabled = (first == 0x01)
            case .ppeCapLevelConfig:
                if (75...100).contains(Int(first)) {
                    state.recordPPELimit(Int(first))
                }
            case .chimeVolume:
                if Date().timeIntervalSince(lastUserChimeVolumeChangeTime) >= 1.2 && first <= 100 {
                    state.chimeVolume = Int(first)
                }
            case .inCaseToneConfig:
                if first == 0x01 || first == 0x02 {
                    state.caseChargingSoundsEnabled = (first == 0x01)
                }
            case .inCaseToneVolume:
                if Date().timeIntervalSince(lastUserCaseToneVolumeChangeTime) >= 1.2 && first <= 100 {
                    state.caseToneVolume = Int(first)
                }
            case .volumeSwipeConfig:
                if first == 0x01 || first == 0x02 {
                    state.volumeSwipeEnabled = (first == 0x01)
                }
            case .volumeSwipeLength:
                if let speed = VolumeSwipeSpeed(rawValue: first) {
                    state.volumeSwipeSpeed = speed
                } else if first >= 1 && first <= 3, let mapped = VolumeSwipeSpeed(rawValue: first - 1) {
                    state.volumeSwipeSpeed = mapped
                }
            case .stemClickSpeed:
                if let speed = StemPressSpeed(rawValue: first) {
                    state.stemPressSpeed = speed
                }
            case .stemPressAndHoldDuration:
                if let duration = StemPressHoldDuration(rawValue: first) {
                    state.stemPressHoldDuration = duration
                }
            case .callManagementConfig:
                if values.count >= 2 && (values[1] == 0x02 || values[1] == 0x03) {
                    state.callControlMapping = (values[1] == 0x02) ? .flipped : .defaultMapping
                }
            case .oneBudANCMode:
                if first == 0x01 || first == 0x02 {
                    state.oneBudANCEnabled = (first == 0x01)
                }
            case .inEarDetection:
                if first == 0x01 || first == 0x02 {
                    state.inEarDetectionEnabled = (first == 0x01)
                }
            case .micMode:
                if let mic = MicrophoneMode(rawValue: first) {
                    state.microphoneMode = mic
                }
            case .dynamicEndOfCharge:
                if Date().timeIntervalSince(lastUserOptimizedChargeLimitChangeTime) >= 1.5,
                   first == 0x01 || first == 0x02 {
                    state.optimizedChargeLimitEnabled = (first == 0x01)
                }
            default:
                break
            }
            persistAndReloadWidgets()

        case .stemPress(let pressType, let side):
            lastStemPress = (pressType, side)

        case .magicCloudKeys(let irk, let enc):
            if let irk { self.irkKey = irk }
            if let enc { self.encKey = enc }
            SharedBatteryStore.shared.saveMagicKeys(irk: irk, encKey: enc)

        case .conversationalDucking(let isSpeaking, _):
            state.isConversationDuckingActive = isSpeaking
            applyConversationalVolumeDucking(isSpeaking: isSpeaking)

        case .sleepDetected(let isAsleep):
            state.isUserAsleepDetected = isAsleep
            if isAsleep && state.sleepDetectionEnabled {
                pauseSystemMediaPlayback()
            }

        case .heartRateSample(let sample):
            guard state.heartRateMonitoringEnabled, (state.isLeftInEar || state.isRightInEar) else { return }
            if state.latestHeartRate == nil { NSLog("SequoiaPods HRM validated live sensor report") }
            armHeartRateTimeout(seconds: 12)
            heartRateErrorStatus = nil
            recordHeartRateSample(sample)

        case .customEQUpdate(let eq):
            if Date().timeIntervalSince(lastUserCustomEQChangeTime) >= 1.2 {
                state.customEQ = eq
                persistAndReloadWidgets()
            }

        case .headphoneAccommodationEQ:
            break

        case .unknown:
            break
        }
    }

    // MARK: - System Volume Ducking & Media Auto-Pause

    private func applyConversationalVolumeDucking(isSpeaking: Bool) {
        guard state.conversationalAwarenessEnabled else { return }
        if isSpeaking {
            if preDuckVolume == nil {
                preDuckVolume = Self.getSystemOutputVolume()
            }
            if let current = preDuckVolume, current > 0.04 {
                let ducked = max(0.03, min(current * 0.35, 0.20))
                Self.setSystemOutputVolume(ducked)
            }
        } else if let restore = preDuckVolume {
            Self.setSystemOutputVolume(restore)
            preDuckVolume = nil
        }
    }

    public func pauseSystemMediaPlayback() {
        let kMRPause: UInt32 = 1
        _ = Self.mediaRemoteSendCommand?(kMRPause, nil)
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : nil
    }

    public static func getSystemOutputVolume() -> Float32? {
        guard let deviceID = defaultOutputDeviceID() else { return nil }
        var volume = Float32(0.5)
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }

    public static func setSystemOutputVolume(_ volume: Float32) {
        guard let deviceID = defaultOutputDeviceID() else { return }
        var clamped = max(0.0, min(1.0, volume))
        let size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped)
    }

    // MARK: - Live Poll Timer

    private func startLiveHardwarePollTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollLiveHardwareState()
            }
        }
    }

    private func recordHeartRateSample(_ sample: HeartRateSample) {
        guard state.heartRateMonitoringEnabled else { return }
        state.latestHeartRate = sample
        state.heartRateHistory.append(sample)
        if state.heartRateHistory.count > 30 {
            state.heartRateHistory.removeFirst(state.heartRateHistory.count - 30)
        }
        SharedBatteryStore.shared.saveState(state, reloadWidget: false)
    }

    private func recordPacket(_ direction: AACPPacketLogEntry.Direction, summary: String, data: Data) {
        let entry = AACPPacketLogEntry(direction: direction, summary: summary, data: data)
        packetLog.insert(entry, at: 0)
        if packetLog.count > 80 {
            packetLog.removeLast(packetLog.count - 80)
        }
    }

    public func persistAndReloadWidgets() {
        let sig = [
            "\(state.isConnected)",
            "\(state.isCaseBeaconActive)",
            state.deviceName,
            "\(state.leftBattery)-\(state.rightBattery)-\(state.caseBattery)-\(state.macBattery)",
            "\(state.isLeftCharging)-\(state.isRightCharging)-\(state.isCaseCharging)-\(state.isMacCharging)",
            "\(state.isLeftPausedAt80)-\(state.isRightPausedAt80)-\(state.isCasePausedAt80)-\(state.isMacPausedAt80)",
            "\(state.isLeftInCase)-\(state.isRightInCase)",
            state.widgetBudGroupingMode.rawValue,
            state.effectiveWidgetBackgroundStyle.rawValue
        ].joined(separator: "|")
        let shouldReload = (sig != lastWidgetReloadSignature)
        if shouldReload {
            lastWidgetReloadSignature = sig
        }
        SharedBatteryStore.shared.saveState(state, reloadWidget: shouldReload)
    }

    /// Performs a brief (<1s) non-duplicate BLE advertisement peek (`AllowDuplicatesKey: false`)
    /// every 30 seconds to nudge `bluetoothd` into logging fresh iCloud-decrypted `0x2029` Case packets
    /// (and decrypt directly if `encKey` is available), then immediately stops scanning.
    private func triggerOneShotBLECasePeekIfNeeded() {
        guard Date().timeIntervalSince(lastBLEPeekTime) >= 30.0 else { return }
        lastBLEPeekTime = Date()

        if blePeekCentral == nil {
            blePeekCentral = CBCentralManager(delegate: self, queue: nil)
        } else if let central = blePeekCentral, central.state == .poweredOn {
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak central] in
                central?.stopScan()
            }
        }
    }

    public func applyDecodedBLEAdvertisement(_ decoded: DecryptedBLEBatteryState) {
        // Strictly accept ONLY verified AirPods Pro 3 (`0x2027`, `0x2028`, `0x2029`)
        // high-precision (decrypted 1%) telemetry — never non-APP3 AirPods, never raw ciphertext,
        // and never coarse 10% nibbles from unrelated nearby devices.
        guard AirPodsPro3Hardware.isAirPodsPro3(productID: decoded.modelID),
              decoded.isHighPrecision else {
            return
        }

        let before = state
        state.isCaseLidOpen = decoded.isLidOpen
        if !decoded.isLidOpen {
            lastBLELidClosedTime = Date()
        }

        if (0...100).contains(decoded.caseBattery) {
            state.caseBattery = decoded.caseBattery
            state.isCaseCharging = decoded.isCaseCharging
            state.isCasePausedAt80 = decoded.isCasePausedAt80
            state.isCaseBeaconActive = true
            SharedBatteryStore.shared.saveLastCaseBattery(decoded.caseBattery)
        }
        if (0...100).contains(decoded.leftBattery) {
            state.leftBattery = decoded.leftBattery
            state.isLeftCharging = decoded.isLeftCharging
            state.isLeftPausedAt80 = decoded.isLeftPausedAt80
            if !aacpSessionPhase.isActive {
                state.isLeftInCase = decoded.isLeftInCase
                state.isLeftInEar = decoded.isLeftInCase ? false : decoded.isLeftInEar
            }
            SharedBatteryStore.shared.saveLastBudBattery(left: decoded.leftBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.leftBattery < 0 {
            state.isLeftCharging = false
            state.isLeftPausedAt80 = false
            if !aacpSessionPhase.isActive {
                state.isLeftInCase = false
            }
        }
        if (0...100).contains(decoded.rightBattery) {
            state.rightBattery = decoded.rightBattery
            state.isRightCharging = decoded.isRightCharging
            state.isRightPausedAt80 = decoded.isRightPausedAt80
            if !aacpSessionPhase.isActive {
                state.isRightInCase = decoded.isRightInCase
                state.isRightInEar = decoded.isRightInCase ? false : decoded.isRightInEar
            }
            SharedBatteryStore.shared.saveLastBudBattery(right: decoded.rightBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.rightBattery < 0 {
            state.isRightCharging = false
            state.isRightPausedAt80 = false
            if !aacpSessionPhase.isActive {
                state.isRightInCase = false
            }
        }
        connectionStatusDescription = state.placementSummary
        if state != before {
            persistAndReloadWidgets()
        }
    }

    /// Extracts only AirPods Pro 3 Continuity `0x07` `AMfD <...>` payloads (`06 29 20`, `01 27 20`, `01 28 20`)
    /// from `bluetoothd` log text.
    nonisolated public static func parseAPP3AMfDPackets(fromLogChunk text: String) -> [Data] {
        var results: [Data] = []
        var searchRange = text.startIndex..<text.endIndex
        while let markerRange = text.range(of: "AMfD <", range: searchRange) {
            let start = markerRange.upperBound
            guard let endRange = text.range(of: ">", range: start..<text.endIndex) else { break }
            let hexSlice = text[start..<endRange.lowerBound]
            let bytes = hexSlice.split(whereSeparator: { $0.isWhitespace }).compactMap { UInt8($0, radix: 16) }
            // Verify Apple Company ID (`4C 00`), Continuity `07`, and exact APP3 subType + modelID header:
            // - `06 29 20` (decrypted A3122 U2 Case beacon)
            // - `01 27 20` / `01 28 20` (AirPods Pro 3 Proximity Pairing)
            if bytes.count >= 13,
               bytes[0] == 0x4C, bytes[1] == 0x00, bytes[2] == 0x07 {
                let subType = bytes[4]
                let modelID = UInt16(bytes[5]) | (UInt16(bytes[6]) << 8)
                if (subType == 0x06 || subType == 0x01) && AirPodsPro3Hardware.isAirPodsPro3(productID: modelID) {
                    results.append(Data(bytes))
                }
            }
            searchRange = endRange.upperBound..<text.endIndex
        }
        return results
    }

    public struct BluetoothdAPP3StatusUpdate: Sendable, Equatable {
        public let isLidOpen: Bool
        public let bothInCase: Bool
    }

    /// Parses real-time `PID 0x2027` / `PID 0x2028` `CBDaemonServer` lines whose `AMfD` tail may be truncated
    /// by `log stream --style compact`, extracting instant `LidClosed` and `InCase` placement state.
    nonisolated public static func parseAPP3StatusUpdates(fromLogChunk text: String) -> [BluetoothdAPP3StatusUpdate] {
        var results: [BluetoothdAPP3StatusUpdate] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("PID 0x2027") || line.contains("PID 0x2028") else { continue }
            // Only accept our own paired AirPods Pro 3 (never a stranger's unpaired APP3)
            guard line.contains("MagicPaired") || line.contains("ClassicPaired") || line.contains("SameAccount") else {
                continue
            }
            guard let dvfStart = line.range(of: "DvF "),
                  let angleOpen = line.range(of: "<", range: dvfStart.upperBound..<line.endIndex),
                  let angleClose = line.range(of: ">", range: angleOpen.upperBound..<line.endIndex) else {
                continue
            }
            let dvfFlags = line[angleOpen.upperBound..<angleClose.lowerBound]
            let isLidOpen = !dvfFlags.contains("LidClosed")

            var bothInCase = false
            if let plcmStart = line.range(of: "Plcm ") {
                let tail = line[plcmStart.upperBound...]
                let plcmField = tail.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                if plcmField.contains("InCase") && !plcmField.contains("InEar") {
                    bothInCase = true
                }
            }
            results.append(BluetoothdAPP3StatusUpdate(isLidOpen: isLidOpen, bothInCase: bothInCase))
        }
        return results
    }

    public func applyBluetoothdStatusUpdate(_ update: BluetoothdAPP3StatusUpdate) {
        let before = state
        state.isCaseLidOpen = update.isLidOpen
        if !update.isLidOpen {
            lastBLELidClosedTime = Date()
        }
        if update.bothInCase {
            state.isLeftInEar = false
            state.isRightInEar = false
            state.isLeftInCase = true
            state.isRightInCase = true
        }
        connectionStatusDescription = state.placementSummary
        if state != before {
            persistAndReloadWidgets()
        }
    }

    public struct BluetoothdDEOCSettingUpdate: Sendable, Equatable {
        public let macAddress: String
        public let isEnabled: Bool
    }

    /// Passively extracts `control cmd 0x3B` (Dynamic End of Charge / Optimized Charge Limit) state
    /// from macOS 15 `bluetoothd` `Server.AACP` logs (`Received unknown (control cmd 0x3B) as 0x00000001 from device ...`)
    /// so SequoiaPods stays synced with the AirPods Pro 3's hardware setting even before claiming AACP.
    nonisolated public static func parseAPP3DEOCSettingUpdates(fromLogChunk text: String) -> [BluetoothdDEOCSettingUpdate] {
        var results: [BluetoothdDEOCSettingUpdate] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let cmdRange = line.range(of: "control cmd 0x3B", options: .caseInsensitive),
                  let asRange = line.range(of: " as 0x", range: cmdRange.upperBound..<line.endIndex),
                  let fromRange = line.range(of: " from device ", range: asRange.upperBound..<line.endIndex) else {
                continue
            }
            let hexStr = line[asRange.upperBound..<fromRange.lowerBound].trimmingCharacters(in: .whitespaces)
            guard let val = UInt32(hexStr, radix: 16), val == 1 || val == 2 else { continue }
            let addrToken = line[fromRange.upperBound...]
                .split(whereSeparator: { $0.isWhitespace || $0 == "," })
                .first
                .map(String.init) ?? ""
            guard !addrToken.isEmpty else { continue }
            results.append(BluetoothdDEOCSettingUpdate(macAddress: addrToken, isEnabled: val == 1))
        }
        return results
    }

    public func applyBluetoothdDEOCSettingUpdate(_ update: BluetoothdDEOCSettingUpdate) {
        guard !aacpSessionPhase.isActive,
              Date().timeIntervalSince(lastUserOptimizedChargeLimitChangeTime) >= 2.0 else {
            return
        }
        let targetAddr = state.macAddress.replacingOccurrences(of: "-", with: ":")
        let updateAddr = update.macAddress.replacingOccurrences(of: "-", with: ":")
        if !targetAddr.isEmpty && targetAddr.caseInsensitiveCompare(updateAddr) != .orderedSame {
            return
        }
        if state.optimizedChargeLimitEnabled != update.isEnabled {
            state.optimizedChargeLimitEnabled = update.isEnabled
            persistAndReloadWidgets()
        }
    }

    public struct AudioAccessoryBatteryUpdate: Equatable, Sendable {
        public let macAddress: String
        public let isLeft: Bool
        public let level: Int
    }

    /// Parses live per-bud battery levels broadcast by AirPods Pro 3 and logged by
    /// `audioaccessoryd` (`BTSmartRoutingDaemon`). Unlike `CBClassicPeer`'s cached
    /// `batteryPercentLeft`/`batteryPercentRight` (which can stay stale for hours when
    /// AACP drops), these reflect the live BLE `0x2027`/`0x2028` advertisement payload.
    public nonisolated static func parseAudioAccessoryBatteryUpdates(fromLogChunk chunk: String) -> [AudioAccessoryBatteryUpdate] {
        var results: [AudioAccessoryBatteryUpdate] = []
        for rawLine in chunk.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("Wx Device found/updated:"),
                  line.contains("AdvD <4c000719012720") || line.contains("AdvD <4c000719012820"),
                  let bdaRange = line.range(of: "BDA "),
                  let battRange = line.range(of: "Batt M +") else {
                continue
            }
            let addrToken = line[bdaRange.upperBound...]
                .split(whereSeparator: { $0.isWhitespace || $0 == "," })
                .first
                .map(String.init) ?? ""
            guard !addrToken.isEmpty else { continue }

            let pctDigits = line[battRange.upperBound...]
                .prefix(while: { $0.isNumber })
            guard let level = Int(pctDigits), (0...100).contains(level) else { continue }

            let isLeft: Bool
            if line.contains("bud is Primary/Left") {
                isLeft = true
            } else if line.contains("bud is Secondary/Right") {
                isLeft = false
            } else {
                continue
            }
            results.append(AudioAccessoryBatteryUpdate(macAddress: addrToken, isLeft: isLeft, level: level))
        }
        return results
    }

    public func applyAudioAccessoryBatteryUpdate(_ update: AudioAccessoryBatteryUpdate) {
        let targetAddr = state.macAddress.replacingOccurrences(of: "-", with: ":")
        let updateAddr = update.macAddress.replacingOccurrences(of: "-", with: ":")
        if !targetAddr.isEmpty && targetAddr.caseInsensitiveCompare(updateAddr) != .orderedSame {
            return
        }
        guard !(hasReceivedLiveL2CAPBattery && AirPodsHardwareSwitchController.shared.hasActiveAACPSocket) else {
            return
        }
        var changed = false
        if update.isLeft {
            if state.leftBattery != update.level {
                state.leftBattery = update.level
                SharedBatteryStore.shared.saveLastBudBattery(left: update.level)
                changed = true
            }
        } else {
            if state.rightBattery != update.level {
                state.rightBattery = update.level
                SharedBatteryStore.shared.saveLastBudBattery(right: update.level)
                changed = true
            }
        }
        if changed {
            persistAndReloadWidgets()
        }
    }

    private static let bluetoothdLogPredicate =
        "(subsystem == \"com.apple.bluetooth\" AND ((category == \"CBDaemonServer\" AND ((eventMessage CONTAINS \"AMfD <4c 00 07\" AND (eventMessage CONTAINS \"06 29 20\" OR eventMessage CONTAINS \"01 27 20\" OR eventMessage CONTAINS \"01 28 20\")) OR eventMessage CONTAINS \"PID 0x2027\" OR eventMessage CONTAINS \"PID 0x2028\")) OR (category == \"Server.AACP\" AND eventMessage CONTAINS[c] \"control cmd 0x3B\"))) OR (process == \"audioaccessoryd\" AND category == \"BTSmartRoutingDaemon\" AND eventMessage CONTAINS \"Wx Device found/updated:\" AND eventMessage CONTAINS \"Batt M +\")"

    private func startBluetoothdMagicPairingLogStream() {
        guard logStreamProcess == nil else { return }

        let predicate = Self.bluetoothdLogPredicate

        // 1. One-shot 3-minute lookback so we immediately pick up the latest closed-lid 0x2029 Case broadcast at launch
        Task.detached(priority: .utility) {
            let lookback = Process()
            lookback.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            lookback.arguments = [
                "show",
                "--last", "3m",
                "--style", "compact",
                "--predicate", predicate
            ]
            let pipe = Pipe()
            lookback.standardOutput = pipe
            lookback.standardError = FileHandle.nullDevice
            do {
                try lookback.run()
            } catch {
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            lookback.waitUntilExit()
            if let text = String(data: data, encoding: .utf8) {
                let packets = Self.parseAPP3AMfDPackets(fromLogChunk: text)
                let statusUpdates = Self.parseAPP3StatusUpdates(fromLogChunk: text)
                let deocUpdates = Self.parseAPP3DEOCSettingUpdates(fromLogChunk: text)
                let aaBatteries = Self.parseAudioAccessoryBatteryUpdates(fromLogChunk: text)
                await MainActor.run {
                    for pkt in packets {
                        if let decoded = BLEProximityDecryptor.parseProximityAdvertisement(
                            manufacturerData: pkt,
                            encKey: nil,
                            isAlreadyDecrypted: true
                        ) {
                            AirPodsPro3BluetoothManager.shared.applyDecodedBLEAdvertisement(decoded)
                        }
                    }
                    if let latest = statusUpdates.last {
                        AirPodsPro3BluetoothManager.shared.applyBluetoothdStatusUpdate(latest)
                    }
                    if let latestDEOC = deocUpdates.last {
                        AirPodsPro3BluetoothManager.shared.applyBluetoothdDEOCSettingUpdate(latestDEOC)
                    }
                    for update in aaBatteries {
                        AirPodsPro3BluetoothManager.shared.applyAudioAccessoryBatteryUpdate(update)
                    }
                }
            }
        }

        // 2. Real-time stream of bluetoothd's iCloud-decrypted 0x2029 (Closed U2 Case) & 0x2027/0x2028 BLE logs
        let stream = Process()
        stream.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        stream.arguments = [
            "stream",
            "--style", "compact",
            "--predicate", "(\(predicate)) OR (process == 'bluetoothd' AND category == 'Server.AACP' AND eventMessage CONTAINS 'received in-ear state update from device') OR (process == 'relatived' AND eventMessage CONTAINS '[CMMediaSession]' AND (eventMessage CONTAINS 'Not starting head tracking' OR eventMessage CONTAINS 'Tracking stalled' OR eventMessage CONTAINS 'Tracking stagnation ended' OR eventMessage CONTAINS 'Starting source DM' OR eventMessage CONTAINS 'Stopping push updates' OR eventMessage CONTAINS 'CMPose,q.x,'))"
        ]
        let pipe = Pipe()
        stream.standardOutput = pipe
        stream.standardError = FileHandle.nullDevice

        // Line-buffer chunks so an `AMfD <...>` frame split across two pipe reads is never truncated,
        // and clear `readabilityHandler` on EOF to prevent a 100% CPU busy loop if the stream exits.
        final class LockedLineBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = ""

            func appendAndDrainLines(_ chunk: String) -> String {
                lock.lock()
                defer { lock.unlock() }
                buffer.append(chunk)
                if let lastNewline = buffer.lastIndex(of: "\n") {
                    let completed = String(buffer[...lastNewline])
                    buffer.removeSubrange(...lastNewline)
                    return completed
                }
                if buffer.count > 65536 {
                    buffer.removeAll()
                }
                return ""
            }
        }

        let lineBuffer = LockedLineBuffer()

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let chunk = String(data: data, encoding: .utf8) else { return }

            let completedText = lineBuffer.appendAndDrainLines(chunk)
            guard !completedText.isEmpty else { return }
            let packets = Self.parseAPP3AMfDPackets(fromLogChunk: completedText)
            let statusUpdates = Self.parseAPP3StatusUpdates(fromLogChunk: completedText)
            let deocUpdates = Self.parseAPP3DEOCSettingUpdates(fromLogChunk: completedText)
            let aaBatteries = Self.parseAudioAccessoryBatteryUpdates(fromLogChunk: completedText)
            let motion = completedText.split(separator: "\n").compactMap { SpatialAudioController.MotionUpdate(line: String($0)) }
            // A live notice only expedites the existing hardware poll. Never infer placement from logs.
            let placementChanged = completedText.contains("received in-ear state update from device")
            guard placementChanged || !motion.isEmpty || !packets.isEmpty || !statusUpdates.isEmpty || !deocUpdates.isEmpty || !aaBatteries.isEmpty else { return }
            Task { @MainActor in
                let manager = AirPodsPro3BluetoothManager.shared
                if placementChanged, !manager.advancedSessionActive, manager.autoPauseOnEarRemoval {
                    manager.pollLiveHardwareState()
                }
                for event in motion { SpatialAudioController.shared.handleMotionUpdate(event) }
                for update in aaBatteries {
                    AirPodsPro3BluetoothManager.shared.applyAudioAccessoryBatteryUpdate(update)
                }
                for pkt in packets {
                    if let decoded = BLEProximityDecryptor.parseProximityAdvertisement(
                        manufacturerData: pkt,
                        encKey: nil,
                        isAlreadyDecrypted: true
                    ) {
                        AirPodsPro3BluetoothManager.shared.applyDecodedBLEAdvertisement(decoded)
                    }
                }
                if let latest = statusUpdates.last {
                    AirPodsPro3BluetoothManager.shared.applyBluetoothdStatusUpdate(latest)
                }
                if let latestDEOC = deocUpdates.last {
                    AirPodsPro3BluetoothManager.shared.applyBluetoothdDEOCSettingUpdate(latestDEOC)
                }
            }
        }

        do {
            try stream.run()
            self.logStreamProcess = stream
            self.logStreamPipe = pipe
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
    }
}

// MARK: - CBCentralManagerDelegate (One-Shot Passive Case Battery Peek)

extension AirPodsPro3BluetoothManager: CBCentralManagerDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let radio = central.state
        Task { @MainActor [weak self] in self?.radioChanged(radio) }
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak central] in
            central?.stopScan()
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              mfg.count >= 11,
              mfg[0] == 0x4C, mfg[1] == 0x00, mfg[2] == 0x07 else {
            return
        }

        Task { @MainActor in
            // Raw over-the-air BLE payload: `isAlreadyDecrypted` MUST be `false` so encrypted
            // `0x06` / `0x01` ciphertext bytes are NEVER interpreted as battery percentages.
            guard let decoded = BLEProximityDecryptor.parseProximityAdvertisement(
                manufacturerData: mfg,
                encKey: self.encKey,
                isAlreadyDecrypted: false
            ) else {
                return
            }

            guard AirPodsPro3Hardware.isAirPodsPro3(productID: decoded.modelID),
                  decoded.isHighPrecision else {
                return
            }

            central.stopScan()
            self.applyDecodedBLEAdvertisement(decoded)
        }
    }
}

// MARK: - IOBluetoothL2CAPChannelDelegate

extension AirPodsPro3BluetoothManager: IOBluetoothL2CAPChannelDelegate {
    nonisolated public func l2capChannelData(
        _ l2capChannel: IOBluetoothL2CAPChannel!,
        data dataPointer: UnsafeMutableRawPointer!,
        length dataLength: Int
    ) {
        guard let dataPointer, dataLength > 0 else { return }
        let packet = Data(bytes: dataPointer, count: dataLength)
        Task { @MainActor in
            self.handleIncomingL2CAPData(packet)
        }
    }
}
