import AudioToolbox
import CoreAudio
import Darwin
import Foundation
@preconcurrency import IOBluetooth

private final class LockedSessionSync: @unchecked Sendable {
    private let lock = NSLock()
    private var _generation: UInt64 = 0
    private var _sawClassicDisconnect: Bool = false

    func nextGeneration() -> UInt64 {
        lock.lock()
        _generation &+= 1
        let val = _generation
        lock.unlock()
        return val
    }

    var generation: UInt64 {
        lock.lock()
        let val = _generation
        lock.unlock()
        return val
    }

    func resetDisconnectSignal() {
        lock.lock()
        _sawClassicDisconnect = false
        lock.unlock()
    }

    func markDisconnectReceived() {
        lock.lock()
        _sawClassicDisconnect = true
        lock.unlock()
    }

    var sawDisconnect: Bool {
        lock.lock()
        let val = _sawClassicDisconnect
        lock.unlock()
        return val
    }
}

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
    private var sessionGeneration: UInt64 { sync.generation }
    private var isPerformingTakeover: Bool = false
    private var isRestoringBluetoothd: Bool = false
    private var awaitingEvictProbeReply: Bool = false
    private var evictProbeWorkItem: DispatchWorkItem?
    private var claimAttempt: Int = 0
    private var sessionKeepHeartRateOff: Bool = true
    private var sessionAllowOffMode: Bool = true
    private var sessionMacAddress: String = ""
    private var rxVerifiedFrames: Int = 0
    private var didDisruptBluetoothd: Bool = false
    private nonisolated static let sharedSync = LockedSessionSync()
    private var sync: LockedSessionSync { Self.sharedSync }

    /// The AACP channel (PSM 0x1001) is opened ONLY inside an explicit session. AirPods accept one
    /// AACP host; while we hold it, bluetoothd loses Server.AACP (handoff, audio ownership, battery,
    /// Control Center noise control). Outside a session every write is dropped, so nothing can
    /// open the channel by accident.
    public private(set) var aacpSessionEnabled: Bool = false

    /// True while intentionally resetting Bluetooth (connecting or restoring bluetoothd on exit),
    /// so disconnect notifications do not flicker the UI to Disconnected.
    public var isExpectingTakeoverDisconnect: Bool { isPerformingTakeover || isRestoringBluetoothd }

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

    /// Called immediately from `handleBluetoothDeviceDisconnected` so ACL-reset waits finish
    /// the exact millisecond `bluetoothd` releases the baseband connection instead of guessing.
    public nonisolated static func notifyClassicDeviceDisconnected() {
        sharedSync.markDisconnectReceived()
    }

    /// Properly invokes `CBClassicPeer.closeL2CAPChannel:(UInt16)` with the `UInt16` PSM value
    /// (never via `perform(_:with:)` which would pass an object pointer as the PSM).
    private func invokeCloseL2CAPChannel(on peer: NSObject, psm: UInt16 = AirPodsPro3Hardware.aacpL2CAPPSM) {
        let closeSel = NSSelectorFromString("closeL2CAPChannel:")
        guard peer.responds(to: closeSel) else { return }
        typealias CloseFn = @convention(c) (AnyObject, Selector, UInt16) -> Void
        let closeFn = unsafeBitCast(peer.method(for: closeSel), to: CloseFn.self)
        closeFn(peer, closeSel, psm)
    }

    private func openFreshL2CAPChannel(
        macAddress: String,
        generation gen: UInt64,
        onOpened: @escaping @MainActor (NSObject, Int32) -> Void,
        onFailed: @escaping @MainActor (String) -> Void
    ) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        guard let dev = device(forAddress: macAddress) else {
            onFailed("AirPods Pro 3 not paired")
            return
        }
        guard dev.isConnected() else {
            onFailed("AirPods not connected to this Mac")
            return
        }
        guard let peer = classicPeer(forAddress: macAddress) else {
            onFailed("CBClassicPeer unavailable")
            return
        }

        let openSel = NSSelectorFromString("openL2CAPChannel:")
        guard peer.responds(to: openSel) else {
            onFailed("openL2CAPChannel unavailable on this macOS")
            return
        }

        // If CBClassicPeer still tracks a stale PSM 0x1001 channel, close it cleanly first.
        let getChSel = NSSelectorFromString("channelWithPSM:")
        if peer.responds(to: getChSel) {
            typealias GetChFn = @convention(c) (AnyObject, Selector, UInt16) -> AnyObject?
            let getChFn = unsafeBitCast(peer.method(for: getChSel), to: GetChFn.self)
            if getChFn(peer, getChSel, AirPodsPro3Hardware.aacpL2CAPPSM) != nil {
                invokeCloseL2CAPChannel(on: peer)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                    guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                    self.performOpenL2CAPChannel(peer: peer, generation: gen, onOpened: onOpened, onFailed: onFailed)
                }
                return
            }
        }

        performOpenL2CAPChannel(peer: peer, generation: gen, onOpened: onOpened, onFailed: onFailed)
    }

    private func performOpenL2CAPChannel(
        peer: NSObject,
        generation gen: UInt64,
        onOpened: @escaping @MainActor (NSObject, Int32) -> Void,
        onFailed: @escaping @MainActor (String) -> Void
    ) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        isOpeningChannel = true
        lastOpenAttemptTime = Date()
        let peerState = peer.value(forKey: "state") as? Int ?? -1
        NSLog("SequoiaPods AACP: Opening PSM 0x1001 (peer state %d)…", peerState)

        let block: @convention(block) (AnyObject?, Int32) -> Void = { [weak self] ch, status in
            guard let chObj = ch as? NSObject else {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.isOpeningChannel = false
                    onFailed("L2CAP open failed (status \(status))")
                }
                return
            }
            let sock = (chObj.value(forKey: "socketFD") as? Int32) ?? -1
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                self.isOpeningChannel = false
                if status == 0 && sock >= 0 {
                    NSLog("SequoiaPods AACP: L2CAP PSM 0x1001 opened (fd %d)", sock)
                    onOpened(chObj, sock)
                } else {
                    onFailed("L2CAP open failed (status \(status), fd \(sock))")
                }
            }
        }
        self.connectCallbackBlock = unsafeBitCast(block, to: AnyObject.self)

        let setCbSel = NSSelectorFromString("setConnectL2CAPCallback:")
        if peer.responds(to: setCbSel) {
            peer.perform(setCbSel, with: block)
        }

        let openSel = NSSelectorFromString("openL2CAPChannel:")
        typealias OpenFn = @convention(c) (AnyObject, Selector, UInt16) -> Void
        let openFn = unsafeBitCast(peer.method(for: openSel), to: OpenFn.self)
        openFn(peer, openSel, AirPodsPro3Hardware.aacpL2CAPPSM)

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            if self.isOpeningChannel {
                self.isOpeningChannel = false
                onFailed("L2CAP open timed out (no response in 3s)")
            }
        }
    }

    public func ensureAACPChannelOpen(
        macAddress: String,
        keepHeartRateOff: Bool = true,
        allowOffListeningMode: Bool? = nil
    ) {
        // Only open AACP inside an active/explicitly requested session (never silently after .failed/.rejected).
        guard aacpSessionEnabled, sessionPhase.isActive else { return }
        if hasActiveAACPSocket || isOpeningChannel { return }
        sessionKeepHeartRateOff = keepHeartRateOff
        if let allowOff = allowOffListeningMode {
            sessionAllowOffMode = allowOff
        }
        runEvictAndClaim(attempt: 1, generation: sessionGeneration)
    }

    /// Start an Advanced H2 DSP session using zero-disconnect **Evict-and-Claim**:
    /// - If AirPods are already connected, no Classic Bluetooth disconnect occurs (zero audio interruption!).
    /// - Channel #1 sends `Handshake`, which causes AirPods firmware to evict `bluetoothd`'s `Server.AACP`
    ///   CID in ~20ms (or promotes us immediately if `bluetoothd` wasn't holding AACP).
    /// - Channel #2 opens 260ms later into the vacant AACP slot, receives `01 00 04 00 00 00` + full H2 DSP
    ///   configuration/telemetry (`0x2E`, `0x28`, `0x26`, `0x04`, `0x06`, `0x09`), and verifies live RX frames.
    public func beginAACPSession(
        macAddress: String,
        keepHeartRateOff: Bool = true,
        allowOffListeningMode: Bool = true
    ) {
        let gen = sync.nextGeneration()
        aacpSessionEnabled = true
        isRestoringBluetoothd = false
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

        let currentPeerState = (classicPeer(forAddress: macAddress)?.value(forKey: "state") as? Int) ?? 0
        if dev.isConnected() && currentPeerState == 2 {
            // Already connected — claim AACP directly with ZERO Bluetooth disconnect & ZERO audio drop!
            runEvictAndClaim(attempt: 1, generation: gen)
            return
        }

        // Not connected yet (e.g. Retry after prior drop) — connect Classic BT off-main first.
        isPerformingTakeover = true
        setPhase(.takingOver("Connecting to AirPods Pro 3…"))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = dev.openConnection()
            let deadline = Date().addingTimeInterval(4.5)
            while Date() < deadline {
                let pState = ((dev.value(forKey: "classicPeer") as? NSObject)?.value(forKey: "state") as? Int) ?? 0
                if dev.isConnected() && pState == 2 { break }
                usleep(50_000)
            }
            // Give FastConnect 300ms to finish bringing up profiles before opening PSM 0x1001.
            usleep(300_000)
            let connectedNow = dev.isConnected()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                guard connectedNow else {
                    self.isPerformingTakeover = false
                    self.aacpSessionEnabled = false
                    self.setPhase(.failed("Could not connect to AirPods (status \(r)) — open case or put in ear"))
                    return
                }
                self.runEvictAndClaim(attempt: 1, generation: gen)
            }
        }
    }

    private func runEvictAndClaim(attempt: Int, generation gen: UInt64) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        claimAttempt = attempt
        isPerformingTakeover = true
        awaitingEvictProbeReply = false
        evictProbeWorkItem?.cancel()
        evictProbeWorkItem = nil
        teardownSocket(reportClosure: false)

        setPhase(.takingOver(attempt > 1 ? "Retrying H2 DSP claim (2/2)…" : "Claiming AACP from macOS…"))

        // Step 1: Open Channel #1 and send a single Handshake.
        // - If AirPods reply `01 00 04 00 00 00`, we already own AACP -> bootstrap directly!
        // - If AirPods reply `01 00 04 00 85 00` (or don't grant 0x00 within 320ms), AirPods just
        //   evicted bluetoothd's FastConnect CID -> close Channel #1 and claim cleanly on Channel #2!
        openFreshL2CAPChannel(
            macAddress: sessionMacAddress,
            generation: gen,
            onOpened: { [weak self] chObj, sock in
                guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                self.retainedCBL2CAPChannel = chObj
                self.l2capSocketFD = sock
                self.didDisruptBluetoothd = true
                self.awaitingEvictProbeReply = true
                self.rxVerifiedFrames = 0
                self.setupSocketReadSource(sock: sock, generation: gen)

                // Send single Handshake probe (evicts bluetoothd's CID if currently held).
                self.txQueue = [AACPPacketBuilder.handshakePacket]
                self.scheduleTxDrain()

                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                    guard self.awaitingEvictProbeReply else { return }
                    self.transitionFromEvictToClaimChannel(generation: gen)
                }
                self.evictProbeWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: work)
            },
            onFailed: { [weak self] reason in
                guard let self, self.sessionGeneration == gen else { return }
                self.isPerformingTakeover = false
                self.aacpSessionEnabled = false
                self.setPhase(.failed(reason))
            }
        )
    }

    private func transitionFromEvictToClaimChannel(generation gen: UInt64) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        awaitingEvictProbeReply = false
        evictProbeWorkItem?.cancel()
        evictProbeWorkItem = nil

        NSLog("SequoiaPods AACP: Channel #1 evicted bluetoothd — closing #1 and claiming #2…")
        setPhase(.takingOver("Opening H2 DSP channel…"))
        teardownSocket(reportClosure: false)

        // Wait 260ms for L2CAP disconnect handshake to settle before opening Channel #2.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
            guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
            self.openFreshL2CAPChannel(
                macAddress: self.sessionMacAddress,
                generation: gen,
                onOpened: { [weak self] chObj, sock in
                    guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                    self.retainedCBL2CAPChannel = chObj
                    self.l2capSocketFD = sock
                    self.didDisruptBluetoothd = true
                    self.isPerformingTakeover = false
                    self.rxVerifiedFrames = 0
                    self.setupSocketReadSource(sock: sock, generation: gen)
                    self.bootstrapAndVerifyActiveChannel(alreadyHandshaked: false, generation: gen)
                },
                onFailed: { [weak self] reason in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.isPerformingTakeover = false
                    self.aacpSessionEnabled = false
                    self.setPhase(.failed(reason))
                }
            )
        }
    }

    private func bootstrapAndVerifyActiveChannel(alreadyHandshaked: Bool, generation gen: UInt64) {
        guard sessionGeneration == gen, aacpSessionEnabled else { return }
        isPerformingTakeover = false
        setPhase(.verifying)

        var bootstrapPackets: [Data] = []
        if !alreadyHandshaked {
            bootstrapPackets.append(AACPPacketBuilder.handshakePacket)
        }
        // Never overwrite the user's stem Press-and-Hold cycle mask (0x1A) or Allow-Off (0x34)
        // during AACP connect; AirPods report their existing settings right after Handshake.
        bootstrapPackets.append(contentsOf: [
            AACPPacketBuilder.hostCapabilitiesPacket,      // 0x4D 0x00 0xFF 0x02 (macOS Sequoia FeatureFlags)
            AACPPacketBuilder.requestNotificationsPacket,  // 0x0F 0x00 FF FF FF FF
            AACPPacketBuilder.setOwnershipState(owned: true), // 0x09 0x00 0x06 0x01 (Audio ownership, matching bluetoothd)
            AACPPacketBuilder.regionalHearingUnlockPacket  // 0x29 0x00 00 FF FF FF FF FF FF FF
        ])
        if sessionKeepHeartRateOff {
            bootstrapPackets.append(RTBuddyHeartRateMachine.hrOffPayload)
        }

        // Prepend bootstrap packets ahead of any pending user commands (spaced 65ms by txQueue).
        txQueue.insert(contentsOf: bootstrapPackets, at: 0)
        scheduleTxDrain()

        // Verify the AirPods actually promoted us to their AACP host (streaming 04 00 04 00 frames).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
            guard self.sessionPhase == .verifying else { return }
            if self.rxVerifiedFrames >= 2 {
                self.setPhase(.active)
            } else if self.claimAttempt < 2 {
                self.runEvictAndClaim(attempt: self.claimAttempt + 1, generation: gen)
            } else {
                self.aacpSessionEnabled = false
                self.teardownSocket(reportClosure: false)
                self.setPhase(.rejected("AirPods did not grant AACP control — tap Retry"))
            }
        }
    }

    private func setupSocketReadSource(sock: Int32, generation gen: UInt64) {
        readSource?.cancel()
        readSource = nil
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = recv(sock, &buf, buf.count, MSG_DONTWAIT)
                if n > 0 {
                    let data = Data(buf[0..<n])
                    self.splitAndDispatchAACPFrames(data, generation: gen)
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

    /// End a session cleanly: close `PSM 0x1001` via typed `closeL2CAPChannel:(UInt16)` and release `CBL2CAPChannel`.
    /// When `resetLink` & `reconnect` are true, waits for TRUE HCI ACL disconnection (`peerDisconnected` +
    /// `peer.state == 0`, ~2.2s) before calling `openConnection()` so macOS `bluetoothd` cleanly restores
    /// native Handoff, battery, and Control Center without ever stranding the AirPods disconnected.
    public func endAACPSession(
        macAddress: String,
        reconnect: Bool,
        resetLink: Bool = true,
        flushDelay: TimeInterval = 0
    ) {
        let gen = sync.nextGeneration()
        isPerformingTakeover = false
        isOpeningChannel = false
        awaitingEvictProbeReply = false
        evictProbeWorkItem?.cancel()
        evictProbeWorkItem = nil
        let shouldResetBluetoothLink = resetLink && didDisruptBluetoothd
        if shouldResetBluetoothLink {
            didDisruptBluetoothd = false
        }

        let finalize: () -> Void = { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.aacpSessionEnabled = false
            self.teardownSocket(reportClosure: false)

            guard shouldResetBluetoothLink, let dev = self.device(forAddress: macAddress) else {
                self.isRestoringBluetoothd = false
                self.setPhase(.inactive)
                return
            }

            if reconnect {
                self.isRestoringBluetoothd = true
                self.setPhase(.restoring)
            } else {
                self.isRestoringBluetoothd = false
                self.setPhase(.inactive)
            }

            let sessionSync = self.sync
            sessionSync.resetDisconnectSignal()
            DispatchQueue.global(qos: .userInitiated).async {
                let initialPeerState = ((dev.value(forKey: "classicPeer") as? NSObject)?.value(forKey: "state") as? Int) ?? 0
                if dev.isConnected() || initialPeerState != 0 {
                    _ = dev.closeConnection()
                    // Wait for TRUE HCI ACL release (~2.2s on macOS Sequoia) before reconnecting;
                    // calling openConnection() earlier is a 0ms no-op against the dying ACL!
                    let dropDeadline = Date().addingTimeInterval(4.5)
                    var zeroStateSince: Date?
                    while Date() < dropDeadline {
                        if sessionSync.generation != gen { return }
                        let pState = ((dev.value(forKey: "classicPeer") as? NSObject)?.value(forKey: "state") as? Int) ?? 0
                        let isDown = !dev.isConnected() && pState == 0
                        if isDown {
                            if sessionSync.sawDisconnect {
                                break
                            }
                            if let since = zeroStateSince {
                                if Date().timeIntervalSince(since) >= 0.35 { break }
                            } else {
                                zeroStateSince = Date()
                            }
                        } else {
                            zeroStateSince = nil
                        }
                        usleep(50_000)
                    }
                }

                guard reconnect, sessionSync.generation == gen else { return }
                // Brief settle pause after full ACL release so FastConnect negotiates cleanly.
                usleep(300_000)
                guard sessionSync.generation == gen else { return }

                // Reconnect off-main and verify the link actually came back up.
                let r1 = dev.openConnection()
                NSLog("SequoiaPods AACP: Restore openConnection() #1 -> %d (connected=%d)", r1, dev.isConnected() ? 1 : 0)
                usleep(300_000)
                let postState = ((dev.value(forKey: "classicPeer") as? NSObject)?.value(forKey: "state") as? Int) ?? 0
                if sessionSync.generation == gen && !dev.isConnected() && postState != 2 {
                    usleep(400_000)
                    if sessionSync.generation == gen {
                        let r2 = dev.openConnection()
                        NSLog("SequoiaPods AACP: Restore openConnection() #2 -> %d (connected=%d)", r2, dev.isConnected() ? 1 : 0)
                    }
                }

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isRestoringBluetoothd = false
                    if self.sessionGeneration == gen {
                        self.setPhase(.inactive)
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

        // 2. Properly close PSM 0x1001 via typed UInt16 selector, then release CBL2CAPChannel
        //    so its dealloc cleans up the underlying socketFD (never Darwin.close a CBL2CAPChannel FD).
        if retainedCBL2CAPChannel != nil {
            if let peer = classicPeer(forAddress: sessionMacAddress) {
                invokeCloseL2CAPChannel(on: peer)
            }
            retainedCBL2CAPChannel = nil
        }

        if reportClosure && hadChannel && aacpSessionEnabled && !isPerformingTakeover && !awaitingEvictProbeReply {
            aacpSessionEnabled = false
            setPhase(.failed("AACP channel closed by AirPods/bluetoothd"))
        }
    }

    /// Splits a raw `recv()` buffer into individual `04 00 04 00`-prefixed AACP frames without falsely
    /// splitting on opcode `0x0004` (`04 00 04 00 04 00 ...` Battery Notification packets).
    public static func extractAACPFrames(from bytes: [UInt8]) -> [Data] {
        guard bytes.count >= 6 else { return [] }
        var starts: [Int] = []
        var i = 0
        while i <= bytes.count - 4 {
            if bytes[i] == 0x04 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x04 && bytes[i + 3] == 0x00 {
                starts.append(i)
                i += 6
            } else {
                i += 1
            }
        }
        guard !starts.isEmpty else { return [] }
        var frames: [Data] = []
        frames.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let start = starts[idx]
            let end = (idx + 1 < starts.count) ? starts[idx + 1] : bytes.count
            guard end - start >= 6 else { continue }
            frames.append(Data(bytes[start..<end]))
        }
        return frames
    }

    private func splitAndDispatchAACPFrames(_ buffer: Data, generation gen: UInt64) {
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

            // Handle Evict-and-Claim probe response on Channel #1:
            if awaitingEvictProbeReply && sessionGeneration == gen {
                let statusLo = bytes[4]
                let statusHi = bytes[5]
                if statusLo == 0x00 && statusHi == 0x00 {
                    // AirPods granted AACP immediately on Channel #1!
                    awaitingEvictProbeReply = false
                    evictProbeWorkItem?.cancel()
                    evictProbeWorkItem = nil
                    bootstrapAndVerifyActiveChannel(alreadyHandshaked: true, generation: gen)
                } else {
                    // Status 0x85 (or non-zero) — bluetoothd's old CID was just evicted; claim on Channel #2!
                    evictProbeWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.sessionGeneration == gen, self.aacpSessionEnabled else { return }
                        guard self.awaitingEvictProbeReply else { return }
                        self.transitionFromEvictToClaimChannel(generation: gen)
                    }
                    evictProbeWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                }
            }
        }

        let frames = Self.extractAACPFrames(from: bytes)
        guard !frames.isEmpty else { return }

        for slice in frames {
            let sliceBytes = [UInt8](slice)
            let opcodeLo = sliceBytes[4]
            let opcodeHi = sliceBytes[5]
            if opcodeLo == 0x17 && opcodeHi == 0x00 {
                if AACPPacketParser.parseRTBuddyServiceAck(from: sliceBytes) == nil
                    && AACPPacketParser.parseRTBuddyServiceError(from: sliceBytes) == nil
                    && AACPPacketParser.parseHeartRateStatus(from: sliceBytes) == nil {
                    continue
                }
            }
            if opcodeLo == 0x17 {
                rxImuFrames += 1
            } else {
                rxFrames += 1
                // Real post-handshake AACP frames (`0x04` battery, `0x06` ear detection, `0x09` control,
                // `0x1D` proximity, `0x2E` devices, `0x53` EQ, etc.) prove the AirPods granted us AACP!
                rxVerifiedFrames += 1
                if sessionPhase == .verifying && rxVerifiedFrames >= 2 {
                    setPhase(.active)
                }
                onTrafficUpdated?()
                NSLog("SequoiaPods AACP RX: %@", Self.hex(sliceBytes))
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

        // Outside a verified/active session nothing is queued (never inject onto the Channel #1 evict probe).
        guard aacpSessionEnabled, !awaitingEvictProbeReply, !isPerformingTakeover else { return false }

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

        // Enqueue 0x0D packet in our paced L2CAP queue AND notify CBClassicPeer.
        // Never touch `setListeningModeConfigs:` here — that mutates the user's stem Press-and-Hold cycle!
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
