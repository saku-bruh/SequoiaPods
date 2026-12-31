import Foundation

// MARK: - AirPods Pro 3 Hardware Constants

public enum AirPodsPro3Hardware {
    public static let appleVendorID: UInt16 = 0x004C

    /// AirPods Pro 3 (`AirPodsPro1,3` / `AirPods3,4`) Bluetooth Product IDs:
    /// - `0x2027` (`Device1,8231`, BLE Proximity LE bytes `27 20`)
    /// - `0x2028` (`Device1,8232`, BLE Proximity LE bytes `28 20`)
    /// - `0x2029` (`Device1,8233`, A3122 U2 MagSafe Charging Case BLE `29 20`)
    public static let productIDs: Set<UInt16> = [0x2027, 0x2028, 0x2029]

    /// Returns `true` only for genuine AirPods Pro 3 Product IDs (`0x2027`, `0x2028`, `0x2029`).
    public static func isAirPodsPro3(productID: UInt16) -> Bool {
        productIDs.contains(productID)
    }

    public static func isAirPodsPro3(productID: Int) -> Bool {
        guard let pid = UInt16(exactly: productID) else { return false }
        return productIDs.contains(pid)
    }

    /// Apple Accessory Control Protocol (AACP / AAP) over Classic Bluetooth L2CAP
    public static let aacpL2CAPPSM: UInt16 = 0x1001 // 4097

    /// ATT over L2CAP channel used for Transparency / Loud Sound Reduction / Hearing Aid
    public static let attL2CAPPSM: UInt16 = 0x001F  // 31

    /// Apple Continuity / Proximity Pairing BLE Service UUID
    public static let aacpServiceUUID = "74EC2172-0BAD-4D01-8F77-997B2BE0722A"

    /// Model Part Numbers
    public static let rightBudModel = "A3063"
    public static let leftBudModel = "A3064"
    public static let setModel = "A3065"
    public static let magSafeCaseModel = "A3122"
}

// MARK: - AirPods Pro 3 Capabilities (AACP Feature IDs)

public enum AirPodsPro3Capability: UInt8, CaseIterable, Sendable, Codable {
    case listeningMode          = 0x01
    case anc                    = 0x02
    case transparency           = 0x03
    case headTracking           = 0x0E
    case adaptiveAudio          = 0x13
    case conversationDetect     = 0x14
    case adaptiveVolume         = 0x15
    case hearingAid             = 0x16
    case loudSoundReduction     = 0x1B
    case sleepDetection         = 0x21
    case cameraControl          = 0x23
    case farFieldUplink         = 0x25
    case heartRateMonitor       = 0x26
    case hearingProtectionPPE   = 0x28
    case caseSpeakerVolume      = 0x29
    case farFieldUplinkModern   = 0x36
    case headGesturesBobble     = 0xF0
}

// MARK: - Listening Mode (AACP Control 0x0D / CBClassicPeer.listeningMode)

public enum ListeningMode: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case off          = 0x01
    case anc          = 0x02
    case transparency = 0x03
    case adaptive     = 0x04

    public var id: UInt8 { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .anc: return "ANC"
        case .transparency: return "Transparency"
        case .adaptive: return "Adaptive"
        }
    }

    public var shortTitle: String {
        switch self {
        case .off: return "Off"
        case .anc: return "ANC"
        case .transparency: return "Transparency"
        case .adaptive: return "Adaptive"
        }
    }

    public var systemSymbolName: String {
        switch self {
        case .off: return "person.fill.xmark"
        case .anc: return "person.crop.circle.badge.minus"
        case .transparency: return "person.wave.2.fill"
        case .adaptive: return "waveform.badge.magnifyingglass"
        }
    }

    /// Bitmask bit in AACP `0x1A` (`listeningModeCycleMask`) & `CBClassicPeer.listeningModeConfigs`.
    public var cycleMaskBit: UInt32 {
        switch self {
        case .off: return 0x01
        case .anc: return 0x02
        case .transparency: return 0x04
        case .adaptive: return 0x08
        }
    }

    /// Computes a new stem Press-and-Hold cycle mask when toggling `mode`, enforcing Apple's
    /// hardware rule that at least 2 listening modes remain selected in the cycle.
    public static func toggledCycleMask(_ currentMask: UInt32, mode: ListeningMode) -> UInt32? {
        let base = currentMask & 0x0F
        let bit = mode.cycleMaskBit
        let next = (base & bit) != 0 ? (base & ~bit) : (base | bit)
        guard next.nonzeroBitCount >= 2 else { return nil }
        return next
    }

    /// Clears only the `Off` bit (`0x01`) from `currentMask` without turning on any modes
    /// the user didn't enable (falls back to ANC + Transparency `0x06` only if <2 modes would remain).
    public static func cycleMaskClearingOff(_ currentMask: UInt32) -> UInt32 {
        let cleared = (currentMask & 0x0F) & ~ListeningMode.off.cycleMaskBit
        if cleared.nonzeroBitCount >= 2 {
            return cleared
        }
        return cleared | ListeningMode.anc.cycleMaskBit | ListeningMode.transparency.cycleMaskBit
    }
}

public enum MicrophoneMode: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case automatic   = 0
    case alwaysLeft  = 1
    case alwaysRight = 2

    public var id: UInt8 { rawValue }

    public var title: String {
        switch self {
        case .automatic: return "Automatically Switch AirPods"
        case .alwaysLeft: return "Always Left AirPod"
        case .alwaysRight: return "Always Right AirPod"
        }
    }
}

// MARK: - Native macOS Spatial Audio (`BTAudioHALPlugin` CoreAudio HAL)

public enum SpatialAudioMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off         = "Off"
    case fixed       = "Fixed"
    case headTracked = "Head Tracked"

    public var id: String { rawValue }
}

