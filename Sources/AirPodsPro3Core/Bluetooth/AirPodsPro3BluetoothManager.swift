import AppKit
import AudioToolbox
import Combine
import CoreAudio
@preconcurrency import CoreBluetooth
import CoreMotion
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
    /// True while SequoiaPods holds the AirPods' AACP channel (Advanced controls). Handoff to the
    /// iPhone/iPad and Control Center's noise control don't work during it.
    @Published public private(set) var advancedSessionActive: Bool = false
    @Published public private(set) var applyingAdaptiveStrength: Bool = false

    // Bluetooth & Sensor Handles
    private var aacpChannel: IOBluetoothL2CAPChannel?
    private var connectNotification: IOBluetoothUserNotification?
    private let motionManager = CMHeadphoneMotionManager()
    private var powerSourceRunLoopSource: CFRunLoopSource?

    // Protocol State Machines & Keys
    private var hrMachine = RTBuddyHeartRateMachine()
    private var irkKey: Data?
    private var encKey: Data?
    private var preDuckVolume: Float32?
    private var pollTimer: Timer?
    private var lastUserModeChangeTime: Date = .distantPast
    private var lastWidgetReloadSignature: String = ""
    private var hasReceivedLiveL2CAPBattery: Bool = false
    private var blePeekCentral: CBCentralManager?
    private var lastBLEPeekTime: Date = .distantPast
    private var logStreamProcess: Process?

    private override init() {
        var initialState = SharedBatteryStore.shared.loadState()
        // Always keep Heart Rate Monitoring OFF by default on launch so it never runs 24/7
        initialState.heartRateMonitoringEnabled = false
        initialState.latestHeartRate = nil
        self.state = initialState
        super.init()

        let keys = SharedBatteryStore.shared.loadMagicKeys()
        self.irkKey = keys.irk
        self.encKey = keys.encKey

        startMonitoring()
        SharedBatteryStore.shared.saveState(self.state, reloadWidget: true)
    }

    // MARK: - Lifecycle & Fast Direct Connection (<1s)

    public func startMonitoring() {
        AirPodsHardwareSwitchController.shared.onAACPPacketReceived = { [weak self] frame in
            self?.handleIncomingL2CAPData(frame)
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
        SharedBatteryStore.applyLiveIOKitPowerSources(to: &state)

        // Use cached MAC address directly without full inquiry scan
        if let dev = AirPodsHardwareSwitchController.shared.device(forAddress: state.macAddress),
           dev.isConnected() {
            AirPodsHardwareSwitchController.shared.bindDevice(dev)
            state.isConnected = true
            if let name = dev.name, !name.isEmpty {
                state.deviceName = name
            }
            if let addr = dev.addressString, !addr.isEmpty {
                state.macAddress = addr
            }
            _ = AirPodsHardwareSwitchController.setAsDefaultCoreAudioOutputDevice(
                macAddress: state.macAddress,
                deviceName: state.deviceName
            )
            syncFromClassicPeer()
            AirPodsHardwareSwitchController.shared.ensureAACPChannelOpen(
                macAddress: state.macAddress,
                keepHeartRateOff: !state.heartRateMonitoringEnabled
            )
            connectionStatusDescription = state.placementSummary
        } else {
            // One-time fallback to already-paired list if MAC address changed
            let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
            if let dev = paired.first(where: { $0.isConnected() && ($0.name ?? "").localizedCaseInsensitiveContains("airpods") }) {
                AirPodsHardwareSwitchController.shared.bindDevice(dev)
                state.isConnected = true
                if let name = dev.name, !name.isEmpty { state.deviceName = name }
                if let addr = dev.addressString, !addr.isEmpty { state.macAddress = addr }
                _ = AirPodsHardwareSwitchController.setAsDefaultCoreAudioOutputDevice(
                    macAddress: state.macAddress,
                    deviceName: state.deviceName
                )
                syncFromClassicPeer()
                AirPodsHardwareSwitchController.shared.ensureAACPChannelOpen(
                    macAddress: state.macAddress,
                    keepHeartRateOff: !state.heartRateMonitoringEnabled
                )
                connectionStatusDescription = state.placementSummary
            }
        }
        persistAndReloadWidgets()
    }

    /// Invoked by IOBluetooth on `com.apple.bluetooth.iobluetooth.coordinatorQueue`.
    /// MUST be `nonisolated` and hop to `@MainActor` to prevent background-thread SwiftUI/ImageRenderer crashes!
    @objc nonisolated private func handleBluetoothDeviceConnected(
        _ notification: IOBluetoothUserNotification?,
        device: IOBluetoothDevice?
    ) {
        let addr = device?.addressString ?? ""
        let name = device?.name ?? ""
        guard name.localizedCaseInsensitiveContains("airpods") || !addr.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if !addr.isEmpty, let dev = AirPodsHardwareSwitchController.shared.device(forAddress: addr) {
                AirPodsHardwareSwitchController.shared.bindDevice(dev)
            }
            _ = AirPodsHardwareSwitchController.setAsDefaultCoreAudioOutputDevice(
                macAddress: addr.isEmpty ? self.state.macAddress : addr,
                deviceName: name.isEmpty ? self.state.deviceName : name
            )
            self.pollLiveHardwareState()
        }
    }

    // MARK: - Live `CBClassicPeer` & `IOPowerSources` Synchronization

    public func pollLiveHardwareState() {
        let before = state
        SharedBatteryStore.applyLiveIOKitPowerSources(to: &state, includeAccessories: !hasReceivedLiveL2CAPBattery)
        syncFromClassicPeer()
        if AirPodsHardwareSwitchController.shared.hasActiveAACPSocket {
            state.isConnected = true
        } else if let dev = AirPodsHardwareSwitchController.shared.device(forAddress: state.macAddress), dev.isConnected() {
            state.isConnected = true
            AirPodsHardwareSwitchController.shared.ensureAACPChannelOpen(
                macAddress: state.macAddress,
                keepHeartRateOff: !state.heartRateMonitoringEnabled
            )
        } else {
            hasReceivedLiveL2CAPBattery = false
        }
        connectionStatusDescription = state.placementSummary

        if state != before {
            persistAndReloadWidgets()
        }
    }

    private func syncFromClassicPeer() {
        guard let peer = AirPodsHardwareSwitchController.shared.classicPeer(forAddress: state.macAddress) else {
            return
        }

        if let name = peer.value(forKey: "name") as? String, !name.isEmpty {
            state.deviceName = name
        }
        if let pid = peer.value(forKey: "productID") as? UInt16, pid > 0 {
            state.productID = pid
        }

        // Only fall back to CBClassicPeer battery if IOKit had no readings yet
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

        // Listening Mode Configs Mask (preserve user's allowOffListeningMode setting)
        if let mask = peer.value(forKey: "listeningModeConfigs") as? UInt32, mask > 0 {
            state.listeningModeConfigsMask = mask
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
        if let pStatus = peer.value(forKey: "primaryInEarStatus") as? UInt8,
           let sStatus = peer.value(forKey: "secondaryInEarStatus") as? UInt8 {
            if pStatus == 0 && sStatus == 0 {
                state.isLeftInEar = true
                state.isRightInEar = true
                state.isLeftInCase = false
                state.isRightInCase = false
            } else if pStatus != 0 && sStatus != 0 {
                state.isLeftInEar = false
                state.isRightInEar = false
            } else if state.isRightCharging || state.isRightInCase {
                state.isLeftInEar = true
                state.isLeftInCase = false
                state.isRightInEar = false
                state.isRightInCase = true
            } else if state.isLeftCharging || state.isLeftInCase {
                state.isRightInEar = true
                state.isRightInCase = false
                state.isLeftInEar = false
                state.isLeftInCase = true
            }
        }
    }

    // MARK: - Isolated Hardware Controls (Delegated to AirPodsHardwareSwitchController)

    public func setListeningMode(_ mode: ListeningMode) {
        lastUserModeChangeTime = Date()
        let onlyOneBudInEar = (state.isLeftInEar != state.isRightInEar) || (state.isLeftCharging != state.isRightCharging)

        state.listeningMode = mode
        AirPodsHardwareSwitchController.shared.setHardwareListeningMode(
            mode,
            macAddress: state.macAddress,
            onlyOneBudInEar: onlyOneBudInEar,
            oneBudANCEnabled: &state.oneBudANCEnabled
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
        // 15 (0x0F) = Off + ANC + Transparency + Adaptive; 14 (0x0E) = ANC + Transparency + Adaptive
        let newMask: UInt32 = enabled ? 15 : 14
        state.listeningModeConfigsMask = newMask
        AirPodsHardwareSwitchController.shared.invokeUInt32Setter(
            "setListeningModeConfigs:",
            value: newMask,
            macAddress: state.macAddress
        )
        sendAACPFrame(
            AACPPacketBuilder.setAllowOffListeningMode(enabled: enabled),
            summary: "Allow 'Off' Listening Mode → \(enabled ? "ON" : "OFF")"
        )
        sendAACPFrame(
            AACPPacketBuilder.controlCommand(.listeningModeCycleMask, d0: UInt8(newMask)),
            summary: "Listening Mode Cycle Mask → \(String(format: "0x%02X", newMask))"
        )
        if !enabled && state.listeningMode == .off {
            setListeningMode(.adaptive)
        }
        persistAndReloadWidgets()
    }

    public func setAdaptiveNoiseStrength(_ strength: Int) {
        state.adaptiveNoiseStrength = max(0, min(100, strength))
        sendAACPFrame(
            AACPPacketBuilder.setAdaptiveANCStrength(state.adaptiveNoiseStrength),
            summary: "Adaptive Noise Strength → \(state.adaptiveNoiseStrength)%"
        )
        persistAndReloadWidgets()
    }

    public func setConversationalAwareness(_ enabled: Bool) {
        state.conversationalAwarenessEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setConversationalAwareness(enabled: enabled),
            summary: "Conversational Awareness → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setPersonalizedVolume(_ enabled: Bool) {
        state.personalizedVolumeEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setPersonalizedVolume(enabled: enabled),
            summary: "Personalized Volume → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    public func setSleepDetection(_ enabled: Bool) {
        state.sleepDetectionEnabled = enabled
        sendAACPFrame(
            AACPPacketBuilder.setSleepDetection(enabled: enabled),
            summary: "Sleep Detection → \(enabled ? "ON" : "OFF")"
        )
        persistAndReloadWidgets()
    }

    // MARK: - Heart Rate Monitoring (OFF by default, strictly stopped when toggled OFF)

    // MARK: - Advanced (AACP) Session

    public func startAdvancedSession() {
        guard !advancedSessionActive else { return }
        advancedSessionActive = true
        AirPodsHardwareSwitchController.shared.beginAACPSession(
            macAddress: state.macAddress,
            keepHeartRateOff: !state.heartRateMonitoringEnabled
        )
    }

    /// `reconnect: true` keeps the AirPods on the Mac with a fresh bluetoothd session;
    /// `false` releases them so the iPhone/iPad can take them.
    public func endAdvancedSession(reconnect: Bool) {
        guard advancedSessionActive else { return }
        if state.heartRateMonitoringEnabled {
            stopHeartRateSession()
        }
        advancedSessionActive = false
        AirPodsHardwareSwitchController.shared.endAACPSession(macAddress: state.macAddress, reconnect: reconnect)
        persistAndReloadWidgets()
    }

    /// Set the adaptive strength without staying in a session: open the channel, send 0x2E,
    /// then end with a reconnect. Whether the buds keep the value afterwards is untested.
    public func applyAdaptiveStrengthBriefly(_ strength: Int) {
        if advancedSessionActive {
            setAdaptiveNoiseStrength(strength)
            return
        }
        guard !applyingAdaptiveStrength else { return }
        applyingAdaptiveStrength = true
        startAdvancedSession()
        let deadline = Date().addingTimeInterval(5)
        func waitForChannel() {
            if AirPodsHardwareSwitchController.shared.hasActiveAACPSocket {
                // Let the bootstrap packets (about 10 x 65 ms) drain first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    guard let self else { return }
                    self.setAdaptiveNoiseStrength(strength)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        self?.endAdvancedSession(reconnect: true)
                        self?.applyingAdaptiveStrength = false
                    }
                }
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitForChannel() }
            } else {
                self.endAdvancedSession(reconnect: true)
                self.applyingAdaptiveStrength = false
            }
        }
        waitForChannel()
    }

    public func setHeartRateMonitoring(_ enabled: Bool) {
        // Heart rate streams over the AACP channel, so it only exists inside a session.
        guard !enabled || advancedSessionActive else { return }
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
                        state.isLeftCharging = (reading.status == .charging)
                        if state.isLeftCharging {
                            state.isLeftInCase = true
                            state.isLeftInEar = false
                        }
                    }
                case .rightBud:
                    if reading.status != .disconnected {
                        state.rightBattery = reading.level
                        state.isRightCharging = (reading.status == .charging)
                        if state.isRightCharging {
                            state.isRightInCase = true
                            state.isRightInEar = false
                        }
                    }
                case .chargingCase:
                    if reading.status != .disconnected {
                        state.caseBattery = reading.level
                        state.isCaseCharging = (reading.status == .charging)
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
                if let mode = ListeningMode(rawValue: first) {
                    state.listeningMode = mode
                }
            case .autoANCStrength:
                if Date().timeIntervalSince(lastUserModeChangeTime) >= 1.5 && first <= 100 {
                    state.adaptiveNoiseStrength = max(0, min(100, 100 - Int(first)))
                }
            case .conversationDetectConfig:
                state.conversationalAwarenessEnabled = (first == 0x01)
            case .adaptiveVolumeConfig:
                state.personalizedVolumeEnabled = (first == 0x01)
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
            Self.setSystemOutputVolume(0.20)
        } else if let restore = preDuckVolume {
            Self.setSystemOutputVolume(restore)
            preDuckVolume = nil
        }
    }

    public func pauseSystemMediaPlayback() {
        typealias MRMediaRemoteSendCommandFunc = @convention(c) (UInt32, AnyObject?) -> Bool
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_LAZY),
              let sym = dlsym(handle, "MRMediaRemoteSendCommand") else {
            return
        }
        let sendCommand = unsafeBitCast(sym, to: MRMediaRemoteSendCommandFunc.self)
        let kMRPause: UInt32 = 1
        _ = sendCommand(kMRPause, nil)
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

    // MARK: - Head Gestures via `CMHeadphoneMotionManager`

    public func startHeadGestureTracking() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let pitchRate = motion.rotationRate.x
            let yawRate = motion.rotationRate.z
            if abs(pitchRate) > 2.6 && abs(pitchRate) > abs(yawRate) * 1.5 {
                self.lastDetectedHeadGesture = .nodYes
            } else if abs(yawRate) > 2.6 && abs(yawRate) > abs(pitchRate) * 1.5 {
                self.lastDetectedHeadGesture = .shakeNo
            }
        }
    }

    // MARK: - Live Poll Timer

    private func startLiveHardwarePollTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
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
        let sig = "\(state.leftBattery)-\(state.rightBattery)-\(state.caseBattery)-\(state.macBattery)-\(state.isLeftCharging)-\(state.isRightCharging)-\(state.isCaseCharging)-\(state.isMacCharging)-\(state.isMacPausedAt80)-\(state.widgetBudGroupingMode.rawValue)"
        let shouldReload = (sig != lastWidgetReloadSignature)
        if shouldReload {
            lastWidgetReloadSignature = sig
        }
        SharedBatteryStore.shared.saveState(state, reloadWidget: shouldReload)
    }

    /// Performs a brief (<1s) non-duplicate BLE advertisement peek (`AllowDuplicatesKey: false`)
    /// every 12 seconds to capture the live 1% Case battery and charging state when a bud is inserted,
    /// then immediately calls `stopScan()` so it never interferes with Classic Bluetooth audio.
    private func triggerOneShotBLECasePeekIfNeeded() {
        guard Date().timeIntervalSince(lastBLEPeekTime) >= 12.0 else { return }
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
        guard AirPodsPro3Hardware.productIDs.contains(decoded.modelID) || decoded.isCaseOnlyBeacon else {
            return
        }

        let before = state
        if (1...100).contains(decoded.caseBattery) {
            state.caseBattery = decoded.caseBattery
            state.isCaseCharging = decoded.isCaseCharging
            state.isCaseBeaconActive = true
            SharedBatteryStore.shared.saveLastCaseBattery(decoded.caseBattery)
        }
        if (1...100).contains(decoded.leftBattery) {
            state.leftBattery = decoded.leftBattery
            state.isLeftCharging = decoded.isLeftCharging
            state.isLeftInCase = decoded.isLeftCharging
            if decoded.isLeftCharging {
                state.isLeftInEar = false
            }
            SharedBatteryStore.shared.saveLastBudBattery(left: decoded.leftBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.leftBattery < 0 {
            state.isLeftCharging = false
            state.isLeftInCase = false
        }
        if (1...100).contains(decoded.rightBattery) {
            state.rightBattery = decoded.rightBattery
            state.isRightCharging = decoded.isRightCharging
            state.isRightInCase = decoded.isRightCharging
            if decoded.isRightCharging {
                state.isRightInEar = false
            }
            SharedBatteryStore.shared.saveLastBudBattery(right: decoded.rightBattery)
        } else if decoded.isCaseOnlyBeacon && decoded.rightBattery < 0 {
            state.isRightCharging = false
            state.isRightInCase = false
        }
        connectionStatusDescription = state.placementSummary
        if state != before {
            persistAndReloadWidgets()
        }
    }

    nonisolated private static func parseAMfDPackets(fromLogChunk text: String) -> [Data] {
        var results: [Data] = []
        var searchRange = text.startIndex..<text.endIndex
        while let markerRange = text.range(of: "AMfD <", range: searchRange) {
            let start = markerRange.upperBound
            guard let endRange = text.range(of: ">", range: start..<text.endIndex) else { break }
            let hexSlice = text[start..<endRange.lowerBound]
            let bytes = hexSlice.split(whereSeparator: { $0.isWhitespace }).compactMap { UInt8($0, radix: 16) }
            if bytes.count >= 11 {
                results.append(Data(bytes))
            }
            searchRange = endRange.upperBound..<text.endIndex
        }
        return results
    }

    private func startBluetoothdMagicPairingLogStream() {
        guard logStreamProcess == nil else { return }

        // 1. One-shot 3-minute lookback so we immediately pick up the latest closed-lid 0x2029 Case broadcast at launch
        Task.detached(priority: .utility) {
            let lookback = Process()
            lookback.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            lookback.arguments = [
                "show",
                "--last", "3m",
                "--predicate", "process == \"bluetoothd\" AND (eventMessage CONTAINS \"29 20\" OR eventMessage CONTAINS \"27 20\")"
            ]
            let pipe = Pipe()
            lookback.standardOutput = pipe
            lookback.standardError = FileHandle.nullDevice
            try? lookback.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            lookback.waitUntilExit()
            if let text = String(data: data, encoding: .utf8) {
                let packets = Self.parseAMfDPackets(fromLogChunk: text)
                await MainActor.run {
                    for pkt in packets {
                        if let decoded = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pkt, encKey: nil) {
                            AirPodsPro3BluetoothManager.shared.applyDecodedBLEAdvertisement(decoded)
                        }
                    }
                }
            }
        }

        // 2. Real-time stream of bluetoothd's iCloud-decrypted 0x2029 (Closed U2 Case) & 0x2027 BLE logs
        let stream = Process()
        stream.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        stream.arguments = [
            "stream",
            "--style", "compact",
            "--predicate", "process == \"bluetoothd\" AND (eventMessage CONTAINS \"29 20\" OR eventMessage CONTAINS \"27 20\")"
        ]
        let pipe = Pipe()
        stream.standardOutput = pipe
        stream.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let packets = Self.parseAMfDPackets(fromLogChunk: text)
            guard !packets.isEmpty else { return }
            Task { @MainActor in
                for pkt in packets {
                    if let decoded = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pkt, encKey: nil) {
                        AirPodsPro3BluetoothManager.shared.applyDecodedBLEAdvertisement(decoded)
                    }
                }
            }
        }

        try? stream.run()
        self.logStreamProcess = stream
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
            guard let decoded = BLEProximityDecryptor.parseProximityAdvertisement(
                manufacturerData: mfg,
                encKey: self.encKey
            ) else {
                return
            }

            guard AirPodsPro3Hardware.productIDs.contains(decoded.modelID) || decoded.isCaseOnlyBeacon else {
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
