import AudioToolbox
import CoreAudio
import Darwin
import Foundation
@preconcurrency import IOBluetooth

/// Isolated hardware controller for AirPods Pro 3 (`0x2027` / `0x2028`):
/// - Opens and strongly retains `CBL2CAPChannel` (`PSM 0x1001`) via `CBClassicPeer.openL2CAPChannel(0x1001)`.
/// - Uses a paced L2CAP PDU transmit queue (65ms between writes) so macOS `bluetoothd` (`Server.PipeMgr`)
///   never coalesces consecutive `write()` calls into a single L2CAP frame.
/// - Sends the full LibrePods initialization sequence (`Handshake` → `0x4D SetFeatureFlags 0xD7` →
///   `0x0F RequestNotifications` → `0x29 DSP/EQ Enable`) so the AirPods Pro 3 H2 DSP honors
///   `0x2E` (0–100% Adaptive Audio strength), `0x28` (Conversational Awareness), and `0x13` (Heart Rate).
@MainActor
public final class AirPodsHardwareSwitchController {
    public static let shared = AirPodsHardwareSwitchController()

    private var cachedDevice: IOBluetoothDevice?
    private var cachedAddress: String = ""

    /// Strongly retained `CBL2CAPChannel` instance (since `CBClassicPeer.L2CAPChannels` is a weak `NSHashTable`)
    private var retainedCBL2CAPChannel: NSObject?
    private var connectCallbackBlock: AnyObject?
    private var l2capSocketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var isOpeningChannel: Bool = false
    private var lastOpenAttemptTime: Date = .distantPast
    private var sessionGeneration: UInt64 = 0
    private var isPerformingTakeover: Bool = false
    private var takeoverAttempt: Int = 0
    private var sessionKeepHeartRateOff: Bool = true
    private var sessionAllowOffMode: Bool = true
    private var sessionMacAddress: String = ""
    private var rxVerifiedFrames: Int = 0
    private var didDisruptBluetoothd: Bool = false

    /// The AACP channel (PSM 0x1001) is opened ONLY inside an explicit session. AirPods accept one
    /// AACP host; while we hold it, bluetoothd loses Server.AACP (handoff, audio ownership, battery,
    /// Control Center noise control). Outside a session every write is dropped, so nothing can
    /// open the channel by accident.
    public private(set) var aacpSessionEnabled: Bool = false

    /// True while intentionally dropping/reconnecting Bluetooth to race `bluetoothd` for PSM 0x1001,
    /// so disconnect notifications do not abort an in-progress takeover.
    public var isExpectingTakeoverDisconnect: Bool { isPerformingTakeover }

    public private(set) var sessionPhase: AACPSessionPhase = .inactive
    public var onPhaseChanged: ((AACPSessionPhase) -> Void)?
    public var onTrafficUpdated: (() -> Void)?

    /// Human-readable state of the AACP channel for the UI, also written to the unified log
    /// (`log show --predicate 'process == "AirPodsPro3Sequoia"'`).
    public private(set) var channelStatus: String = "Closed"
    private func setStatus(_ text: String) {
        channelStatus = text
        NSLog("SequoiaPods AACP: %@", text)
    }

    private func setPhase(_ newPhase: AACPSessionPhase) {
        guard sessionPhase != newPhase else { return }
        sessionPhase = newPhase
        setStatus(newPhase.statusText)
        onPhaseChanged?(newPhase)
    }

    /// Traffic counters shown next to the status, and every non-IMU frame logged in hex.
    public private(set) var txPackets = 0
    public private(set) var rxFrames = 0
    public private(set) var rxImuFrames = 0
    public var trafficSummary: String { "tx \(txPackets) · rx \(rxFrames)" }
    private static func hex(_ b: [UInt8], max: Int = 40) -> String {
        b.prefix(max).map { String(format: "%02x", $0) }.joined(separator: " ") + (b.count > max ? " …(\(b.count))" : "")
    }

