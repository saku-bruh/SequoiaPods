// Stereo HFP (48 kHz High Stereo Mic) & Instant Mic engine for AirPods Pro 3 on macOS Sequoia.
// Adapted from Airband (https://tangled.org/kaeden.codes/airband)
// Copyright (c) 2026 Kaeden Murphy — MIT License.

import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.hid

// MARK: - BTAudioHALPlugin CoreAudio Selectors & Profiles

public enum StereoHFPBluetoothProperty {
    /// `'shsp'` — kBluetoothAudioDevicePropertyStereoHFPSupported (UInt32: 0 or 1)
    public static let stereoHFPSupported: AudioObjectPropertySelector = 0x7368_7370
    /// `'shal'` — kBluetoothAudioDevicePropertyStereoHFPAllowed (UInt32: 0 or 1; 0 while BT HID blocks Stereo HFP)
    public static let stereoHFPAllowed: AudioObjectPropertySelector = 0x7368_616C
    /// `'shen'` — kBluetoothAudioDevicePropertyStereoHFPEnabled (UInt32: 0 or 1)
    public static let stereoHFPEnabled: AudioObjectPropertySelector = 0x7368_656E
    /// `'btfo'` — kBluetoothAudioDevicePropertyFormat (CFDictionary { "kBluetoothAudioDevicePropertyFormat": NSNumber(UInt32) })
    public static let format: AudioObjectPropertySelector = 0x6274_666F
    /// `'avcp'` — kBluetoothAudioDevicePropertyCurrentAudioProfile (UInt32 FourCC)
    public static let currentAudioProfile: AudioObjectPropertySelector = 0x6176_6370

    public static let formatDictKey = "kBluetoothAudioDevicePropertyFormat"
    public static let formatA2DP: UInt32 = 0
    public static let formatStereoHFP: UInt32 = 1
}

public enum StereoHFPAudioProfile: UInt32, Equatable, Sendable {
    case a2dp             = 0x7461_636C // 'tacl' A2DP output-only stereo
    case sco              = 0x7473_636F // 'tsco' SCO / Stereo HFP bidirectional
    case leAudio          = 0x746C_6561 // 'tlea' LE Audio
    case leConnectedAudio = 0x6C65_6361 // 'leca' LE Connected Audio
    case routedElsewhere  = 0x686E_6574 // 'hnet' Another Apple device owns the audio route

    public var displayName: String {
        switch self {
        case .a2dp: return "Normal Audio (A2DP)"
        case .sco: return "Stereo HFP"
        case .leAudio: return "LE Audio"
        case .leConnectedAudio: return "LE Connected"
        case .routedElsewhere: return "Another Device"
        }
    }
}

public struct StereoHFPHeadsetSnapshot: Equatable, Sendable {
    public let outputDeviceID: AudioDeviceID
    public let inputDeviceID: AudioDeviceID?
    public let name: String
    public let outputUID: String
    public let stereoHFPSupported: Bool
    public let stereoHFPAllowed: Bool?
    public let formatSettable: Bool
    public let currentProfileRaw: UInt32?
    public let nominalSampleRate: Double
    public let isOutputRunning: Bool
    public let isInputRunning: Bool

    public init(
        outputDeviceID: AudioDeviceID,
        inputDeviceID: AudioDeviceID?,
        name: String,
        outputUID: String,
        stereoHFPSupported: Bool,
        stereoHFPAllowed: Bool?,
        formatSettable: Bool,
        currentProfileRaw: UInt32?,
        nominalSampleRate: Double,
        isOutputRunning: Bool,
        isInputRunning: Bool
    ) {
        self.outputDeviceID = outputDeviceID
        self.inputDeviceID = inputDeviceID
        self.name = name
        self.outputUID = outputUID
        self.stereoHFPSupported = stereoHFPSupported
        self.stereoHFPAllowed = stereoHFPAllowed
        self.formatSettable = formatSettable
        self.currentProfileRaw = currentProfileRaw
        self.nominalSampleRate = nominalSampleRate
        self.isOutputRunning = isOutputRunning
        self.isInputRunning = isInputRunning
    }

    public var isBlockedByHID: Bool {
        stereoHFPSupported && stereoHFPAllowed == false
    }

    public var canUseStereoHFP: Bool {
        stereoHFPSupported && formatSettable && !isBlockedByHID
    }

    public var isInSCO: Bool {
        currentProfileRaw == StereoHFPAudioProfile.sco.rawValue
    }

    public var isInA2DP: Bool {
        currentProfileRaw == StereoHFPAudioProfile.a2dp.rawValue
    }

    public var isRoutedElsewhere: Bool {
        // Never treat AirPods as routed to another Apple device while audio or mic is actively
        // running on this Mac; BTAudioHALPlugin can transiently report 'hnet' during profile/AACP swaps.
        currentProfileRaw == StereoHFPAudioProfile.routedElsewhere.rawValue
            && !isOutputRunning
            && !isInputRunning
    }

    public var isDegradedMono: Bool {
        isInSCO && nominalSampleRate > 0 && nominalSampleRate <= 16_000.0
    }

    public var isLowStereo: Bool {
        isInSCO && nominalSampleRate > 16_000.0 && nominalSampleRate < 44_100.0
    }

    public var isHighStereo: Bool {
        isInSCO && nominalSampleRate >= 44_100.0
    }

    public var formattedSampleRate: String {
        guard nominalSampleRate > 0 else { return "—" }
        let khz = nominalSampleRate / 1000.0
        if abs(khz.rounded() - khz) < 0.05 {
            return String(format: "%.0f kHz", khz)
        }
        return String(format: "%.1f kHz", khz)
    }
}

// MARK: - User-Facing State & Presets

public enum StereoHFPModeState: Equatable, Sendable {
    case off
    case unavailable
    case enabling
    case disabling
    case activeHighStereo
    case activeLowOrDegraded(sampleRate: Double)
    case pendingMicReset
    case pendingAudioPause
    case waitingForOtherDevice
    case pausedForIdleOrLock(reason: String)
    case blockedByBluetoothHID(devices: [String])

    public var badgeText: String {
        switch self {
        case .off: return "24 kHz"
        case .unavailable: return "Unavailable"
        case .enabling: return "Switching…"
        case .disabling: return "Turning Off…"
        case .activeHighStereo: return "48 kHz"
        case .activeLowOrDegraded(let rate):
            if rate > 0 && rate <= 16_000 { return "16 kHz Mono" }
            if rate > 0 { return "\(Int((rate / 1000.0).rounded())) kHz" }
            return "Active"
        case .pendingMicReset: return "Mic Busy"
        case .pendingAudioPause: return "Pause Audio"
        case .waitingForOtherDevice: return "Other Device"
        case .pausedForIdleOrLock(let reason): return "Paused (\(reason))"
        case .blockedByBluetoothHID: return "BT HID Block"
        }
    }

    public var detailText: String {
        switch self {
        case .off: return "Auto 24 kHz stereo calls (mono mic) · Enable for 48 kHz stereo output while mic is active"
        case .unavailable: return "Connect AirPods Pro 3 to use Stereo Call Audio"
        case .enabling: return "Switching to 48 kHz Stereo Call Audio…"
        case .disabling: return "Returning to Normal Audio (A2DP)…"
        case .activeHighStereo: return "48 kHz stereo output active during calls"
        case .activeLowOrDegraded(let rate):
            if rate > 0 && rate <= 16_000 {
                return "16 kHz Mono — disconnect Bluetooth keyboard/mouse for 48 kHz"
            }
            return "\(Int((rate / 1000.0).rounded())) kHz Low Stereo — pause audio briefly for 48 kHz"
        case .pendingMicReset: return "Waiting for current mic session to finish…"
        case .pendingAudioPause: return "Pause playback briefly to upgrade to 48 kHz"
        case .waitingForOtherDevice: return "Audio routed to another Apple device"
        case .pausedForIdleOrLock(let reason): return "Paused (\(reason)) to save battery"
        case .blockedByBluetoothHID(let devices):
            if devices.isEmpty {
                return "Blocked by connected Bluetooth keyboard/mouse"
            }
            return "Blocked by \(devices.joined(separator: ", "))"
        }
    }

    public var isTransitioning: Bool {
        switch self {
        case .enabling, .disabling: return true
        default: return false
        }
    }

    public var isActivelyHighStereo: Bool {
        if case .activeHighStereo = self { return true }
        return false
    }
}

public enum StereoHFPPreset: String, CaseIterable, Identifiable, Sendable {
    case balanced
    case alwaysReady
    case batterySaver

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .balanced: return "Balanced"
        case .alwaysReady: return "Always Ready"
        case .batterySaver: return "Battery Saver"
        }
    }

    public var summary: String {
        switch self {
        case .balanced: return "Returns to Normal Audio after 10 min away or on sleep."
        case .alwaysReady: return "Stays in 48 kHz High Stereo whenever your Mac is awake."
        case .batterySaver: return "Returns to Normal Audio 15 min after mic use for best battery."
        }
    }
}

public enum StereoHFPIdlePauseMode: String, Sendable {
    case off
    case userActivity
    case micActivity
}

// MARK: - Universal Now Playing Recovery (SCO → A2DP Stalls Across All Apps)

/// Works around macOS CoreAudio's `BTAudioXpcConnection::SendStartMsg null values` bug
/// when an AirPods microphone session exits (`tsco` → `tacl`), which leaves Apple Music,
/// Spotify, browsers, and other Now Playing apps stuck in `playing` with silent output
/// until paused and resumed. Uses `MediaRemote` (no per-app Automation prompts).
public enum MediaRemotePlaybackRecovery {
    private static let kMRPlay: UInt32 = 0
    private static let kMRPause: UInt32 = 1

    private static let handle: UnsafeMutableRawPointer? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY) else {
            return nil
        }
        // Register once so mediaremoted pushes live Now Playing state to this process
        // instead of returning a stale cached false on the first query.
        if let sym = dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications") {
            typealias RegisterFn = @convention(c) (DispatchQueue) -> Void
            let register = unsafeBitCast(sym, to: RegisterFn.self)
            register(DispatchQueue.main)
        }
        return h
    }()

    private typealias GetIsPlayingFn = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
    private typealias SendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool

    private static let getIsPlayingFn: GetIsPlayingFn? = {
        guard let handle, let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") else { return nil }
        return unsafeBitCast(sym, to: GetIsPlayingFn.self)
    }()

    private static let sendCommandFn: SendCommandFn? = {
        guard let handle, let sym = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(sym, to: SendCommandFn.self)
    }()

    public static func shouldTriggerRecovery(
        previousProfileRaw: UInt32?,
        newProfileRaw: UInt32?,
        previousInputRunning: Bool,
        newInputRunning: Bool,
        isAirPodsDefaultOutput: Bool,
        isStereoCallTransitioning: Bool,
        isExternalMicActive: Bool,
        secondsSinceLastRecovery: TimeInterval
    ) -> Bool {
        guard isAirPodsDefaultOutput,
              !isStereoCallTransitioning,
              !isExternalMicActive,
              secondsSinceLastRecovery >= 3.0 else {
            return false
        }
        let leftSCO = (previousProfileRaw == StereoHFPAudioProfile.sco.rawValue)
            && (newProfileRaw == StereoHFPAudioProfile.a2dp.rawValue)
        let micEndedOnA2DP = previousInputRunning && !newInputRunning
            && (newProfileRaw == StereoHFPAudioProfile.a2dp.rawValue)
        return leftSCO || micEndedOnA2DP
    }

    /// Returns bundle IDs of processes actively outputting audio via CoreAudio's public
    /// `kAudioHardwarePropertyProcessObjectList`. Unlike `MRMediaRemoteGetNowPlayingApplicationIsPlaying`
    /// (which macOS 15.4+ returns as `false` for third-party ad-hoc signed apps), this works
    /// reliably across all apps (Apple Music, Spotify, browsers, Podcasts, VLC, etc.).
    public static func activeOutputBundleIDs(excludingBundleIDs: Set<String> = ["com.saku.AirPodsPro3Sequoia"]) -> Set<String> {
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var procs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size, &procs) == noErr else {
            return []
        }

        var active: Set<String> = []
        for p in procs where p != 0 {
            guard StereoHFPHardware.getUInt32(p, selector: kAudioProcessPropertyIsRunningOutput) == 1 else { continue }
            if let bid = StereoHFPHardware.getCFString(p, selector: kAudioProcessPropertyBundleID), !bid.isEmpty {
                if !excludingBundleIDs.contains(bid) {
                    active.insert(bid)
                }
            }
        }
        return active
    }

    public static func queryIsNowPlaying(completion: @escaping @Sendable (Bool) -> Void) {
        // Prefer public CoreAudio active-output check because macOS 15.4+ blocks third-party
        // ad-hoc signed apps from reading MRMediaRemoteGetNowPlayingApplicationIsPlaying.
        if !activeOutputBundleIDs().isEmpty {
            completion(true)
            return
        }
        guard let getIsPlayingFn else {
            completion(false)
            return
        }
        getIsPlayingFn(DispatchQueue.main) { playing in
            completion(playing)
        }
    }

    @discardableResult
    public static func sendPause() -> Bool {
        guard let sendCommandFn else { return false }
        return sendCommandFn(kMRPause, nil)
    }

    @discardableResult
    public static func sendPlay() -> Bool {
        guard let sendCommandFn else { return false }
        return sendCommandFn(kMRPlay, nil)
    }
}

