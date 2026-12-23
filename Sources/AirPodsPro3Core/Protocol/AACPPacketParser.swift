import Foundation

// MARK: - Parsed AACP Event Types

public struct BatteryComponentReading: Sendable, Equatable {
    public enum Component: UInt8, Sendable {
        case singleHeadphone = 0x01
        case rightBud        = 0x02
        case leftBud         = 0x04
        case chargingCase    = 0x08
    }

    public enum ChargingStatus: UInt8, Sendable {
        case unknown      = 0x00
        case charging     = 0x01
        case notCharging  = 0x02
        case disconnected = 0x04
        /// Optimized Charge Limit (80% DEOC — Dynamic End of Charge) active
        case deocCharging = 0x05
        /// Optimized Battery Charging (80% OBC) active
        case obcCharging  = 0x06

        public var isOptimizedHold: Bool {
            self == .deocCharging || self == .obcCharging
        }
    }

    public let component: Component
    public let level: Int // 0...100
    public let status: ChargingStatus

    public init(component: Component, level: Int, status: ChargingStatus) {
        self.component = component
        self.level = level
        self.status = status
    }
}

public enum EarPlacementState: UInt8, Sendable, Equatable {
    case inEar     = 0x00
    case outOfEar  = 0x01
    case inCase    = 0x02
    case unknown   = 0xFF
}

public enum ParsedAACPEvent: Sendable, Equatable {
    case handshakeAck
    case connect4Ack
    case rtBuddyServiceAck(serviceID: UInt8)
    case rtBuddyServiceError(serviceID: UInt8, statusCode: UInt32)
    case heartRateStatus(code: UInt8)
    case batteryUpdate([BatteryComponentReading])
    case earDetection(primary: EarPlacementState, secondary: EarPlacementState)
    case controlCommandUpdate(id: AACPControlCommandID, values: [UInt8])
    case stemPress(type: StemPressType, side: EarSide)
    case magicCloudKeys(irk: Data?, encKey: Data?)
    case conversationalDucking(isSpeaking: Bool, rawLevel: UInt8)
    case sleepDetected(isAsleep: Bool)
    case heartRateSample(HeartRateSample)
    case customEQUpdate(CustomEQSettings)
    case headphoneAccommodationEQ(bands: [Float], phoneEnabled: Bool, mediaEnabled: Bool)
    case unknown(opcode: UInt16, raw: Data)
}

// MARK: - AACP Packet Parser

public struct AACPPacketParser: Sendable {
    /// Canonical 6-byte Protobuf envelope marker for RTBuddy Heart Rate Service (0x13)
    public static let heartRateMarker: [UInt8] = [0x3A, 0x16, 0x08, 0x13, 0x1A, 0x12]
    public static let heartRateReportLength = 18
    private static let validHeartRateTails: [[UInt8]] = [
        [16,0,0], [16,0,128], [32,0,0], [32,128,0], [32,2,128], [32,130,128]
    ]

    /// Observed Handshake ACK prefix (`01 00 04 00 00 00 01 00 03`)
    public static let handshakeAckPrefix: [UInt8] = [0x01, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01, 0x00, 0x03]

    /// Observed Connect4 ACK (`01 00 04 00 85 00 01 00 03 00 00 00 00 00 00 00 00 00`)
    public static let connect4AckBytes: [UInt8] = [
        0x01, 0x00, 0x04, 0x00, 0x85, 0x00, 0x01, 0x00, 0x03,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ]

    public static func parse(_ frame: Data) -> ParsedAACPEvent? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 6 else { return nil }

        // 1. Check Connect4 ACK & Handshake ACK envelopes
        if bytes == connect4AckBytes {
            return .connect4Ack
        }
        if bytes.starts(with: handshakeAckPrefix) {
            return .handshakeAck
        }

        // 2. Check RTBuddy Heart Rate sample marker (`3A 16 08 13 1A 12`)
        if let hrSample = parseHeartRateReport(from: bytes) {
            return .heartRateSample(hrSample)
        }

