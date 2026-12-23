import CoreAudio
import Foundation

// MARK: - BTAudioHALPlugin CoreAudio Selectors for Game Mode Low Latency

public enum LowLatencyBluetoothProperty {
    /// `'lola'` — `kA2DPLowLatencyMode` (UInt32; present & settable on `BTUnifiedAudioDevice` while active profile is `'tacl'` A2DP).
    /// Writing `1` invokes `SetA2DPLowLatency(true, 1)` -> `SendGameStatePropertyChanged(true)` (`kBTAudioMsgPropertyGameOn`),
    /// engaging `bluetoothd`'s Low Latency Game (LLM 60 ms -> AoS 30 ms) state machine and HAoS 10 ms AAC-ELD Stereo HFP.
    /// Writing `0` disables Game Mode Low Latency.
    public static let a2dpLowLatencyMode: AudioObjectPropertySelector = 0x6C6F_6C61
    /// `'gmav'` — `kBluetoothAudioDevicePropertyGameModeEnable` (UInt32: 0 or 1, read-only; reflects `bluetoothd`'s live `LowLatencyGameMode`).
    public static let gameModeEnabled: AudioObjectPropertySelector = 0x676D_6176
    /// `'llsp'` — `kBluetoothAudioDevicePropertyLowLatencySupport` (UInt32: 0 or 1, read-only).
    public static let lowLatencySupported: AudioObjectPropertySelector = 0x6C6C_7370
    /// `'dljl'` — Dynamic Latency Jitter Level in milliseconds (UInt32, read-only in A2DP `'tacl'`: 150 normal, 60 LLM/UHP60, 30 AoS).
    public static let dynamicLatencyJitterMs: AudioObjectPropertySelector = 0x646C_6A6C
    /// `'avcp'` — `kBluetoothAudioDevicePropertyCurrentAudioProfile` (UInt32 FourCC: `'tacl'` A2DP, `'tsco'` Stereo HFP).
    public static let currentAudioProfile: AudioObjectPropertySelector = 0x6176_6370

    public static let categoryOff: UInt32 = 0
    public static let categoryGameMode: UInt32 = 1
}

// MARK: - Hardware State Snapshot & User-Facing State

public struct LowLatencyHardwareSnapshot: Equatable, Sendable {
    public let outputDeviceID: AudioDeviceID
    public let outputUID: String
    public let isSupported: Bool
    public let isGameModeActive: Bool
    public let hasLolaProperty: Bool
    public let isLolaSettable: Bool
    public let currentProfileRaw: UInt32?
    public let nominalSampleRate: Double
    public let outputLatencyFrames: UInt32?
    public let dynamicJitterMs: UInt32?
    public let isOutputRunning: Bool
    public let isDefaultOutput: Bool

    public init(
        outputDeviceID: AudioDeviceID,
        outputUID: String,
        isSupported: Bool,
        isGameModeActive: Bool,
        hasLolaProperty: Bool,
        isLolaSettable: Bool,
        currentProfileRaw: UInt32?,
        nominalSampleRate: Double,
        outputLatencyFrames: UInt32?,
        dynamicJitterMs: UInt32?,
        isOutputRunning: Bool,
        isDefaultOutput: Bool = true
    ) {
        self.outputDeviceID = outputDeviceID
        self.outputUID = outputUID
        self.isSupported = isSupported
        self.isGameModeActive = isGameModeActive
        self.hasLolaProperty = hasLolaProperty
        self.isLolaSettable = isLolaSettable
        self.currentProfileRaw = currentProfileRaw
        self.nominalSampleRate = nominalSampleRate
        self.outputLatencyFrames = outputLatencyFrames
        self.dynamicJitterMs = dynamicJitterMs
        self.isOutputRunning = isOutputRunning
        self.isDefaultOutput = isDefaultOutput
    }

    public var isInA2DP: Bool {
        currentProfileRaw == StereoHFPAudioProfile.a2dp.rawValue
    }