public struct SpatialAudioStatus: Equatable, Sendable {
    public var isSupported: Bool
    public var isAvailable: Bool
    public var isMultichannel: Bool
    public var isHeadTrackingAvailable: Bool
    public var isHeadTrackingDisabledByAccessibility: Bool
    /// Non-nil when Rogue Amoeba's Audio Routing Kit (`arkaudiod`, e.g. SoundSource / Loopback)
    /// is overriding `AXSSpatialAudioHeadTracking = 0` while processing AirPods audio.
    public var headTrackingBlockedByAppName: String?
    public var mode: SpatialAudioMode
    public var channelCount: Int
    public var formatLabel: String?

    public init(
        isSupported: Bool = false,
        isAvailable: Bool = false,
        isMultichannel: Bool = false,
        isHeadTrackingAvailable: Bool = false,
        isHeadTrackingDisabledByAccessibility: Bool = false,
        headTrackingBlockedByAppName: String? = nil,
        mode: SpatialAudioMode = .off,
        channelCount: Int = 0,
        formatLabel: String? = nil
    ) {
        self.isSupported = isSupported
        self.isAvailable = isAvailable
        self.isMultichannel = isMultichannel
        self.isHeadTrackingAvailable = isHeadTrackingAvailable
        self.isHeadTrackingDisabledByAccessibility = isHeadTrackingDisabledByAccessibility
        self.headTrackingBlockedByAppName = headTrackingBlockedByAppName
        self.mode = mode
        self.channelCount = channelCount
        self.formatLabel = formatLabel
    }

    public var sectionTitle: String {
        guard isAvailable else { return "Spatial Audio" }
        return channelCount == 2 && !isDolbyFormat ? "Spatialize Stereo" : "Spatial Audio"
    }

    public var statusSubtitle: String {
        guard isAvailable else { return "Not Playing" }
        if isDolbyFormat && mode == .off {
            return "\(formatLabel ?? "Dolby Atmos") Available"
        }
        // Generic HAL overrides can survive track changes. Require channel
        // evidence for surround, even if the driver advertises Spatial Audio.
        if let label = formatLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty, !["multichannel", "multi-channel", "multi channel", "stereo"].contains(label.lowercased()) {
            return label
        }
        if channelCount > 2 { return "Multichannel" }
        return channelCount == 1 ? "Mono" : "Stereo"
    }

    /// True ONLY when an active Dolby track (`Dolby Atmos` / `Dolby Audio`) is playing.
    public var isDolbyFormat: Bool {
        guard isAvailable, let formatLabel else { return false }
        return formatLabel.localizedCaseInsensitiveContains("Dolby")
    }

    /// True when Dolby Spatial Audio is actively engaged (`Fixed` or `Head Tracked`, not `Off`).
    public var isDolbyActive: Bool {
        isDolbyFormat && mode != .off
    }
}

// MARK: - AACP Control Command Identifiers (Opcode 0x09)

public enum AACPControlCommandID: UInt8, Sendable {
    case micMode                   = 0x01
    case ownershipState            = 0x06
    case inEarDetection            = 0x0A
    case listeningMode             = 0x0D
    case doubleTapLeft             = 0x0E
    case doubleTapRight            = 0x0F
    case ownershipTo               = 0x14
    case listeningModeCycleMask    = 0x1A
    case oneBudANCMode             = 0x1B
    case stemClickSpeed            = 0x17
    case stemPressAndHoldDuration  = 0x18
    case chimeVolume               = 0x1F
    case volumeSwipeLength         = 0x23
    case callManagementConfig      = 0x24
    case volumeSwipeConfig         = 0x25
    case adaptiveVolumeConfig      = 0x26
    case conversationDetectConfig  = 0x28
    case hearingAidConfig          = 0x2C
    case autoANCStrength           = 0x2E
    case hpsGainSwipe              = 0x2F
    case hrmState                  = 0x30
    case inCaseToneConfig          = 0x31
    case siriMultitoneConfig       = 0x32
    case allowOffListeningMode     = 0x34
    case sleepDetectionConfig      = 0x35
    case allowAutoConnect          = 0x36
    case ppeToggleConfig           = 0x37
    case ppeCapLevelConfig         = 0x38
    case rawGesturesConfig         = 0x39
    case dynamicEndOfCharge        = 0x3B
    case inCaseToneVolume          = 0x40
}

// MARK: - Heart Rate Monitoring (RTBuddy Service 0x13)

public enum EarSide: UInt8, Codable, Sendable {
    case unknown = 0
    case left    = 1
    case right   = 2

    public var label: String {
        switch self {
        case .unknown: return "Auto"
        case .left: return "Left"
        case .right: return "Right"
        }
    }
}

public struct HeartRateSample: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var bpm: Int
    public var confidence: Int
    public var statusByte: UInt8
    public var phaseByte: UInt8
    public var sensorSide: EarSide
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        bpm: Int,
        confidence: Int,
        statusByte: UInt8 = 0,
        phaseByte: UInt8 = 0,
        sensorSide: EarSide,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.bpm = bpm
        self.confidence = confidence
        self.statusByte = statusByte
        self.phaseByte = phaseByte
        self.sensorSide = sensorSide
        self.timestamp = timestamp
    }
}

// MARK: - Stem Press & Head Gesture Events

public enum StemPressType: UInt8, Codable, Sendable {
    case singlePress = 0x05
    case doublePress = 0x06
    case triplePress = 0x07
    case longPress   = 0x08

    public var label: String {
        switch self {
        case .singlePress: return "Single Press"
        case .doublePress: return "Double Press"
        case .triplePress: return "Triple Press"
        case .longPress: return "Press & Hold"
        }
    }
}

public enum HeadGestureType: String, Codable, Sendable {
    case nodYes = "Nod (Yes)"
    case shakeNo = "Shake (No)"
}

// MARK: - Graphical EQ / Custom EQ (AACP Opcode 0x63)