// MARK: - Bluetooth HID Blocker Detection (IORegistry, Zero Extra Permissions)

public struct StereoHFPHIDDeviceRecord: Equatable, Sendable {
    public var product: String?
    public var transport: String?
    public var primaryUsagePage: Int?
    public var primaryUsage: Int?

    public init(product: String?, transport: String?, primaryUsagePage: Int?, primaryUsage: Int?) {
        self.product = product
        self.transport = transport
        self.primaryUsagePage = primaryUsagePage
        self.primaryUsage = primaryUsage
    }
}

public enum StereoHFPBluetoothHID {
    private static let genericDesktopUsages: Set<Int> = [
        kHIDUsage_GD_Pointer, kHIDUsage_GD_Mouse, kHIDUsage_GD_Joystick,
        kHIDUsage_GD_GamePad, kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad
    ]

    public static func connectedDeviceNames(from records: [StereoHFPHIDDeviceRecord]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for record in records where isBluetoothInputDevice(record) {
            guard let name = record.product?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                continue
            }
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    public static func isBluetoothInputDevice(_ record: StereoHFPHIDDeviceRecord) -> Bool {
        guard let transport = record.transport,
              transport.lowercased().contains("bluetooth"),
              let page = record.primaryUsagePage else {
            return false
        }
        if page == kHIDPage_Digitizer { return true }
        guard page == kHIDPage_GenericDesktop, let usage = record.primaryUsage else { return false }
        return genericDesktopUsages.contains(usage)
    }

    static func queryConnectedBluetoothHIDNames() -> [String] {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator)
        guard result == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var records: [StereoHFPHIDDeviceRecord] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let prop: (String) -> Any? = { key in
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            records.append(StereoHFPHIDDeviceRecord(
                product: prop(kIOHIDProductKey) as? String,
                transport: prop(kIOHIDTransportKey) as? String,
                primaryUsagePage: (prop(kIOHIDPrimaryUsagePageKey) as? NSNumber)?.intValue,
                primaryUsage: (prop(kIOHIDPrimaryUsageKey) as? NSNumber)?.intValue
            ))
        }
        return connectedDeviceNames(from: records)
    }
}

// MARK: - Leak-Free CoreAudio C Function Pointer Listener Token

private final class StereoHFPListenerToken: @unchecked Sendable {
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
    ) -> StereoHFPListenerToken? {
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
        return StereoHFPListenerToken(objectID: objectID, address: address, tokenID: assigned)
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

private enum StereoHFPHardware {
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

    static func getUInt32(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        guard objectID != 0 else { return nil }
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

    static func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    static func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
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

    static func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] {
        guard deviceID != 0 else { return [] }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyRelatedDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devs = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &devs) == noErr ? devs : []
    }

    static func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: StereoHFPBluetoothProperty.format,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr && settable.boolValue
    }

    static func currentProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        getUInt32(deviceID, selector: StereoHFPBluetoothProperty.currentAudioProfile)
    }

    /// Returns `true` only when `avcp == 'hnet'` AND the AirPods are neither actively running audio
    /// nor selected as this Mac's default output device (preventing false "Other Device" states during
    /// transient profile/AACP switches while the user is actively using AirPods on this Mac).
    static func isTrulyRoutedElsewhere(_ outputID: AudioDeviceID, profile: UInt32?) -> Bool {
        guard profile == StereoHFPAudioProfile.routedElsewhere.rawValue else { return false }
        if isRunningSomewhere(outputID) { return false }
        let defOut = getUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        if defOut == outputID { return false }
        return true
    }

    @discardableResult
    static func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var addr = AudioObjectPropertyAddress(
            mSelector: StereoHFPBluetoothProperty.format,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let dict: CFDictionary = [StereoHFPBluetoothProperty.formatDictKey: NSNumber(value: format)] as NSDictionary
        var rawRef = Unmanaged.passUnretained(dict)
        let status = withExtendedLifetime(dict) {
            withUnsafePointer(to: &rawRef) { ptr in
                AudioObjectSetPropertyData(
                    deviceID,
                    &addr,
                    0,
                    nil,
                    UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size),
                    ptr
                )
            }
        }
        NSLog("SequoiaPods StereoHFP: set btfo=%u on dev %u -> %d", format, deviceID, status)
        return status
    }

    static func isExternalMicActive(excludingPID: pid_t) -> Bool {
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size) == noErr,
              size > 0 else { return false }
        var processIDs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &size, &processIDs) == noErr else {
            return false
        }

        for procID in processIDs where procID != 0 {
            guard getUInt32(procID, selector: kAudioProcessPropertyIsRunningInput) == 1 else { continue }
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(procID, &pidAddr, 0, nil, &pidSize, &pid) == noErr,
               pid == excludingPID {
                continue
            }
            if let bid = getCFString(procID, selector: kAudioProcessPropertyBundleID),
               bid == "com.apple.CoreSpeech" {
                continue
            }
            return true
        }
        return false
    }

    // MARK: Volume & Balance Helpers

    static func getVirtualMainVolume(_ deviceID: AudioDeviceID) -> Float? {
        guard deviceID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &addr) {
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
        if let main = getChannelVolume(deviceID, element: kAudioObjectPropertyElementMain) { return main }
        if let l = getChannelVolume(deviceID, element: 1), let r = getChannelVolume(deviceID, element: 2) {
            return (l + r) * 0.5
        }
        return nil
    }

    static func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        guard deviceID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr && settable.boolValue
    }

    static func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? {
        guard deviceID != 0 else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr ? vol : nil
    }

    static func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        var val = Float32(min(max(volume, 0), 1))
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val)
    }

    static func setVirtualMainVolume(_ deviceID: AudioDeviceID, volume: Float) -> OSStatus {
        guard deviceID != 0 else { return kAudioHardwareBadDeviceError }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = Float32(min(max(volume, 0), 1))
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val)
    }

    /// Profile-guarded centered stereo output volume setter (writes explicit L & R with rollback so balance stays centered).
    @discardableResult
    static func setBalancedOutputVolume(_ deviceID: AudioDeviceID, volume: Float, expectedProfile: UInt32?) -> Bool {
        guard deviceID != 0 else { return false }
        let clamped = min(max(volume, 0), 1)
        func matches() -> Bool {
            guard let expected = expectedProfile else { return true }
            return currentProfile(deviceID) == expected
        }

        if hasSettableVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            guard matches() else { return false }
            return setChannelVolume(deviceID, element: kAudioObjectPropertyElementMain, volume: clamped) == noErr
        }

        if hasSettableVolume(deviceID, element: 1) && hasSettableVolume(deviceID, element: 2),
           let priorLeft = getChannelVolume(deviceID, element: 1),
           getChannelVolume(deviceID, element: 2) != nil {
            guard matches(), setChannelVolume(deviceID, element: 1, volume: clamped) == noErr else { return false }
            let rightOK = matches() && (setChannelVolume(deviceID, element: 2, volume: clamped) == noErr)
            if !rightOK {
                if matches() { _ = setChannelVolume(deviceID, element: 1, volume: priorLeft) }
                return false
            }
            return true
        }

        guard matches() else { return false }
        return setVirtualMainVolume(deviceID, volume: clamped) == noErr
    }

    static func isBalanceCentered(_ deviceID: AudioDeviceID) -> Bool {
        guard let l = getChannelVolume(deviceID, element: 1),
              let r = getChannelVolume(deviceID, element: 2) else { return true }
        return abs(l - r) <= 0.015
    }

    static func rebalanceIfDrifted(_ deviceID: AudioDeviceID, expectedProfile: UInt32?, preferredVolume: Float?) {
        guard deviceID != 0, isAlive(deviceID) else { return }
        if let expected = expectedProfile, currentProfile(deviceID) != expected { return }
        guard let l = getChannelVolume(deviceID, element: 1),
              let r = getChannelVolume(deviceID, element: 2),
              abs(l - r) > 0.005 else { return }
        let target = min(max(preferredVolume ?? max(l, r), 0), 1)
        _ = setBalancedOutputVolume(deviceID, volume: target, expectedProfile: expectedProfile)
    }

    // MARK: Target AirPods Pro 3 Discovery

    static func discoverTargetAirPods(macAddress: String) -> StereoHFPHeadsetSnapshot? {
        let devices = allDevices()
        var byUID: [String: AudioDeviceID] = [:]
        for dev in devices {
            if let uid = getCFString(dev, selector: kAudioDevicePropertyDeviceUID) {
                byUID[uid] = dev
            }
        }

        let normalizedColon = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        let normalizedDash = macAddress.replacingOccurrences(of: ":", with: "-").lowercased()

        var fallbackCandidate: StereoHFPHeadsetSnapshot?

        for dev in devices {
            guard isAlive(dev),
                  let transport = getUInt32(dev, selector: kAudioDevicePropertyTransportType),
                  transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                  streamCount(dev, scope: kAudioDevicePropertyScopeOutput) > 0,
                  let uid = getCFString(dev, selector: kAudioDevicePropertyDeviceUID) else {
                continue
            }

            let inputID = findPairedInputDevice(outputDeviceID: dev, outputUID: uid, byUID: byUID)
            let snapshot = StereoHFPHeadsetSnapshot(
                outputDeviceID: dev,
                inputDeviceID: inputID,
                name: getCFString(dev, selector: kAudioObjectPropertyName) ?? "AirPods Pro 3",
                outputUID: uid,
                stereoHFPSupported: getUInt32(dev, selector: StereoHFPBluetoothProperty.stereoHFPSupported) == 1,
                stereoHFPAllowed: getUInt32(dev, selector: StereoHFPBluetoothProperty.stereoHFPAllowed).map { $0 == 1 },
                formatSettable: isFormatSettable(dev),
                currentProfileRaw: currentProfile(dev),
                nominalSampleRate: nominalSampleRate(dev),
                isOutputRunning: isRunningSomewhere(dev),
                isInputRunning: inputID.map { isRunningSomewhere($0) } ?? false
            )

            let lowerUID = uid.lowercased()
            if !normalizedColon.isEmpty && (lowerUID.contains(normalizedColon) || lowerUID.contains(normalizedDash)) {
                return snapshot
            }
            if fallbackCandidate == nil && snapshot.stereoHFPSupported {
                fallbackCandidate = snapshot
            }
        }
        return normalizedColon.isEmpty ? fallbackCandidate : nil
    }

    private static func findPairedInputDevice(
        outputDeviceID: AudioDeviceID,
        outputUID: String,
        byUID: [String: AudioDeviceID]
    ) -> AudioDeviceID? {
        for related in relatedDevices(outputDeviceID) where related != outputDeviceID && related != 0 {
            if let t = getUInt32(related, selector: kAudioDevicePropertyTransportType),
               t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE,
               streamCount(related, scope: kAudioDevicePropertyScopeInput) > 0 {
                return related
            }
        }
        if outputUID.hasSuffix(":output") {
            let inputUID = String(outputUID.dropLast(":output".count)) + ":input"
            if let candidate = byUID[inputUID], streamCount(candidate, scope: kAudioDevicePropertyScopeInput) > 0 {
                return candidate
            }
        }
        if streamCount(outputDeviceID, scope: kAudioDevicePropertyScopeInput) > 0 {
            return outputDeviceID
        }
        return nil
    }
}

