import Foundation
import CoreAudio
import IOBluetooth

/// Two successive samples of real playback, then one attempt and one retry.
/// Continued output after a disconnect must not immediately take the buds back.
public struct PlaybackReconnectGate {
    private var started: TimeInterval?
    private var attempts = 0
    private var nextAttempt: TimeInterval = 0
    private var waitForSilence = false

    public init() {}

    public mutating func disconnected(duringPlayback: Bool) {
        started = nil
        attempts = 0
        waitForSilence = duringPlayback
    }

    public mutating func observe(playing: Bool, eligible: Bool, now: TimeInterval) -> Bool {
        if !playing { disconnected(duringPlayback: false) }
        guard playing, eligible, !waitForSilence else { started = nil; return false }
        guard let started else { self.started = now; return false }
        guard now - started >= 0.8, now >= nextAttempt, attempts < 2 else { return false }
        attempts += 1
        nextAttempt = now + (attempts == 1 ? 6 : 20)
        return true
    }

    public static func isMedia(_ id: String) -> Bool {
        let id = id.lowercased()
        return !id.isEmpty && !["systemsoundserver", "soundsource", "rogueamoeba", "t3tools.",
            "whatsapp", "facetime", "zoom.us", "microsoft.teams", "airpodspro3sequoia",
            "com.apple.controlcenter", "com.apple.notificationcenter"].contains(where: id.contains)
    }
}

/// Classic Bluetooth can connect before CoreAudio publishes the device.
/// Stop on success or an explicit output change, never chase the user.
struct RouteWindow {
    private var deadline: TimeInterval = 0
    mutating func opened(at now: TimeInterval) { deadline = now + 10 }
    mutating func clear() { deadline = 0 }
    func active(at now: TimeInterval) -> Bool { now < deadline }
}

enum PlaybackRoute {
    static func builtInPlayback() -> Bool {
        guard let output = StereoHFPHardware.getUInt32(AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDefaultOutputDevice),
              StereoHFPHardware.getUInt32(output, selector: kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
              StereoHFPHardware.isRunningSomewhere(output) else { return false }
        return MediaRemotePlaybackRecovery.activeOutputBundleIDs().contains(where: PlaybackReconnectGate.isMedia)
    }

    static func connect(_ device: IOBluetoothDevice, address: String, automatic: Bool, routeOnly: Bool) -> Bool {
        guard !address.isEmpty, normalize(device.addressString ?? "") == normalize(address),
              AirPodsHardwareSwitchController.isAirPodsPro3Device(device),
              !automatic || (builtInPlayback() && !StereoHFPHardware.isExternalMicActive(excludingPID: getpid())) else { return false }
        if !device.isConnected() {
            guard !routeOnly else { return false }
            let result = device.openConnection()
            NSLog("SequoiaPods: %@ connection returned %d", automatic ? "playback" : "manual", result)
            guard result == 0 || device.isConnected() else { return false }
        }
        // The ACL notification generally precedes creation of the CoreAudio output.
        for _ in 0..<20 {
            guard device.isConnected() else { return false }
            if let output = StereoHFPHardware.discoverTargetAirPods(macAddress: normalize(address))?.outputDeviceID {
                let system = AudioObjectID(kAudioObjectSystemObject)
                let current = StereoHFPHardware.getUInt32(system, selector: kAudioHardwarePropertyDefaultOutputDevice)
                if current == output { return true }
                guard !automatic || (builtInPlayback() && !StereoHFPHardware.isExternalMicActive(excludingPID: getpid())) else { return false }
                var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var target = output
                if AudioObjectSetPropertyData(system, &property, 0, nil,
                    UInt32(MemoryLayout<AudioDeviceID>.size), &target) == noErr {
                    Thread.sleep(forTimeInterval: 0.25)
                    return StereoHFPHardware.getUInt32(system, selector: kAudioHardwarePropertyDefaultOutputDevice) == output
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    static func normalize(_ address: String) -> String {
        address.replacingOccurrences(of: "-", with: ":").lowercased()
    }
}