/// 3-Band Hardware Graphical EQ (`AACP Opcode 0x63`, `CUSTOM_EQ`).
/// Wire format: `04 00 04 00 63 00 05 00 01 <state> <low> <mid> <high>`
/// where `state`: `0x01` = Off (Recommended/Flat), `0x02` = Custom Enabled,
/// and `low`, `mid`, `high` are in `0...100` (`50` = neutral).
public struct CustomEQSettings: Codable, Sendable, Equatable {
    public enum Preset: String, CaseIterable, Identifiable, Sendable {
        case flat      = "Flat"
        case bassBoost = "Bass"
        case vocal     = "Vocal"
        case treble    = "Treble"
        case vShape    = "V-Shape"
        case lateNight = "Night"

        public var id: String { rawValue }

        public var bands: (low: Int, mid: Int, high: Int) {
            switch self {
            case .flat:      return (50, 50, 50)
            case .bassBoost: return (78, 50, 52)
            case .vocal:     return (42, 74, 58)
            case .treble:    return (48, 54, 78)
            case .vShape:    return (74, 38, 74)
            case .lateNight: return (36, 62, 42)
            }
        }
    }

    public var isEnabled: Bool
    public var low: Int
    public var mid: Int
    public var high: Int

    public init(isEnabled: Bool = false, low: Int = 50, mid: Int = 50, high: Int = 50) {
        self.isEnabled = isEnabled
        self.low = max(0, min(100, low))
        self.mid = max(0, min(100, mid))
        self.high = max(0, min(100, high))
    }

    public var wireStateByte: UInt8 {
        isEnabled ? 0x02 : 0x01
    }

    public var isFlat: Bool {
        low == 50 && mid == 50 && high == 50
    }

    public var matchingPreset: Preset? {
        Preset.allCases.first { preset in
            let b = preset.bands
            return b.low == low && b.mid == mid && b.high == high
        }
    }

    public func applying(_ preset: Preset, enabled: Bool = true) -> CustomEQSettings {
        let b = preset.bands
        return CustomEQSettings(isEnabled: enabled, low: b.low, mid: b.mid, high: b.high)
    }
}

// MARK: - Stem, Touch & Call Control Accessibility Settings

/// Stem Press Speed (`AACP 0x09` control cmd `0x17` `DOUBLE_CLICK_INTERVAL`).
public enum StemPressSpeed: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case `default` = 0x00
    case slower    = 0x01
    case slowest   = 0x02

    public var id: UInt8 { rawValue }

    public var title: String {
        switch self {
        case .default: return "Default"
        case .slower:  return "Slower"
        case .slowest: return "Slowest"
        }
    }
}

/// Stem Press & Hold Duration (`AACP 0x09` control cmd `0x18` `CLICK_HOLD_INTERVAL`).
public enum StemPressHoldDuration: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case `default` = 0x00
    case shorter   = 0x01
    case shortest  = 0x02

    public var id: UInt8 { rawValue }

    public var title: String {
        switch self {
        case .default:  return "Default"
        case .shorter:  return "Shorter"
        case .shortest: return "Shortest"
        }
    }
}

/// Volume Swipe Speed (`AACP 0x09` control cmd `0x23` `VOLUME_SWIPE_INTERVAL`).
public enum VolumeSwipeSpeed: UInt8, CaseIterable, Codable, Sendable, Identifiable {
    case `default` = 0x00
    case longer    = 0x01
    case longest   = 0x02

    public var id: UInt8 { rawValue }

    public var title: String {
        switch self {
        case .default: return "Default"
        case .longer:  return "Longer"
        case .longest: return "Longest"
        }
    }
}

/// Call Controls press mapping (`AACP 0x09` control cmd `0x24` `CALL_MANAGEMENT_CONFIG`).
/// Verified against LibrePods (`AppNavGraph.kt` / `CallControlScreen.kt`):
/// - `.defaultMapping` (`[0x00, 0x03]`): Press Once = Mute & Unmute, Press Twice = End Call
/// - `.flipped` (`[0x00, 0x02]`): Press Once = End Call, Press Twice = Mute & Unmute
public enum CallControlPressMapping: String, CaseIterable, Codable, Sendable, Identifiable {
    case defaultMapping = "default"
    case flipped        = "flipped"

    public var id: String { rawValue }

    public var wireSecondByte: UInt8 {
        switch self {
        case .defaultMapping: return 0x03
        case .flipped:        return 0x02
        }
    }

    public var shortTitle: String {
        switch self {
        case .defaultMapping: return "Mute 1× · End 2×"
        case .flipped:        return "End 1× · Mute 2×"
        }
    }

    public var muteLabel: String {
        self == .defaultMapping ? "Press Once" : "Press Twice"
    }

    public var endCallLabel: String {
        self == .defaultMapping ? "Press Twice" : "Press Once"
    }
}

// MARK: - Hearing Health & 8-Band Audiogram

public struct HearingHealthConfiguration: Codable, Sendable, Equatable {
    public static let frequenciesHz: [Int] = [250, 500, 1000, 2000, 3000, 4000, 6000, 8000]

    public var hearingAidEnabled: Bool
    public var ppeHearingProtectionEnabled: Bool
    public var ppeCapLeveldB: Int
    public var loudSoundReductionEnabled: Bool
    public var customTransparencyEnabled: Bool
    public var amplification: Float
    public var balance: Float
    public var tone: Float
    public var ambientNoiseReduction: Float
    public var conversationBoostEnabled: Bool
    public var leftAudiogramdBHL: [Float]
    public var rightAudiogramdBHL: [Float]

