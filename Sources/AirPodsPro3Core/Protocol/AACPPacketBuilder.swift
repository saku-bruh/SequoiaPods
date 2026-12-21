import Foundation

public enum AACPOpcode: UInt16, Sendable {
    case batteryNotification       = 0x0004
    case earDetection              = 0x0006
    case controlCommand            = 0x0009
    case requestNotifications      = 0x000F
    case timeSync                  = 0x0010
    case rtBuddyCommand            = 0x0017
    case stemPress                 = 0x0019
    case renameDevice              = 0x001A
    case proximityInfo             = 0x001D
    case regionalCountryUnlock     = 0x0029
    case magicCloudKeys            = 0x0030
    case connectedDevices          = 0x0033
    case audioSource               = 0x0043
    case conversationalDucking     = 0x004B
    case capabilitiesHandshake     = 0x004D
    case headphoneAccommodationEQ  = 0x0053
    case sleepDetectionEvent       = 0x0057
    case highQualityDoAPMicStream  = 0x0058
    case dynamicEndOfChargeMessage = 0x0059
    case personalTranslation       = 0x0060
    case customEQ                  = 0x0063
}

public enum ATTHandle: UInt8, Sendable {
    case transparency       = 0x18
    case loudSoundReduction = 0x1B
    case hearingAid         = 0x2A
}

public struct AACPPacketBuilder: Sendable {
    public static let headerPrefix: [UInt8] = [0x04, 0x00, 0x04, 0x00]

    // MARK: - Session Bootstrap

    /// Initial AAP L2CAP PSM 0x1001 Handshake
    public static let handshakePacket = Data([
        0x00, 0x00, 0x04, 0x00,
        0x01, 0x00, 0x02, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00
    ])

    /// Secondary Service Channel 4 Connect Packet
    public static let connectService4Packet = Data([
        0x00, 0x00, 0x04, 0x00,
        0x01, 0x00, 0x03, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00
    ])

    /// Advertises macOS Sequoia Host Feature Capabilities (Opcode 0x4D, feature mask 0x02FF)
    /// matching native macOS `bluetoothd` so AirPods Pro 3 enable all H2 DSP controls
    /// (Adaptive Audio `0x2E`, Conversational Awareness `0x28`, Personalized Volume `0x26`, etc.).
    public static let hostCapabilitiesPacket = Data([
        0x04, 0x00, 0x04, 0x00,
        0x4D, 0x00, 0xFF, 0x02,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00
    ])

    /// Subscribes to all telemetry notifications on L2CAP 0x1001 (Opcode 0x0F)
    public static let requestNotificationsPacket = Data([
        0x04, 0x00, 0x04, 0x00,
        0x0F, 0x00, 0xFF, 0xFF, 0xFF, 0xFF
    ])

    /// Requests the 16-byte IRK (0x01) and 16-byte AES-128-ECB ENC_KEY (0x04)
    /// used to resolve RPAs and decrypt BLE Proximity Pairing & Case beacons.
    public static let requestMagicCloudKeysPacket = Data([
        0x04, 0x00, 0x04, 0x00,
        0x30, 0x00, 0x05, 0x00
    ])

    /// Unlocks regional Hearing Aid / PPE / Loud Sound Reduction restrictions (Opcode 0x29)
    public static let regionalHearingUnlockPacket = Data([
        0x04, 0x00, 0x04, 0x00,
        0x29, 0x00, 0x00, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF
    ])

    // MARK: - Generic Control Command (Opcode 0x09)

    public static func controlCommand(
        _ id: AACPControlCommandID,
        d0: UInt8,
        d1: UInt8 = 0x00,
        d2: UInt8 = 0x00,
        d3: UInt8 = 0x00
    ) -> Data {
        Data([
            0x04, 0x00, 0x04, 0x00,
            0x09, 0x00,
            id.rawValue,
            d0, d1, d2, d3
        ])
    }

    // MARK: - AirPods Pro 3 Feature Control Builders

    public static func setOwnershipState(owned: Bool) -> Data {
        controlCommand(.ownershipState, d0: owned ? 0x01 : 0x00)
    }

    public static func setListeningMode(_ mode: ListeningMode) -> Data {
        controlCommand(.listeningMode, d0: mode.rawValue)
    }

    public static func setAdaptiveANCStrength(_ strength: Int) -> Data {
        // In AACP 0x2E (AUTO_ANC_STRENGTH):
        // Wire   0 (0x00) = Minimum Auto-ANC ("More Noise" — left end, closer to Transparency)
        // Wire  50 (0x32) = Default balanced Adaptive Audio (center notch)
        // Wire 100 (0x64) = Maximum Auto-ANC ("Less Noise" — right end, closer to Noise Cancellation)
        let clamped = max(0, min(100, strength))
        return controlCommand(.autoANCStrength, d0: UInt8(clamped))
    }

