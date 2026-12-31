import Foundation

/// A newly opened channel reports its current configuration without being asked.
/// A write may produce no echo, so request one fresh snapshot before timing out.
struct DeviceSettingChange {
    enum Stage { case opening, queued, sent, readingBack }
    enum Result { case pending, alreadySet, confirmed, unchanged }

    let id: AACPControlCommandID
    let enabled: Bool
    var temporary: Bool
    private(set) var stage: Stage = .opening

    var packet: Data { AACPPacketBuilder.controlCommand(id, d0: enabled ? 1 : 2) }

    mutating func enqueue() -> Data? {
        guard stage == .opening else { return nil }
        stage = .queued
        return packet
    }

    mutating func didWrite(_ data: Data) -> Bool {
        guard stage == .queued, data == packet else { return false }
        stage = .sent
        return true
    }

    mutating func beginReadback() -> Bool {
        guard stage == .sent else { return false }
        stage = .readingBack
        return true
    }

    func report(_ command: AACPControlCommandID, value: UInt8) -> Result {
        guard command == id, value == 1 || value == 2 else { return .pending }
        let matches = (value == 1) == enabled
        switch stage {
        case .opening: return temporary && matches ? .alreadySet : .pending
        case .queued: return .pending
        case .sent: return matches ? .confirmed : .pending
        case .readingBack: return matches ? .confirmed : .unchanged
        }
    }
}