    public init(
        hearingAidEnabled: Bool = false,
        ppeHearingProtectionEnabled: Bool = true,
        ppeCapLeveldB: Int = 85,
        loudSoundReductionEnabled: Bool = true,
        customTransparencyEnabled: Bool = false,
        amplification: Float = 0.25,
        balance: Float = 0.0,
        tone: Float = 0.15,
        ambientNoiseReduction: Float = 0.40,
        conversationBoostEnabled: Bool = false,
        leftAudiogramdBHL: [Float] = [10, 12, 15, 18, 22, 25, 24, 20],
        rightAudiogramdBHL: [Float] = [10, 10, 14, 16, 20, 24, 22, 18]
    ) {
        self.hearingAidEnabled = hearingAidEnabled
        self.ppeHearingProtectionEnabled = ppeHearingProtectionEnabled
        self.ppeCapLeveldB = ppeCapLeveldB
        self.loudSoundReductionEnabled = loudSoundReductionEnabled
        self.customTransparencyEnabled = customTransparencyEnabled
        self.amplification = amplification
        self.balance = balance
        self.tone = tone
        self.ambientNoiseReduction = ambientNoiseReduction
        self.conversationBoostEnabled = conversationBoostEnabled
        self.leftAudiogramdBHL = leftAudiogramdBHL
        self.rightAudiogramdBHL = rightAudiogramdBHL
    }
}

// MARK: - Complete Device & Widget State (Shared with WidgetKit)

public enum WidgetBudGroupingMode: String, Codable, CaseIterable, Sendable {
    case automatic = "Automatic"
    case alwaysCombined = "Combined"
    case alwaysSplit = "Split L / R"
}

public enum WidgetBackgroundStyle: String, Codable, CaseIterable, Sendable {
    case systemGray = "Default Gray"
    case amoledBlack = "AMOLED Black"
}

/// Live state of the optional AACP (`L2CAP PSM 0x1001`) takeover session used for
/// H2 DSP controls that macOS Sequoia does not expose on `CBClassicPeer`
/// (`0x2E` Adaptive Audio strength, `0x28` Conversational Awareness, `0x26` Personalized Volume, `0x13` Heart Rate).
public enum AACPSessionPhase: Equatable, Sendable {
    case inactive
    case takingOver(String)
    case verifying
    case active
    case restoring
    case rejected(String)
    case failed(String)

    public var isInFlight: Bool {
        switch self {
        case .takingOver, .verifying, .restoring: return true
        default: return false
        }
    }

    public var isActive: Bool {
        self == .active
    }

    public var statusText: String {
        switch self {
        case .inactive:
            return "Off · macOS Handoff & Control Center active"
        case .takingOver(let detail):
            return detail
        case .verifying:
            return "Verifying H2 DSP response…"
        case .active:
            return "Connected to AirPods H2 DSP"
        case .restoring:
            return "Restoring macOS Handoff & Control Center…"
        case .rejected(let detail):
            return detail
        case .failed(let detail):
            return detail
        }
    }
}

public struct AirPodsPro3State: Codable, Sendable, Equatable {
    public var deviceName: String
    public var macAddress: String
    public var productID: UInt16
    public var firmwareVersion: String
    public var caseFirmwareVersion: String
    public var serialNumber: String
    public var leftSerialNumber: String
    public var rightSerialNumber: String
    public var isConnected: Bool
    public var isSimulatedHardware: Bool

    // 1% Granularity Battery Telemetry + 80% Charge Limit Detection
    public var leftBattery: Int          // 0...100, or -1 if unavailable
    public var rightBattery: Int         // 0...100, or -1 if unavailable
    public var caseBattery: Int          // 0...100, or -1 if unavailable
    public var isLeftCharging: Bool
    public var isRightCharging: Bool
    public var isCaseCharging: Bool
    public var isLeftPausedAt80: Bool
    public var isRightPausedAt80: Bool
    public var isCasePausedAt80: Bool
    public var isLeftInEar: Bool
    public var isRightInEar: Bool
    public var isLeftInCase: Bool
    public var isRightInCase: Bool
    public var isCaseLidOpen: Bool
    public var isCaseBeaconActive: Bool

    // Host Mac Battery for 1:1 macOS Sequoia Batteries Widget
    public var macName: String
    public var macBattery: Int
    public var isMacCharging: Bool
    public var isMacOnACPower: Bool
    public var isMacPausedAt80: Bool

    // AirPods Pro 3 Controls & Settings
    public var listeningMode: ListeningMode
    public var listeningModeConfigsMask: UInt32 // Bitmask of cycle modes
    public var inEarDetectionEnabled: Bool
    public var microphoneMode: MicrophoneMode
    public var automaticConnectionEnabled: Bool
    public var adaptiveNoiseStrength: Int
    public var conversationalAwarenessEnabled: Bool
    public var isConversationDuckingActive: Bool
    public var personalizedVolumeEnabled: Bool
    public var allowOffListeningMode: Bool
    public var oneBudANCEnabled: Bool
    public var sleepDetectionEnabled: Bool
    public var isUserAsleepDetected: Bool
    public var headGesturesEnabled: Bool
    public var caseChargingSoundsEnabled: Bool
    public var caseToneVolume: Int
    public var cameraRemoteStemEnabled: Bool

    /// AirPods Pro 3 Optimized Charge Limit (80% DEOC — AACP `0x09` cmd `0x3B`).
    /// Optional for backwards-compatible Codable decoding of persisted state.
    public var optimizedChargeLimitEnabled: Bool?
    /// Local expiration timestamp when "Charge to Full Until Tomorrow" (AACP `0x59`) is active.
    public var optimizedChargeLimitTempDisabledUntil: Date?

    // LibrePods AACP Extensions (All Optional for backwards-compatible Codable decoding)
    public var customEQ: CustomEQSettings?
    public var chimeVolume: Int?
    public var volumeSwipeEnabled: Bool?
    public var volumeSwipeSpeed: VolumeSwipeSpeed?
    public var stemPressSpeed: StemPressSpeed?
    public var stemPressHoldDuration: StemPressHoldDuration?
    public var callControlMapping: CallControlPressMapping?

    // Heart Rate Monitoring
    public var heartRateMonitoringEnabled: Bool
    public var latestHeartRate: HeartRateSample?
    public var heartRateHistory: [HeartRateSample]

    // Hearing Health
    public var hearingHealth: HearingHealthConfiguration

    // AACP reports the cap, but the limit lives on the buds after we release the channel.
    private var reportedLimits: [String: Int]?
    private var limitKey: String { macAddress.lowercased().replacingOccurrences(of: "-", with: ":") }