        // 2b. Check RTBuddy Heart Rate status/rejection report (`3A 06 08 13 1A 02 02 <code>`)
        if let statusCode = parseHeartRateStatus(from: bytes) {
            return .heartRateStatus(code: statusCode)
        }

        // 3. Check RTBuddy Service Error (`4A <len> 08 <svc> 10 <nonzero varint>`)
        if let err = parseRTBuddyServiceError(from: bytes) {
            return .rtBuddyServiceError(serviceID: err.serviceID, statusCode: err.statusCode)
        }

        // 3b. Check RTBuddy Service ACK (`0x0E` Head Tracking or `0x13` Heart Rate)
        if let ackedService = parseRTBuddyServiceAck(from: bytes) {
            return .rtBuddyServiceAck(serviceID: ackedService)
        }

        // 4. Standard AACP frames start with `04 00 04 00`
        guard bytes[0] == 0x04, bytes[1] == 0x00, bytes[2] == 0x04, bytes[3] == 0x00 else {
            return nil
        }

        let opcodeRaw = UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
        guard let opcode = AACPOpcode(rawValue: opcodeRaw) else {
            return .unknown(opcode: opcodeRaw, raw: frame)
        }

        switch opcode {
        case .batteryNotification:
            return parseBattery(bytes)

        case .earDetection:
            guard bytes.count >= 8 else { return nil }
            let p = EarPlacementState(rawValue: bytes[6]) ?? .unknown
            let s = EarPlacementState(rawValue: bytes[7]) ?? .unknown
            return .earDetection(primary: p, secondary: s)

        case .controlCommand:
            guard bytes.count >= 11,
                  let cmdID = AACPControlCommandID(rawValue: bytes[6]) else {
                return .unknown(opcode: opcodeRaw, raw: frame)
            }
            let values = Array(bytes[7..<11])
            return .controlCommandUpdate(id: cmdID, values: values)

        case .stemPress:
            guard bytes.count >= 8,
                  let pressType = StemPressType(rawValue: bytes[6]) else {
                return nil
            }
            let side = EarSide(rawValue: bytes[7]) ?? .unknown
            return .stemPress(type: pressType, side: side)

        case .magicCloudKeys:
            return parseMagicCloudKeys(bytes)

        case .conversationalDucking:
            // Format: 04 00 04 00 4B 00 02 00 01 <status>
            // bytes[8] is always 0x01 (type/channel); bytes[9] is the live speaking state:
            //   0x01 / 0x02 = user speaking -> duck system media volume
            //   0x06 / 0x08 / 0x09 = speech ended -> restore system media volume
            //   other values (e.g. 0x07) = transitional codes; ignore to prevent volume flapping
            guard bytes.count >= 10 else { return nil }
            let status = bytes[9]
            if status == 0x01 || status == 0x02 {
                return .conversationalDucking(isSpeaking: true, rawLevel: status)
            } else if status == 0x06 || status == 0x08 || status == 0x09 {
                return .conversationalDucking(isSpeaking: false, rawLevel: status)
            }
            return nil

        case .sleepDetectionEvent:
            let asleep = bytes.count >= 7 ? (bytes[6] == 0x01) : true
            return .sleepDetected(isAsleep: asleep)

        case .customEQ:
            return parseCustomEQ(bytes)

        case .headphoneAccommodationEQ:
            return parseHeadphoneAccommodationEQ(bytes)

        default:
            return .unknown(opcode: opcodeRaw, raw: frame)
        }
    }

    // MARK: - Sub-parsers

    private static func parseBattery(_ bytes: [UInt8]) -> ParsedAACPEvent? {
        guard bytes.count >= 7 else { return nil }
        let count = Int(bytes[6])
        guard count >= 1, count <= 4, bytes.count >= 7 + count * 5 else { return nil }

        var readings: [BatteryComponentReading] = []
        for i in 0..<count {
            let offset = 7 + i * 5
            guard let comp = BatteryComponentReading.Component(rawValue: bytes[offset]) else {
                continue
            }
            let level = Int(bytes[offset + 2])
            let status = BatteryComponentReading.ChargingStatus(rawValue: bytes[offset + 3]) ?? .unknown
            readings.append(BatteryComponentReading(component: comp, level: level, status: status))
        }
        return .batteryUpdate(readings)
    }

    private static func parseCustomEQ(_ bytes: [UInt8]) -> ParsedAACPEvent? {
        // Format: 04 00 04 00 63 00 05 00 01 <state> <low> <mid> <high>
        guard bytes.count >= 13 else { return nil }
        let state = bytes[9]
        let low = min(100, Int(bytes[10]))
        let mid = min(100, Int(bytes[11]))
        let high = min(100, Int(bytes[12]))
        return .customEQUpdate(
            CustomEQSettings(
                isEnabled: state == 0x02,
                low: low,
                mid: mid,
                high: high
            )
        )
    }

    private static func parseHeadphoneAccommodationEQ(_ bytes: [UInt8]) -> ParsedAACPEvent? {
        // LibrePods AACPManager.kt layout (140 bytes):
        // bytes[6] == 0x84, bytes[10] = phone/media flag, bytes[11] = phone/media flag,
        // 4 x 8-float LE blocks at offsets 12, 44, 76, 108.
        guard bytes.count == 140, bytes[6] == 0x84 else { return nil }
        let phoneEnabled = (bytes[10] == 0x01)
        let mediaEnabled = (bytes[11] == 0x01)
        var bands: [Float] = []
        bands.reserveCapacity(8)
        for i in 0..<8 {
            let offset = 12 + i * 4
            let bits = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            bands.append(Float(bitPattern: bits))
        }
        return .headphoneAccommodationEQ(
            bands: bands,
            phoneEnabled: phoneEnabled,
            mediaEnabled: mediaEnabled
        )
    }

    private static func parseMagicCloudKeys(_ bytes: [UInt8]) -> ParsedAACPEvent? {
        guard bytes.count >= 8 else { return nil }
        let count = Int(bytes[6])
        var offset = 8
        var irk: Data?
        var encKey: Data?

        for _ in 0..<count {
            guard offset + 4 <= bytes.count else { break }
            let keyType = bytes[offset]
            let keyLen = Int(bytes[offset + 2])
            offset += 4
            guard keyLen == 16, offset + 16 <= bytes.count else { break }
            let keyData = Data(bytes[offset..<(offset + 16)])
            if keyType == 0x01 {
                irk = keyData
            } else if keyType == 0x04 {
                encKey = keyData
            }
            offset += 16
        }

        return .magicCloudKeys(irk: irk, encKey: encKey)
    }

    /// Parses the canonical 18-byte AirPods Pro 3 Heart Rate report following `3A 16 08 13 1A 12`.
    public static func parseHeartRateReport(from bytes: [UInt8]) -> HeartRateSample? {
        guard bytes.count >= heartRateMarker.count + heartRateReportLength else { return nil }

        for idx in 0...(bytes.count - heartRateMarker.count - heartRateReportLength) {
            if bytes[idx] == 0x3A, bytes[idx+1] == 0x16, bytes[idx+2] == 8,
               [19,20,84].contains(bytes[idx+3]), bytes[idx+4] == 0x1A, bytes[idx+5] == 18 {
                let reportStart = idx + heartRateMarker.count
                let report = Array(bytes[reportStart..<(reportStart + heartRateReportLength)])
                let tail = Array(report.suffix(3))
                guard report[0] == 1, report[2] >= 128, validHeartRateTails.contains(tail) else { continue }
                let bpm = Int(report[1])
                guard (30...220).contains(bpm) else { continue }
                let confidence = Int(report[2])
                let statusByte = report[3]
                let phaseByte = report[4]
                let side = EarSide(rawValue: report[5]) ?? .unknown
                return HeartRateSample(
                    bpm: bpm,
                    confidence: confidence,
                    statusByte: statusByte,
                    phaseByte: phaseByte,
                    sensorSide: side
                )
            }
        }
        return nil
    }

    /// Detects RTBuddy (`0x17`) service acknowledgements for Service `0x0E` (Head Tracking)
    /// and Service `0x13` (Heart Rate Monitoring), supporting both explicit-zero (`4A 04 08 <svc> 10 00`)
    /// and protobuf-omitted-zero (`4A 02 08 <svc>`) wire forms observed on FW 9B47.
    public static func parseRTBuddyServiceAck(from bytes: [UInt8]) -> UInt8? {
        guard bytes.count >= 20,
              bytes[0] == 0x04, bytes[1] == 0x00, bytes[2] == 0x04, bytes[3] == 0x00,
              bytes[4] == 0x17, bytes[5] == 0x00,
              bytes[8] == 0x10, bytes[9] == 0x00,
              bytes[12] == 0x08 else {
            return nil
        }
        let n = bytes.count
        // Form A: `[0x4A, 0x04, 0x08, serviceID, 0x10, 0x00]`
        if n >= 22,
           bytes[n - 6] == 0x4A,
           bytes[n - 5] == 0x04,
           bytes[n - 4] == 0x08,
           bytes[n - 2] == 0x10,
           bytes[n - 1] == 0x00 {
            let serviceID = bytes[n - 3]
            if [14,19,20,84].contains(serviceID) {
                return serviceID
            }
        }
        // Form B (FW 9B47): `[0x4A, 0x02, 0x08, serviceID]` (default status=0 omitted by protobuf)
        if bytes[n - 4] == 0x4A,
           bytes[n - 3] == 0x02,
           bytes[n - 2] == 0x08 {
            let serviceID = bytes[n - 1]
            if [14,19,20,84].contains(serviceID) {
                return serviceID
            }
        }
        return nil
    }

    /// Detects RTBuddy (`0x17`) non-zero error responses such as `4A 08 08 13 10 C2 85 80 80 0E`
    /// (`kIOReturnBadArgument` `0xE00002C2`) when a sensor refuses activation.
    public static func parseRTBuddyServiceError(from bytes: [UInt8]) -> (serviceID: UInt8, statusCode: UInt32)? {
        guard bytes.count >= 22,
              bytes[0] == 0x04, bytes[1] == 0x00, bytes[2] == 0x04, bytes[3] == 0x00,
              bytes[4] == 0x17, bytes[5] == 0x00,
              bytes[8] == 0x10, bytes[9] == 0x00 else {
            return nil
        }
        for i in 12..<(bytes.count - 5) {
            if bytes[i] == 0x4A {
                let len = Int(bytes[i + 1])
                guard len >= 4, i + 2 + len <= bytes.count,
                      bytes[i + 2] == 0x08,
                      bytes[i + 4] == 0x10 else { continue }
                let serviceID = bytes[i + 3]
                guard [14,19,20,84].contains(serviceID) else { continue }
                // Decode protobuf varint starting at i + 5
                var val: UInt64 = 0
                var shift: UInt64 = 0
                var idx = i + 5
                let limit = i + 2 + len
                while idx < limit && shift < 35 {
                    let b = bytes[idx]
                    val |= UInt64(b & 0x7F) << shift
                    idx += 1
                    if (b & 0x80) == 0 { break }
                    shift += 7
                }
                let code = UInt32(truncatingIfNeeded: val)
                if code != 0 {
                    return (serviceID, code)
                }
            }
        }
        return nil
    }

    /// Detects RTBuddy Service `0x13` status/rejection reports (`3A 06 08 13 1A 02 02 <code>`).
    public static func parseHeartRateStatus(from bytes: [UInt8]) -> UInt8? {
        let marker: [UInt8] = [0x3A, 0x06, 0x08, 0x13, 0x1A, 0x02, 0x02]
        guard bytes.count >= marker.count + 1 else { return nil }
        for idx in 0...(bytes.count - marker.count - 1) {
            if Array(bytes[idx..<(idx + marker.count)]) == marker {
                return bytes[idx + marker.count]
            }
        }
        return nil
    }
}
