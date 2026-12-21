import Foundation

/// Implements the proven AirPods Pro 3 Heart Rate Monitoring (RTBuddy Service `0x13`)
/// activation and cleanup sequence over AACP L2CAP (`PSM 0x1001`).
public struct RTBuddyHeartRateMachine: Sendable {
    public enum State: Int, Sendable, Equatable {
        case descriptorsReady      = 0
        case stopHeadSent          = 1
        case stopHeadAcknowledged  = 2
        case connect0Sent          = 3
        case caps0Sent             = 4
        case connect4Sent          = 5
        case connect4Acknowledged  = 6
        case caps4Sent             = 7
        case hrOnSent              = 8
        case startHRSent           = 9
        case streamingActive       = 10
        case stopHRSent            = 11
        case stopped               = 12
    }

    // MARK: - Canonical Wire Payloads (Verified on AirPods Pro 3 A3063/A3064)

    /// Pauses RTBuddy Service `0x0E` (Head Tracking) so optical HRM (`0x13`) can initialize
    public static let stopHeadTrackingPayload = Data([
        0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x10, 0x00, 0x08, 0x86, 0x01, 0x42,
        0x0B, 0x08, 0x0E, 0x10, 0x02, 0x1A, 0x05, 0x01,
        0x00, 0x00, 0x00, 0x00
    ])

    public static let connect0Payload = Data([
        0x00, 0x00, 0x04, 0x00, 0x01, 0x00, 0x02, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ])

    public static let caps0Payload = Data([
        0x04, 0x00, 0x04, 0x00, 0x4D, 0x00, 0xFF, 0x02,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ])

    public static let connect4Payload = Data([
        0x00, 0x00, 0x04, 0x00, 0x01, 0x00, 0x03, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ])

    public static let caps4Payload = Data([
        0x04, 0x00, 0x04, 0x00, 0x0F, 0x00, 0xFF, 0xFF, 0xFF, 0xFF
    ])

    /// AACP Control Command `0x30` (`HRM_STATE = 0x01`)
    public static let hrOnPayload = Data([
        0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x30, 0x01, 0x00, 0x00, 0x00
    ])

    /// Starts RTBuddy Service `0x13` (`HeartRateService`) at 1,000,000 µs (`40 42 0F 00` LE = 1 Hz)
    public static let startHRStreamPayload = Data([
        0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x10, 0x00, 0x08, 0xE3, 0x46, 0x42,
        0x0B, 0x08, 0x13, 0x10, 0x02, 0x1A, 0x05, 0x01,
        0x40, 0x42, 0x0F, 0x00
    ])

    /// Stops RTBuddy Service `0x13` (`HeartRateService`) — Report ID `0x01`, interval `0` (verified `4a 02 08 13` ACK on FW 9B47)
    public static let stopHRStreamPayload = Data([
        0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x10, 0x00, 0x08, 0xE4, 0x46, 0x42,
        0x0B, 0x08, 0x13, 0x10, 0x02, 0x1A, 0x05, 0x01,
        0x00, 0x00, 0x00, 0x00
    ])

    /// AACP Control Command `0x30` (`HRM_STATE = 0x02`)
    public static let hrOffPayload = Data([
        0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x30, 0x02, 0x00, 0x00, 0x00
    ])

    public private(set) var state: State = .descriptorsReady

    public init() {}

    /// Begins the HRM activation sequence by returning the initial `STOP_HEAD` frame.
    public mutating func beginActivation() -> [Data] {
        state = .stopHeadSent
        return [Self.stopHeadTrackingPayload]
    }

    /// Advances the HRM activation state machine when an ACK arrives from `PSM 0x1001`.
    public mutating func handleIncomingEvent(_ event: ParsedAACPEvent) -> [Data] {
        switch (state, event) {
        case (.stopHeadSent, .rtBuddyServiceAck(let serviceID)) where serviceID == 0x0E:
            state = .connect4Sent
            return [
                Self.connect0Payload,
                Self.caps0Payload,
                Self.connect4Payload
            ]

        case (.connect4Sent, .connect4Ack):
            state = .startHRSent
            return [
                Self.caps4Payload,
                Self.hrOnPayload,
                Self.startHRStreamPayload
            ]

        case (.startHRSent, .rtBuddyServiceAck(let serviceID)) where serviceID == 0x13:
            state = .streamingActive
            return []

        default:
            return []
        }
    }

    /// Returns the ordered cleanup frames (`STOP_HR` + `HR_OFF`) to cleanly shut down HRM.
    public mutating func stopActivation() -> [Data] {
        state = .stopped
        return [
            Self.stopHRStreamPayload,
            Self.hrOffPayload
        ]
    }
}