    public var reportedPPELimit: Int? {
        guard hearingHealth.ppeHearingProtectionEnabled, let value = reportedLimits?[limitKey],
              (75...100).contains(value) else { return nil }
        return value
    }

    mutating func recordPPELimit(_ value: Int) {
        guard !macAddress.isEmpty, (75...100).contains(value) else { return }
        let key = limitKey
        if reportedLimits == nil { reportedLimits = [:] }
        reportedLimits?[key] = value
        hearingHealth.ppeCapLeveldB = value
    }

    mutating func migrateLegacyPPELimit() {
        guard reportedLimits == nil else { return }
        reportedLimits = [:]
        // Old snapshots used 85 as an unverified default. Never label that as a report.
        if hearingHealth.ppeCapLeveldB != HearingHealthConfiguration().ppeCapLeveldB {
            recordPPELimit(hearingHealth.ppeCapLeveldB)
        }
    }

    // Widget Preferences
    public var widgetBudGroupingMode: WidgetBudGroupingMode
    public var widgetBackgroundStyle: WidgetBackgroundStyle?
    public var lastUpdated: Date

    public var effectiveWidgetBackgroundStyle: WidgetBackgroundStyle {
        widgetBackgroundStyle ?? .systemGray
    }

    public var effectiveOptimizedChargeLimitEnabled: Bool {
        optimizedChargeLimitEnabled ?? true
    }

    public var isOptimizedChargeLimitTempDisabled: Bool {
        guard let until = optimizedChargeLimitTempDisabledUntil else { return false }
        return until > Date()
    }

    public var isAnyComponentPausedAt80: Bool {
        isLeftPausedAt80 || isRightPausedAt80 || isCasePausedAt80
    }

    public var effectiveCustomEQ: CustomEQSettings {
        customEQ ?? CustomEQSettings()
    }

    public var effectiveChimeVolume: Int {
        max(0, min(100, chimeVolume ?? 75))
    }

    public var effectiveVolumeSwipeEnabled: Bool {
        volumeSwipeEnabled ?? true
    }

    public var effectiveVolumeSwipeSpeed: VolumeSwipeSpeed {
        volumeSwipeSpeed ?? .default
    }

    public var effectiveStemPressSpeed: StemPressSpeed {
        stemPressSpeed ?? .default
    }

    public var effectiveStemPressHoldDuration: StemPressHoldDuration {
        stemPressHoldDuration ?? .default
    }

    public var effectiveCallControlMapping: CallControlPressMapping {
        callControlMapping ?? .defaultMapping
    }

    public init(
        deviceName: String = "AirPods Pro³",
        macAddress: String = "",
        productID: UInt16 = 0x2027,
        firmwareVersion: String = "—",
        caseFirmwareVersion: String = "—",
        serialNumber: String = "—",
        leftSerialNumber: String = "",
        rightSerialNumber: String = "",
        isConnected: Bool = false,
        isSimulatedHardware: Bool = false,
        leftBattery: Int = -1,
        rightBattery: Int = -1,
        caseBattery: Int = -1,
        isLeftCharging: Bool = false,
        isRightCharging: Bool = false,
        isCaseCharging: Bool = false,
        isLeftPausedAt80: Bool = false,
        isRightPausedAt80: Bool = false,
        isCasePausedAt80: Bool = false,
        isLeftInEar: Bool = false,
        isRightInEar: Bool = false,
        isLeftInCase: Bool = false,
        isRightInCase: Bool = false,
        isCaseLidOpen: Bool = false,
        isCaseBeaconActive: Bool = false,
        macName: String = Host.current().localizedName ?? "MacBook Pro",
        macBattery: Int = 100,
        isMacCharging: Bool = false,
        isMacOnACPower: Bool = false,
        isMacPausedAt80: Bool = false,
        listeningMode: ListeningMode = .anc,
        listeningModeConfigsMask: UInt32 = 0x0E,
        inEarDetectionEnabled: Bool = true,
        microphoneMode: MicrophoneMode = .automatic,
        automaticConnectionEnabled: Bool = true,
        adaptiveNoiseStrength: Int = 65,
        conversationalAwarenessEnabled: Bool = true,
        isConversationDuckingActive: Bool = false,
        personalizedVolumeEnabled: Bool = true,
        allowOffListeningMode: Bool = true,
        oneBudANCEnabled: Bool = true,
        sleepDetectionEnabled: Bool = true,
        isUserAsleepDetected: Bool = false,
        headGesturesEnabled: Bool = true,
        caseChargingSoundsEnabled: Bool = true,
        caseToneVolume: Int = 75,
        cameraRemoteStemEnabled: Bool = true,
        optimizedChargeLimitEnabled: Bool? = nil,
        optimizedChargeLimitTempDisabledUntil: Date? = nil,
        customEQ: CustomEQSettings? = nil,
        chimeVolume: Int? = nil,
        volumeSwipeEnabled: Bool? = nil,
        volumeSwipeSpeed: VolumeSwipeSpeed? = nil,
        stemPressSpeed: StemPressSpeed? = nil,
        stemPressHoldDuration: StemPressHoldDuration? = nil,
        callControlMapping: CallControlPressMapping? = nil,
        heartRateMonitoringEnabled: Bool = false,
        latestHeartRate: HeartRateSample? = nil,
        heartRateHistory: [HeartRateSample] = [],
        hearingHealth: HearingHealthConfiguration = HearingHealthConfiguration(),
        widgetBudGroupingMode: WidgetBudGroupingMode = .automatic,
        widgetBackgroundStyle: WidgetBackgroundStyle? = .systemGray,
        lastUpdated: Date = Date()
    ) {
        self.deviceName = deviceName
        self.macAddress = macAddress
        self.productID = productID
        self.firmwareVersion = firmwareVersion
        self.caseFirmwareVersion = caseFirmwareVersion
        self.serialNumber = serialNumber
        self.leftSerialNumber = leftSerialNumber
        self.rightSerialNumber = rightSerialNumber
        self.isConnected = isConnected
        self.isSimulatedHardware = isSimulatedHardware
        self.leftBattery = leftBattery
        self.rightBattery = rightBattery
        self.caseBattery = caseBattery
        self.isLeftCharging = isLeftCharging
        self.isRightCharging = isRightCharging
        self.isCaseCharging = isCaseCharging
        self.isLeftPausedAt80 = isLeftPausedAt80
        self.isRightPausedAt80 = isRightPausedAt80
        self.isCasePausedAt80 = isCasePausedAt80
        self.isLeftInEar = isLeftInEar
        self.isRightInEar = isRightInEar
        self.isLeftInCase = isLeftInCase
        self.isRightInCase = isRightInCase
        self.isCaseLidOpen = isCaseLidOpen
        self.isCaseBeaconActive = isCaseBeaconActive
        self.macName = macName
        self.macBattery = macBattery
        self.isMacCharging = isMacCharging
        self.isMacOnACPower = isMacOnACPower
        self.isMacPausedAt80 = isMacPausedAt80
        self.listeningMode = listeningMode
        self.listeningModeConfigsMask = listeningModeConfigsMask
        self.inEarDetectionEnabled = inEarDetectionEnabled
        self.microphoneMode = microphoneMode
        self.automaticConnectionEnabled = automaticConnectionEnabled
        self.adaptiveNoiseStrength = adaptiveNoiseStrength
        self.conversationalAwarenessEnabled = conversationalAwarenessEnabled
        self.isConversationDuckingActive = isConversationDuckingActive
        self.personalizedVolumeEnabled = personalizedVolumeEnabled
        self.allowOffListeningMode = allowOffListeningMode
        self.oneBudANCEnabled = oneBudANCEnabled
        self.sleepDetectionEnabled = sleepDetectionEnabled
        self.isUserAsleepDetected = isUserAsleepDetected
        self.headGesturesEnabled = headGesturesEnabled
        self.caseChargingSoundsEnabled = caseChargingSoundsEnabled
        self.caseToneVolume = caseToneVolume
        self.cameraRemoteStemEnabled = cameraRemoteStemEnabled
        self.optimizedChargeLimitEnabled = optimizedChargeLimitEnabled
        self.optimizedChargeLimitTempDisabledUntil = optimizedChargeLimitTempDisabledUntil
        self.customEQ = customEQ
        self.chimeVolume = chimeVolume
        self.volumeSwipeEnabled = volumeSwipeEnabled
        self.volumeSwipeSpeed = volumeSwipeSpeed
        self.stemPressSpeed = stemPressSpeed
        self.stemPressHoldDuration = stemPressHoldDuration
        self.callControlMapping = callControlMapping
        self.heartRateMonitoringEnabled = heartRateMonitoringEnabled
        self.latestHeartRate = latestHeartRate
        self.heartRateHistory = heartRateHistory
        self.hearingHealth = hearingHealth
        self.widgetBudGroupingMode = widgetBudGroupingMode
        self.widgetBackgroundStyle = widgetBackgroundStyle
        self.lastUpdated = lastUpdated
    }

