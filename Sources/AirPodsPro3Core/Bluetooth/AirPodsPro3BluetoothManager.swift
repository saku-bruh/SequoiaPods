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
    private var lastUserPersonalizedVolumeChangeTime: Date = .distantPast
    private var lastWidgetReloadSignature: String = ""
    private var hasReceivedLiveL2CAPBattery: Bool = false
    private var lastBLELidClosedTime: Date = .distantPast
    private var pendingAdaptiveSendWorkItem: DispatchWorkItem?
    private var pendingAdaptivePersistWorkItem: DispatchWorkItem?
    private var pendingConversationalAwareness: Bool?
    private var pendingPersonalizedVolume: Bool?
    private var blePeekCentral: CBCentralManager?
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
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.advancedSessionActive {
                    // Close our L2CAP socket cleanly on quit without dropping active audio right before exit.
                    self.endAdvancedSession(reconnect: false, resetLink: false)
                }
                StereoHFPController.shared.shutdownForTermination()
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
        AirPodsHardwareSwitchController.shared.onAACPPacketReceived = { [weak self] frame in
            self?.handleIncomingL2CAPData(frame)
        }
        AirPodsHardwareSwitchController.shared.onPhaseChanged = { [weak self] phase in
            guard let self else { return }
            self.aacpSessionPhase = phase
            self.advancedSessionActive = (phase != .inactive && phase != .restoring)
            if phase.isActive {
                if let pendingCA = self.pendingConversationalAwareness {
                    self.pendingConversationalAwareness = nil
                    self.setConversationalAwareness(pendingCA)
                }
                if let pendingPV = self.pendingPersonalizedVolume {
                    self.pendingPersonalizedVolume = nil
                    self.setPersonalizedVolume(pendingPV)
                }
            } else if !phase.isInFlight {
                self.pendingConversationalAwareness = nil
                self.pendingPersonalizedVolume = nil
            }
            if !phase.isActive && self.state.heartRateMonitoringEnabled {
                self.state.heartRateMonitoringEnabled = false
                self.state.latestHeartRate = nil
            }
            if phase == .inactive {
                self.pollLiveHardwareState()
            }
        }
        AirPodsHardwareSwitchController.shared.onTrafficUpdated = { [weak self] in
            self?.aacpTrafficSummary = AirPodsHardwareSwitchController.shared.trafficSummary
        }

        // 1. Register for Classic Bluetooth connections (hopped safely to MainActor)
        if connectNotification == nil {
            connectNotification = IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(handleBluetoothDeviceConnected(_:device:))
            )
        }

        // 2. Register for IOKit Power Source notifications (instant 1% battery & charging updates)
        registerPowerSourceNotifications()

        // 3. Direct fast lookup by cached MAC address (no slow Bluetooth discovery scan)
        connectCachedDeviceDirectly()

        // 4. Start 2.0s live hardware synchronization timer
        startLiveHardwarePollTimer()

        // 5. Subscribe to bluetoothd's iCloud-decrypted 0x2029 (Closed U2 Case) & 0x2027 BLE logs
        startBluetoothdMagicPairingLogStream()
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

    public func connectCachedDeviceDirectly() {
        let iokitConnected = SharedBatteryStore.applyLiveIOKitPowerSources(to: &state)

        // Look up ONLY genuine AirPods Pro 3 (`0x2027` / `0x2028` / `0x2029`)
        if let dev = AirPodsHardwareSwitchController.shared.device(forAddress: state.macAddress),
           AirPodsHardwareSwitchController.isAirPodsPro3Device(dev) {
            AirPodsHardwareSwitchController.shared.bindDevice(dev)
            registerDisconnectNotification(for: dev)
            if let name = dev.name, !name.isEmpty {
                state.deviceName = name
            }
            if let addr = dev.addressString, !addr.isEmpty {
                state.macAddress = addr
            }
            if dev.isConnected() || iokitConnected {
                state.isConnected = true
                _ = AirPodsHardwareSwitchController.setAsDefaultCoreAudioOutputDevice(
                    macAddress: state.macAddress,
                    deviceName: state.deviceName
                )
                syncFromClassicPeer()
            } else {
                state.isConnected = false
                state.isLeftInEar = false
                state.isRightInEar = false
            }
        } else {
            state.isConnected = iokitConnected
            if !iokitConnected {
                state.isLeftInEar = false
                state.isRightInEar = false
            }
        }

        refreshHardwareMetadataIfNeeded()
        SpatialAudioController.shared.configure(macAddress: state.macAddress)
        StereoHFPController.shared.configure(macAddress: state.macAddress)
        connectionStatusDescription = state.placementSummary
        persistAndReloadWidgets()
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
            _ = AirPodsHardwareSwitchController.setAsDefaultCoreAudioOutputDevice(
                macAddress: addr.isEmpty ? self.state.macAddress : addr,
                deviceName: name.isEmpty ? self.state.deviceName : name
            )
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
            self.hasReceivedLiveL2CAPBattery = false
            self.preDuckVolume = nil
            self.state.isConnected = false
            self.state.isCaseLidOpen = false
            self.state.isLeftInEar = false
            self.state.isRightInEar = false
            self.state.isConversationDuckingActive = false
            self.state.latestHeartRate = nil
            SpatialAudioController.shared.refresh()
            self.connectionStatusDescription = self.state.placementSummary
            self.persistAndReloadWidgets()
        }
    }

    // MARK: - Live `CBClassicPeer` & `IOPowerSources` Synchronization

    public func pollLiveHardwareState() {
        // Avoid flickering to Disconnected during the intentional 1.5s reconnect of an AACP takeover.
        if AirPodsHardwareSwitchController.shared.isExpectingTakeoverDisconnect {
            return
        }
        let before = state
        let wasConnected = state.isConnected
        let wasBothInCase = state.areBothBudsInCase
        let iokitConnected = SharedBatteryStore.applyLiveIOKitPowerSources(
            to: &state,
            includeAccessories: !hasReceivedLiveL2CAPBattery
        )
        let hasAACP = AirPodsHardwareSwitchController.shared.hasActiveAACPSocket
        let boundDevice: IOBluetoothDevice? = {
            guard let dev = AirPodsHardwareSwitchController.shared.device(forAddress: state.macAddress),
                  AirPodsHardwareSwitchController.isAirPodsPro3Device(dev) else {
                return nil
            }
            return dev
        }()
        if let boundDevice {
            registerDisconnectNotification(for: boundDevice)
        }
        let classicConnected = boundDevice?.isConnected() ?? false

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
            syncFromClassicPeer()
            SpatialAudioController.shared.configure(macAddress: state.macAddress)
            StereoHFPController.shared.configure(macAddress: state.macAddress)
            // If Classic Bluetooth just connected with both buds in case, or both buds were just placed
            // into the case while connected, the lid is open unless BLE just reported LidClosed.
            if Date().timeIntervalSince(lastBLELidClosedTime) > 3.0
                && ((!wasConnected && state.areBothBudsInCase) || (!wasBothInCase && state.areBothBudsInCase)) {
                state.isCaseLidOpen = true
            }
        } else {
            state.isCaseLidOpen = false
            SpatialAudioController.shared.refresh()
            triggerOneShotBLECasePeekIfNeeded()
        }
        connectionStatusDescription = state.placementSummary

        if state != before {
            persistAndReloadWidgets()
        }
    }

    private func syncFromClassicPeer() {
        guard let peer = AirPodsHardwareSwitchController.shared.classicPeer(forAddress: state.macAddress),
              AirPodsHardwareSwitchController.isAirPodsPro3Peer(peer) else {
            return
        }

        if let name = peer.value(forKey: "name") as? String, !name.isEmpty {
            state.deviceName = name
        }
        if let pid = peer.value(forKey: "productID") as? UInt16, AirPodsPro3Hardware.isAirPodsPro3(productID: pid) {
            state.productID = pid
        }
        if let serial = peer.value(forKey: "serialNumber") as? String, !serial.isEmpty {
            state.serialNumber = serial
        }

        // Only fall back to CBClassicPeer battery if IOKit had no readings yet (`0` on CBClassicPeer means unavailable)
        if !hasReceivedLiveL2CAPBattery && !AirPodsHardwareSwitchController.shared.hasActiveAACPSocket {
            if state.leftBattery < 0, let left = peer.value(forKey: "batteryPercentLeft") as? Int, (1...100).contains(left) {
                state.leftBattery = left
            }
            if state.rightBattery < 0, let right = peer.value(forKey: "batteryPercentRight") as? Int, (1...100).contains(right) {
                state.rightBattery = right
            }
            if let caseBatt = peer.value(forKey: "batteryPercentCase") as? Int, (1...100).contains(caseBatt) {
                state.caseBattery = caseBatt
                state.isCaseBeaconActive = true
                SharedBatteryStore.shared.saveLastCaseBattery(caseBatt)
            }
        }
        triggerOneShotBLECasePeekIfNeeded()

        if !AirPodsHardwareSwitchController.shared.hasActiveAACPSocket && Date().timeIntervalSince(lastUserModeChangeTime) >= 1.5 {
            if let rawMode = peer.value(forKey: "listeningMode") as? UInt8,
               let mode = ListeningMode(rawValue: rawMode) {
                state.listeningMode = mode
            }
        }

        // Listening Mode Configs Mask (stem Press-and-Hold cycle)
        if Date().timeIntervalSince(lastUserCycleMaskChangeTime) >= 1.5,
           let mask = peer.value(forKey: "listeningModeConfigs") as? UInt32, mask > 0 {
            state.listeningModeConfigsMask = mask & 0x0F
        }

        // One-Bud ANC Mode (1 = Enabled, 2 = Disabled)
        if let oneBud = peer.value(forKey: "oneBudANCMode") as? UInt8, oneBud > 0 {
            state.oneBudANCEnabled = (oneBud == 1)
        }

        // Automatic Ear Detection
        if let inEarDet = peer.value(forKey: "inEarDetectionEnabled") as? Bool {
            state.inEarDetectionEnabled = inEarDet
        } else if let inEarDetInt = peer.value(forKey: "inEarDetectionEnabled") as? Int {
            state.inEarDetectionEnabled = (inEarDetInt != 0)
        }

        // Microphone Mode (0 = Automatic, 1 = Always Left, 2 = Always Right)
        if let rawMic = peer.value(forKey: "micMode") as? UInt8,
           let mic = MicrophoneMode(rawValue: rawMic) {
            state.microphoneMode = mic
        }

        // Smart Routing / Automatic Connection
        if let smartRouting = peer.value(forKey: "smartRoutingEnabled") as? UInt8, smartRouting > 0 {
            state.automaticConnectionEnabled = (smartRouting == 1)
        }

        // In-Ear / In-Case Placement from primaryInEarStatus & secondaryInEarStatus
        // 0 = inEar, 1 = outOfEar, 2 = inCase, 3 = notDetected / unknown
        if let pStatus = peer.value(forKey: "primaryInEarStatus") as? UInt8,
           let sStatus = peer.value(forKey: "secondaryInEarStatus") as? UInt8,
           (pStatus <= 2 || sStatus <= 2) {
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
        lastUserPersonalizedVolumeChangeTime = Date()
        state.personalizedVolumeEnabled = enabled
        if aacpSessionPhase.isActive {
            sendAACPFrame(
                AACPPacketBuilder.setPersonalizedVolume(enabled: enabled),
                summary: "Adaptive Volume → \(enabled ? "ON" : "OFF")"
            )
        } else if state.isConnected {
            pendingPersonalizedVolume = enabled
            if !aacpSessionPhase.isInFlight {
                startAdvancedSession()
            }
        }
        persistAndReloadWidgets()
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
        pendingConversationalAwareness = nil
        pendingPersonalizedVolume = nil
        if state.isConversationDuckingActive || preDuckVolume != nil {
            state.isConversationDuckingActive = false
            if let restore = preDuckVolume {
                Self.setSystemOutputVolume(restore)
                preDuckVolume = nil
            }
        }
        let needsHRMFlush = state.heartRateMonitoringEnabled
        if needsHRMFlush {
            stopHeartRateSession()
        }
        advancedSessionActive = false
        if !reconnect || !resetLink {
            aacpSessionPhase = .inactive
        }
        aacpTrafficSummary = ""
        AirPodsHardwareSwitchController.shared.endAACPSession(
            macAddress: state.macAddress,
            reconnect: reconnect,
            resetLink: resetLink,
            flushDelay: needsHRMFlush ? 0.18 : 0
        )
        persistAndReloadWidgets()
    }

    public func setHeartRateMonitoring(_ enabled: Bool) {
        // Heart rate streams over the AACP channel, so it only exists inside a verified active session.
        guard !enabled || aacpSessionPhase.isActive else { return }
        state.heartRateMonitoringEnabled = enabled
        if enabled {
            startHeartRateSession()
        } else {
            stopHeartRateSession()
        }
        persistAndReloadWidgets()
    }

    public func startHeartRateSession() {
        state.latestHeartRate = nil
        let initialFrames = hrMachine.beginActivation()
        for frame in initialFrames {
            sendAACPFrame(frame, summary: "HRM Step 1: STOP_HEAD (0x0E)")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.state.heartRateMonitoringEnabled else { return }
            self.sendAACPFrame(RTBuddyHeartRateMachine.connect0Payload, summary: "HRM Step 2a: CONNECT0")
            self.sendAACPFrame(RTBuddyHeartRateMachine.caps0Payload, summary: "HRM Step 2b: CAPS0")
            self.sendAACPFrame(RTBuddyHeartRateMachine.connect4Payload, summary: "HRM Step 2c: CONNECT4")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self] in
            guard let self, self.state.heartRateMonitoringEnabled else { return }
            self.sendAACPFrame(RTBuddyHeartRateMachine.caps4Payload, summary: "HRM Step 3a: CAPS4")
            self.sendAACPFrame(RTBuddyHeartRateMachine.hrOnPayload, summary: "HRM Step 3b: HR_ON (0x30 = 1)")
            self.sendAACPFrame(RTBuddyHeartRateMachine.startHRStreamPayload, summary: "HRM Step 3c: START_HR (0x13 @ 1Hz)")
        }
    }

    public func stopHeartRateSession() {
        state.heartRateMonitoringEnabled = false
        state.latestHeartRate = nil
        let cleanupFrames = hrMachine.stopActivation()
        for frame in cleanupFrames {
            sendAACPFrame(frame, summary: "Stop Heart Rate Session")
        }
    }

    public func setPPEHearingProtection(_ enabled: Bool) {
        state.hearingHealth.ppeHearingProtectionEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setPPEHearingProtection(enabled: enabled),
            summary: "Hearing Protection → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setPPECapLevel(_ dBA: Int) {
        state.hearingHealth.ppeCapLeveldB = dBA
        sendAACPFrame(
            AACPPacketBuilder.setPPECapLevel(dBA: dBA),
            summary: "Hearing Protection Cap → \(dBA) dBA"
        )
        persistAndReloadWidgets()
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

    public func setCaseToneVolume(_ volume: Int) {
        state.caseToneVolume = max(0, min(100, volume))
        sendAACPFrame(
            AACPPacketBuilder.setCaseToneVolume(state.caseToneVolume),
            summary: "Case Tone Volume → \(state.caseToneVolume)%"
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
        recordPacket(.tx, summary: summary, data: data)
        _ = AirPodsHardwareSwitchController.shared.writeRawAACP(data, macAddress: state.macAddress)
    }

    public func handleIncomingL2CAPData(_ data: Data) {
        guard let event = AACPPacketParser.parse(data) else { return }

        switch event {
        case .handshakeAck, .connect4Ack, .rtBuddyServiceAck:
            guard state.heartRateMonitoringEnabled else { return }
            let nextFrames = hrMachine.handleIncomingEvent(event)
            for frame in nextFrames {
                sendAACPFrame(frame, summary: "HRM Handshake Step")
            }

        case .batteryUpdate(let readings):
            hasReceivedLiveL2CAPBattery = true
            for reading in readings {
                switch reading.component {
                case .leftBud, .singleHeadphone:
                    if reading.status != .disconnected {
                        state.leftBattery = reading.level
                        let rawCharging = (reading.status == .charging) && reading.level < 100
                        let paused80 = !rawCharging && state.isLeftInCase && (78...82).contains(reading.level) && state.caseBattery >= 10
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
                        let paused80 = !rawCharging && state.isRightInCase && (78...82).contains(reading.level) && state.caseBattery >= 10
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
                        state.isCaseCharging = (reading.status == .charging) && reading.level < 100
                        if state.isCaseCharging || !(78...82).contains(reading.level) {
                            state.isCasePausedAt80 = false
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
            case .adaptiveVolumeConfig:
                if Date().timeIntervalSince(lastUserPersonalizedVolumeChangeTime) >= 1.5 {
                    state.personalizedVolumeEnabled = (first == 0x01)
                }
            case .listeningModeCycleMask:
                if Date().timeIntervalSince(lastUserCycleMaskChangeTime) >= 1.5, first > 0 {
                    state.listeningModeConfigsMask = UInt32(first & 0x0F)
                }
            case .allowOffListeningMode:
                state.allowOffListeningMode = (first == 0x01)
            case .sleepDetectionConfig:
                state.sleepDetectionEnabled = (first == 0x01)
            case .ppeToggleConfig:
                state.hearingHealth.ppeHearingProtectionEnabled = (first == 0x01)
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
            recordHeartRateSample(sample)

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
            state.isLeftInCase = decoded.isLeftInCase
            state.isLeftInEar = decoded.isLeftInCase ? false : decoded.isLeftInEar
            SharedBatteryStore.shared.saveLastBudBattery(left: decoded.leftBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.leftBattery < 0 {
            state.isLeftCharging = false
            state.isLeftPausedAt80 = false
            state.isLeftInCase = false
        }
        if (0...100).contains(decoded.rightBattery) {
            state.rightBattery = decoded.rightBattery
            state.isRightCharging = decoded.isRightCharging
            state.isRightPausedAt80 = decoded.isRightPausedAt80
            state.isRightInCase = decoded.isRightInCase
            state.isRightInEar = decoded.isRightInCase ? false : decoded.isRightInEar
            SharedBatteryStore.shared.saveLastBudBattery(right: decoded.rightBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.rightBattery < 0 {
            state.isRightCharging = false
            state.isRightPausedAt80 = false
            state.isRightInCase = false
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

    private static let bluetoothdLogPredicate =
        "subsystem == \"com.apple.bluetooth\" AND category == \"CBDaemonServer\" AND ((eventMessage CONTAINS \"AMfD <4c 00 07\" AND (eventMessage CONTAINS \"06 29 20\" OR eventMessage CONTAINS \"01 27 20\" OR eventMessage CONTAINS \"01 28 20\")) OR eventMessage CONTAINS \"PID 0x2027\" OR eventMessage CONTAINS \"PID 0x2028\")"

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
                }
            }
        }

        // 2. Real-time stream of bluetoothd's iCloud-decrypted 0x2029 (Closed U2 Case) & 0x2027/0x2028 BLE logs
        let stream = Process()
        stream.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        stream.arguments = [
            "stream",
            "--style", "compact",
            "--predicate", predicate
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
            guard !packets.isEmpty || !statusUpdates.isEmpty else { return }
            Task { @MainActor in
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