    public static func setConversationalAwareness(enabled: Bool) -> Data {
        controlCommand(.conversationDetectConfig, d0: enabled ? 0x01 : 0x02)
    }

    public static func setPersonalizedVolume(enabled: Bool) -> Data {
        controlCommand(.adaptiveVolumeConfig, d0: enabled ? 0x01 : 0x02)
    }

    public static func setAllowOffListeningMode(enabled: Bool) -> Data {
        controlCommand(.allowOffListeningMode, d0: enabled ? 0x01 : 0x02)
    }

    public static func setOneBudANC(enabled: Bool) -> Data {
        controlCommand(.oneBudANCMode, d0: enabled ? 0x01 : 0x02)
    }

    public static func setSleepDetection(enabled: Bool) -> Data {
        controlCommand(.sleepDetectionConfig, d0: enabled ? 0x01 : 0x02)
    }

    public static func setPPEHearingProtection(enabled: Bool) -> Data {
        controlCommand(.ppeToggleConfig, d0: enabled ? 0x01 : 0x02)
    }

    public static func setPPECapLevel(dBA: Int) -> Data {
        let clamped = UInt8(max(75, min(100, dBA)))
        return controlCommand(.ppeCapLevelConfig, d0: clamped)
    }

    public static func setHearingAid(enabled: Bool) -> Data {
        controlCommand(
            .hearingAidConfig,
            d0: enabled ? 0x01 : 0x02,
            d1: enabled ? 0x02 : 0x01
        )
    }

    public static func setCaseChargingSounds(enabled: Bool) -> Data {
        controlCommand(.inCaseToneConfig, d0: enabled ? 0x01 : 0x02)
    }

    public static func setCaseToneVolume(_ volume: Int) -> Data {
        let clamped = UInt8(max(0, min(100, volume)))
        return controlCommand(.inCaseToneVolume, d0: clamped)
    }

    /// Sets AirPods Tone / Chime Volume (`AACP 0x09` control cmd `0x1F`, `CHIME_VOLUME`).
    /// Verified against LibrePods (`AccessibilitySettingsScreen.kt`): `d0 = volume (0...100)`, `d1 = 0x50`.
    public static func setChimeVolume(_ volume: Int) -> Data {
        let clamped = UInt8(max(0, min(100, volume)))
        return controlCommand(.chimeVolume, d0: clamped, d1: 0x50)
    }

    /// Enables or disables Volume Control Swipe on the AirPods stem (`AACP 0x09` cmd `0x25`).
    public static func setVolumeSwipeEnabled(_ enabled: Bool) -> Data {
        controlCommand(.volumeSwipeConfig, d0: enabled ? 0x01 : 0x02)
    }

    /// Sets Volume Swipe Speed (`AACP 0x09` cmd `0x23`: `0x00` Default, `0x01` Longer, `0x02` Longest).
    public static func setVolumeSwipeSpeed(_ speed: VolumeSwipeSpeed) -> Data {
        controlCommand(.volumeSwipeLength, d0: speed.rawValue)
    }

    /// Sets Stem Press Speed (`AACP 0x09` cmd `0x17`: `0x00` Default, `0x01` Slower, `0x02` Slowest).
    public static func setStemPressSpeed(_ speed: StemPressSpeed) -> Data {
        controlCommand(.stemClickSpeed, d0: speed.rawValue)
    }

    /// Sets Stem Press & Hold Duration (`AACP 0x09` cmd `0x18`: `0x00` Default, `0x01` Shorter, `0x02` Shortest).
    public static func setStemPressHoldDuration(_ duration: StemPressHoldDuration) -> Data {
        controlCommand(.stemPressAndHoldDuration, d0: duration.rawValue)
    }

    /// Sets Call Controls stem press mapping (`AACP 0x09` cmd `0x24` `CALL_MANAGEMENT_CONFIG`).
    /// Verified against LibrePods (`AppNavGraph.kt`): `[0x00, 0x03]` = Mute 1× / End 2×, `[0x00, 0x02]` = End 1× / Mute 2×.
    public static func setCallControlMapping(_ mapping: CallControlPressMapping) -> Data {
        controlCommand(.callManagementConfig, d0: 0x00, d1: mapping.wireSecondByte)
    }

    // MARK: - Graphical EQ / Custom EQ (Opcode 0x63)