    /// Determines whether the macOS Sequoia Battery widget should render a single
    /// combined `airpods.pro.gen3` ring or split `airpods.pro.gen3.left` / `.right` rings.
    /// Splits automatically whenever one bud is in the case/charging/paused while the other is not,
    /// or when Left and Right battery differ by >= 10%.
    public var shouldDisplayCombinedBudsRing: Bool {
        switch widgetBudGroupingMode {
        case .alwaysCombined:
            return leftBattery >= 0 || rightBattery >= 0
        case .alwaysSplit:
            return false
        case .automatic:
            guard leftBattery >= 0, rightBattery >= 0 else { return false }
            if isLeftCharging != isRightCharging { return false }
            if isLeftPausedAt80 != isRightPausedAt80 { return false }
            if isLeftInCase != isRightInCase { return false }
            return abs(leftBattery - rightBattery) < 10
        }
    }

    public var combinedBudsBattery: Int {
        if leftBattery >= 0 && rightBattery >= 0 {
            return min(leftBattery, rightBattery)
        }
        return max(leftBattery, rightBattery)
    }

    public var isCombinedBudsCharging: Bool {
        isLeftCharging || isRightCharging
    }

    public var isCombinedBudsPausedAt80: Bool {
        isLeftPausedAt80 || isRightPausedAt80
    }

    /// True when neither AirPod is in an ear and both are sitting inside the charging case
    /// (whether the lid is open/connected or closed via the U2 case beacon).
    public var areBothBudsInCase: Bool {
        if isLeftInEar || isRightInEar { return false }
        if isLeftInCase && isRightInCase { return true }
        if !isConnected && isCaseBeaconActive && (isLeftInCase || isRightInCase || leftBattery >= 0 || rightBattery >= 0) {
            return true
        }
        return false
    }

    /// Noise Control (Off / Transparency / Adaptive / Noise Cancellation) can only be changed
    /// while connected with at least one AirPod in an ear (including when the case is open and
    /// the other bud is in the case), or outside the case if Automatic Ear Detection is disabled.
    public var canControlListeningMode: Bool {
        guard isConnected else { return false }
        if isLeftInEar || isRightInEar { return true }
        if !inEarDetectionEnabled && !areBothBudsInCase { return true }
        return false
    }