    public var isInSCO: Bool {
        currentProfileRaw == StereoHFPAudioProfile.sco.rawValue
    }

    public var halLatencyMs: Double? {
        guard let frames = outputLatencyFrames, nominalSampleRate > 0 else { return nil }
        return (Double(frames) / nominalSampleRate) * 1000.0
    }
}

/// A short system sound is also an A2DP stream. Let the driver negotiate
/// first and never fight an automatic fallback during the same playback run.
public struct LowLatencyPlaybackGate {
    public enum Action: Equatable { case idle, confirm, enable }
    private var device: AudioDeviceID?
    private var start: TimeInterval = 0
    private var settled = false
    public static let delay: TimeInterval = 1.25
    public init() {}

    public mutating func observe(deviceID: AudioDeviceID, eligible: Bool,
                                 active: Bool, now: TimeInterval) -> Action {
        guard eligible else {
            device = nil
            return .idle
        }
        if device != deviceID {
            device = deviceID
            start = now
            settled = false
        }
        if active { settled = true }
        guard !settled else { return .idle }
        guard now - start >= Self.delay else { return .confirm }
        settled = true
        return .enable
    }
}

public enum LowLatencyGameModeState: Equatable, Sendable {
    case unavailable
    case unsupported
    case off(latencyMs: Double?)
    case transitioning
    case pausedByStereoHFP
    case activeA2DPLowLatency(jitterMs: Int, halLatencyMs: Double?)

    public var isActive: Bool {
        if case .activeA2DPLowLatency = self { return true }
        return false
    }

    public var badgeText: String {
        switch self {
        case .unavailable:
            return "Unavailable"
        case .unsupported:
            return "Unsupported"
        case .off(let ms):
            if let ms, ms > 0 {
                return "\(Int(ms.rounded())) ms"
            }
            return "Off"
        case .transitioning:
            return "Switching…"
        case .pausedByStereoHFP:
            return "Paused"
        case .activeA2DPLowLatency(let jitterMs, _):
            if jitterMs <= 35 {
                return "\(jitterMs) ms AoS"
            }
            return "\(jitterMs) ms"
        }
    }

    public var detailText: String {
        switch self {
        case .unavailable:
            return "Connect AirPods Pro 3 to use Low Latency"
        case .unsupported:
            return "This audio device does not support Bluetooth Low Latency"
        case .off(let ms):
            if let ms, ms > 0 {
                return "Standard A2DP jitter buffer (\(Int(ms.rounded())) ms) · Enable for 60 ms / 30 ms AoS low-latency audio"
            }
            return "Enable for 60 ms / 30 ms AoS low-latency A2DP audio"
        case .transitioning:
            return "Switching Bluetooth Low Latency…"
        case .pausedByStereoHFP:
            return "Paused while an active call/HFP transport is running — resumes automatically in A2DP"
        case .activeA2DPLowLatency(let jitterMs, _):
            if jitterMs <= 35 {
                return "AoS Low Latency active (\(jitterMs) ms A2DP jitter buffer)"
            }
            return "Low Latency active (\(jitterMs) ms A2DP jitter buffer; promotes to 30 ms AoS during playback)"
        }
    }
}

// MARK: - Leak-Free CoreAudio C Function Pointer Listener Token

private final class LowLatencyListenerToken: @unchecked Sendable {
    private final class Context: @unchecked Sendable {
        let queue: DispatchQueue
        let block: @Sendable () -> Void
        private let lock = NSLock()
        private var invalidated = false

        init(queue: DispatchQueue, block: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.block = block
        }

        var isInvalidated: Bool {
            lock.lock(); defer { lock.unlock() }
            return invalidated
        }

        func markInvalidated() {
            lock.lock(); invalidated = true; lock.unlock()
        }
    }

    private static let registryLock = NSLock()
    private static var nextTokenID: UInt = 1
    private static var registry: [UInt: Context] = [:]