    /// Paced outbound PDU queue (1 packet per 65ms so `Server.PipeMgr` sends each as a separate L2CAP PDU)
    private var txQueue: [Data] = []
    private var txDrainScheduled: Bool = false

    public var onAACPPacketReceived: ((Data) -> Void)?

    private init() {}

    // MARK: - Device & Peer Resolution

    /// Returns `true` only if `device` is a genuine Apple AirPods Pro 3 (`0x2027`, `0x2028`, `0x2029`).
    public static func isAirPodsPro3Device(_ device: IOBluetoothDevice) -> Bool {
        guard device.responds(to: NSSelectorFromString("classicPeer")),
              let peer = device.value(forKey: "classicPeer") as? NSObject else {
            return false
        }
        return isAirPodsPro3Peer(peer)
    }

    public static func isAirPodsPro3Peer(_ peer: NSObject) -> Bool {
        guard let pid = peer.value(forKey: "productID") as? UInt16,
              AirPodsPro3Hardware.isAirPodsPro3(productID: pid) else {
            return false
        }
        if let vid = peer.value(forKey: "vendorID") as? UInt16, vid > 0 {
            return vid == AirPodsPro3Hardware.appleVendorID
        }
        return true
    }

    public func bindDevice(_ device: IOBluetoothDevice) {
        guard Self.isAirPodsPro3Device(device) else { return }
        self.cachedDevice = device
        if let addr = device.addressString, !addr.isEmpty {
            self.cachedAddress = addr
        }
    }

    public func device(forAddress address: String) -> IOBluetoothDevice? {
        let normalized = address.replacingOccurrences(of: "-", with: ":")
        if let existing = cachedDevice, Self.isAirPodsPro3Device(existing) {
            if normalized.isEmpty
                || (existing.addressString ?? "").replacingOccurrences(of: "-", with: ":").caseInsensitiveCompare(normalized) == .orderedSame {
                return existing
            }
        }
        let pairedAPP3 = ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [])
            .filter { Self.isAirPodsPro3Device($0) }

        if !normalized.isEmpty,
           let exactMatch = pairedAPP3.first(where: {
               ($0.addressString ?? "").replacingOccurrences(of: "-", with: ":").caseInsensitiveCompare(normalized) == .orderedSame
           }) {
            self.cachedDevice = exactMatch
            self.cachedAddress = exactMatch.addressString ?? normalized
            return exactMatch
        }

        if let connectedMatch = pairedAPP3.first(where: { $0.isConnected() }) {
            self.cachedDevice = connectedMatch
            self.cachedAddress = connectedMatch.addressString ?? normalized
            return connectedMatch
        }

        if let anyAPP3 = pairedAPP3.first {
            self.cachedDevice = anyAPP3
            self.cachedAddress = anyAPP3.addressString ?? normalized
            return anyAPP3
        }