// MARK: - Zero-Stream InputKeeper (<100ms Instant Mic, No Recording, No Orange Dot)

private final class StereoHFPInputKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.inputKeeper", qos: .utility)

    private var heldDeviceID: AudioDeviceID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var aliveListener: StereoHFPListenerToken?
    private var holdGeneration: UInt64 = 0

    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)?

    @discardableResult
    func startHolding(inputDeviceID: AudioDeviceID) -> Bool {
        lock.lock()
        if heldDeviceID == inputDeviceID && ioProcID != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        stopHolding()
        guard inputDeviceID != 0 else { return false }

        var procID: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcIDWithBlock(&procID, inputDeviceID, nil, { _, _, _, _, _ in }) == noErr,
              let validProcID = procID else {
            return false
        }

        guard disableAllStreams(deviceID: inputDeviceID, procID: validProcID, scope: kAudioDevicePropertyScopeInput),
              disableAllStreams(deviceID: inputDeviceID, procID: validProcID, scope: kAudioDevicePropertyScopeOutput) else {
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProcID)
            return false
        }

        guard AudioDeviceStart(inputDeviceID, validProcID) == noErr else {
            _ = AudioDeviceDestroyIOProcID(inputDeviceID, validProcID)
            return false
        }

        lock.lock()
        holdGeneration &+= 1
        let gen = holdGeneration
        heldDeviceID = inputDeviceID
        ioProcID = validProcID
        lock.unlock()

        let aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let token = StereoHFPListenerToken.register(
            objectID: inputDeviceID,
            address: aliveAddr,
            queue: listenerQueue
        ) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = (self.heldDeviceID == inputDeviceID && self.holdGeneration == gen && self.ioProcID != nil)
            self.lock.unlock()
            guard active else { return }
            if !StereoHFPHardware.isAlive(inputDeviceID) {
                self.stopHolding()
                self.onDeviceDied?(inputDeviceID)
            }
        }

        lock.lock()
        let stillActive = (holdGeneration == gen && heldDeviceID == inputDeviceID)
        if stillActive { aliveListener = token }
        lock.unlock()
        if !stillActive { token?.invalidate() }

        NSLog("SequoiaPods StereoHFP: Instant Mic holding input dev %u (zero-stream IOProc)", inputDeviceID)
        return true
    }

    func stopHolding() {
        lock.lock()
        let deviceID = heldDeviceID
        let procID = ioProcID
        let token = aliveListener
        holdGeneration &+= 1
        heldDeviceID = 0
        ioProcID = nil
        aliveListener = nil
        lock.unlock()

        token?.invalidate()
        if let procID, deviceID != 0 {
            _ = AudioDeviceStop(deviceID, procID)
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
        }
    }

    deinit {
        stopHolding()
    }

    private func disableAllStreams(
        deviceID: AudioDeviceID,
        procID: AudioDeviceIOProcID,
        scope: AudioObjectPropertyScope
    ) -> Bool {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr else { return true }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        guard streamCount > 0 else { return true }

        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let totalSize = headerSize + streamCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalSize, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: totalSize)
        raw.storeBytes(of: procID, toByteOffset: 0, as: AudioDeviceIOProcID.self)
        raw.storeBytes(of: UInt32(streamCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)

        var usageAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(deviceID, &usageAddr, 0, nil, UInt32(totalSize), raw) == noErr
    }
}

// MARK: - Volume & Stereo Balance Protection Across A2DP <-> Stereo HFP Transitions

private final class StereoHFPVolumeGuard: @unchecked Sendable {
    struct ReleasePlan: Sendable {
        let generation: UInt64
        let manualHFPVolume: Float?
        let isAlive: Bool
    }

    private struct IdleRestore {
        let target: Float
        let startedAt = Date()
        var appliedAt: Date?
        var staleLevels: [Float] = []
        var userTookOver = false
    }