    /// Encodes the 13-byte AACP `0x63` (`CUSTOM_EQ`) Graphical EQ frame verified against LibrePods (`CustomEq.kt`):
    /// `04 00 04 00 63 00 05 00 01 <state> <low> <mid> <high>`
    /// where `state`: `0x01` = Off/Flat, `0x02` = Custom Enabled; `low`/`mid`/`high` in `0...100` (`50` = neutral).
    public static func setCustomEQ(_ settings: CustomEQSettings) -> Data {
        let low = UInt8(max(0, min(100, settings.low)))
        let mid = UInt8(max(0, min(100, settings.mid)))
        let high = UInt8(max(0, min(100, settings.high)))
        return Data([
            0x04, 0x00, 0x04, 0x00,
            0x63, 0x00,
            0x05, 0x00,
            0x01,
            settings.wireStateByte,
            low,
            mid,
            high
        ])
    }

    public static func setRawStemGestures(enabled: Bool) -> Data {
        controlCommand(.rawGesturesConfig, d0: enabled ? 0x01 : 0x00)
    }

    public static func setHeartRateControlState(enabled: Bool) -> Data {
        controlCommand(.hrmState, d0: enabled ? 0x01 : 0x02)
    }

    /// Toggles AirPods Pro 3 Optimized Charge Limit (80% DEOC, AACP `0x09` control cmd `0x3B`):
    /// `0x01` = Enabled, `0x02` = Disabled (verified against macOS 27.0.1 `bluetoothd`).
    public static func setOptimizedChargeLimit(enabled: Bool) -> Data {
        controlCommand(.dynamicEndOfCharge, d0: enabled ? 0x01 : 0x02)
    }

