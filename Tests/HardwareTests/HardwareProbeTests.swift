import Foundation
import Testing
@testable import AirPodsPro3Core

@Test @MainActor
func slowSystemServiceDoesNotBlockMainActorOrAccumulateWork() async throws {
    let probe = HardwareProbe("test")
    let release = DispatchSemaphore(value: 0)
    var results = [Int]()
    let clock = ContinuousClock()
    let start = clock.now
    probe.read({
        _ = release.wait(timeout: .now() + 2)
        return 0
    }) { results.append($0) }
    for n in 1...1000 {
        probe.read({ n }) { results.append($0) }
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(start.duration(to: clock.now) < .seconds(1))
    #expect(results.isEmpty)
    release.signal()
    for _ in 0..<100 where results.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(results == [0, 1000])
}

@Test func microphoneRetriesKeepControlWithCallApp() {
    var cooldown = CallCooldown()
    #expect(!cooldown.busy(at: 0))
    cooldown.recordActivity(at: 1)
    #expect(cooldown.busy(at: 4.5))
    cooldown.recordActivity(at: 4.5)
    #expect(cooldown.busy(at: 8))
    #expect(!cooldown.busy(at: 9.5))
}

@Test func hearingProtectionCommandsRoundTrip() {
    for enabled in [true, false] {
        let data = AACPPacketBuilder.setPPEHearingProtection(enabled: enabled)
        guard case let .controlCommandUpdate(id, values) = AACPPacketParser.parse(data) else {
            Issue.record("Missing hearing protection report")
            return
        }
        #expect(id == .ppeToggleConfig)
        #expect(values.first == (enabled ? 1 : 2))
    }
}

@Test func freshSnapshotVerifiesSilentWritesWithoutSendingTwice() {
    for id in [AACPControlCommandID.ppeToggleConfig, .adaptiveVolumeConfig] {
        var change = DeviceSettingChange(id: id, enabled: true, temporary: true)
        #expect(change.report(id, value: 2) == .pending)
        let packet = change.enqueue()
        #expect(packet == change.packet)
        #expect(change.report(id, value: 1) == .pending)
        let unrelated = !change.didWrite(AACPPacketBuilder.handshakePacket)
        #expect(unrelated)
        let written = change.didWrite(change.packet)
        #expect(written)
        #expect(change.report(id, value: 2) == .pending)
        #expect(change.report(id, value: 1) == .confirmed)
        let firstRead = change.beginReadback()
        #expect(firstRead)
        let secondWrite = change.enqueue() == nil
        #expect(secondWrite)
        let secondRead = !change.beginReadback()
        #expect(secondRead)
        #expect(change.report(.ppeCapLevelConfig, value: 82) == .pending)
        #expect(change.report(id, value: 1) == .confirmed)
        #expect(change.report(id, value: 2) == .unchanged)
    }
}

@Test func alreadyOffDoesNotNeedAnotherWrite() {
    let change = DeviceSettingChange(id: .ppeToggleConfig, enabled: false, temporary: true)
    #expect(change.report(.ppeToggleConfig, value: 2) == .alreadySet)
    #expect(change.report(.adaptiveVolumeConfig, value: 2) == .pending)
}

@Test func startupPromptsAreOrderedAndNeverRepeated() {
    let ask = StereoHFPController.shouldRequestMicrophone
    #expect(!ask(.notDetermined, .notDetermined, false))
    #expect(ask(.allowedAlways, .notDetermined, false))
    #expect(!ask(.allowedAlways, .notDetermined, true))
    #expect(!ask(.allowedAlways, .authorized, false))
    #expect(!ask(.allowedAlways, .denied, false))
    #expect(!ask(.allowedAlways, .restricted, false))
}

@Test func routeRepairIsBoundedToNewConnections() {
    var window = RouteWindow()
    #expect(!window.active(at: 100))
    window.opened(at: 100)
    #expect(window.active(at: 105))
    #expect(!window.active(at: 110))
    window.opened(at: 200)
    window.clear()
    #expect(!window.active(at: 201))
}

@Test func inputHandoffHoldsRouteUntilLastClientStops() {
    var cooldown = CallCooldown()
    cooldown.update(client: 17, at: 0)
    #expect(cooldown.busy(at: 3600))
    cooldown.update(client: 21, at: 3601)
    #expect(cooldown.busy(at: 7200))
    cooldown.update(client: nil, at: 7200)
    cooldown.update(client: nil, at: 7204)
    #expect(cooldown.busy(at: 7204))
    #expect(!cooldown.busy(at: 7205))
}

@Test func volumeDragsKeepOnlyNewestPositionOnOriginalDevice() {
    var writes = VolumeWriteBuffer()
    writes.submit(device: 7, level: 0.3)
    let first = writes.take()
    #expect(first == .init(device: 7, level: 0.3))
    for step in 1...1000 { writes.submit(device: 7, level: Float(step) / 2000) }
    let final = writes.take()
    #expect(final == .init(device: 7, level: 0.5))
    writes.submit(device: 7, level: 0.8)
    writes.submit(device: 7, level: 0.5)
    let duplicate = writes.take()
    #expect(duplicate == nil)
    writes.submit(device: 8, level: 0.5)
    let next = writes.take()
    #expect(next == .init(device: 8, level: 0.5))
}

@Test func volumeOnlyMatchesTheConnectedAirPodsOutput() {
    let matches = SystemVolumeObserver.matchesOutput
    let address = "AA:BB:CC:DD:EE:FF"
    let output = "aa-bb-cc-dd-ee-ff:output"
    #expect(matches(output, address))
    #expect(matches(address + ":output", address))
    #expect(!matches(output, nil))
    #expect(!matches(output, ""))
    #expect(!matches(nil, address))
    #expect(!matches("BuiltInSpeakerDevice", address))
    #expect(!matches("USB Headphones", address))
    #expect(!matches("11-22-33-44-55-66:output", address))
    #expect(!matches(address + ":input", address))
}