    private let queue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.volume", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.volListeners", qos: .userInitiated)

    private var generation: UInt64 = 0
    private var savedA2DPVolume: Float?
    private var settledSCOLevel: Float?
    private var syncVolumeToA2DP = false
    private var isFadedOut = false
    private var awaitingEntryFadeIn = false
    private var userBalanceWasCentered = true
    private var idleRestore: IdleRestore?

    private var entryListeners: [StereoHFPListenerToken] = []
    private var entryFadeWorkItem: DispatchWorkItem?
    private var syncWorkItem: DispatchWorkItem?
    private var rebalanceWorkItems: [DispatchWorkItem] = []
    private var idleRestoreWorkItems: [DispatchWorkItem] = []

    func prepareForEntry(outputDeviceID: AudioDeviceID) {
        queue.sync {
            guard outputDeviceID != 0 else { return }
            generation &+= 1
            let gen = generation
            cancelPendingWorkLocked()

            settledSCOLevel = nil
            syncVolumeToA2DP = false

            let currentProfile = StereoHFPHardware.currentProfile(outputDeviceID)
            let isPlaying = StereoHFPHardware.isRunningSomewhere(outputDeviceID)
            let wasMidTransition = isFadedOut || awaitingEntryFadeIn
            if !wasMidTransition {
                userBalanceWasCentered = StereoHFPHardware.isBalanceCentered(outputDeviceID)
            }
            if currentProfile == StereoHFPAudioProfile.a2dp.rawValue || (savedA2DPVolume == nil && !wasMidTransition) {
                if let vol = readStableVolumeLocked(outputDeviceID), vol >= 0.02 {
                    savedA2DPVolume = vol
                }
            }
            isFadedOut = false
            awaitingEntryFadeIn = false

            guard let targetVolume = savedA2DPVolume, targetVolume >= 0.02 else {
                scheduleSettledCaptureLocked(deviceID: outputDeviceID, generation: gen)
                scheduleRebalanceChecksLocked(deviceID: outputDeviceID, expectedProfile: StereoHFPAudioProfile.sco.rawValue, preferredVolume: savedA2DPVolume, expectedGen: gen)
                return
            }

            guard isPlaying else {
                beginIdleEntryRestoreLocked(deviceID: outputDeviceID, target: targetVolume, generation: gen)
                return
            }

            awaitingEntryFadeIn = true
            installVolumeListenersLocked(deviceID: outputDeviceID) { [weak self] in
                self?.clampEntryVolumeLocked(deviceID: outputDeviceID, expectedGen: gen)
            }
            let work = DispatchWorkItem { [weak self] in
                self?.performEntryFadeInLocked(deviceID: outputDeviceID, expectedGen: gen)
            }
            entryFadeWorkItem = work
            queue.asyncAfter(deadline: .now() + 0.85, execute: work)
        }
    }

    func applySavedVolumeForIdleEntry(outputDeviceID: AudioDeviceID) {
        queue.async { [weak self] in
            guard let self else { return }
            self.handleIdleRestoreEventLocked(deviceID: outputDeviceID, expectedGen: self.generation)
        }
    }

    func fadeOutForRelease(outputDeviceID: AudioDeviceID) -> ReleasePlan {
        queue.sync {
            generation &+= 1
            let gen = generation
            let wasClamped = awaitingEntryFadeIn || (idleRestore.map { !$0.userTookOver } ?? false)
            awaitingEntryFadeIn = false
            idleRestore = nil
            cancelPendingWorkLocked()

            let alive = StereoHFPHardware.isAlive(outputDeviceID)
            let isInSCO = alive && StereoHFPHardware.currentProfile(outputDeviceID) == StereoHFPAudioProfile.sco.rawValue
            let isPlaying = alive && StereoHFPHardware.isRunningSomewhere(outputDeviceID)
            let currentVol = alive ? readStableVolumeLocked(outputDeviceID) : nil

            if !isFadedOut && !wasClamped {
                userBalanceWasCentered = StereoHFPHardware.isBalanceCentered(outputDeviceID)
            }

            var manualHFPVolume: Float?
            if let cur = currentVol, isInSCO, !isFadedOut, !wasClamped {
                if let ref = settledSCOLevel ?? savedA2DPVolume, abs(cur - ref) > 0.025 {
                    manualHFPVolume = cur
                    syncVolumeToA2DP = true
                    if cur >= 0.02 { savedA2DPVolume = cur }
                }
            }

            if isInSCO && isPlaying, !wasClamped, let startVol = currentVol, startVol > 0.005 {
                isFadedOut = true
                let steps = 4
                let stepInterval = 0.06 / Double(steps)
                let deadline = Date().addingTimeInterval(0.12)
                for step in 1...steps {
                    if Date() >= deadline {
                        _ = StereoHFPHardware.setBalancedOutputVolume(outputDeviceID, volume: 0, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
                        break
                    }
                    let frac = Float(step) / Float(steps)
                    let eased = 0.5 * (1.0 - cosf(frac * .pi))
                    _ = StereoHFPHardware.setBalancedOutputVolume(outputDeviceID, volume: max(0, startVol * (1.0 - eased)), expectedProfile: StereoHFPAudioProfile.sco.rawValue)
                    if step < steps { Thread.sleep(forTimeInterval: stepInterval) }
                }
                Thread.sleep(forTimeInterval: 0.015)
            }

            return ReleasePlan(generation: gen, manualHFPVolume: manualHFPVolume, isAlive: alive)
        }
    }

    func completeRelease(outputDeviceID: AudioDeviceID, plan: ReleasePlan) {
        queue.async { [weak self] in
            guard let self, self.generation == plan.generation else { return }
            let targetA2DPVol = plan.manualHFPVolume ?? self.savedA2DPVolume
            if let volToSync = plan.manualHFPVolume, self.syncVolumeToA2DP, plan.isAlive {
                self.scheduleA2DPVolumeSyncLocked(deviceID: outputDeviceID, targetVolume: volToSync, expectedGen: plan.generation, startedAt: Date())
            } else {
                self.settledSCOLevel = nil
                self.isFadedOut = false
                if plan.isAlive {
                    self.scheduleRebalanceChecksLocked(deviceID: outputDeviceID, expectedProfile: StereoHFPAudioProfile.a2dp.rawValue, preferredVolume: targetA2DPVol, expectedGen: plan.generation)
                }
            }
        }
    }

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.awaitingEntryFadeIn = false
            self.idleRestore = nil
            self.cancelPendingWorkLocked()
            self.savedA2DPVolume = nil
            self.settledSCOLevel = nil
            self.syncVolumeToA2DP = false
            self.isFadedOut = false
            self.userBalanceWasCentered = true
        }
    }

    private func beginIdleEntryRestoreLocked(deviceID: AudioDeviceID, target: Float, generation gen: UInt64) {
        idleRestore = IdleRestore(target: target)
        installVolumeListenersLocked(deviceID: deviceID) { [weak self] in
            self?.handleIdleRestoreEventLocked(deviceID: deviceID, expectedGen: gen)
        }
        let delays: [TimeInterval] = [0.25, 0.60, 0.95]
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.handleIdleRestoreEventLocked(deviceID: deviceID, expectedGen: gen)
                if delay == delays.last {
                    self.finishIdleEntryRestoreLocked(deviceID: deviceID, expectedGen: gen)
                }
            }
            idleRestoreWorkItems.append(item)
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func handleIdleRestoreEventLocked(deviceID: AudioDeviceID, expectedGen: UInt64) {
        guard generation == expectedGen, var restore = idleRestore, !restore.userTookOver else { return }
        guard StereoHFPHardware.isAlive(deviceID),
              StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.sco.rawValue else { return }

        let levels = [
            StereoHFPHardware.getVirtualMainVolume(deviceID),
            StereoHFPHardware.getChannelVolume(deviceID, element: 1),
            StereoHFPHardware.getChannelVolume(deviceID, element: 2)
        ].compactMap { $0 }

        let offTarget = levels.filter { abs($0 - restore.target) > 0.01 }
        guard let appliedAt = restore.appliedAt else {
            restore.appliedAt = Date()
            restore.staleLevels = offTarget
            idleRestore = restore
            if !offTarget.isEmpty {
                _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: restore.target, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
            }
            return
        }

        guard !offTarget.isEmpty else { return }
        let inSpikeWindow = Date().timeIntervalSince(appliedAt) <= 0.40
        let isStalePush = offTarget.allSatisfy { level in
            level <= 0.06 || restore.staleLevels.contains { abs($0 - level) <= 0.01 }
        }
        if inSpikeWindow || isStalePush {
            if inSpikeWindow {
                restore.staleLevels.append(contentsOf: offTarget)
                idleRestore = restore
            }
            _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: restore.target, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
        } else {
            restore.userTookOver = true
            idleRestore = restore
        }
    }

    private func finishIdleEntryRestoreLocked(deviceID: AudioDeviceID, expectedGen: UInt64) {
        guard generation == expectedGen, let restore = idleRestore else { return }
        let sinceTSCO = restore.appliedAt.map { Date().timeIntervalSince($0) } ?? 0
        if !restore.userTookOver,
           (restore.appliedAt == nil || sinceTSCO < 0.40),
           Date().timeIntervalSince(restore.startedAt) < 2.0 {
            let item = DispatchWorkItem { [weak self] in
                self?.handleIdleRestoreEventLocked(deviceID: deviceID, expectedGen: expectedGen)
                self?.finishIdleEntryRestoreLocked(deviceID: deviceID, expectedGen: expectedGen)
            }
            idleRestoreWorkItems.append(item)
            queue.asyncAfter(deadline: .now() + 0.15, execute: item)
            return
        }
        idleRestore = nil
        idleRestoreWorkItems.removeAll()
        entryListeners.forEach { $0.invalidate() }
        entryListeners.removeAll()

        guard StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.sco.rawValue else { return }
        settledSCOLevel = readStableVolumeLocked(deviceID)
        if !restore.userTookOver {
            scheduleRebalanceChecksLocked(deviceID: deviceID, expectedProfile: StereoHFPAudioProfile.sco.rawValue, preferredVolume: restore.target, expectedGen: expectedGen)
        }
    }

    private func installVolumeListenersLocked(deviceID: AudioDeviceID, onChange: @escaping () -> Void) {
        let addresses = [
            AudioObjectPropertyAddress(mSelector: StereoHFPBluetoothProperty.currentAudioProfile, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementWildcard)
        ]
        for addr in addresses {
            if let token = StereoHFPListenerToken.register(objectID: deviceID, address: addr, queue: listenerQueue, block: { [weak self] in
                self?.queue.async { onChange() }
            }) {
                entryListeners.append(token)
            }
        }
    }

    private func clampEntryVolumeLocked(deviceID: AudioDeviceID, expectedGen: UInt64) {
        guard generation == expectedGen, awaitingEntryFadeIn,
              StereoHFPHardware.isAlive(deviceID),
              StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.sco.rawValue else { return }
        let l = StereoHFPHardware.getChannelVolume(deviceID, element: 1) ?? 0
        let r = StereoHFPHardware.getChannelVolume(deviceID, element: 2) ?? 0
        let m = StereoHFPHardware.getVirtualMainVolume(deviceID) ?? 0
        if l > 0.002 || r > 0.002 || m > 0.002 {
            _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: 0, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
        }
    }

    private func performEntryFadeInLocked(deviceID: AudioDeviceID, expectedGen: UInt64) {
        guard generation == expectedGen else { return }
        awaitingEntryFadeIn = false
        entryFadeWorkItem = nil
        entryListeners.forEach { $0.invalidate() }
        entryListeners.removeAll()

        guard StereoHFPHardware.isAlive(deviceID),
              StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.sco.rawValue,
              let targetVol = savedA2DPVolume, targetVol > 0.001 else { return }

        let steps = 8
        let stepInterval = 0.14 / Double(steps)
        _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: 0, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
        for step in 1...steps {
            guard generation == expectedGen else { return }
            let eased = sinf((Float(step) / Float(steps)) * (.pi * 0.5))
            if !StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: targetVol * eased, expectedProfile: StereoHFPAudioProfile.sco.rawValue) { break }
            if step < steps { Thread.sleep(forTimeInterval: stepInterval) }
        }
        _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: targetVol, expectedProfile: StereoHFPAudioProfile.sco.rawValue)
        settledSCOLevel = readStableVolumeLocked(deviceID) ?? targetVol
        scheduleRebalanceChecksLocked(deviceID: deviceID, expectedProfile: StereoHFPAudioProfile.sco.rawValue, preferredVolume: targetVol, expectedGen: expectedGen)
    }

    private func scheduleSettledCaptureLocked(deviceID: AudioDeviceID, generation expectedGen: UInt64) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == expectedGen else { return }
            if StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.sco.rawValue {
                self.settledSCOLevel = self.readStableVolumeLocked(deviceID)
            }
        }
        entryFadeWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    private func scheduleA2DPVolumeSyncLocked(deviceID: AudioDeviceID, targetVolume: Float, expectedGen: UInt64, startedAt: Date) {
        guard generation == expectedGen, StereoHFPHardware.isAlive(deviceID) else { return }
        if StereoHFPHardware.currentProfile(deviceID) == StereoHFPAudioProfile.a2dp.rawValue {
            _ = StereoHFPHardware.setBalancedOutputVolume(deviceID, volume: targetVolume, expectedProfile: StereoHFPAudioProfile.a2dp.rawValue)
            syncVolumeToA2DP = false
            settledSCOLevel = nil
            isFadedOut = false
            scheduleRebalanceChecksLocked(deviceID: deviceID, expectedProfile: StereoHFPAudioProfile.a2dp.rawValue, preferredVolume: targetVolume, expectedGen: expectedGen)
            return
        }
        guard Date().timeIntervalSince(startedAt) < 2.0 else {
            syncVolumeToA2DP = false
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.scheduleA2DPVolumeSyncLocked(deviceID: deviceID, targetVolume: targetVolume, expectedGen: expectedGen, startedAt: startedAt)
        }
        syncWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func scheduleRebalanceChecksLocked(deviceID: AudioDeviceID, expectedProfile: UInt32, preferredVolume: Float?, expectedGen: UInt64) {
        guard userBalanceWasCentered else { return }
        for delay in [0.15, 0.45, 0.90] {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.generation == expectedGen else { return }
                StereoHFPHardware.rebalanceIfDrifted(deviceID, expectedProfile: expectedProfile, preferredVolume: preferredVolume)
            }
            rebalanceWorkItems.append(item)
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func readStableVolumeLocked(_ deviceID: AudioDeviceID) -> Float? {
        if let v = StereoHFPHardware.getVirtualMainVolume(deviceID) { return v }
        if let l = StereoHFPHardware.getChannelVolume(deviceID, element: 1),
           let r = StereoHFPHardware.getChannelVolume(deviceID, element: 2) {
            return (l + r) * 0.5
        }
        return nil
    }

    private func cancelPendingWorkLocked() {
        entryFadeWorkItem?.cancel(); entryFadeWorkItem = nil
        syncWorkItem?.cancel(); syncWorkItem = nil
        rebalanceWorkItems.forEach { $0.cancel() }; rebalanceWorkItems.removeAll()
        idleRestoreWorkItems.forEach { $0.cancel() }; idleRestoreWorkItems.removeAll()
        entryListeners.forEach { $0.invalidate() }; entryListeners.removeAll()
    }
}

// MARK: - Serialized Stereo HFP Transition Engine

private enum StereoHFPEngageOutcome: Sendable {
    case engaged(keeperHolding: Bool, reachedSCO: Bool, outputWasBusy: Bool)
    case outputBusy
    case waitingForA2DP
    case routedElsewhere
    case failed(OSStatus)
    case cancelled
}

private final class StereoHFPTransitionEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.hardware", qos: .userInitiated)
    private let keeper: StereoHFPInputKeeper
    private let volume: StereoHFPVolumeGuard
    private let genLock = NSLock()
    private var latestGeneration: UInt64 = 0
    private var engagedOutputID: AudioDeviceID = 0
    private var interruptedReleases: Set<AudioDeviceID> = []

    init(keeper: StereoHFPInputKeeper, volume: StereoHFPVolumeGuard) {
        self.keeper = keeper
        self.volume = volume
    }

    func noteRequest(generation: UInt64) {
        genLock.lock(); latestGeneration = generation; genLock.unlock()
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        genLock.lock(); defer { genLock.unlock() }
        return latestGeneration == generation
    }

    func engage(
        outputID: AudioDeviceID,
        inputID: AudioDeviceID,
        holdInput: Bool,
        allowBusyOutput: Bool,
        generation: UInt64,
        completion: @escaping @Sendable (StereoHFPEngageOutcome) -> Void
    ) {
        queue.async { [self] in
            completion(performEngage(outputID: outputID, inputID: inputID, holdInput: holdInput, allowBusyOutput: allowBusyOutput, generation: generation))
        }
    }

    func release(outputID: AudioDeviceID, inputID: AudioDeviceID, routeTaken: Bool, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if routeTaken && engagedOutputID == outputID {
                interruptedReleases.insert(outputID)
            }
            performRelease(outputID: outputID, inputID: inputID, waitForA2DP: true)
            completion()
        }
    }

    func startKeeper(outputID: AudioDeviceID, inputID: AudioDeviceID, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard engagedOutputID == outputID, inputID != 0,
                  StereoHFPHardware.currentProfile(outputID) == StereoHFPAudioProfile.sco.rawValue else {
                completion(false)
                return
            }
            completion(keeper.startHolding(inputDeviceID: inputID))
        }
    }

    func stopKeeper(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            keeper.stopHolding()
            completion()
        }
    }

    func forget(outputID: AudioDeviceID) {
        queue.async { [self] in
            interruptedReleases.remove(outputID)
            if engagedOutputID == outputID { engagedOutputID = 0 }
            keeper.stopHolding()
            volume.reset()
        }
    }

    func shutdownSynchronously(inputID: AudioDeviceID) {
        queue.sync {
            let outputID = engagedOutputID
            guard outputID != 0 else { keeper.stopHolding(); return }
            // Wait briefly for A2DP ('tacl') so LowLatencyGameModeController can clear 'lola' on quit.
            performRelease(outputID: outputID, inputID: inputID, waitForA2DP: true)
        }
    }

    private func performEngage(
        outputID: AudioDeviceID,
        inputID: AudioDeviceID,
        holdInput: Bool,
        allowBusyOutput: Bool,
        generation: UInt64
    ) -> StereoHFPEngageOutcome {
        guard isCurrent(generation) else { return .cancelled }
        guard StereoHFPHardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }

        let profile = StereoHFPHardware.currentProfile(outputID)
        if StereoHFPHardware.isTrulyRoutedElsewhere(outputID, profile: profile) { return .routedElsewhere }
        if profile == StereoHFPAudioProfile.a2dp.rawValue { interruptedReleases.remove(outputID) }
        if engagedOutputID == outputID && profile == StereoHFPAudioProfile.sco.rawValue {
            let held = (holdInput && inputID != 0) ? keeper.startHolding(inputDeviceID: inputID) : false
            return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: false)
        }

        if profile == StereoHFPAudioProfile.sco.rawValue {
            if StereoHFPHardware.nominalSampleRate(outputID) >= 44_100.0 {
                engagedOutputID = outputID
                let held = (holdInput && inputID != 0) ? keeper.startHolding(inputDeviceID: inputID) : false
                return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: false)
            }
            if inputID != 0 && StereoHFPHardware.isRunningSomewhere(inputID) { return .waitingForA2DP }

            Thread.sleep(forTimeInterval: 0.060)
            guard isCurrent(generation) else { return .cancelled }
            guard StereoHFPHardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }
            if inputID != 0 && StereoHFPHardware.isRunningSomewhere(inputID) { return .waitingForA2DP }

            let settledProfile = StereoHFPHardware.currentProfile(outputID)
            if StereoHFPHardware.isTrulyRoutedElsewhere(outputID, profile: settledProfile) { return .routedElsewhere }
            if settledProfile == StereoHFPAudioProfile.sco.rawValue {
                if !interruptedReleases.contains(outputID) {
                    _ = StereoHFPHardware.setBluetoothFormat(outputID, format: StereoHFPBluetoothProperty.formatStereoHFP)
                }
                _ = StereoHFPHardware.setBluetoothFormat(outputID, format: StereoHFPBluetoothProperty.formatA2DP)
                let releaseProfile = waitForRelease(outputID)
                guard isCurrent(generation) else { return .cancelled }
                guard StereoHFPHardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }
                if releaseProfile == .routedElsewhere { return .routedElsewhere }
                guard releaseProfile == .a2dp else { return .waitingForA2DP }
            }
        }

        let readyProfile = StereoHFPHardware.currentProfile(outputID)
        if StereoHFPHardware.isTrulyRoutedElsewhere(outputID, profile: readyProfile) { return .routedElsewhere }
        if interruptedReleases.contains(outputID) {
            if readyProfile == nil { return .routedElsewhere }
            guard readyProfile == StereoHFPAudioProfile.a2dp.rawValue else { return .waitingForA2DP }
            interruptedReleases.remove(outputID)
        }

        let outputWasBusy = StereoHFPHardware.isRunningSomewhere(outputID)
        if outputWasBusy && !allowBusyOutput {
            return .outputBusy
        }

        volume.prepareForEntry(outputDeviceID: outputID)
        guard isCurrent(generation) else { volume.reset(); return .cancelled }
        if StereoHFPHardware.isTrulyRoutedElsewhere(outputID, profile: StereoHFPHardware.currentProfile(outputID)) {
            volume.reset()
            return .routedElsewhere
        }

        // Always clear Low Latency ('lola' = 0) and wait for bluetoothd's 'gmav' to drop to 0
        // before entering Stereo HFP ('tsco'). Entering tsco while gmav == 1 causes BTAudioHALPlugin
        // to select 10ms HAoS (codec 130), which sounds severely bitcrunched on AirPods Pro 3.
        if StereoHFPHardware.getUInt32(outputID, selector: LowLatencyBluetoothProperty.gameModeEnabled) == 1 {
            var lolaAddr = AudioObjectPropertyAddress(
                mSelector: LowLatencyBluetoothProperty.a2dpLowLatencyMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(outputID, &lolaAddr) {
                var off: UInt32 = LowLatencyBluetoothProperty.categoryOff
                _ = AudioObjectSetPropertyData(outputID, &lolaAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
            }
            _ = poll(interval: 0.020, timeout: 0.450) {
                !self.isCurrent(generation)
                    || StereoHFPHardware.getUInt32(outputID, selector: LowLatencyBluetoothProperty.gameModeEnabled) != 1
            }
            guard isCurrent(generation) else { volume.reset(); return .cancelled }
            Thread.sleep(forTimeInterval: 0.040)
        }

        let status = StereoHFPHardware.setBluetoothFormat(outputID, format: StereoHFPBluetoothProperty.formatStereoHFP)
        guard status == noErr else { volume.reset(); return .failed(status) }
        engagedOutputID = outputID

        var observedProfile: UInt32?
        let reachedSCO = poll(interval: 0.025, timeout: 1.5) {
            observedProfile = StereoHFPHardware.currentProfile(outputID)
            return !self.isCurrent(generation)
                || observedProfile == StereoHFPAudioProfile.sco.rawValue
                || observedProfile == StereoHFPAudioProfile.routedElsewhere.rawValue
        }
        guard isCurrent(generation) else { return .cancelled }
        if observedProfile == StereoHFPAudioProfile.routedElsewhere.rawValue { return .routedElsewhere }
        guard reachedSCO else {
            return .engaged(keeperHolding: false, reachedSCO: false, outputWasBusy: outputWasBusy)
        }

        volume.applySavedVolumeForIdleEntry(outputDeviceID: outputID)
        Thread.sleep(forTimeInterval: 0.060)
        guard isCurrent(generation) else { return .cancelled }
        let settled = StereoHFPHardware.currentProfile(outputID)
        if settled == StereoHFPAudioProfile.routedElsewhere.rawValue { return .routedElsewhere }
        guard settled == StereoHFPAudioProfile.sco.rawValue else {
            return .engaged(keeperHolding: false, reachedSCO: false, outputWasBusy: outputWasBusy)
        }

        let held = (holdInput && inputID != 0) ? keeper.startHolding(inputDeviceID: inputID) : false
        return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: outputWasBusy)
    }

    private func performRelease(outputID: AudioDeviceID, inputID: AudioDeviceID, waitForA2DP: Bool) {
        let wasEngaged = (engagedOutputID == outputID)
        if wasEngaged { engagedOutputID = 0 }
        let alive = StereoHFPHardware.isAlive(outputID)
        let plan = (wasEngaged && alive) ? volume.fadeOutForRelease(outputDeviceID: outputID) : nil

        keeper.stopHolding()

        guard wasEngaged, alive else {
            if let plan { volume.completeRelease(outputDeviceID: outputID, plan: plan) }
            return
        }

        if inputID != 0 {
            _ = poll(interval: 0.020, timeout: 0.300) { !StereoHFPHardware.isRunningSomewhere(inputID) }
            Thread.sleep(forTimeInterval: 0.060)
        }

        _ = StereoHFPHardware.setBluetoothFormat(outputID, format: StereoHFPBluetoothProperty.formatA2DP)
        if waitForA2DP { _ = waitForRelease(outputID) }
        if let plan { volume.completeRelease(outputDeviceID: outputID, plan: plan) }
    }

    @discardableResult
    private func waitForRelease(_ outputID: AudioDeviceID) -> StereoHFPAudioProfile? {
        var profile: StereoHFPAudioProfile?
        let finished = poll(interval: 0.020, timeout: 1.0) {
            guard StereoHFPHardware.isAlive(outputID) else { return true }
            profile = StereoHFPHardware.currentProfile(outputID).flatMap(StereoHFPAudioProfile.init(rawValue:))
            return profile == .a2dp || profile == .routedElsewhere
        }
        if profile == .routedElsewhere {
            interruptedReleases.insert(outputID)
        } else if finished {
            interruptedReleases.remove(outputID)
        }
        return profile
    }

    private func poll(interval: TimeInterval, timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = DispatchTime.now() + timeout
        while true {
            if condition() { return true }
            if DispatchTime.now() >= deadline { return false }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}

// MARK: - Main-Actor Stereo HFP Controller (ObservableObject for SequoiaPods UI)

@MainActor
public final class StereoHFPController: ObservableObject {
    public static let shared = StereoHFPController()

    @Published public private(set) var state: StereoHFPModeState = .unavailable
    @Published public private(set) var headset: StereoHFPHeadsetSnapshot?
    @Published public private(set) var isKeeperHolding: Bool = false
    @Published public private(set) var micAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published public private(set) var connectedHIDDevices: [String] = []

    @Published private var stereoRequested: Bool
    @Published public private(set) var lidClosed = readLidClosed()
    public var macMicActive: Bool { useMacBookMic && !lidClosed }
    public var isEnabled: Bool {
        get { stereoRequested && !macMicActive }
        set {
            let before = isEnabled
            stereoRequested = newValue
            defaults.set(newValue, forKey: Keys.isEnabled)
            if before != isEnabled { handleToggleChanged() }
        }
    }

    private static func readLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?
            .takeRetainedValue() as? Bool ?? false
    }

    private func checkLid() {
        let closed = Self.readLidClosed()
        guard closed != lidClosed else { return }
        let before = isEnabled
        lidClosed = closed
        if before != isEnabled { handleToggleChanged() }
        refreshDevices()
    }

    /// Optional Instant Mic (<100 ms startup via zero-stream IOProc). Defaults OFF so SequoiaPods
    /// never prompts for Microphone access unless the user explicitly turns on Instant Mic.
    @Published public var prewarmMic: Bool {
        didSet {
            defaults.set(prewarmMic, forKey: Keys.prewarmMic)
            if prewarmMic != oldValue { handlePrewarmChanged() }
        }
    }

    @Published public var autoEnableOnConnect: Bool {
        didSet { defaults.set(autoEnableOnConnect, forKey: Keys.autoEnableOnConnect) }
    }

    @Published public var pauseOnSleep: Bool {
        didSet {
            defaults.set(pauseOnSleep, forKey: Keys.pauseOnSleep)
            if pauseOnSleep != oldValue { recomputeState() }
        }
    }

    @Published public var pauseOnScreenLock: Bool {
        didSet {
            defaults.set(pauseOnScreenLock, forKey: Keys.pauseOnScreenLock)
            if pauseOnScreenLock != oldValue { recomputeState() }
        }
    }

    @Published public var deferReleaseWhilePlaying: Bool {
        didSet { defaults.set(deferReleaseWhilePlaying, forKey: Keys.deferReleaseWhilePlaying) }
    }

    @Published public var preset: StereoHFPPreset {
        didSet {
            defaults.set(preset.rawValue, forKey: Keys.preset)
            if preset != oldValue { applyPresetBehavior(preset) }
        }
    }

    public var isSupported: Bool {
        headset?.stereoHFPSupported == true && headset?.formatSettable == true
    }

    private enum Keys {
        static let isEnabled = "SequoiaPods.StereoHFP.isEnabled"
        static let prewarmMic = "SequoiaPods.StereoHFP.prewarmMic"
        static let autoEnableOnConnect = "SequoiaPods.StereoHFP.autoEnableOnConnect"
        static let pauseOnSleep = "SequoiaPods.StereoHFP.pauseOnSleep"
        static let pauseOnScreenLock = "SequoiaPods.StereoHFP.pauseOnScreenLock"
        static let deferReleaseWhilePlaying = "SequoiaPods.StereoHFP.deferReleaseWhilePlaying"
        static let preset = "SequoiaPods.StereoHFP.preset"
    }

    private var previousInput: AudioDeviceID?
    private var forcedInput: AudioDeviceID?
    @Published public var useMacBookMic = UserDefaults.standard.bool(forKey: "SequoiaPods.useMacBookMic") {
        didSet {
            if oldValue != useMacBookMic && stereoRequested && !lidClosed { handleToggleChanged() }
            defaults.set(useMacBookMic, forKey: "SequoiaPods.useMacBookMic")
            refreshDevices()
        }
    }

    private func updateMicrophone(_ snapshot: StereoHFPHeadsetSnapshot?) {
        guard macMicActive || forcedInput != nil else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let selector = kAudioHardwarePropertyDefaultInputDevice
        guard let current = StereoHFPHardware.getUInt32(system, selector: selector) else { return }
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        func select(_ id: AudioDeviceID) -> Bool {
            var device = id
            return AudioObjectSetPropertyData(system, &address, 0, nil,
                UInt32(MemoryLayout<AudioDeviceID>.size), &device) == noErr
        }
        guard macMicActive, !targetMacAddress.isEmpty, let snapshot,
              StereoHFPHardware.getUInt32(system, selector: kAudioHardwarePropertyDefaultOutputDevice) == snapshot.outputDeviceID else {
            defer { forcedInput = nil; previousInput = nil }
            if current == forcedInput, let previousInput, StereoHFPHardware.isAlive(previousInput) {
                _ = select(previousInput)
            }
            return
        }
        guard let mic = StereoHFPHardware.allDevices().first(where: {
            StereoHFPHardware.getUInt32($0, selector: kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn &&
            StereoHFPHardware.isAlive($0) &&
            StereoHFPHardware.streamCount($0, scope: kAudioObjectPropertyScopeInput) > 0
        }), current != mic else { return }
        if select(mic) {
            previousInput = current
            forcedInput = mic
        }
    }

    private let defaults = UserDefaults.standard
    private let discoveryQueue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.discovery", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "com.saku.SequoiaPods.stereoHFP.listeners", qos: .userInitiated)
    private let keeper = StereoHFPInputKeeper()
    private let volumeGuard = StereoHFPVolumeGuard()
    private let engine: StereoHFPTransitionEngine

    private var targetMacAddress: String = ""
    private var systemListeners: [StereoHFPListenerToken] = []
    private var deviceListeners: [StereoHFPListenerToken] = []
    private var observedOutputID: AudioDeviceID = 0
    private var observedInputID: AudioDeviceID = 0

    private var opGeneration: UInt64 = 0
    private var activeBtfoDeviceID: AudioDeviceID = 0
    private var activeInputDeviceID: AudioDeviceID = 0
    private var engageInFlight = false
    private var releasesInFlight = 0
    private var pendingDeviceID: AudioDeviceID = 0
    private var pendingSawActiveInput = false
    private var pendingAudioPauseDeviceID: AudioDeviceID = 0
    private var audioPauseRecheck: Task<Void, Never>?
    private var routedElsewhereDeviceID: AudioDeviceID = 0
    private var routedElsewhereRecheck: Task<Void, Never>?
    private var keeperDeferredUntilSCO = false
    private var keeperStartInFlight = false
    private var lateKeeperAttempts = 0
    private var micPermissionInFlight = false
    private var lowStereoRecoveryUsed = false
    private var busyEngageAwaitingHighStereo = false
    private var busyEngageFailedUIDs: Set<String> = []

    private var discoveryInFlight = false
    private var discoveryPending = false
    private var lastKnownConnectedUID: String?

    private var isSleeping = false
    private var isScreenLocked = false
    private var isIdlePaused = false
    private var idlePauseReason = "Idle"
    private var lastExternalMicActivityDate = Date()
    private var pendingMicIdleRelease = false
    private var lastKnownExternalMicActive = false
    private var lastObservedProfileRaw: UInt32?
    private var lastObservedInputRunning = false
    private var lastPlaybackRecoveryUptime: TimeInterval = -.infinity
    private var playbackRecoveryWorkItem: DispatchWorkItem?
    private var playbackResumeWorkItem: DispatchWorkItem?
    private var briefBounceInFlight = false

    private var hidFetchInFlight = false
    private var lastHIDFetch: Date?
    private var idleTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    private var idlePauseMode: StereoHFPIdlePauseMode {
        switch preset {
        case .balanced: return .userActivity
        case .alwaysReady: return .off
        case .batterySaver: return .micActivity
        }
    }

    private var isPausedForSystemEvent: Bool {
        (pauseOnSleep && isSleeping) || (pauseOnScreenLock && isScreenLocked) || isIdlePaused
    }

    private init() {
        self.engine = StereoHFPTransitionEngine(keeper: keeper, volume: volumeGuard)
        self.stereoRequested = (defaults.object(forKey: Keys.isEnabled) as? Bool) ?? false
        self.prewarmMic = (defaults.object(forKey: Keys.prewarmMic) as? Bool) ?? false
        self.autoEnableOnConnect = (defaults.object(forKey: Keys.autoEnableOnConnect) as? Bool) ?? false
        self.pauseOnSleep = (defaults.object(forKey: Keys.pauseOnSleep) as? Bool) ?? true
        self.pauseOnScreenLock = (defaults.object(forKey: Keys.pauseOnScreenLock) as? Bool) ?? false
        self.deferReleaseWhilePlaying = (defaults.object(forKey: Keys.deferReleaseWhilePlaying) as? Bool) ?? true
        self.preset = StereoHFPPreset(rawValue: defaults.string(forKey: Keys.preset) ?? "") ?? .balanced

        keeper.onDeviceDied = { [weak self] deadID in
            Task { @MainActor [weak self] in
                self?.handleInputDeviceDied(deadID)
            }
        }

        installSystemListeners()
        installLifecycleObservers()
        startIdleTimer()
        let lidTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkLid() }
        }
        lidTimer.tolerance = 0.25
        refreshDevices()
    }

    public func configure(macAddress: String) {
        let normalized = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        guard normalized != targetMacAddress || headset == nil else { return }
        targetMacAddress = normalized
        refreshDevices()
    }

    public func requestMicrophonePermission() {
        guard !micPermissionInFlight else { return }
        micPermissionInFlight = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micPermissionInFlight = false
                self.micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                if granted && self.isEnabled && self.prewarmMic && self.activeBtfoDeviceID != 0 && !self.engageInFlight {
                    self.startKeeperForCurrentDevice()
                }
            }
        }
    }

    /// Synchronous teardown on app quit so AirPods are never left stranded in Stereo HFP (`tsco`).
    public func shutdownForTermination() {
        bumpGeneration()
        cancelAudioPauseRecheck()
        cancelRoutedElsewhereRecheck()
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0
        engageInFlight = false
        engine.shutdownSynchronously(inputID: inputID)
        volumeGuard.reset()
    }

    /// Briefly drops out of Stereo HFP (`tsco`) to A2DP (`tacl`) when idle so a caller (such as
    /// `LowLatencyGameModeController`) can write A2DP-only CoreAudio HAL properties like `'lola'`,
    /// then immediately re-engages Stereo HFP (`tsco`) if `isEnabled` is still true.
    ///
    /// Returns `false` if Stereo HFP is not active, a transition is already running, or an external
    /// mic / audio output stream is currently active (avoiding any interruption to live calls/playback).
    @discardableResult
    public func performBriefA2DPBounce(onA2DPReady: @escaping @MainActor () -> Void) -> Bool {
        guard isEnabled,
              !briefBounceInFlight,
              !engageInFlight,
              releasesInFlight == 0,
              activeBtfoDeviceID != 0,
              let snapshot = headset,
              snapshot.outputDeviceID == activeBtfoDeviceID,
              snapshot.isInSCO,
              !snapshot.isOutputRunning,
              !StereoHFPHardware.isExternalMicActive(excludingPID: getpid()) else {
            return false
        }

        briefBounceInFlight = true
        let outputID = snapshot.outputDeviceID
        disengage()

        Task { @MainActor [weak self] in
            defer {
                self?.briefBounceInFlight = false
                self?.refreshDevices()
            }
            // Wait up to 1.5s for BTAudioHALPlugin to complete tsco -> tacl transition.
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if StereoHFPHardware.currentProfile(outputID) == StereoHFPAudioProfile.a2dp.rawValue {
                    break
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            onA2DPReady()
            // Allow bluetoothd ~140ms to propagate kBTAudioMsgPropertyLowLatencyGameMode to BTHAL
            // before re-engaging Stereo HFP so HFPStereo selects HAoS 10ms AAC-ELD (codec 130).
            try? await Task.sleep(nanoseconds: 140_000_000)
        }
        return true
    }

    public func refreshDevices() {
        if discoveryInFlight {
            discoveryPending = true
            return
        }
        discoveryInFlight = true

        let targetMac = targetMacAddress
        let checkExternalMic = (idlePauseMode == .micActivity)
        let ownPID = getpid()

        discoveryQueue.async { [weak self] in
            let snapshot = StereoHFPHardware.discoverTargetAirPods(macAddress: targetMac)
            let micBusy = checkExternalMic ? StereoHFPHardware.isExternalMicActive(excludingPID: ownPID) : false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishDiscovery(snapshot, externalMicActive: micBusy)
                }
            }
        }
    }

    // MARK: - Discovery & State Transitions

    private func finishDiscovery(_ snapshot: StereoHFPHeadsetSnapshot?, externalMicActive: Bool) {
        discoveryInFlight = false
        lastKnownExternalMicActive = externalMicActive
        applyDiscovery(snapshot)
        if !discoveryPending { updateMicrophone(snapshot) }
        if discoveryPending {
            discoveryPending = false
            refreshDevices()
        }
    }

    private func applyDiscovery(_ snapshot: StereoHFPHeadsetSnapshot?) {
        let newlyConnected = (snapshot != nil && snapshot?.outputUID != lastKnownConnectedUID)
        lastKnownConnectedUID = snapshot?.outputUID

        headset = snapshot
        micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        observeHeadsetListeners(snapshot)

        if let snapshot, snapshot.outputDeviceID == activeBtfoDeviceID {
            if activeInputDeviceID == 0, let inID = snapshot.inputDeviceID, inID != 0 {
                activeInputDeviceID = inID
            }
        } else if activeBtfoDeviceID != 0 {
            let goneID = activeBtfoDeviceID
            bumpGeneration()
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            engageInFlight = false
            busyEngageAwaitingHighStereo = false
            keeperStartInFlight = false
            isKeeperHolding = false
            engine.forget(outputID: goneID)
        }

        if pendingDeviceID != 0 && snapshot?.outputDeviceID != pendingDeviceID {
            pendingDeviceID = 0
            pendingSawActiveInput = false
        }
        if pendingAudioPauseDeviceID != 0 && snapshot?.outputDeviceID != pendingAudioPauseDeviceID {
            pendingAudioPauseDeviceID = 0
            cancelAudioPauseRecheck()
        }

        handleHIDBlocking(snapshot)
        observeProfileTransitionForPlaybackRecovery(snapshot)

        if idlePauseMode == .micActivity && isEnabled {
            if let snapshot, snapshot.canUseStereoHFP, newlyConnected {
                lastExternalMicActivityDate = Date()
                pendingMicIdleRelease = false
                if isIdlePaused { isIdlePaused = false; idlePauseReason = "Idle" }
            }
            if lastKnownExternalMicActive {
                lastExternalMicActivityDate = Date()
                pendingMicIdleRelease = false
                if isIdlePaused { isIdlePaused = false; idlePauseReason = "Idle" }
            } else if pendingMicIdleRelease,
                      activeBtfoDeviceID != 0,
                      let snapshot, !snapshot.isOutputRunning, !snapshot.isRoutedElsewhere {
                pendingMicIdleRelease = false
                isIdlePaused = true
                idlePauseReason = "Mic Idle"
                disengage()
                return
            }
        }

        if autoEnableOnConnect && !macMicActive && !isEnabled, let snapshot, snapshot.canUseStereoHFP, newlyConnected {
            isEnabled = true
            return
        }

        guard isEnabled, !isPausedForSystemEvent, !briefBounceInFlight, let snapshot, snapshot.canUseStereoHFP else {
            // Self-heal: if Stereo Call Audio is OFF and hardware was stranded in 'tsco' with no
            // external mic running (e.g. after crash/restart), cleanly restore A2DP ('tacl').
            if !isEnabled,
               !briefBounceInFlight,
               releasesInFlight == 0,
               let snapshot,
               snapshot.isInSCO,
               !snapshot.isInputRunning,
               !StereoHFPHardware.isExternalMicActive(excludingPID: getpid()) {
                _ = StereoHFPHardware.setBluetoothFormat(snapshot.outputDeviceID, format: StereoHFPBluetoothProperty.formatA2DP)
            }
            if snapshot?.outputDeviceID == routedElsewhereDeviceID {
                cancelRoutedElsewhereRecheck()
            } else {
                clearRoutedElsewhere()
            }
            recomputeState()
            return
        }

        let outputID = snapshot.outputDeviceID
        let defaultOutputID = StereoHFPHardware.getUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        let isMacDefaultOutput = (defaultOutputID == outputID)
        // Only treat 'hnet' as "Other Device" when AirPods are NOT this Mac's default output and
        // not actively running audio/mic. Otherwise 'hnet' is just a transient unrouted/AACP state.
        if snapshot.isRoutedElsewhere && !isMacDefaultOutput {
            markRoutedElsewhere(snapshot)
            return
        }
        if routedElsewhereDeviceID != 0 {
            if routedElsewhereDeviceID == outputID && idlePauseMode == .micActivity {
                lastExternalMicActivityDate = Date()
                pendingMicIdleRelease = false
            }
            clearRoutedElsewhere()
        }

        if pendingDeviceID == outputID {
            if snapshot.isInputRunning { pendingSawActiveInput = true }
            if snapshot.isInA2DP || snapshot.isHighStereo || (pendingSawActiveInput && !snapshot.isInputRunning) {
                pendingDeviceID = 0
                pendingSawActiveInput = false
                engage(snapshot)
            } else {
                recomputeState()
            }
            return
        }

        if pendingAudioPauseDeviceID == outputID && !snapshot.isHighStereo {
            if snapshot.isOutputRunning {
                cancelAudioPauseRecheck()
            } else {
                scheduleAudioPauseRecheck()
            }
            recomputeState()
            return
        }

        if activeBtfoDeviceID != outputID {
            engage(snapshot)
            return
        }

        if snapshot.isHighStereo { busyEngageAwaitingHighStereo = false }

        if keeperDeferredUntilSCO && snapshot.isInSCO && !engageInFlight {
            keeperDeferredUntilSCO = false
            if prewarmMic { startKeeperForCurrentDevice() }
        } else if prewarmMic && !isKeeperHolding && !keeperStartInFlight && !micPermissionInFlight
                    && !engageInFlight && snapshot.isInSCO
                    && (snapshot.inputDeviceID ?? 0) != 0 && lateKeeperAttempts < 3
                    && micAuthStatus == .authorized {
            lateKeeperAttempts += 1
            startKeeperForCurrentDevice()
        }

        recoverFromLowStereoIfNeeded(snapshot)
        recomputeState()
    }

    private func observeProfileTransitionForPlaybackRecovery(_ snapshot: StereoHFPHeadsetSnapshot?) {
        guard let snapshot else {
            playbackRecoveryWorkItem?.cancel()
            playbackRecoveryWorkItem = nil
            playbackResumeWorkItem?.cancel()
            playbackResumeWorkItem = nil
            lastObservedProfileRaw = nil
            lastObservedInputRunning = false
            return
        }

        let prevProfile = lastObservedProfileRaw
        let prevInput = lastObservedInputRunning
        lastObservedProfileRaw = snapshot.currentProfileRaw
        lastObservedInputRunning = snapshot.isInputRunning

        // Cancel any pending recovery if a new mic session starts.
        if snapshot.currentProfileRaw == StereoHFPAudioProfile.sco.rawValue || snapshot.isInputRunning {
            playbackRecoveryWorkItem?.cancel()
            playbackRecoveryWorkItem = nil
            playbackResumeWorkItem?.cancel()
            playbackResumeWorkItem = nil
            return
        }

        let defaultOutputID = StereoHFPHardware.getUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        let isDefaultOutput = (defaultOutputID == snapshot.outputDeviceID)
        let externalMic = StereoHFPHardware.isExternalMicActive(excludingPID: getpid())
        let now = ProcessInfo.processInfo.systemUptime

        guard MediaRemotePlaybackRecovery.shouldTriggerRecovery(
            previousProfileRaw: prevProfile,
            newProfileRaw: snapshot.currentProfileRaw,
            previousInputRunning: prevInput,
            newInputRunning: snapshot.isInputRunning,
            isAirPodsDefaultOutput: isDefaultOutput,
            isStereoCallTransitioning: engageInFlight || briefBounceInFlight,
            isExternalMicActive: externalMic,
            secondsSinceLastRecovery: now - lastPlaybackRecoveryUptime
        ) else {
            return
        }

        playbackRecoveryWorkItem?.cancel()
        let expectedOutputID = snapshot.outputDeviceID
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.playbackRecoveryWorkItem = nil
            guard !self.engageInFlight,
                  !self.briefBounceInFlight,
                  StereoHFPHardware.isAlive(expectedOutputID),
                  StereoHFPHardware.currentProfile(expectedOutputID) == StereoHFPAudioProfile.a2dp.rawValue,
                  StereoHFPHardware.getUInt32(
                      AudioObjectID(kAudioObjectSystemObject),
                      selector: kAudioHardwarePropertyDefaultOutputDevice
                  ) == expectedOutputID,
                  !StereoHFPHardware.isExternalMicActive(excludingPID: getpid()) else {
                return
            }

            MediaRemotePlaybackRecovery.queryIsNowPlaying { [weak self] isPlaying in
                guard isPlaying else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let fireTime = ProcessInfo.processInfo.systemUptime
                    guard fireTime - self.lastPlaybackRecoveryUptime >= 3.0,
                          !self.engageInFlight,
                          !self.briefBounceInFlight,
                          !StereoHFPHardware.isExternalMicActive(excludingPID: getpid()) else {
                        return
                    }
                    self.lastPlaybackRecoveryUptime = fireTime
                    NSLog("SequoiaPods StereoHFP: recovering stalled playback after SCO→A2DP via MediaRemote pause/play")
                    guard MediaRemotePlaybackRecovery.sendPause() else { return }
                    self.playbackResumeWorkItem?.cancel()
                    let resume = DispatchWorkItem { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.playbackResumeWorkItem = nil
                            guard StereoHFPHardware.isAlive(expectedOutputID),
                                  !StereoHFPHardware.isExternalMicActive(excludingPID: getpid()) else {
                                return
                            }
                            _ = MediaRemotePlaybackRecovery.sendPlay()
                        }
                    }
                    self.playbackResumeWorkItem = resume
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: resume)
                }
            }
        }
        playbackRecoveryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    private func handleToggleChanged() {
        isIdlePaused = false
        idlePauseReason = "Idle"
        pendingMicIdleRelease = false
        if isEnabled { lastExternalMicActivityDate = Date() }
        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        clearRoutedElsewhere()

        if isEnabled {
            // Mutually exclusive with Low Latency: turn Low Latency off first so it never
            // re-writes 'lola'=1 while StereoHFP clears 'gmav' before entering 'tsco'.
            if LowLatencyGameModeController.shared.isEnabled {
                LowLatencyGameModeController.shared.isEnabled = false
            }
            lowStereoRecoveryUsed = false
            if let snapshot = headset, !isPausedForSystemEvent, snapshot.canUseStereoHFP {
                engage(snapshot)
            } else {
                recomputeState()
            }
        } else {
            disengage()
        }
    }

    private func handlePrewarmChanged() {
        if prewarmMic {
            micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if micAuthStatus == .notDetermined {
                requestMicrophonePermission()
            }
        }
        guard isEnabled, activeBtfoDeviceID != 0, !engageInFlight else { return }
        if prewarmMic {
            lateKeeperAttempts = 0
            startKeeperForCurrentDevice()
        } else {
            keeperDeferredUntilSCO = false
            keeperStartInFlight = false
            engine.stopKeeper { [weak self] in
                Task { @MainActor [weak self] in
                    self?.isKeeperHolding = false
                }
            }
        }
    }

    private func applyPresetBehavior(_ preset: StereoHFPPreset) {
        isIdlePaused = false
        idlePauseReason = "Idle"
        pendingMicIdleRelease = false
        if preset == .batterySaver {
            lastExternalMicActivityDate = Date()
        }
        if isEnabled {
            refreshDevices()
        }
    }

    private func engage(_ snapshot: StereoHFPHeadsetSnapshot) {
        let outputID = snapshot.outputDeviceID
        guard outputID != 0, snapshot.canUseStereoHFP else { recomputeState(); return }

        if activeBtfoDeviceID == outputID {
            if !engageInFlight && prewarmMic && !isKeeperHolding && snapshot.isInSCO {
                startKeeperForCurrentDevice()
            }
            recomputeState()
            return
        }

        if activeBtfoDeviceID != 0 { disengage() }
        if StereoHFPHardware.isTrulyRoutedElsewhere(outputID, profile: snapshot.currentProfileRaw) {
            markRoutedElsewhere(snapshot)
            return
        }

        let requiresIdleOutput = busyEngageFailedUIDs.contains(snapshot.outputUID)
        if snapshot.isOutputRunning && requiresIdleOutput && !snapshot.isHighStereo {
            pendingAudioPauseDeviceID = outputID
            recomputeState()
            return
        }

        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()

        let gen = bumpGeneration()
        let inputID = snapshot.inputDeviceID ?? 0
        activeBtfoDeviceID = outputID
        activeInputDeviceID = inputID
        engageInFlight = true
        busyEngageAwaitingHighStereo = false
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        lateKeeperAttempts = 0
        state = .enabling

        micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if prewarmMic && inputID != 0 && micAuthStatus == .notDetermined {
            requestMicrophonePermission()
        }
        let holdInput = prewarmMic && inputID != 0 && micAuthStatus == .authorized

        engine.engage(
            outputID: outputID,
            inputID: inputID,
            holdInput: holdInput,
            allowBusyOutput: !requiresIdleOutput,
            generation: gen
        ) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleEngageOutcome(outcome, outputID: outputID, generation: gen, wantedKeeper: holdInput)
                }
            }
        }
    }

    private func handleEngageOutcome(_ outcome: StereoHFPEngageOutcome, outputID: AudioDeviceID, generation gen: UInt64, wantedKeeper: Bool) {
        guard gen == opGeneration, activeBtfoDeviceID == outputID else { return }
        engageInFlight = false

        switch outcome {
        case .engaged(let keeperHolding, let reachedSCO, let outputWasBusy):
            let alreadyHigh = headset?.outputDeviceID == outputID && headset?.isHighStereo == true
            busyEngageAwaitingHighStereo = outputWasBusy && !alreadyHigh
            isKeeperHolding = keeperHolding
            keeperDeferredUntilSCO = wantedKeeper && !reachedSCO
            refreshDevices()
            for delay in [0.35, 1.05] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.opGeneration == gen else { return }
                        self.refreshDevices()
                    }
                }
            }
        case .outputBusy:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingAudioPauseDeviceID = outputID
            refreshDevices()
        case .waitingForA2DP:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingDeviceID = outputID
            pendingSawActiveInput = headset?.outputDeviceID == outputID && headset?.isInputRunning == true
            refreshDevices()
        case .routedElsewhere:
            if let snapshot = headset, snapshot.outputDeviceID == outputID {
                markRoutedElsewhere(snapshot)
            } else {
                disengage()
            }
            return
        case .failed:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
        case .cancelled:
            break
        }
        recomputeState()
    }

    private func disengage(routeTaken: Bool = false) {
        bumpGeneration()
        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        clearRoutedElsewhere()
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        engageInFlight = false
        busyEngageAwaitingHighStereo = false
        isKeeperHolding = false

        let outputID = activeBtfoDeviceID
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0

        guard outputID != 0 else {
            engine.stopKeeper {}
            recomputeState()
            return
        }

        releasesInFlight += 1
        engine.release(outputID: outputID, inputID: inputID, routeTaken: routeTaken) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.releasesInFlight -= 1
                    self.refreshDevices()
                }
            }
        }
        recomputeState()
    }

    private func startKeeperForCurrentDevice() {
        let outputID = activeBtfoDeviceID
        guard outputID != 0, let inputID = headset?.inputDeviceID, inputID != 0 else { return }
        micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micAuthStatus {
        case .authorized:
            guard !keeperStartInFlight else { return }
            keeperStartInFlight = true
            let gen = opGeneration
            engine.startKeeper(outputID: outputID, inputID: inputID) { [weak self] held in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.opGeneration == gen else { return }
                        self.keeperStartInFlight = false
                        self.isKeeperHolding = held
                    }
                }
            }
        case .notDetermined:
            requestMicrophonePermission()
        default:
            isKeeperHolding = false
        }
    }

    private func handleInputDeviceDied(_ deadID: AudioDeviceID) {
        isKeeperHolding = false
        if activeBtfoDeviceID != 0 && activeInputDeviceID == deadID {
            disengage()
        } else {
            refreshDevices()
        }
    }

    private func recoverFromLowStereoIfNeeded(_ snapshot: StereoHFPHeadsetSnapshot) {
        guard snapshot.isLowStereo, !engageInFlight, releasesInFlight == 0 else { return }
        if busyEngageAwaitingHighStereo {
            busyEngageFailedUIDs.insert(snapshot.outputUID)
            disengage()
            if snapshot.isOutputRunning {
                pendingAudioPauseDeviceID = snapshot.outputDeviceID
            } else {
                engage(snapshot)
            }
            return
        }
        guard !lowStereoRecoveryUsed, !snapshot.isOutputRunning else { return }
        lowStereoRecoveryUsed = true
        disengage()
        engage(snapshot)
    }

    private func handleHIDBlocking(_ snapshot: StereoHFPHeadsetSnapshot?) {
        let blocked = snapshot?.isBlockedByHID ?? false
        if blocked && isEnabled && (activeBtfoDeviceID != 0 || pendingDeviceID != 0 || pendingAudioPauseDeviceID != 0) {
            disengage()
        }
        if blocked || snapshot?.isDegradedMono == true {
            guard !hidFetchInFlight else { return }
            if let last = lastHIDFetch, Date().timeIntervalSince(last) < 15 { return }
            hidFetchInFlight = true
            lastHIDFetch = Date()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let names = StereoHFPBluetoothHID.queryConnectedBluetoothHIDNames()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.hidFetchInFlight = false
                        self.connectedHIDDevices = names
                        self.recomputeState()
                    }
                }
            }
        } else if !connectedHIDDevices.isEmpty {
            connectedHIDDevices = []
            lastHIDFetch = nil
        }
    }

    private func scheduleAudioPauseRecheck() {
        guard audioPauseRecheck == nil else { return }
        audioPauseRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            self.audioPauseRecheck = nil
            guard self.isEnabled, !self.isPausedForSystemEvent,
                  let snapshot = self.headset,
                  snapshot.outputDeviceID == self.pendingAudioPauseDeviceID,
                  !snapshot.isOutputRunning else { return }
            self.engage(snapshot)
        }
    }

    private func cancelAudioPauseRecheck() {
        audioPauseRecheck?.cancel()
        audioPauseRecheck = nil
    }

    private func markRoutedElsewhere(_ snapshot: StereoHFPHeadsetSnapshot) {
        if activeBtfoDeviceID == snapshot.outputDeviceID {
            disengage(routeTaken: true)
        } else if activeBtfoDeviceID != 0 {
            disengage()
        }
        pendingMicIdleRelease = false
        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        routedElsewhereDeviceID = snapshot.outputDeviceID
        if routedElsewhereRecheck == nil {
            routedElsewhereRecheck = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard let self, !Task.isCancelled else { return }
                    guard self.routedElsewhereDeviceID != 0, self.isEnabled, !self.isPausedForSystemEvent else {
                        self.routedElsewhereRecheck = nil
                        return
                    }
                    self.refreshDevices()
                }
            }
        }
        recomputeState()
    }

    private func clearRoutedElsewhere() {
        routedElsewhereDeviceID = 0
        cancelRoutedElsewhereRecheck()
    }

    private func cancelRoutedElsewhereRecheck() {
        routedElsewhereRecheck?.cancel()
        routedElsewhereRecheck = nil
    }

    private func recomputeState() {
        if let snapshot = headset, snapshot.isBlockedByHID {
            state = .blockedByBluetoothHID(devices: connectedHIDDevices)
            return
        }
        guard let snapshot = headset, snapshot.canUseStereoHFP else {
            state = .unavailable
            return
        }
        if !isEnabled {
            state = releasesInFlight > 0 ? .disabling : .off
            return
        }
        if pauseOnSleep && isSleeping {
            state = .pausedForIdleOrLock(reason: "Sleep")
            return
        }
        if pauseOnScreenLock && isScreenLocked {
            state = .pausedForIdleOrLock(reason: "Locked")
            return
        }
        if isIdlePaused {
            state = .pausedForIdleOrLock(reason: idlePauseReason)
            return
        }
        if routedElsewhereDeviceID == snapshot.outputDeviceID {
            state = .waitingForOtherDevice
            return
        }
        if pendingDeviceID == snapshot.outputDeviceID {
            state = .pendingMicReset
            return
        }
        if pendingAudioPauseDeviceID == snapshot.outputDeviceID {
            state = .pendingAudioPause
            return
        }
        if briefBounceInFlight {
            state = .enabling
            return
        }
        if activeBtfoDeviceID == snapshot.outputDeviceID {
            if engageInFlight {
                state = .enabling
            } else if snapshot.isHighStereo {
                state = .activeHighStereo
            } else if snapshot.isInSCO {
                state = .activeLowOrDegraded(sampleRate: snapshot.nominalSampleRate)
            } else {
                state = .enabling
            }
            return
        }
        state = releasesInFlight > 0 ? .enabling : .off
    }

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        opGeneration &+= 1
        engine.noteRequest(generation: opGeneration)
        return opGeneration
    }

    // MARK: - Listeners & Lifecycle

    private func installSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            let addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if let token = StereoHFPListenerToken.register(objectID: sysObj, address: addr, queue: listenerQueue, block: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshDevices() }
            }) {
                systemListeners.append(token)
            }
        }
    }

    private func observeHeadsetListeners(_ snapshot: StereoHFPHeadsetSnapshot?) {
        let outID = snapshot?.outputDeviceID ?? 0
        let inID = snapshot?.inputDeviceID ?? 0
        if outID == observedOutputID && inID == observedInputID { return }

        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        observedOutputID = outID
        observedInputID = inID

        if outID != 0 {
            let selectors: [AudioObjectPropertySelector] = [
                StereoHFPBluetoothProperty.currentAudioProfile,
                StereoHFPBluetoothProperty.stereoHFPSupported,
                StereoHFPBluetoothProperty.stereoHFPAllowed,
                kAudioDevicePropertyNominalSampleRate,
                kAudioDevicePropertyDeviceIsRunningSomewhere,
                kAudioDevicePropertyDeviceIsAlive
            ]
            for sel in selectors {
                let addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                if let token = StereoHFPListenerToken.register(objectID: outID, address: addr, queue: listenerQueue, block: { [weak self] in
                    Task { @MainActor [weak self] in self?.refreshDevices() }
                }) {
                    deviceListeners.append(token)
                }
            }
        }

        if inID != 0 && inID != outID {
            let addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if let token = StereoHFPListenerToken.register(objectID: inID, address: addr, queue: listenerQueue, block: { [weak self] in
                Task { @MainActor [weak self] in self?.refreshDevices() }
            }) {
                deviceListeners.append(token)
            }
        }
    }

    private func installLifecycleObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSleeping = true
                if self.pauseOnSleep && self.activeBtfoDeviceID != 0 {
                    self.disengage()
                } else {
                    self.recomputeState()
                }
            }
        })
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSleeping = false
                if self.idlePauseMode == .micActivity {
                    self.lastExternalMicActivityDate = Date()
                    self.pendingMicIdleRelease = false
                    self.isIdlePaused = false
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.refreshDevices()
            }
        })

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScreenLocked = true
                if self.pauseOnScreenLock && self.activeBtfoDeviceID != 0 {
                    self.disengage()
                } else {
                    self.recomputeState()
                }
            }
        })
        distributedObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScreenLocked = false
                if self.idlePauseMode != .micActivity {
                    self.isIdlePaused = false
                    self.idlePauseReason = "Idle"
                }
                self.refreshDevices()
            }
        })
    }

    private func startIdleTimer() {
        idleTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIdleState()
            }
        }
        timer.tolerance = 5.0
        idleTimer = timer
    }

    private func checkIdleState() {
        guard isEnabled, idlePauseMode != .off else {
            pendingMicIdleRelease = false
            if isIdlePaused { isIdlePaused = false; idlePauseReason = "Idle"; refreshDevices() }
            return
        }

        let userIdle = currentUserIdleSeconds()
        if idlePauseMode == .micActivity {
            let ownPID = getpid()
            discoveryQueue.async { [weak self] in
                let micActive = StereoHFPHardware.isExternalMicActive(excludingPID: ownPID)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.evaluateMicIdle(userIdle: userIdle, micActive: micActive)
                    }
                }
            }
            return
        }

        // Balanced preset: pause after 10 min away (deferred up to 30 min while audio plays)
        let limitSeconds: TimeInterval = 10 * 60
        let hardCapSeconds: TimeInterval = 30 * 60
        if userIdle >= limitSeconds {
            guard activeBtfoDeviceID != 0 else { return }
            if deferReleaseWhilePlaying && userIdle < hardCapSeconds && headset?.isOutputRunning == true {
                return
            }
            isIdlePaused = true
            idlePauseReason = "Idle"
            disengage()
        } else if isIdlePaused && userIdle < 30.0 {
            isIdlePaused = false
            idlePauseReason = "Idle"
            refreshDevices()
        }
    }

    private func evaluateMicIdle(userIdle: TimeInterval, micActive: Bool) {
        lastKnownExternalMicActive = micActive
        if micActive {
            lastExternalMicActivityDate = Date()
            pendingMicIdleRelease = false
            if isIdlePaused { isIdlePaused = false; idlePauseReason = "Idle"; refreshDevices() }
            return
        }
        let micLimitSeconds: TimeInterval = 15 * 60
        guard Date().timeIntervalSince(lastExternalMicActivityDate) >= micLimitSeconds,
              activeBtfoDeviceID != 0 else { return }

        if deferReleaseWhilePlaying && userIdle < 30 * 60 && headset?.isOutputRunning == true {
            pendingMicIdleRelease = true
            return
        }
        pendingMicIdleRelease = false
        isIdlePaused = true
        idlePauseReason = "Mic Idle"
        disengage()
    }

    private func currentUserIdleSeconds() -> TimeInterval {
        let events: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .flagsChanged]
        var minSeconds = TimeInterval.greatestFiniteMagnitude
        for type in events {
            let secs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if secs < minSeconds { minSeconds = secs }
        }
        return minSeconds == .greatestFiniteMagnitude ? 0 : minSeconds
    }
}
