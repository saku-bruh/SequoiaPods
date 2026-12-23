import Foundation

/// RTBuddy heart-rate startup. Only a validated report establishes a live session.
public struct RTBuddyHeartRateMachine: Sendable {
    public static let hrOffPayload = Data([4,0,4,0,9,0,0x30,2,0,0,0])
    private var sequence: UInt16 = 128
    public init() {}

    private mutating func setting(_ service: UInt8, running: Bool) -> Data {
        // Keep the protobuf sequence within the two-byte varint range.
        sequence = sequence == 16383 ? 128 : sequence + 1
        var frame = Data([4,0,4,0,0x17,0, 0,0,0x10,0, 18,0,
                          8,UInt8(sequence & 127) | 128,UInt8(sequence >> 7),
                          0x10,2, 0x42,11,8,service,0x10,2,0x1a,5,1])
        frame.append(contentsOf: running ? [0x40,0x42,0x0f,0] : [0,0,0,0])
        return frame
    }

    /// Absolute offsets in milliseconds, including time for the AACP bootstrap queue to drain.
    public mutating func activation() -> [(Int, Data)] {
        var steps: [(Int, Data)] = []
        for service: UInt8 in [0,4] {
            let time = service == 0 ? 400 : 800
            steps.append((time, Data([0,0,service,0,1,0,3,0,0,0,0,0,0,0,0,0])))
            steps.append((time + 180, Data([4,0,service,0,1,0,0])))
        }
        steps.append((1200, Data([4,0,4,0,9,0,0x30,1,0,0,0])))
        steps.append((1320, setting(84, running: true)))
        // The v2 descriptor appears only AFTER HR_ON has had time to settle.
        // On 9B47 a successful acknowledgement of 84 alone produces no samples.
        steps.append((2200, Data([4,0,4,0,23,0,0,0,16,0,5,0,8,232,7,34,0])))
        steps.append((2700, setting(20, running: true)))
        return steps
    }

    public mutating func stopActivation() -> [Data] {
        [setting(20, running: false), setting(84, running: false), Self.hrOffPayload]
    }
}