    /// Clean human-readable placement summary (e.g. "Left in Ear · Right in Case", "In Case")
    public var placementSummary: String {
        if !isConnected {
            if isCaseBeaconActive {
                if isLeftPausedAt80 || isRightPausedAt80 {
                    return "In Case · Optimized Charging (80%)"
                }
                if isLeftCharging && isRightCharging {
                    return "Charging in Case"
                }
                if isCaseCharging {
                    return "In Case · Case Charging"
                }
                if isCasePausedAt80 {
                    return "In Case · Case at 80% Limit"
                }
                return "In Case"
            }
            return "Disconnected"
        }
        if isLeftInEar && isRightInEar {
            return "Both in Ears · \(listeningMode.title)"
        } else if isLeftInEar && (isRightInCase || isRightCharging || isRightPausedAt80) {
            return "Left in Ear · Right in Case"
        } else if isRightInEar && (isLeftInCase || isLeftCharging || isLeftPausedAt80) {
            return "Right in Ear · Left in Case"
        } else if isLeftInEar {
            return "Left in Ear · \(listeningMode.title)"
        } else if isRightInEar {
            return "Right in Ear · \(listeningMode.title)"
        } else if isLeftPausedAt80 && isRightPausedAt80 {
            return "In Case · Optimized Charging (80%)"
        } else if isLeftCharging && isRightCharging {
            return "Charging in Case"
        } else if isLeftInCase && isRightInCase {
            return isCaseLidOpen ? "In Case · Lid Open" : "In Case"
        } else if isLeftInCase || isRightInCase {
            return "In Case"
        }
        return inEarDetectionEnabled ? "Not in Ears" : "Connected · \(listeningMode.title)"
    }
}

// MARK: - Widget Ring Item Model

public enum SequoiaWidgetGlyphKind: String, Codable, Sendable {
    case macBookPro
    case airPodsPro3Combined
    case airPodsPro3Left
    case airPodsPro3Right
    case airPodsPro3Case
    case emptySlot
}

public struct SequoiaBatteryRingItem: Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var shortTitle: String
    public var statusText: String
    public var percentage: Int
    public var isCharging: Bool
    public var isPausedAt80: Bool
    public var isOnACPower: Bool
    public var glyph: SequoiaWidgetGlyphKind
    public var sideBadge: String? // "L" or "R" when split

    public init(
        id: String,
        title: String,
        shortTitle: String? = nil,
        statusText: String = "",
        percentage: Int,
        isCharging: Bool,
        isPausedAt80: Bool = false,
        isOnACPower: Bool = false,
        glyph: SequoiaWidgetGlyphKind,
        sideBadge: String? = nil
    ) {
        self.id = id
        self.title = title
        self.shortTitle = shortTitle ?? title
        self.statusText = statusText
        self.percentage = percentage
        self.isCharging = isCharging
        self.isPausedAt80 = isPausedAt80
        self.isOnACPower = isOnACPower
        self.glyph = glyph
        self.sideBadge = sideBadge
    }
}

extension AirPodsPro3State {
    /// Builds the 4-slot array rendered by the 1:1 macOS Sequoia Battery Widget
    /// (`systemSmall` 2x2 grid, `systemMedium` 1x4 horizontal row, and `systemLarge` list).
    public func buildSequoiaWidgetRingItems() -> [SequoiaBatteryRingItem] {
        let macStatus: String = {
            if isMacCharging { return "Charging" }
            if isMacPausedAt80 { return "Held at 80% (On Adapter)" }
            if isMacOnACPower { return "Plugged In" }
            return "On Battery"
        }()

        var items: [SequoiaBatteryRingItem] = [
            SequoiaBatteryRingItem(
                id: "mac",
                title: macName,
                shortTitle: "Mac",
                statusText: macStatus,
                percentage: max(0, min(100, macBattery)),
                isCharging: isMacCharging,
                isPausedAt80: isMacPausedAt80,
                isOnACPower: isMacOnACPower,
                glyph: .macBookPro
            )
        ]

        if isConnected || isCaseBeaconActive {
            if shouldDisplayCombinedBudsRing && combinedBudsBattery >= 0 {
                let status: String = {
                    if isCombinedBudsCharging { return "Charging" }
                    if isCombinedBudsPausedAt80 { return "Charged to 80% Limit" }
                    if isLeftInEar && isRightInEar { return "In Ears" }
                    return "Connected"
                }()
                items.append(
                    SequoiaBatteryRingItem(
                        id: "app3-combined",
                        title: deviceName,
                        shortTitle: "AirPods Pro³",
                        statusText: status,
                        percentage: combinedBudsBattery,
                        isCharging: isCombinedBudsCharging,
                        isPausedAt80: isCombinedBudsPausedAt80,
                        isOnACPower: isCombinedBudsCharging || isCombinedBudsPausedAt80,
                        glyph: .airPodsPro3Combined
                    )
                )
            } else {
                if leftBattery >= 0 {
                    let leftStatus: String = {
                        if isLeftCharging { return "Charging in Case" }
                        if isLeftPausedAt80 { return "Held at 80% Limit" }
                        if isLeftInEar { return "In Ear" }
                        if isLeftInCase { return "In Case" }
                        return "Connected"
                    }()
                    items.append(
                        SequoiaBatteryRingItem(
                            id: "app3-left",
                            title: "\(deviceName) 🅛",
                            shortTitle: "Left",
                            statusText: leftStatus,
                            percentage: leftBattery,
                            isCharging: isLeftCharging,
                            isPausedAt80: isLeftPausedAt80,
                            isOnACPower: isLeftCharging || isLeftPausedAt80,
                            glyph: .airPodsPro3Left,
                            sideBadge: "L"
                        )
                    )
                }
                if rightBattery >= 0 {
                    let rightStatus: String = {
                        if isRightCharging { return "Charging in Case" }
                        if isRightPausedAt80 { return "Held at 80% Limit" }
                        if isRightInEar { return "In Ear" }
                        if isRightInCase { return "In Case" }
                        return "Connected"
                    }()
                    items.append(
                        SequoiaBatteryRingItem(
                            id: "app3-right",
                            title: "\(deviceName) 🅡",
                            shortTitle: "Right",
                            statusText: rightStatus,
                            percentage: rightBattery,
                            isCharging: isRightCharging,
                            isPausedAt80: isRightPausedAt80,
                            isOnACPower: isRightCharging || isRightPausedAt80,
                            glyph: .airPodsPro3Right,
                            sideBadge: "R"
                        )
                    )
                }
            }

            if caseBattery >= 0 {
                let caseStatus: String = {
                    if isCaseCharging { return "Charging" }
                    if isCasePausedAt80 { return "Held at 80% Limit" }
                    return "MagSafe Case"
                }()
                items.append(
                    SequoiaBatteryRingItem(
                        id: "app3-case",
                        title: "AirPods Case",
                        shortTitle: "Case",
                        statusText: caseStatus,
                        percentage: caseBattery,
                        isCharging: isCaseCharging,
                        isPausedAt80: isCasePausedAt80,
                        isOnACPower: isCaseCharging || isCasePausedAt80,
                        glyph: .airPodsPro3Case
                    )
                )
            }
        }

        while items.count < 4 {
            items.append(
                SequoiaBatteryRingItem(
                    id: "empty-\(items.count)",
                    title: "",
                    shortTitle: "",
                    statusText: "",
                    percentage: 0,
                    isCharging: false,
                    glyph: .emptySlot
                )
            )
        }

        return Array(items.prefix(4))
    }
}