    private static let trampoline: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let id = UInt(bitPattern: clientData)
        registryLock.lock()
        let context = registry[id]
        registryLock.unlock()
        guard let context else { return noErr }
        context.queue.async {
            guard !context.isInvalidated else { return }
            context.block()
        }
        return noErr
    }

    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let tokenID: UInt
    private let lock = NSLock()
    private var invalidated = false

    static func register(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> LowLatencyListenerToken? {
        let context = Context(queue: queue, block: block)
        registryLock.lock()
        let assigned = nextTokenID
        nextTokenID &+= 1
        if nextTokenID == 0 { nextTokenID = 1 }
        registry[assigned] = context
        registryLock.unlock()

        guard let clientData = UnsafeMutableRawPointer(bitPattern: assigned) else {
            registryLock.lock(); registry.removeValue(forKey: assigned); registryLock.unlock()
            return nil
        }

        var addr = address
        guard AudioObjectAddPropertyListener(objectID, &addr, Self.trampoline, clientData) == noErr else {
            registryLock.lock(); registry.removeValue(forKey: assigned); registryLock.unlock()
            return nil
        }
        return LowLatencyListenerToken(objectID: objectID, address: address, tokenID: assigned)
    }

    private init(objectID: AudioObjectID, address: AudioObjectPropertyAddress, tokenID: UInt) {
        self.objectID = objectID
        self.address = address
        self.tokenID = tokenID
    }

    func invalidate() {
        lock.lock()
        if invalidated { lock.unlock(); return }
        invalidated = true
        lock.unlock()

        Self.registryLock.lock()
        let removed = Self.registry.removeValue(forKey: tokenID)
        Self.registryLock.unlock()
        removed?.markInvalidated()

        var addr = address
        if AudioObjectHasProperty(objectID, &addr) {
            _ = AudioObjectRemovePropertyListener(objectID, &addr, Self.trampoline, UnsafeMutableRawPointer(bitPattern: tokenID))
        }
    }

    deinit {
        invalidate()
    }
}

// MARK: - CoreAudio Hardware Helper