    /// Temporarily disables Optimized Charge Limit (80% DEOC) across `[startDate, endDate]`
    /// via AACP Opcode `0x0059` (`sendDynamicEndOfChargeMessage`):
    /// `04 00 04 00 59 00 11 00 01 <startEpochUInt64LE> <endEpochUInt64LE>`
    /// (verified byte-for-byte against macOS 27.0.1 `audioaccessoryd` + `bluetoothd`).
    public static func setOptimizedChargeLimitTempDisable(from startDate: Date, until endDate: Date) -> Data {
        let startSec = UInt64(max(0, startDate.timeIntervalSince1970)).littleEndian
        let endSec = UInt64(max(0, endDate.timeIntervalSince1970)).littleEndian
        var bytes: [UInt8] = [
            0x04, 0x00, 0x04, 0x00,
            0x59, 0x00,
            0x11, 0x00, // 17-byte payload
            0x01        // subtype: temp-disable interval
        ]
        withUnsafeBytes(of: startSec) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: endSec) { bytes.append(contentsOf: $0) }
        return Data(bytes)
    }

    /// Computes tomorrow at 6:00 AM in `calendar` (matching Apple `audioaccessoryd`'s
    /// `[NSDate tomorrowAtHour:6]` for "Turn Off Until Tomorrow" / "Charge to Full Now").
    public static func tomorrowAt6AM(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday),
           let tomorrow6AM = calendar.date(byAdding: .hour, value: 6, to: tomorrow) {
            return tomorrow6AM
        }
        return now.addingTimeInterval(24 * 3600)
    }

    // MARK: - Device Rename (Opcode 0x1A)

    public static func renameDevice(_ newName: String) -> Data {
        let utf8 = Array(newName.utf8)
        let length = UInt8(min(255, utf8.count))
        var bytes: [UInt8] = [0x04, 0x00, 0x04, 0x00, 0x1A, 0x00, 0x01, length, 0x00]
        bytes.append(contentsOf: utf8.prefix(Int(length)))
        return Data(bytes)
    }

    // MARK: - High-Quality 64kHz AAC-ELD / Opus Uplink Mic Stream (Opcode 0x58)

    public static func setHighQualityMicrophoneStream(enabled: Bool) -> Data {
        Data([
            0x04, 0x00, 0x04, 0x00,
            0x58, 0x00,
            0x00, 0x00, 0x09, 0x00,
            0x00, enabled ? 0x01 : 0x00,
            0x82, 0x00, 0x00, 0x00,
            0x04, 0x96, 0x00
        ])
    }

    // MARK: - 140-Byte 8-Band Float32 Audiogram & Headphone Accommodations (Opcode 0x53)

    /// Encodes the 140-byte AACP `0x53` (`HEADPHONE_ACCOMMODATION`) payload containing
    /// 8-band Float32 Left & Right audiograms (250Hz..8kHz) and tone/amplification gains.
    public static func buildAudiogramPacket(_ config: HearingHealthConfiguration) -> Data {
        var buffer = [UInt8](repeating: 0, count: 140)
        // Header: 04 00 04 00 53 00
        buffer[0] = 0x04
        buffer[1] = 0x00
        buffer[2] = 0x04
        buffer[3] = 0x00
        buffer[4] = 0x53
        buffer[5] = 0x00
        // Enable flag & length descriptor
        buffer[6] = (config.hearingAidEnabled || config.customTransparencyEnabled) ? 0x01 : 0x00
        buffer[7] = 0x84 // 132-byte body

        func writeFloatLE(_ value: Float, at offset: Int) {
            guard offset + 4 <= buffer.count else { return }
            let bits = value.bitPattern.littleEndian
            buffer[offset]     = UInt8(bits & 0xFF)
            buffer[offset + 1] = UInt8((bits >> 8) & 0xFF)
            buffer[offset + 2] = UInt8((bits >> 16) & 0xFF)
            buffer[offset + 3] = UInt8((bits >> 24) & 0xFF)
        }

        // Left 8-band audiogram (offsets 12 ..< 44)
        for i in 0..<8 {
            let sample = i < config.leftAudiogramdBHL.count ? config.leftAudiogramdBHL[i] : 0
            writeFloatLE(sample, at: 12 + i * 4)
        }

        // Right 8-band audiogram (offsets 44 ..< 76)
        for i in 0..<8 {
            let sample = i < config.rightAudiogramdBHL.count ? config.rightAudiogramdBHL[i] : 0
            writeFloatLE(sample, at: 44 + i * 4)
        }

        // Amplification, Balance, Tone, Ambient Noise Reduction (offsets 76 ..< 92)
        writeFloatLE(config.amplification, at: 76)
        writeFloatLE(config.balance, at: 80)
        writeFloatLE(config.tone, at: 84)
        writeFloatLE(config.ambientNoiseReduction, at: 88)
        buffer[92] = config.conversationBoostEnabled ? 0x01 : 0x00

        return Data(buffer)
    }

    /// Encodes LibrePods' 140-byte AACP `0x53` (`HEADPHONE_ACCOMMODATION`) Phone/Media 8-band Float32 EQ packet:
    /// `04 00 04 00 53 00 84 00 02 02 <phone> <media> [4 × 8 Float32 LE]`
    /// Note: LibrePods' `AccessibilitySettingsScreen.kt` notes `0x53` media EQ does not visibly alter
    /// playback on standard firmware without Headphone Accommodations/Audiogram; prefer `setCustomEQ(_:)` (`0x63`).
    public static func buildPhoneMediaEQPacket(
        bands: [Float],
        phoneEnabled: Bool,
        mediaEnabled: Bool
    ) -> Data {
        var buffer = [UInt8](repeating: 0, count: 140)
        buffer[0] = 0x04
        buffer[1] = 0x00
        buffer[2] = 0x04
        buffer[3] = 0x00
        buffer[4] = 0x53
        buffer[5] = 0x00
        buffer[6] = 0x84
        buffer[7] = 0x00
        buffer[8] = 0x02
        buffer[9] = 0x02
        buffer[10] = phoneEnabled ? 0x01 : 0x02
        buffer[11] = mediaEnabled ? 0x01 : 0x02

        for block in 0..<4 {
            for i in 0..<8 {
                let sample = i < bands.count ? bands[i] : 0
                let offset = 12 + (block * 8 + i) * 4
                let bits = sample.bitPattern.littleEndian
                buffer[offset]     = UInt8(bits & 0xFF)
                buffer[offset + 1] = UInt8((bits >> 8) & 0xFF)
                buffer[offset + 2] = UInt8((bits >> 16) & 0xFF)
                buffer[offset + 3] = UInt8((bits >> 24) & 0xFF)
            }
        }
        return Data(buffer)
    }

    // MARK: - ATT over L2CAP (PSM 0x001F) PDUs

    /// Builds an ATT Read Request PDU (`0x0A <handle_lo> 0x00`) for L2CAP PSM 31.
    public static func attReadPDU(handle: ATTHandle) -> Data {
        Data([0x0A, handle.rawValue, 0x00])
    }

    /// Builds an ATT Write Request PDU (`0x12 <handle_lo> 0x00 <payload...>`) for L2CAP PSM 31.
    public static func attWritePDU(handle: ATTHandle, payload: Data) -> Data {
        var data = Data([0x12, handle.rawValue, 0x00])
        data.append(payload)
        return data
    }
}