// MARK: - Velocity-Responsive Trackpad Slider Scratching Haptics (iOS 27-Style Tactile Scrubber)

/// Velocity-gated haptic tick engine for macOS Force Touch trackpad sliders.
///
/// Keeps slow deliberate drags calm and sparse (`slowScratchStep`), ramps tick density up smoothly
/// on medium-to-fast flicks down to `fastScratchStep` (bounded by `minScratchInterval`), and always
/// fires a stronger `.majorDetent` impulse whenever crossing into an anchor stop (`0%`, `50%`, `100%`).
public struct SliderScratchHapticEngine: Sendable {
    public enum Event: Equatable, Sendable {
        case none
        case scratchTick
        case majorDetent
    }

    public let slowScratchStep: Double
    public let fastScratchStep: Double
    public let slowVelocityThreshold: Double
    public let fastVelocityThreshold: Double
    public let minScratchInterval: TimeInterval
    public let majorDetents: [Double]
    public let detentTolerance: Double

    private var isActive: Bool = false
    private var lastSampleValue: Double = 0
    private var lastSampleTime: TimeInterval = -.infinity
    private var smoothedVelocity: Double = 0
    private var lastTickValue: Double = 0
    private var lastTickTime: TimeInterval = -.infinity
    private var lastMajorDetent: Double? = nil

    public init(
        slowScratchStep: Double = 0.15,
        fastScratchStep: Double = 0.018,
        slowVelocityThreshold: Double = 0.35,
        fastVelocityThreshold: Double = 2.20,
        minScratchInterval: TimeInterval = 0.016,
        majorDetents: [Double] = [0.0, 0.5, 1.0],
        detentTolerance: Double = 0.004
    ) {
        self.slowScratchStep = max(0.005, slowScratchStep)
        self.fastScratchStep = max(0.002, min(slowScratchStep, fastScratchStep))
        self.slowVelocityThreshold = max(0.01, slowVelocityThreshold)
        self.fastVelocityThreshold = max(self.slowVelocityThreshold + 0.05, fastVelocityThreshold)
        self.minScratchInterval = max(0.0, minScratchInterval)
        self.majorDetents = majorDetents
        self.detentTolerance = max(0.0, detentTolerance)
    }

    /// Computes the active normalized travel step required before the next `.scratchTick` at `velocity`
    /// (in normalized slider-widths per second). Slow drags require large travel (~15% per tick);
    /// mid-to-very-fast flicks tighten down smoothly to ~1.8% per tick.
    public func effectiveScratchStep(forVelocity velocity: Double) -> Double {
        if velocity <= slowVelocityThreshold {
            return slowScratchStep
        }
        if velocity >= fastVelocityThreshold {
            return fastScratchStep
        }
        let t = (velocity - slowVelocityThreshold) / (fastVelocityThreshold - slowVelocityThreshold)
        // Ease-out curve so mid-speed flicks open up crisply while slow drags stay quiet.
        let eased = 1.0 - pow(1.0 - t, 1.65)
        return slowScratchStep + (fastScratchStep - slowScratchStep) * eased
    }

    public mutating func update(
        value rawValue: Double,
        initialValue rawInitial: Double,
        timestamp: TimeInterval
    ) -> Event {
        let value = max(0.0, min(1.0, rawValue))
        let initial = max(0.0, min(1.0, rawInitial))
        let detent = matchingDetent(for: value)

        if !isActive {
            isActive = true
            lastSampleValue = value
            lastSampleTime = timestamp
            smoothedVelocity = 0
            lastTickValue = value
            lastMajorDetent = detent
            let initialDetent = matchingDetent(for: initial)
            if let detent, detent != initialDetent {
                lastTickTime = timestamp
                return .majorDetent
            }
            return .none
        }

        let dt = timestamp - lastSampleTime
        if dt > 0.0005 {
            let instantVelocity = abs(value - lastSampleValue) / dt
            // Fast attack on flicks, gentle decay so brief pauses calm back down cleanly.
            let alpha = instantVelocity > smoothedVelocity ? 0.55 : 0.30
            smoothedVelocity = smoothedVelocity * (1.0 - alpha) + instantVelocity * alpha
            lastSampleValue = value
            lastSampleTime = timestamp
        }

        if detent != lastMajorDetent {
            lastMajorDetent = detent
            if detent != nil {
                lastTickValue = value
                lastTickTime = timestamp
                return .majorDetent
            }
        }

        let requiredStep = effectiveScratchStep(forVelocity: smoothedVelocity)
        if abs(value - lastTickValue) >= requiredStep {
            if timestamp - lastTickTime >= minScratchInterval {
                lastTickValue = value
                lastTickTime = timestamp
                return .scratchTick
            }
        }

        return .none
    }

    public mutating func end() {
        isActive = false
        smoothedVelocity = 0
        lastMajorDetent = nil
    }

    private func matchingDetent(for value: Double) -> Double? {
        majorDetents.first { abs(value - $0) <= detentTolerance }
    }
}
