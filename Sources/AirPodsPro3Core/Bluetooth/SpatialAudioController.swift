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
    private var optimisticHoldUntil: Date = .distantPast
    private var pendingConfirmWorkItem: DispatchWorkItem?

    private init() {
        installSystemListeners()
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
            if observedDeviceID != kAudioObjectUnknown {
                removeDeviceListeners()
            }
            if status != SpatialAudioStatus() {
                status = SpatialAudioStatus()
            }
            return
        }

        if devID != observedDeviceID {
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

        let hasLiveClient = acsc > 0 && Self.isValidSpatialClientPID(acsc)
        let isAvailable = (spap != 0) && (spav != 0 || spsv != 0) && hasLiveClient
        let isMultichannel = (spav != 0) && (spsv == 0 || spnc > 2 || spfi == FourCC.qc3 || spfi == FourCC.ec3 || spfi == FourCC.ac3 || spfi == FourCC.apac)
        let headTrackingEnabled = (htav != 0) && (htac != 0)
        let headTrackingBlocked = (htav != 0) && (htac == 0)

        let spatialEnabled: Bool = {
            if !isAvailable { return false }
            return isMultichannel ? (spcs != 0) : (spss != 0 || spcs != 0)
        }()

        let resolvedMode: SpatialAudioMode = {
            if let held = optimisticMode, Date() < optimisticHoldUntil, isAvailable {
                return held
            }
            guard spatialEnabled else { return .off }
            return (headTrackingEnabled && htst != 0) ? .headTracked : .fixed
        }()

        let formatLabel: String? = {
            guard isAvailable else { return nil }
            if spfi == FourCC.qc3 || spfi == FourCC.ec3 || spfi == FourCC.apac {
                return "Dolby Atmos"
            }
            if spfi == FourCC.ac3 {
                return "Dolby Audio"
            }
            if let overrideStr = getCFStringProperty(devID, selector: FourCC.spfo), !overrideStr.isEmpty {
                return overrideStr
            }
            return isMultichannel ? "Multichannel" : "Stereo"
        }()

        let next = SpatialAudioStatus(
            isSupported: spap != 0,
            isAvailable: isAvailable,
            isMultichannel: isMultichannel,
            isHeadTrackingAvailable: headTrackingEnabled,
            isHeadTrackingDisabledByAccessibility: headTrackingBlocked,
            mode: resolvedMode,
            channelCount: spnc,
            formatLabel: formatLabel
        )
        if next != status {
            status = next
        }
    }

    @discardableResult
    public func setMode(_ mode: SpatialAudioMode) -> Bool {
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
            guard htav != 0 && htac != 0 else {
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

        // BTAudioHALPlugin debounces UI readback by ~250ms (`delaySpatialUIUpdate`); hold optimistic UI briefly.
        optimisticMode = mode
        optimisticHoldUntil = Date().addingTimeInterval(0.65)
        var updated = status
        updated.mode = mode
        status = updated

        pendingConfirmWorkItem?.cancel()
        let confirm = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.optimisticMode = nil
            self.optimisticHoldUntil = .distantPast
            self.refresh()
        }
        pendingConfirmWorkItem = confirm
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.70, execute: confirm)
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