private enum LowLatencyHardware {
    static func allDevices() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else {
            return []
        }
        return devices
    }

    static func getUInt32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        guard objectID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func getCFString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        guard objectID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
              let retained = cfStr?.takeRetainedValue() else { return nil }
        return retained as String
    }

    static func hasProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool {
        guard objectID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectHasProperty(objectID, &addr)
    }

    static func isPropertySettable(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool {
        guard objectID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(objectID, &addr, &settable) == noErr && settable.boolValue
    }

    static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        guard deviceID != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    static func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        guard deviceID != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    @discardableResult
    static func setLowLatencyMode(_ deviceID: AudioDeviceID, enabled: Bool) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var addr = AudioObjectPropertyAddress(
            mSelector: LowLatencyBluetoothProperty.a2dpLowLatencyMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return kAudioHardwareUnknownPropertyError }
        var category: UInt32 = enabled
            ? LowLatencyBluetoothProperty.categoryGameMode
            : LowLatencyBluetoothProperty.categoryOff
        let status = AudioObjectSetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &category
        )
        NSLog("SequoiaPods LowLatency: set lola=%u on dev %u -> %d", category, deviceID, status)
        return status
    }

    static func discoverTargetAirPods(macAddress: String) -> LowLatencyHardwareSnapshot? {
        let normalizedColon = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        let normalizedDash = macAddress.replacingOccurrences(of: ":", with: "-").lowercased()
        let defaultOutputID = getUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        var fallback: LowLatencyHardwareSnapshot?

        for dev in allDevices() {
            guard (getUInt32(dev, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0,
                  let transport = getUInt32(dev, selector: kAudioDevicePropertyTransportType),
                  transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                  streamCount(dev, scope: kAudioDevicePropertyScopeOutput) > 0,
                  let uid = getCFString(dev, selector: kAudioDevicePropertyDeviceUID) else {
                continue
            }

            let llsp = getUInt32(dev, selector: LowLatencyBluetoothProperty.lowLatencySupported) == 1
            let hasLola = hasProperty(dev, selector: LowLatencyBluetoothProperty.a2dpLowLatencyMode)
            let snapshot = LowLatencyHardwareSnapshot(
                outputDeviceID: dev,
                outputUID: uid,
                isSupported: llsp || hasLola,
                isGameModeActive: getUInt32(dev, selector: LowLatencyBluetoothProperty.gameModeEnabled) == 1,
                hasLolaProperty: hasLola,
                isLolaSettable: isPropertySettable(dev, selector: LowLatencyBluetoothProperty.a2dpLowLatencyMode),
                currentProfileRaw: getUInt32(dev, selector: LowLatencyBluetoothProperty.currentAudioProfile),
                nominalSampleRate: nominalSampleRate(dev),
                outputLatencyFrames: getUInt32(dev, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput),
                dynamicJitterMs: getUInt32(dev, selector: LowLatencyBluetoothProperty.dynamicLatencyJitterMs),
                isOutputRunning: (getUInt32(dev, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0,
                isDefaultOutput: (defaultOutputID == dev)
            )

            let lowerUID = uid.lowercased()
            if !normalizedColon.isEmpty && (lowerUID.contains(normalizedColon) || lowerUID.contains(normalizedDash)) {
                return snapshot
            }
            if fallback == nil && snapshot.isSupported {
                fallback = snapshot
            }
        }
        return normalizedColon.isEmpty ? fallback : nil
    }
}

// MARK: - Game Mode Low Latency Controller

/// Controls macOS Sequoia's native Bluetooth Low Latency Game Mode (`'lola'` / `kA2DPLowLatencyMode`)
/// on AirPods Pro 3 using documented CoreAudio HAL APIs.
///
/// Verified live hardware behavior on macOS 15.8.4 + AirPods Pro 3 (FW 9B47):
/// - In A2DP (`'tacl'`), writing `'lola' = 1` triggers `bluetoothd`'s `fGameModeOn = 1` state machine,
///   dropping the AirPods jitter buffer (`'dljl'`) from 150 ms -> 60 ms immediately and promoting to
///   30 ms AoS Gaming during playback.
/// - Coexists with 48 kHz Stereo HFP (`StereoHFPController`, `'tsco'`): when Game Mode is active
///   (`'gmav' == 1`), `BTAudioHALPlugin` upgrades Stereo HFP from legacy 20 ms (`codec 129`) to
///   48 kHz 10 ms `AAC-ELD-Stereo48K-10ms` HAoS (`codec 130`, `BT_TRANSPORT_TYPE_ADVANCED`, 5.0 ms HAL latency).
@MainActor
public final class LowLatencyGameModeController: ObservableObject {
    public static let shared = LowLatencyGameModeController()

    private enum Keys {
        static let isEnabled = "sequoiapods_low_latency_game_mode_enabled"
    }

    @Published public var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.isEnabled)
            if oldValue != isEnabled {
                if isEnabled && StereoHFPController.shared.macMicActive {
                    // A later explicit Low Latency choice supersedes paused stereo.
                    StereoHFPController.shared.isEnabled = false
                }
                handleToggleChanged()
            }
        }
    }

    @Published public private(set) var state: LowLatencyGameModeState = .unavailable
    @Published public private(set) var latencyMs: Double?
    @Published public private(set) var jitterBufferMs: Int?
    @Published public private(set) var halLatencyMs: Double?
    @Published public private(set) var isSupported: Bool = false
    @Published public private(set) var isHardwareGameModeActive: Bool = false
    @Published public private(set) var isSelectedOutputDevice: Bool = false
    @Published public private(set) var coexistsWithStereoHFP: Bool = true
    @Published public private(set) var snapshot: LowLatencyHardwareSnapshot?

    public var badgeText: String { state.badgeText }
    public var detailText: String { state.detailText }

    private let defaults = UserDefaults.standard
    private let listenerQueue = DispatchQueue(label: "com.saku.SequoiaPods.lowLatency.listeners", qos: .userInitiated)

    private var targetMacAddress: String = ""
    private var observedDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var systemListeners: [LowLatencyListenerToken] = []
    private var deviceListeners: [LowLatencyListenerToken] = []
    private var followUpWorkItems: [DispatchWorkItem] = []

    private var isTransitioning = false
    private var transitionGeneration: UInt64 = 0
    private var transitionTimeoutWorkItem: DispatchWorkItem?
    private var pendingDesiredState: Bool?
    private var lastObservedOutputRunning = false
    private var playbackGate = LowLatencyPlaybackGate()
    private var playbackCheck: Task<Void, Never>?
    private var playbackDevice: AudioDeviceID?

    private func resetPlaybackCheck() {
        playbackCheck?.cancel()
        playbackCheck = nil
        playbackDevice = nil
        playbackGate = LowLatencyPlaybackGate()
    }
    private var lastLolaWriteValue: Bool?
    private var lastLolaWriteUptime: TimeInterval = -.infinity

    private init() {
        let savedEnabled = (defaults.object(forKey: Keys.isEnabled) as? Bool) ?? false
        let stereoHFPSavedEnabled = (defaults.object(forKey: "SequoiaPods.StereoHFP.isEnabled") as? Bool) ?? false
        if savedEnabled && stereoHFPSavedEnabled {
            // Resolve any legacy persisted overlap in favor of Stereo Call Audio so neither races on launch.
            self.isEnabled = false
            defaults.set(false, forKey: Keys.isEnabled)
        } else {
            self.isEnabled = savedEnabled
        }
        installSystemListeners()
        refresh()
    }

    public func configure(macAddress: String) {
        let normalized = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        let changed = (normalized != targetMacAddress)
        targetMacAddress = normalized
        if changed || snapshot == nil {
            refresh()
        }
    }

    public func refresh() {
        let snap = LowLatencyHardware.discoverTargetAirPods(macAddress: targetMacAddress)
        applySnapshot(snap)
    }

    /// Clean teardown on app quit: releases CoreAudio listeners and resets `'lola' = 0` on live hardware.
    public func shutdownForTermination() {
        cancelFollowUps()
        resetPlaybackCheck()
        if let liveSnap = LowLatencyHardware.discoverTargetAirPods(macAddress: targetMacAddress) ?? snapshot,
           (isEnabled || liveSnap.isGameModeActive),
           liveSnap.isInA2DP,
           liveSnap.isLolaSettable {
            _ = LowLatencyHardware.setLowLatencyMode(liveSnap.outputDeviceID, enabled: false)
        }
        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        systemListeners.forEach { $0.invalidate() }
        systemListeners.removeAll()
    }

    // MARK: - State Application & Hardware Sync

    private func applySnapshot(_ snap: LowLatencyHardwareSnapshot?) {
        let previousRunning = lastObservedOutputRunning
        snapshot = snap
        observeDeviceListeners(snap?.outputDeviceID ?? kAudioObjectUnknown)

        guard let snap else {
            isSupported = false
            isHardwareGameModeActive = false
            isSelectedOutputDevice = false
            jitterBufferMs = nil
            halLatencyMs = nil
            latencyMs = nil
            lastObservedOutputRunning = false
            resetPlaybackCheck()
            pendingDesiredState = nil
            cancelTransitionTimeout()
            isTransitioning = false
            state = .unavailable
            return
        }

        isSupported = snap.isSupported
        isHardwareGameModeActive = snap.isGameModeActive
        isSelectedOutputDevice = snap.isDefaultOutput || snap.isOutputRunning
        jitterBufferMs = snap.dynamicJitterMs.map { Int($0) }
        halLatencyMs = snap.halLatencyMs
        lastObservedOutputRunning = snap.isOutputRunning

        if snap.isInA2DP, let jitter = snap.dynamicJitterMs {
            latencyMs = Double(jitter)
        } else {
            latencyMs = snap.halLatencyMs
        }

        // If playback just started while A2DP Game Mode is active, schedule bounded refreshes
        // so we observe bluetoothd's automatic 60 ms -> 30 ms AoS promotion without polling.
        if snap.isInA2DP && snap.isGameModeActive && snap.isOutputRunning && !previousRunning {
            scheduleFollowUpRefreshes(delays: [0.5, 1.5, 3.0])
        }

        let eligible = isEnabled && snap.isSupported && snap.isInA2DP && snap.isLolaSettable
            && snap.isOutputRunning && !targetMacAddress.isEmpty && !isTransitioning
            && pendingDesiredState == nil && !StereoHFPController.shared.isEnabled
        if !eligible || playbackDevice != snap.outputDeviceID {
            resetPlaybackCheck()
            if eligible { playbackDevice = snap.outputDeviceID }
        }
        let action = playbackGate.observe(deviceID: snap.outputDeviceID, eligible: eligible,
                                          active: snap.isGameModeActive, now: ProcessInfo.processInfo.systemUptime)
        if action == .confirm && playbackCheck == nil {
            playbackCheck = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(LowLatencyPlaybackGate.delay)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.playbackCheck = nil
                self.refresh() // Re-read route, output activity and mode before writing.
            }
        }

        // Immediately complete any pending toggle as soon as A2DP ('tacl') with settable 'lola' arrives,
        // without waiting out the safety timeout.
        if snap.isSupported {
            let stereoHFPActive = StereoHFPController.shared.isEnabled
            if snap.isInA2DP && snap.isLolaSettable {
                if let pending = pendingDesiredState {
                    if !pending || !stereoHFPActive {
                        pendingDesiredState = nil
                        cancelTransitionTimeout()
                        isTransitioning = false
                        applyHardwareLola(deviceID: snap.outputDeviceID, enabled: pending)
                        return
                    }
                }
                if action == .enable {
                    applyHardwareLola(deviceID: snap.outputDeviceID, enabled: true)
                    return
                }
                // Jitter is telemetry, not a command. It can remain low after playback stops.
                if !isTransitioning && !isEnabled && snap.isGameModeActive && !targetMacAddress.isEmpty
                    && (lastLolaWriteValue != false || ProcessInfo.processInfo.systemUptime - lastLolaWriteUptime > 5) {
                    applyHardwareLola(deviceID: snap.outputDeviceID, enabled: false)
                    return
                }
            } else if !isTransitioning && snap.isInSCO && snap.isGameModeActive && !snap.isOutputRunning {
                // Never leave gmav=1 active inside Stereo HFP (tsco) — forces bitcrunched 10ms HAoS codec 130.
                // Briefly bounce through A2DP when idle to clear lola=0 cleanly.
                let deviceID = snap.outputDeviceID
                let gen = beginTransition(timeout: 2.0)
                let bounced = StereoHFPController.shared.performBriefA2DPBounce { [weak self] in
                    guard let self, self.transitionGeneration == gen else { return }
                    _ = LowLatencyHardware.setLowLatencyMode(deviceID, enabled: false)
                    self.finishTransition()
                    self.pendingDesiredState = nil
                    self.scheduleFollowUpRefreshes(delays: [0.3, 0.9])
                }
                if !bounced {
                    finishTransition()
                } else {
                    return
                }
            }
        }

        recomputeState(snap)
    }

    private func handleToggleChanged() {
        cancelFollowUps()
        resetPlaybackCheck()
        finishTransition()
        pendingDesiredState = nil
        let desired = isEnabled

        guard let snap = LowLatencyHardware.discoverTargetAirPods(macAddress: targetMacAddress) else {
            applySnapshot(nil)
            return
        }

        snapshot = snap
        observeDeviceListeners(snap.outputDeviceID)

        guard snap.isSupported else {
            recomputeState(snap)
            return
        }

        // Turning ON Low Latency while Stereo Call Audio is active or SCO is still releasing:
        // cleanly turn Stereo Call Audio OFF and wait dynamically for A2DP ('tacl') to appear,
        // applying 'lola' = 1 the instant the CoreAudio profile listener reports 'tacl'.
        if desired && (StereoHFPController.shared.isEnabled || snap.isInSCO || !snap.isLolaSettable) {
            pendingDesiredState = true
            _ = beginTransition(timeout: 1.8)
            if StereoHFPController.shared.isEnabled {
                StereoHFPController.shared.isEnabled = false
            }
            scheduleFollowUpRefreshes(delays: [0.15, 0.35, 0.70, 1.25])
            return
        }

        // Already matches hardware state.
        if snap.isGameModeActive == desired && (desired || !snap.isInA2DP) {
            recomputeState(snap)
            return
        }

        // Fast path: A2DP ('tacl') exposes settable 'lola' directly.
        if snap.isInA2DP && snap.isLolaSettable {
            applyHardwareLola(deviceID: snap.outputDeviceID, enabled: desired)
            return
        }

        // Turning OFF while stuck in 'tsco' with gmav=1: bounce through A2DP to clear lola=0.
        if !desired && snap.isInSCO && snap.isGameModeActive {
            let deviceID = snap.outputDeviceID
            let gen = beginTransition(timeout: 2.0)
            let bounced = StereoHFPController.shared.performBriefA2DPBounce { [weak self] in
                guard let self, self.transitionGeneration == gen else { return }
                _ = LowLatencyHardware.setLowLatencyMode(deviceID, enabled: false)
                self.resetPlaybackCheck()
                self.finishTransition()
                self.scheduleFollowUpRefreshes(delays: [0.3, 0.9])
            }
            if !bounced {
                finishTransition()
                pendingDesiredState = false
                recomputeState(snap)
            }
            return
        }

        recomputeState(snap)
    }

    @discardableResult
    private func beginTransition(timeout: TimeInterval) -> UInt64 {
        transitionGeneration &+= 1
        let gen = transitionGeneration
        isTransitioning = true
        state = .transitioning
        cancelTransitionTimeout()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.transitionGeneration == gen else { return }
                self.isTransitioning = false
                self.transitionTimeoutWorkItem = nil
                self.refresh()
            }
        }
        transitionTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
        return gen
    }

    private func finishTransition() {
        transitionGeneration &+= 1
        cancelTransitionTimeout()
        isTransitioning = false
    }

    private func cancelTransitionTimeout() {
        transitionTimeoutWorkItem?.cancel()
        transitionTimeoutWorkItem = nil
    }

    private func applyHardwareLola(deviceID: AudioDeviceID, enabled: Bool) {
        lastLolaWriteValue = enabled
        lastLolaWriteUptime = ProcessInfo.processInfo.systemUptime
        // A failed write must not enqueue itself again on every confirmation.
        _ = LowLatencyHardware.setLowLatencyMode(deviceID, enabled: enabled)
        if enabled, snapshot?.isOutputRunning == true {
            playbackDevice = deviceID
            _ = playbackGate.observe(deviceID: deviceID, eligible: true, active: true,
                                     now: lastLolaWriteUptime)
        }
        // Re-read immediately and schedule bounded confirmations for bluetoothd's
        // async jitter buffer transition (150 -> 60 -> 30 ms AoS, or 30 -> 60 -> 150 ms).
        if let updated = LowLatencyHardware.discoverTargetAirPods(macAddress: targetMacAddress) {
            snapshot = updated
            isSupported = updated.isSupported
            isHardwareGameModeActive = updated.isGameModeActive
            isSelectedOutputDevice = updated.isDefaultOutput || updated.isOutputRunning
            jitterBufferMs = updated.dynamicJitterMs.map { Int($0) }
            halLatencyMs = updated.halLatencyMs
            if updated.isInA2DP, let jitter = updated.dynamicJitterMs {
                latencyMs = Double(jitter)
            } else {
                latencyMs = updated.halLatencyMs
            }
            recomputeState(updated)
        }
        scheduleFollowUpRefreshes(delays: [0.18, 0.55, 1.3, 2.5])
    }

    private func recomputeState(_ snap: LowLatencyHardwareSnapshot) {
        guard snap.isSupported else {
            state = .unsupported
            return
        }
        if isTransitioning {
            state = .transitioning
            return
        }
        if snap.isInSCO {
            state = isEnabled ? .pausedByStereoHFP : .off(latencyMs: nil)
            return
        }
        let awaitingRecentWrite = (ProcessInfo.processInfo.systemUptime - lastLolaWriteUptime) < 0.45
            && lastLolaWriteValue == isEnabled
            && snap.isGameModeActive != isEnabled
        if awaitingRecentWrite {
            state = .transitioning
            return
        }
        if snap.isGameModeActive {
            let rawJitter = snap.dynamicJitterMs.map { Int($0) } ?? 60
            // Never display stale 150 ms in green while Game Mode is active.
            let activeJitter = rawJitter > 60 ? 60 : rawJitter
            state = .activeA2DPLowLatency(jitterMs: activeJitter, halLatencyMs: snap.halLatencyMs)
        } else {
            // Standard A2DP baseline is 150 ms; bluetoothd can leave 'dljl' stale at 60 ms
            // while idle or when another output device is selected, so never show yellow "60 ms".
            let rawMs = snap.dynamicJitterMs.map { Double($0) } ?? 150.0
            let baselineMs = max(150.0, rawMs)
            state = .off(latencyMs: baselineMs)
        }
    }

    private func scheduleFollowUpRefreshes(delays: [TimeInterval]) {
        cancelFollowUps()
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            followUpWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func cancelFollowUps() {
        followUpWorkItems.forEach { $0.cancel() }
        followUpWorkItems.removeAll()
    }

    // MARK: - CoreAudio Listeners

    private func installSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            let addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let token = LowLatencyListenerToken.register(objectID: sysObj, address: addr, queue: listenerQueue, block: { [weak self] in
                Task { @MainActor [weak self] in self?.refresh() }
            }) {
                systemListeners.append(token)
            }
        }
    }

    private func observeDeviceListeners(_ deviceID: AudioDeviceID) {
        if deviceID == observedDeviceID { return }
        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        observedDeviceID = deviceID

        guard deviceID != kAudioObjectUnknown else { return }

        let globalSelectors: [AudioObjectPropertySelector] = [
            LowLatencyBluetoothProperty.currentAudioProfile,
            LowLatencyBluetoothProperty.gameModeEnabled,
            LowLatencyBluetoothProperty.lowLatencySupported,
            LowLatencyBluetoothProperty.dynamicLatencyJitterMs,
            kAudioDevicePropertyNominalSampleRate,
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioDevicePropertyDeviceIsAlive
        ]
        for sel in globalSelectors {
            let addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let token = LowLatencyListenerToken.register(objectID: deviceID, address: addr, queue: listenerQueue, block: { [weak self] in
                Task { @MainActor [weak self] in self?.refresh() }
            }) {
                deviceListeners.append(token)
            }
        }

        let latencyAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if let token = LowLatencyListenerToken.register(objectID: deviceID, address: latencyAddr, queue: listenerQueue, block: { [weak self] in
            Task { @MainActor [weak self] in self?.refresh() }
        }) {
            deviceListeners.append(token)
        }
    }
}