        return nil
    }

    public func classicPeer(forAddress address: String) -> NSObject? {
        guard let dev = device(forAddress: address),
              dev.responds(to: NSSelectorFromString("classicPeer")),
              let peer = dev.value(forKey: "classicPeer") as? NSObject,
              Self.isAirPodsPro3Peer(peer) else {
            return nil
        }
        return peer
    }

    // MARK: - Persistent L2CAP PSM 0x1001 (`CBL2CAPChannel`) Socket

    public var hasActiveAACPSocket: Bool {
        l2capSocketFD >= 0 && retainedCBL2CAPChannel != nil
    }

    public func ensureAACPChannelOpen(
        macAddress: String,
        keepHeartRateOff: Bool = true,
        allowOffListeningMode: Bool? = nil
    ) {
        guard aacpSessionEnabled else { return }
        if hasActiveAACPSocket || isOpeningChannel { return }

        let effectiveAllowOff = allowOffListeningMode ?? sessionAllowOffMode

        guard let dev = device(forAddress: macAddress) else {
            setPhase(.failed("AirPods Pro 3 not paired"))
            return
        }
        guard dev.isConnected() else {
            if !isPerformingTakeover {
                setPhase(.failed("AirPods not connected to this Mac"))
            }
            return
        }
        guard let peer = classicPeer(forAddress: macAddress) else {
            setPhase(.failed("CBClassicPeer unavailable"))
            return
        }

        let peerState = peer.value(forKey: "state") as? Int ?? -1
        let minCooldown: TimeInterval = isPerformingTakeover ? 0.15 : 3.0
        guard Date().timeIntervalSince(lastOpenAttemptTime) >= minCooldown else { return }
        lastOpenAttemptTime = Date()
        let gen = sessionGeneration
        setStatus("Opening PSM 0x1001 (peer state \(peerState))…")

        let getChSel = NSSelectorFromString("channelWithPSM:")
        if peer.responds(to: getChSel) {
            typealias GetChFn = @convention(c) (AnyObject, Selector, UInt16) -> AnyObject?
            let getChFn = unsafeBitCast(peer.method(for: getChSel), to: GetChFn.self)
            if let existing = getChFn(peer, getChSel, AirPodsPro3Hardware.aacpL2CAPPSM) as? NSObject,
               let sock = existing.value(forKey: "socketFD") as? Int32, sock >= 0 {
                attachAndBootstrapChannel(
                    existing,
                    sock: sock,
                    keepHeartRateOff: keepHeartRateOff,
                    allowOffListeningMode: effectiveAllowOff,
                    generation: gen
                )
                return
            }
        }

        isOpeningChannel = true

        let block: @convention(block) (AnyObject?, Int32) -> Void = { [weak self] ch, status in
            guard let chObj = ch as? NSObject else {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.isOpeningChannel = false
                    self.setStatus("Open failed: no channel returned (status \(status))")
                }
                return
            }
            let sock = (chObj.value(forKey: "socketFD") as? Int32) ?? -1
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                self.isOpeningChannel = false
                if status == 0 && sock >= 0 {
                    self.setStatus("Open (fd \(sock))")
                    self.attachAndBootstrapChannel(
                        chObj,
                        sock: sock,
                        keepHeartRateOff: keepHeartRateOff,
                        allowOffListeningMode: effectiveAllowOff,
                        generation: gen
                    )
                } else {
                    self.setStatus("Open failed: status \(status), fd \(sock)")
                }
            }
        }
        self.connectCallbackBlock = unsafeBitCast(block, to: AnyObject.self)

        let setCbSel = NSSelectorFromString("setConnectL2CAPCallback:")
        if peer.responds(to: setCbSel) {
            peer.perform(setCbSel, with: block)
        }

        let openSel = NSSelectorFromString("openL2CAPChannel:")
        if !peer.responds(to: openSel) {
            isOpeningChannel = false
            setPhase(.failed("openL2CAPChannel unavailable on this macOS"))
            return
        }
        typealias OpenFn = @convention(c) (AnyObject, Selector, UInt16) -> Void
        let openFn = unsafeBitCast(peer.method(for: openSel), to: OpenFn.self)
        openFn(peer, openSel, AirPodsPro3Hardware.aacpL2CAPPSM)

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            if self.isOpeningChannel {
                self.isOpeningChannel = false
                self.setStatus("Open timed out: no callback in 2.5 s")
            }
        }
    }

    /// Called immediately from `handleBluetoothDeviceConnected` during takeover to win the race against `bluetoothd` with 0ms polling delay.
    public func notifyClassicDeviceConnected(macAddress: String) {
        guard aacpSessionEnabled, isPerformingTakeover, !hasActiveAACPSocket, !isOpeningChannel else { return }
        lastOpenAttemptTime = .distantPast
        ensureAACPChannelOpen(
            macAddress: macAddress.isEmpty ? sessionMacAddress : macAddress,
            keepHeartRateOff: sessionKeepHeartRateOff,
            allowOffListeningMode: sessionAllowOffMode
        )
    }

    private func attachAndBootstrapChannel(
        _ chObj: NSObject,
        sock: Int32,
        keepHeartRateOff: Bool,
        allowOffListeningMode: Bool,
        generation gen: UInt64
    ) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        self.retainedCBL2CAPChannel = chObj
        self.l2capSocketFD = sock
        self.didDisruptBluetoothd = true
        self.isPerformingTakeover = false
        self.rxVerifiedFrames = 0
        setupSocketReadSource(sock: sock, generation: gen)
        setPhase(.verifying)

        let cycleMask: UInt8 = allowOffListeningMode ? 0x0F : 0x0E

        // Exact LibrePods initialization sequence (spaced 65ms per packet by txQueue):
        // Round 1 (closes any old CID):
        var bootstrapPackets: [Data] = [
            AACPPacketBuilder.handshakePacket,
            AACPPacketBuilder.hostCapabilitiesPacket,      // 0x4D 0x00 0xD7 (SetFeatureFlags)
            AACPPacketBuilder.requestNotificationsPacket,  // 0x0F 0x00 FF FF FF FF
            // Round 2 (unlocks H2 DSP for 0x2E Adaptive Strength, 0x28 Conversational Awareness, and 0x29 EQ):
            AACPPacketBuilder.handshakePacket,
            AACPPacketBuilder.hostCapabilitiesPacket,      // 0x4D 0x00 0xD7
            AACPPacketBuilder.requestNotificationsPacket,  // 0x0F 0x00 FF FF FF FF
            AACPPacketBuilder.regionalHearingUnlockPacket, // 0x29 0x00 00 FF FF FF FF FF FF FF
            AACPPacketBuilder.setAllowOffListeningMode(enabled: allowOffListeningMode),
            AACPPacketBuilder.controlCommand(.listeningModeCycleMask, d0: cycleMask)
        ]
        if keepHeartRateOff {
            bootstrapPackets.append(RTBuddyHeartRateMachine.hrOffPayload)
        }

        // Prepend bootstrap packets ahead of any pending user commands
        txQueue.insert(contentsOf: bootstrapPackets, at: 0)
        scheduleTxDrain()

        // Verify the AirPods actually promoted us to their AACP host (vs ignoring a second CID).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
            guard self.sessionPhase == .verifying else { return }
            if self.rxVerifiedFrames >= 2 {
                self.setPhase(.active)
            } else if self.takeoverAttempt < 2 {
                // Automatic single retry when bluetoothd won the first race.
                self.setPhase(.takingOver("Retrying takeover (attempt 2/2)…"))
                self.teardownSocket(reportClosure: false)
                self.runTakeoverAttempt(
                    macAddress: self.sessionMacAddress,
                    keepHeartRateOff: self.sessionKeepHeartRateOff,
                    allowOffListeningMode: self.sessionAllowOffMode,
                    attempt: self.takeoverAttempt + 1,
                    generation: gen
                )
            } else {
                self.setPhase(.rejected("macOS bluetoothd kept AACP ownership — tap Retry"))
            }
        }
    }

    private func setupSocketReadSource(sock: Int32, generation gen: UInt64) {
        readSource?.cancel()
        readSource = nil
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(sock, &buf, buf.count, MSG_DONTWAIT)
                if n > 0 {
                    let data = Data(buf[0..<n])
                    self.splitAndDispatchAACPFrames(data)
                } else {
                    if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        self.teardownSocket(reportClosure: true)
                    }
                    break
                }
            }
        }
        source.resume()
        self.readSource = source
    }

    public func closeAACPChannel() {
        teardownSocket(reportClosure: false)
    }

    /// Start a session: take the AACP channel from bluetoothd using non-blocking disconnect/reconnect
    /// so the UI stays responsive and `openL2CAPChannel(0x1001)` fires the instant ACL comes up.
    public func beginAACPSession(
        macAddress: String,
        keepHeartRateOff: Bool = true,
        allowOffListeningMode: Bool = true
    ) {
        sessionGeneration &+= 1
        let gen = sessionGeneration
        aacpSessionEnabled = true
        sessionMacAddress = macAddress
        sessionKeepHeartRateOff = keepHeartRateOff
        sessionAllowOffMode = allowOffListeningMode
        txPackets = 0
        rxFrames = 0
        rxImuFrames = 0
        rxVerifiedFrames = 0
        onTrafficUpdated?()
        teardownSocket(reportClosure: false)

        guard let dev = device(forAddress: macAddress) else {
            aacpSessionEnabled = false
            setPhase(.failed("AirPods Pro 3 not paired"))
            return
        }
        guard dev.isConnected() else {
            aacpSessionEnabled = false
            setPhase(.failed("Connect your AirPods Pro 3 first"))
            return
        }

        runTakeoverAttempt(
            macAddress: macAddress,
            keepHeartRateOff: keepHeartRateOff,
            allowOffListeningMode: allowOffListeningMode,
            attempt: 1,
            generation: gen
        )
    }

    private func runTakeoverAttempt(
        macAddress: String,
        keepHeartRateOff: Bool,
        allowOffListeningMode: Bool,
        attempt: Int,
        generation gen: UInt64
    ) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        guard let dev = device(forAddress: macAddress) else {
            setPhase(.failed("AirPods Pro 3 not found"))
            return
        }

        takeoverAttempt = attempt
        didDisruptBluetoothd = true
        isPerformingTakeover = true
        isOpeningChannel = false
        lastOpenAttemptTime = .distantPast
        setPhase(.takingOver(attempt > 1 ? "Retrying takeover (2/2): resetting link…" : "Resetting Bluetooth link…"))

        // Close connection off the main thread so AppKit/SwiftUI never freezes.
        DispatchQueue.global(qos: .userInitiated).async {
            if dev.isConnected() {
                _ = dev.closeConnection()
            }
            // Wait up to 1.8s for ACL to cleanly drop, then let buds clear old CID for 350ms.
            let dropDeadline = Date().addingTimeInterval(1.8)
            while dev.isConnected() && Date() < dropDeadline {
                usleep(40_000)
            }
            usleep(350_000)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                self.setPhase(.takingOver("Reconnecting & racing bluetoothd…"))

                // Open ACL connection asynchronously on a background thread so our 15ms race loop
                // AND `handleBluetoothDeviceConnected` can open PSM 0x1001 the instant ACL is up!
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = dev.openConnection()
                }

                self.raceForChannel(
                    macAddress: macAddress,
                    keepHeartRateOff: keepHeartRateOff,
                    allowOffListeningMode: allowOffListeningMode,
                    until: Date().addingTimeInterval(8.0),
                    generation: gen
                )
            }
        }
    }

    private func raceForChannel(
        macAddress: String,
        keepHeartRateOff: Bool,
        allowOffListeningMode: Bool,
        until deadline: Date,
        generation gen: UInt64
    ) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        if hasActiveAACPSocket {
            isPerformingTakeover = false
            return
        }
        if let dev = device(forAddress: macAddress), dev.isConnected(), !isOpeningChannel {
            ensureAACPChannelOpen(
                macAddress: macAddress,
                keepHeartRateOff: keepHeartRateOff,
                allowOffListeningMode: allowOffListeningMode
            )
        }
        guard Date() < deadline else {
            isPerformingTakeover = false
            if !hasActiveAACPSocket {
                setPhase(.failed("Takeover timed out — AirPods did not reconnect"))
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
            self?.raceForChannel(
                macAddress: macAddress,
                keepHeartRateOff: keepHeartRateOff,
                allowOffListeningMode: allowOffListeningMode,
                until: deadline,
                generation: gen
            )
        }
    }

    /// End a session with a clean break: cancel read source, release `CBL2CAPChannel` cleanly (no FD double-close),
    /// then drop the Mac's Bluetooth link off-main so bluetoothd rebuilds its native AACP session cleanly.
    public func endAACPSession(macAddress: String, reconnect: Bool, flushDelay: TimeInterval = 0) {
        sessionGeneration &+= 1
        let gen = sessionGeneration
        isPerformingTakeover = false
        isOpeningChannel = false
        let shouldResetBluetoothLink = didDisruptBluetoothd
        didDisruptBluetoothd = false

        let finalize: () -> Void = { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.aacpSessionEnabled = false
            self.teardownSocket(reportClosure: false)
            self.setPhase(.inactive)
            guard shouldResetBluetoothLink, let dev = self.device(forAddress: macAddress) else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                if dev.isConnected() {
                    _ = dev.closeConnection()
                }
                guard reconnect else { return }
                usleep(2_000_000)
                DispatchQueue.main.async { [weak self] in
                    // Do not reconnect if the user already started a new session in the meantime.
                    guard let self, self.sessionGeneration == gen else { return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        if !dev.isConnected() {
                            _ = dev.openConnection()
                        }
                    }
                }
            }
        }

        if flushDelay > 0 && hasActiveAACPSocket {
            DispatchQueue.main.asyncAfter(deadline: .now() + flushDelay) {
                finalize()
            }
        } else {
            finalize()
        }
    }

    private func teardownSocket(reportClosure: Bool) {
        // 1. Always cancel DispatchSourceRead BEFORE releasing the channel/FD!
        readSource?.cancel()
        readSource = nil
        txQueue.removeAll()
        txDrainScheduled = false

        let hadChannel = (l2capSocketFD >= 0 || retainedCBL2CAPChannel != nil)
        l2capSocketFD = -1

        // 2. Ask CBClassicPeer to unregister the L2CAP channel if supported, then release CBL2CAPChannel
        //    so its own dealloc closes the underlying socketFD cleanly (never Darwin.close a CBL2CAPChannel FD).
        if let ch = retainedCBL2CAPChannel {
            if let peer = classicPeer(forAddress: sessionMacAddress) {
                let closeSel = NSSelectorFromString("closeL2CAPChannel:")
                if peer.responds(to: closeSel) {
                    peer.perform(closeSel, with: ch)
                }
            }
            retainedCBL2CAPChannel = nil
        }

        if reportClosure && hadChannel && aacpSessionEnabled && !isPerformingTakeover {
            setPhase(.failed("AACP channel closed by AirPods/bluetoothd"))
        }
    }

    private func splitAndDispatchAACPFrames(_ buffer: Data) {
        let bytes = [UInt8](buffer)
        guard !bytes.isEmpty else { return }

        if AACPPacketParser.parseHeartRateReport(from: bytes) != nil {
            onAACPPacketReceived?(buffer)
        }

        if bytes.count >= 9 && bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2] == 0x04 && bytes[3] == 0x00 {
            rxFrames += 1
            onTrafficUpdated?()
            NSLog("SequoiaPods AACP RX(01): %@", Self.hex(bytes))
            onAACPPacketReceived?(buffer)
        }

        var starts: [Int] = []
        if bytes.count >= 4 {
            for i in 0...(bytes.count - 4) {
                if bytes[i] == 0x04 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x04 && bytes[i + 3] == 0x00 {
                    starts.append(i)
                }
            }
        }

        guard !starts.isEmpty else { return }

        for idx in 0..<starts.count {
            let start = starts[idx]
            let end = (idx + 1 < starts.count) ? starts[idx + 1] : bytes.count
            guard end - start >= 6 else { continue }
            let opcodeLo = bytes[start + 4]
            let opcodeHi = bytes[start + 5]
            if opcodeLo == 0x17 && opcodeHi == 0x00 {
                let sliceBytes = Array(bytes[start..<end])
                if AACPPacketParser.parseRTBuddyServiceAck(from: sliceBytes) == nil {
                    continue
                }
            }
            let slice = Data(bytes[start..<end])
            if opcodeLo == 0x17 {
                rxImuFrames += 1
            } else {
                rxFrames += 1
                // Real post-handshake AACP frames (`0x04` battery, `0x06` ear detection, `0x09` control,
                // `0x1D` proximity, `0x33` connected devices, `0x4B` ducking, etc.) prove the AirPods
                // accepted SequoiaPods as their active AACP host!
                rxVerifiedFrames += 1
                if sessionPhase == .verifying && rxVerifiedFrames >= 2 {
                    setPhase(.active)
                }
                onTrafficUpdated?()
                NSLog("SequoiaPods AACP RX: %@", Self.hex(Array(bytes[start..<end])))
            }
            onAACPPacketReceived?(slice)
        }
    }

    // MARK: - Paced L2CAP PDU Writer (Prevents PipeMgr Frame Coalescing)

    @discardableResult
    public func writeRawAACP(_ data: Data, macAddress: String = "") -> Bool {
        // Deduplicate pending 0x2E (AutoANCStrength) or 0x0D (ListeningMode) packets in queue
        // so dragging the slider always sends the latest value without building a queue backlog
        let bytes = [UInt8](data)
        if bytes.count == 11 && bytes[0] == 0x04 && bytes[4] == 0x09 {
            let cmdID = bytes[6]
            if cmdID == AACPControlCommandID.autoANCStrength.rawValue
                || cmdID == AACPControlCommandID.listeningMode.rawValue {
                txQueue.removeAll { existing in
                    let eb = [UInt8](existing)
                    return eb.count == 11 && eb[0] == 0x04 && eb[4] == 0x09 && eb[6] == cmdID
                }
            }
        }

        // Outside a session nothing is queued: a queued packet would reopen the channel later.
        guard aacpSessionEnabled else { return false }

        txQueue.append(data)

        if l2capSocketFD >= 0 {
            scheduleTxDrain()
            return true
        } else if !macAddress.isEmpty {
            ensureAACPChannelOpen(macAddress: macAddress)
            return true
        }
        return false
    }

    private func scheduleTxDrain() {
        guard !txDrainScheduled, !txQueue.isEmpty, l2capSocketFD >= 0 else { return }
        txDrainScheduled = true
        let gen = sessionGeneration

        let packet = txQueue.removeFirst()
        let written = packet.withUnsafeBytes { ptr in
            write(l2capSocketFD, ptr.baseAddress, ptr.count)
        }
        txPackets += 1
        onTrafficUpdated?()
        NSLog("SequoiaPods AACP TX(%ld): %@", written, Self.hex([UInt8](packet)))

        if written <= 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
            teardownSocket(reportClosure: true)
            return
        }

        // Wait 65ms before writing the next packet so bluetoothd's Server.PipeMgr
        // flushes each packet as its own distinct L2CAP PDU!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.txDrainScheduled = false
            if !self.txQueue.isEmpty && self.l2capSocketFD >= 0 {
                self.scheduleTxDrain()
            }
        }
    }

    // MARK: - Hardware Listening Mode Switch

    public func setHardwareListeningMode(
        _ mode: ListeningMode,
        macAddress: String,
        onlyOneBudInEar: Bool,
        oneBudANCEnabled: inout Bool,
        allowOffListeningMode: Bool = true
    ) {
        if onlyOneBudInEar && (mode == .anc || mode == .adaptive) && !oneBudANCEnabled {
            oneBudANCEnabled = true
            _ = writeRawAACP(AACPPacketBuilder.setOneBudANC(enabled: true), macAddress: macAddress)
            invokeUInt8Setter("setOneBudANCMode:", value: 1, macAddress: macAddress)
        }

        let desiredMask: UInt32 = (allowOffListeningMode || mode == .off) ? 15 : 14
        invokeUInt32Setter("setListeningModeConfigs:", value: desiredMask, macAddress: macAddress)

        // Enqueue 0x0D packet in our paced L2CAP queue AND notify CBClassicPeer
        _ = writeRawAACP(AACPPacketBuilder.setListeningMode(mode), macAddress: macAddress)
        invokeUInt8Setter("setListeningMode:", value: mode.rawValue, macAddress: macAddress)
    }

    public func invokeUInt8Setter(_ selectorName: String, value: UInt8, macAddress: String) {
        let sel = NSSelectorFromString(selectorName)
        typealias SetU8Fn = @convention(c) (AnyObject, Selector, UInt8) -> Void

        if let peer = classicPeer(forAddress: macAddress), peer.responds(to: sel) {
            let fn = unsafeBitCast(peer.method(for: sel), to: SetU8Fn.self)
            fn(peer, sel, value)
        }
    }

    public func invokeUInt32Setter(_ selectorName: String, value: UInt32, macAddress: String) {
        let sel = NSSelectorFromString(selectorName)
        typealias SetU32Fn = @convention(c) (AnyObject, Selector, UInt32) -> Void

        if let peer = classicPeer(forAddress: macAddress), peer.responds(to: sel) {
            let fn = unsafeBitCast(peer.method(for: sel), to: SetU32Fn.self)
            fn(peer, sel, value)
        }
    }

    // MARK: - Fast <1s Direct Connect & Immediate CoreAudio Default Output Routing

    public func connectDirectlyAndRouteAudio(macAddress: String, deviceName: String) {
        guard let dev = device(forAddress: macAddress) else { return }
        if !dev.isConnected() {
            _ = dev.openConnection()
        }
        _ = Self.setAsDefaultCoreAudioOutputDevice(macAddress: macAddress, deviceName: deviceName)
        ensureAACPChannelOpen(macAddress: macAddress)
    }

    @discardableResult
    public static func setAsDefaultCoreAudioOutputDevice(macAddress: String, deviceName: String) -> Bool {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return false
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return false
        }

        let cleanColonAddr = macAddress.replacingOccurrences(of: "-", with: ":").lowercased()
        let cleanDashAddr = macAddress.replacingOccurrences(of: ":", with: "-").lowercased()
        let cleanName = deviceName.lowercased()

        for id in deviceIDs {
            guard hasOutputStreams(deviceID: id) else { continue }
            let uid = (deviceStringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) ?? "").lowercased()
            let name = (deviceStringProperty(deviceID: id, selector: kAudioObjectPropertyName) ?? "").lowercased()

            let matchesAddr = (!cleanColonAddr.isEmpty && (uid.contains(cleanColonAddr) || uid.contains(cleanDashAddr)))
            let matchesExactName = cleanColonAddr.isEmpty && !cleanName.isEmpty && name == cleanName

            if matchesAddr || matchesExactName {
                var targetID = id
                let idSize = UInt32(MemoryLayout<AudioDeviceID>.size)

                var defOutAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectSetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &defOutAddr,
                    0,
                    nil,
                    idSize,
                    &targetID
                )

                var sysOutAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectSetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &sysOutAddr,
                    0,
                    nil,
                    idSize,
                    &targetID
                )
                return true
            }
        }
        return false
    }

    private static func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let bufferListPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferListPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, bufferListPtr) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(bufferListPtr.assumingMemoryBound(to: AudioBufferList.self))
        var channels: UInt32 = 0
        for buf in bufferList {
            channels += buf.mNumberChannels
        }
        return channels > 0
    }

    private static func deviceStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let unwrapped = cfStr?.takeUnretainedValue() else {
            return nil
        }
        return unwrapped as String
    }
}
