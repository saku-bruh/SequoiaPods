import AirPodsPro3Core
import Foundation
import SwiftUI

@main
struct AirPodsPro3ProtocolRunner {
    static func main() {
        var passed = 0

        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if condition() {
                passed += 1
            } else {
                fputs("FAIL: \(message)\n", stderr)
                exit(1)
            }
        }

        let transient = SpatialAudioController.trackingState(accessibilityOff: false, blockedByApp: false, available: true, driverAllowed: false)
        check(!transient.showSettings && !transient.available, "Route transition must not trigger Accessibility prompt")
        check(SpatialAudioController.trackingState(accessibilityOff: false, blockedByApp: false, available: true, driverAllowed: true).available, "Tracking requires live driver permission")
        typealias Motion = SpatialAudioController.MotionUpdate
        let prefix = "relatived[1:2] [CMMediaSession] "
        check(Motion(line: prefix + "#Warning Not starting head tracking because one bud is out of ear!") == .missingEar, "Missing ear report")
        check(Motion(line: prefix + "Tracking stalled, likely due to data gap > 0.5s") == .stalled, "Motion stall")
        check(Motion(line: prefix + "Tracking stagnation ended.") == .running, "Motion resumed")
        check(Motion(line: prefix + "Starting source DM") == .started, "Motion started")
        check(Motion(line: prefix + "Stopping push updates") == .stopped, "Motion stopped")
        check(Motion(line: prefix + "CMPose,q.x,0.000000,q.y,0.000000,q.z,0.000000,q.w,1.000000,translation.x,0.000000") == nil, "Ignore identity pose")
        check(Motion(line: prefix + "CMPose,q.x,0.000000,q.y,0.087156,q.z,0.000000,q.w,0.996195,translation.x,0.000000") == nil, "Ignore startup placeholder pose")
        check(Motion(line: prefix + "CMPose,q.x,0.128662,q.y,0.008607,q.z,0.981654,q.w,0.140451,translation.x,0.000000") == .running, "Live CMPose clears startup stall")
        check(Motion(line: "Music[1:2] [CMMediaSession] Tracking stalled") == nil, "Ignore unrelated sources")
        check(SpatialAudioController.trackingState(accessibilityOff: true, blockedByApp: false, available: true, driverAllowed: true).showSettings, "Respect explicit Accessibility disable")
        check(!SpatialAudioController.trackingState(accessibilityOff: true, blockedByApp: true, available: true, driverAllowed: false).showSettings, "Routing blocker takes precedence")

        // Verify live audioaccessoryd per-bud battery parsing (ignores non-APP3 and stale CBClassicPeer cache)
        let aaChunk = """
        2026-12-23 23:00:22.193 Df audioaccessoryd[661:56141] [com.apple.bluetooth:BTSmartRoutingDaemon] Wx Device found/updated: SFBLEDevice ID bb00482d-1941-1000-8000-001ff3fb80df, BDA F8:1E:49:B0:31:96, RSSI -50 (0)t~U, Ch 37, AdvD <4c0007190127203555b95e000858b9b75dbc1244b0319661118481467b>, ST Status, Batt M +57%, headphone Status 0x193, bud is Primary/Left, source device count: 2
        2026-12-23 23:00:22.475 Df audioaccessoryd[661:56be1] [com.apple.bluetooth:BTSmartRoutingDaemon] Wx Device found/updated: SFBLEDevice ID bb00482d-1941-1000-8000-001ff3fb80df, BDA F8:1E:49:B0:31:96, RSSI -58 (0)t~U, Ch 37, AdvD <4c0007190127205555b95c000858b7b95dbc1244b031966111e60c61d4>, ST Status, Batt M +55%, headphone Status 0x13, bud is Secondary/Right, source device count: 2
        2026-12-23 23:00:22.500 Df audioaccessoryd[661:56be1] [com.apple.bluetooth:BTSmartRoutingDaemon] Wx Device found/updated: SFBLEDevice ID 00000000-0000-0000-0000-000000000000, BDA 4C:B9:10:83:41:1D, RSSI -60, Ch 37, AdvD <4c000719010e203555b95e000858b9b75dbc1244b0319661118481467b>, ST Status, Batt M +99%, bud is Primary/Left
        """
        let aaUpdates = AirPodsPro3BluetoothManager.parseAudioAccessoryBatteryUpdates(fromLogChunk: aaChunk)
        check(aaUpdates.count == 2, "Must parse only AirPods Pro 3 audioaccessoryd battery updates")
        check(aaUpdates[0].macAddress == "F8:1E:49:B0:31:96" && aaUpdates[0].isLeft && aaUpdates[0].level == 57, "Must parse Primary/Left 57%")
        check(aaUpdates[1].macAddress == "F8:1E:49:B0:31:96" && !aaUpdates[1].isLeft && aaUpdates[1].level == 55, "Must parse Secondary/Right 55%")

        // Verify SCO → A2DP universal playback recovery gating
        let sco = StereoHFPAudioProfile.sco.rawValue
        let a2dp = StereoHFPAudioProfile.a2dp.rawValue
        check(
            MediaRemotePlaybackRecovery.shouldTriggerRecovery(
                previousProfileRaw: sco, newProfileRaw: a2dp,
                previousInputRunning: false, newInputRunning: false,
                isAirPodsDefaultOutput: true, isStereoCallTransitioning: false,
                isExternalMicActive: false, secondsSinceLastRecovery: 10.0
            ),
            "Must recover playback on SCO→A2DP exit"
        )
        check(
            MediaRemotePlaybackRecovery.shouldTriggerRecovery(
                previousProfileRaw: a2dp, newProfileRaw: a2dp,
                previousInputRunning: true, newInputRunning: false,
                isAirPodsDefaultOutput: true, isStereoCallTransitioning: false,
                isExternalMicActive: false, secondsSinceLastRecovery: 10.0
            ),
            "Must recover playback when mic session ends on A2DP"
        )
        check(
            !MediaRemotePlaybackRecovery.shouldTriggerRecovery(
                previousProfileRaw: a2dp, newProfileRaw: a2dp,
                previousInputRunning: false, newInputRunning: false,
                isAirPodsDefaultOutput: true, isStereoCallTransitioning: false,
                isExternalMicActive: false, secondsSinceLastRecovery: 10.0
            ),
            "Must not recover when staying idle on A2DP"
        )
        check(
            !MediaRemotePlaybackRecovery.shouldTriggerRecovery(
                previousProfileRaw: sco, newProfileRaw: a2dp,
                previousInputRunning: true, newInputRunning: false,
                isAirPodsDefaultOutput: true, isStereoCallTransitioning: false,
                isExternalMicActive: true, secondsSinceLastRecovery: 10.0
            ),
            "Must not recover while another mic session is active"
        )
        check(
            !MediaRemotePlaybackRecovery.shouldTriggerRecovery(
                previousProfileRaw: sco, newProfileRaw: a2dp,
                previousInputRunning: false, newInputRunning: false,
                isAirPodsDefaultOutput: true, isStereoCallTransitioning: false,
                isExternalMicActive: false, secondsSinceLastRecovery: 1.0
            ),
            "Must respect 3s recovery cooldown"
        )

        // Verify 1:1 native AACP auto-pause/resume on ear removal (both-bud & single-bud-with-case)
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 2, nowInEarCount: 1, nowInCaseCount: 0, didAutoPause: false) == .pause,
            "Must pause when removing one of two buds"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 2, nowInEarCount: 0, nowInCaseCount: 2, didAutoPause: false) == .pause,
            "Must pause when docking both buds"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 1, nowInEarCount: 0, nowInCaseCount: 1, didAutoPause: false) == .pause,
            "Must pause when removing the only worn bud"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 1, nowInEarCount: 1, nowInCaseCount: 0, didAutoPause: false) == .none,
            "Must not pause when taking second bud out of case while wearing one"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 1, nowInEarCount: 2, nowInCaseCount: 0, didAutoPause: true) == .resume,
            "Must resume when returning second bud to ear after auto-pause"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 1, nowInEarCount: 1, nowInCaseCount: 1, didAutoPause: true) == .resume,
            "Must resume in single-bud mode when removed bud is placed in case"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 0, nowInEarCount: 1, nowInCaseCount: 1, didAutoPause: true) == .resume,
            "Must resume when putting one bud in ear while the other stays in case"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: true, prevInEarCount: 1, nowInEarCount: 2, nowInCaseCount: 0, didAutoPause: false) == .none,
            "Must not resume when user had manually paused"
        )
        check(
            AirPodsPro3BluetoothManager.earRemovalPlaybackAction(enabled: false, prevInEarCount: 2, nowInEarCount: 1, nowInCaseCount: 0, didAutoPause: false) == .none,
            "Must do nothing when toggle is disabled"
        )
        check(
            AirPodsPro3BluetoothManager.shouldAutoPause(activeBundleIDs: ["com.apple.Music"], knownPlayerIsPlaying: ["com.apple.Music": true]),
            "Must pause when Music is known playing"
        )
        check(
            !AirPodsPro3BluetoothManager.shouldAutoPause(activeBundleIDs: ["com.apple.Music"], knownPlayerIsPlaying: ["com.apple.Music": false]),
            "Must not pause when Music is known paused even if isRunningOutput stays 1"
        )
        check(
            AirPodsPro3BluetoothManager.shouldAutoPause(activeBundleIDs: ["com.apple.Safari"], knownPlayerIsPlaying: ["com.apple.Music": false]),
            "Must still pause unknown media apps like browsers"
        )

        // 1. Test Real AirPods Pro 3 (`0x2027`) BLE Packet Pair when Left is in Ear (`0x33` & `0x53`)
        let pktLeftPrimary = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x33,
            0xAA, 0xA6, 0x10, 0x00, 0x05, 0x05,
            0x64, 0xE4, 0x45,
            0x97, 0xA4, 0xF7, 0x00, 0x00, 0x00, 0x06, 0x1C, 0xB7, 0x76, 0x9D, 0x4C
        ])
        let pktLeftPrimaryAlt = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x53,
            0xAA, 0x96, 0x31, 0x00, 0x05, 0x05,
            0xE4, 0x64, 0x45,
            0x97, 0xA4, 0xF7, 0x00, 0x00, 0x00, 0x06, 0x1C, 0x93, 0xAF, 0x77, 0xA1
        ])

        let p1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktLeftPrimary, encKey: nil, isAlreadyDecrypted: true)!
        let p2 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktLeftPrimaryAlt, encKey: nil, isAlreadyDecrypted: true)!

        check(p1.isLeftPrimaryBud == true && p2.isLeftPrimaryBud == true, "Both alternating BLE packets must agree Left is Primary")
        check(p1.isLeftInEar == true && p1.isRightInEar == false, "Packet 1 must report Left in ear, Right out")
        check(p2.isLeftInEar == true && p2.isRightInEar == false, "Packet 2 must report Left in ear, Right out (no spazzing)")
        check(p1 == p2, "Both alternating BLE packets must decode to identical state")

        // 2. Test Real AirPods Pro 3 (`0x2027`) BLE Packet Pair when Right is in Ear (`0x13` & `0x73`, `09 09`)
        let pktRightPrimary = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x13,
            0x9A, 0xA6, 0x16, 0x00, 0x09, 0x09,
            0x64, 0xDB, 0x44,
            0x97, 0xA4, 0xF7, 0x00, 0x00, 0x00, 0x16, 0x1C, 0xFE, 0x0D, 0x3A, 0x47
        ])
        let pktRightPrimaryAlt = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x73,
            0xA9, 0x96, 0x51, 0x00, 0x09, 0x09,
            0xDB, 0x64, 0x44,
            0x97, 0xA4, 0xF7, 0x00, 0x00, 0x00, 0x16, 0x1C, 0x06, 0xD8, 0x9E, 0x33
        ])

        let r1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktRightPrimary, encKey: nil, isAlreadyDecrypted: true)!
        let r2 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktRightPrimaryAlt, encKey: nil, isAlreadyDecrypted: true)!

        check(r1.isLeftPrimaryBud == false && r2.isLeftPrimaryBud == false, "Both alternating BLE packets must agree Right is Primary")
        check(r1.isLeftInEar == false && r1.isRightInEar == true, "Right-primary packet 1 must report Right in ear, Left out")
        check(r2.isLeftInEar == false && r2.isRightInEar == true, "Right-primary packet 2 must report Right in ear, Left out (no spazzing)")
        check(r1.leftBattery == 91 && r1.isLeftCharging == true, "Left bud must be 91% charging")
        check(r1.rightBattery == 100 && r1.isRightCharging == false, "Right bud must be 100% not charging")
        check(r1.caseBattery == 68 && r1.isCaseCharging == false, "Case must be 68% not charging")
        check(r1 == r2, "Both Right-primary BLE packets must decode to identical state")

        // 3. Test One-Bud-In-Case + One-Bud-In-Ear Automatic Split Widget Ring Logic
        let state = AirPodsPro3State(
            isConnected: true,
            leftBattery: 91,
            rightBattery: 100,
            caseBattery: 68,
            isLeftCharging: true,
            isRightCharging: false,
            isCaseCharging: false,
            isLeftInEar: false,
            isRightInEar: true,
            isLeftInCase: true,
            isRightInCase: false,
            macBattery: 80,
            isMacCharging: false,
            isMacOnACPower: true,
            isMacPausedAt80: true,
            widgetBudGroupingMode: .automatic
        )
        check(state.shouldDisplayCombinedBudsRing == false, "Should split when one bud is in case and one is in ear")
        check(state.placementSummary == "Right in Ear · Left in Case", "Placement summary should say Right in Ear · Left in Case")

        // 4. Test SF Symbols 7 Vector Path Parsing (`AirPodsPro3` & `AirPodsPro3CaseFill`)
        let combinedPath = SVGPathShape.parseSVGPath(AirPodsPro3VectorPaths.combinedPrimaryPath)
        let casePath = SVGPathShape.parseSVGPath(AirPodsPro3VectorPaths.caseFillPath)
        check(!combinedPath.isEmpty && combinedPath.boundingRect.width > 50, "Expected non-empty AirPodsPro3 vector path")
        check(!casePath.isEmpty && casePath.boundingRect.width > 50, "Expected non-empty AirPodsPro3CaseFill vector path")

        // 5. Test 0x2E AutoANCStrength Direct Wire Encoding (100 = Less Noise / Max ANC, 50 = Default, 0 = More Noise)
        let lessNoisePkt = AACPPacketBuilder.setAdaptiveANCStrength(100)
        let defaultPkt = AACPPacketBuilder.setAdaptiveANCStrength(50)
        let moreNoisePkt = AACPPacketBuilder.setAdaptiveANCStrength(0)
        check(lessNoisePkt[6] == 0x2E && lessNoisePkt[7] == 100, "100 (Less Noise / Max ANC) must encode wire byte 100 (0x64)")
        check(defaultPkt[6] == 0x2E && defaultPkt[7] == 50, "50 (Default) must encode wire byte 50 (0x32)")
        check(moreNoisePkt[6] == 0x2E && moreNoisePkt[7] == 0, "0 (More Noise / Min ANC) must encode wire byte 0 (0x00)")

        // 6. Test AirPods Pro 3 U2 Case (`0x2029`) Closed-Lid `subType 0x06` Beacon (`4C 00 07 11 06 29 20 09 C0 CC FF ...`)
        let closedCasePkt = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x29, 0x20, 0x09,
            0xC0, // Case: 0x80 | 64% (Charging)
            0xCC, // Left in case: 0x80 | 76% (Charging)
            0xFF, // Right not in case
            0x5B, 0x02, 0x00, 0x00, 0x00, 0x00, 0xEA, 0x1A, 0x0A, 0x00
        ])
        let c1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: closedCasePkt, encKey: nil, isAlreadyDecrypted: true)!
        check(c1.modelID == 0x2029 && c1.isCaseOnlyBeacon == true, "Expected 0x2029 closed-lid U2 case beacon")
        check(c1.caseBattery == 64 && c1.isCaseCharging == true, "Expected Case 64% charging")
        check(c1.leftBattery == 76 && c1.isLeftCharging == true && c1.isLeftInCase == true, "Expected Left bud in case 76% charging")
        check(c1.rightBattery == -1 && c1.isRightInCase == false && c1.isLidOpen == false, "Expected Right bud absent (-1) and lid closed")

        // 6b. Verify `asFl` bit 3 (`0x08`) accurately distinguishes LidClosed (`0x08`/`0x0F`) vs LidOpen (`0x00`)
        let closedLidZeroCounterPkt = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x29, 0x20, 0x08,
            0x46, 0xE4, 0xE4, 0x5B, 0x02, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x51, 0x0B, 0x00
        ])
        let cClosed = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: closedLidZeroCounterPkt, encKey: nil, isAlreadyDecrypted: true)!
        check(cClosed.isLidOpen == false && cClosed.caseBattery == 70 && cClosed.leftBattery == 100 && cClosed.rightBattery == 100, "flags=0x08 must decode LidClosed with L=100 R=100 C=70")
        check(cClosed.isLeftCharging == false && cClosed.isRightCharging == false && cClosed.isLeftInCase == true && cClosed.isRightInCase == true, "100% buds in closed case must stay inCase=true and charging=false")

        let openLidCasePkt = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x29, 0x20, 0x00,
            0x46, 0xE4, 0xE4, 0x5B, 0x02, 0x00, 0x00, 0x00, 0x00, 0x2E, 0xEA, 0x0A, 0x00
        ])
        let cOpen = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: openLidCasePkt, encKey: nil, isAlreadyDecrypted: true)!
        check(cOpen.isLidOpen == true, "flags=0x00 must decode LidOpen")

        // 7. Test 100% Full Charge (`04 44 E4 E4 64`) Does NOT Report as Charging or PausedAt80
        let fullBudsInCasePkt = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x34,
            0xAA, 0xBA, 0x3B, 0x00, 0x04, 0x44,
            0xE4, 0xE4, 0x64,
            0x97, 0xA4, 0xF7, 0xB0, 0x31, 0x96, 0x06, 0x12, 0x77, 0xD0, 0x9A, 0x66
        ])
        let f1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: fullBudsInCasePkt, encKey: nil, isAlreadyDecrypted: true)!
        check(f1.leftBattery == 100 && f1.rightBattery == 100 && f1.caseBattery == 100, "Expected 100% on L, R, and Case")
        check(f1.isLeftCharging == false && f1.isRightCharging == false && f1.isCaseCharging == false, "100% full buds/case must not show as charging")
        check(f1.isLeftPausedAt80 == false && f1.isRightPausedAt80 == false && f1.isCasePausedAt80 == false, "100% full buds/case must not show as paused at 80%")

        // 8. Test Raw Encrypted Over-the-Air `07 11 06` Ciphertext Packets Are Strictly REJECTED (Fixes 5-15% / 100% garbage bug!)
        let realEncryptedCiphertext1 = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0xD1, 0x94, 0xAF, 0x72, 0x7C, 0x8E,
            0xBF, 0x02, 0xF5, 0xC5, 0x0A, 0xD3, 0x5D, 0x32, 0x22, 0xEC
        ])
        let realEncryptedCiphertext2 = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x19, 0x73, 0xC1, 0x88, 0x27, 0x3F,
            0xF1, 0x2C, 0x03, 0xA2, 0x91, 0xFF, 0x45, 0x1F, 0x1E, 0xED
        ])
        check(BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: realEncryptedCiphertext1, encKey: nil, isAlreadyDecrypted: false) == nil, "Raw encrypted 07 11 06 ciphertext must be rejected")
        check(BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: realEncryptedCiphertext2, encKey: nil, isAlreadyDecrypted: false) == nil, "Raw encrypted 07 11 06 ciphertext #2 must be rejected")
        check(BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: realEncryptedCiphertext1, encKey: nil, isAlreadyDecrypted: true) == nil, "Ciphertext with invalid modelID must be rejected even if flagged decrypted")

        // 8b. Test Raw Encrypted `07 19 01` Packet Never Parses Ciphertext Bytes as 1% Telemetry Even on Accidental `bytes[10] == (bytes[11] & 0x3F)` Collision
        let encryptedProximityWithCollision = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x34,
            0x88, 0xB7, 0x3B, 0x00, 0x05, 0x05, // bytes[10] == bytes[11] accidental ciphertext match
            0x0B, 0x64, 0x09,                   // random ciphertext that would read 11%, 100%, 9%!
            0x97, 0xA4, 0xF7, 0xB0, 0x31, 0x96, 0x06, 0x12, 0x77, 0xD0, 0x9A, 0x66
        ])
        let rawProx = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: encryptedProximityWithCollision, encKey: nil, isAlreadyDecrypted: false)!
        check(rawProx.isHighPrecision == false && rawProx.leftBattery == 80 && rawProx.rightBattery == 80, "Raw over-the-air 07 19 01 must NOT parse unauthenticated ciphertext bytes[11..14]")

        // 9. Test Strict AirPods Pro 3 Product ID Filtering (Rejects AirPods 1/2/3/4, Pro 1/2, Max, clones)
        check(AirPodsPro3Hardware.isAirPodsPro3(productID: 0x2027) == true, "0x2027 is AirPods Pro 3")
        check(AirPodsPro3Hardware.isAirPodsPro3(productID: 0x2028) == true, "0x2028 is AirPods Pro 3")
        check(AirPodsPro3Hardware.isAirPodsPro3(productID: 0x2029) == true, "0x2029 is AirPods Pro 3 U2 Case")
        for nonAPP3: Int in [0x2002, 0x200E, 0x200F, 0x2014, 0x2024, 0x200A, 0x2019, -1, 0x10000] {
            check(AirPodsPro3Hardware.isAirPodsPro3(productID: nonAPP3) == false, "Product ID \(nonAPP3) must NOT be treated as AirPods Pro 3")
        }

        // 9b. Test `parseAPP3AMfDPackets` ignores non-APP3 AirPods and encrypted 0x06 packets
        let mixedLog = """
        BLE Scanner Device Found: AMfD <4c 00 07 11 06 19 73 c1 88 27 3f f1 2c 03 a2 91 ff 45 1f 1e ed>, ppPI 0x7319
        BLE Scanner Device Found: AMfD <4c 00 07 19 01 14 20 33 aa a6 10 00 05 05 64 e4 45 00 00 00 00 00 00 00 00 00 00 00 00>, ppPI 0x2014
        BLE Scanner Device Found: AMfD <4c 00 07 11 06 29 20 08 46 d0 d0 5b 02 00 00 00 00 0c 51 0b 00>, ppPI 0x2029
        """
        let filteredPackets = AirPodsPro3BluetoothManager.parseAPP3AMfDPackets(fromLogChunk: mixedLog)
        check(filteredPackets.count == 1, "parseAPP3AMfDPackets must keep ONLY the single genuine APP3 packet")

        // 10. Test 80% Optimized Battery Charging Detection on BOTH `0x2029` (Closed Case) and `0x2027` (Open/Connected)
        // Case A: Closed-lid `0x2029` with buds held at 80% and charging bit cleared (`0x50`) while case has 70% (`0x46`)
        let optClosedCaseClearedBitPkt = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x29, 0x20, 0x08,
            0x46, 0x50, 0x50, 0x5B, 0x02, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x51, 0x0B, 0x00
        ])
        let opt1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: optClosedCaseClearedBitPkt, encKey: nil, isAlreadyDecrypted: true)!
        check(opt1.leftBattery == 80 && opt1.rightBattery == 80, "Expected 80% on both buds")
        check(opt1.isLeftPausedAt80 == true && opt1.isRightPausedAt80 == true, "Docked 80% buds with charging off in charged case must set isPausedAt80=true")
        check(opt1.isLeftCharging == false && opt1.isRightCharging == false, "Paused-at-80% buds must not show active charging")

        // Case B: Connected `0x2027` with `04 44` charge-hold bit (`0x40`) and buds docked at 80% (`0xD0`)
        let optOpenCasePkt = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x34,
            0x88, 0xB7, 0x3B, 0x00, 0x04, 0x44,
            0xD0, 0xD0, 0x46,
            0x97, 0xA4, 0xF7, 0xB0, 0x31, 0x96, 0x06, 0x12, 0x77, 0xD0, 0x9A, 0x66
        ])
        let opt2 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: optOpenCasePkt, encKey: nil, isAlreadyDecrypted: true)!
        check(opt2.leftBattery == 80 && opt2.rightBattery == 80 && opt2.caseBattery == 70, "Expected 80%/80%/70%")
        check(opt2.isLeftPausedAt80 == true && opt2.isRightPausedAt80 == true, "04 44 hold flag at 80% must set isPausedAt80=true")
        check(opt2.isLeftCharging == false && opt2.isRightCharging == false, "04 44 hold flag at 80% must clear isCharging")

        // 11. Test macOS System Accent Color Mapping + Low Battery Color Switch (Including Red Scheme Contrast!)
        check(SequoiaSystemAccent.fromPreferenceValue(nil) == .multicolor, "nil AppleAccentColor maps to Multicolor")
        check(SequoiaSystemAccent.fromPreferenceValue(-1) == .graphite, "-1 maps to Graphite")
        check(SequoiaSystemAccent.fromPreferenceValue(0) == .red, "0 maps to Red")
        check(SequoiaSystemAccent.fromPreferenceValue(1) == .orange, "1 maps to Orange")
        check(SequoiaSystemAccent.fromPreferenceValue(2) == .yellow, "2 maps to Yellow")
        check(SequoiaSystemAccent.fromPreferenceValue(3) == .green, "3 maps to Green")
        check(SequoiaSystemAccent.fromPreferenceValue(4) == .blue, "4 maps to Blue")
        check(SequoiaSystemAccent.fromPreferenceValue(5) == .purple, "5 maps to Purple")
        check(SequoiaSystemAccent.fromPreferenceValue(6) == .pink, "6 maps to Pink")

        // Verify Multicolor keeps green normal + red low battery
        check(SequoiaSystemAccent.multicolor.ringColor(percentage: 80, isCharging: false) == Color(nsColor: .systemGreen), "Multicolor normal must be green")
        check(SequoiaSystemAccent.multicolor.ringColor(percentage: 15, isCharging: false) == Color(nsColor: .systemRed), "Multicolor low battery must be red")
        check(SequoiaSystemAccent.multicolor.ringColor(percentage: 15, isCharging: true) == Color(nsColor: .systemGreen), "Multicolor low battery while charging must be green")

        // Verify explicit non-red accent colors follow accent color normally and switch to red at <= 20%
        check(SequoiaSystemAccent.blue.ringColor(percentage: 80, isCharging: false) == Color(nsColor: .systemBlue), "Blue normal must be blue")
        check(SequoiaSystemAccent.blue.ringColor(percentage: 15, isCharging: false) == Color(nsColor: .systemRed), "Blue low battery must switch to red")
        check(SequoiaSystemAccent.purple.ringColor(percentage: 80, isCharging: false) == Color(nsColor: .systemPurple), "Purple normal must be purple")
        check(SequoiaSystemAccent.purple.ringColor(percentage: 20, isCharging: false) == Color(nsColor: .systemRed), "Purple at 20% must switch to red")
        check(SequoiaSystemAccent.graphite.ringColor(percentage: 80, isCharging: false) == Color(nsColor: .systemGray), "Graphite normal must be gray")
        check(SequoiaSystemAccent.graphite.ringColor(percentage: 10, isCharging: false) == Color(nsColor: .systemRed), "Graphite low battery must switch to red")

        // Verify Red accent scheme stays red normally and switches to distinct high-contrast Low Power amber-yellow on low battery
        check(SequoiaSystemAccent.red.ringColor(percentage: 80, isCharging: false) == Color(nsColor: .systemRed), "Red normal must be red")
        check(SequoiaSystemAccent.red.ringColor(percentage: 15, isCharging: false) == Color(nsColor: .systemYellow), "Red low battery must switch to high-contrast systemYellow")
        check(SequoiaSystemAccent.red.ringColor(percentage: 15, isCharging: true) == Color(nsColor: .systemRed), "Red low battery while charging must use normal red accent")

        // 12. Test In-Case Placement Summary & Noise Control Locking Rules
        let bothInOpenCase = AirPodsPro3State(
            isConnected: true,
            leftBattery: 100,
            rightBattery: 100,
            caseBattery: 69,
            isLeftInEar: false,
            isRightInEar: false,
            isLeftInCase: true,
            isRightInCase: true,
            isCaseLidOpen: true,
            isCaseBeaconActive: true
        )
        check(bothInOpenCase.areBothBudsInCase == true, "Both buds docked in open case must report areBothBudsInCase=true")
        check(bothInOpenCase.canControlListeningMode == false, "Must NOT allow changing transparency/ANC while both buds are in case")
        check(bothInOpenCase.placementSummary == "In Case · Lid Open", "Open case with both buds inside must say 'In Case · Lid Open'")

        let bothInClosedCase = AirPodsPro3State(
            isConnected: false,
            leftBattery: 100,
            rightBattery: 100,
            caseBattery: 69,
            isLeftInEar: false,
            isRightInEar: false,
            isLeftInCase: true,
            isRightInCase: true,
            isCaseLidOpen: false,
            isCaseBeaconActive: true
        )
        check(bothInClosedCase.canControlListeningMode == false, "Must NOT allow changing transparency/ANC while in closed case")
        check(bothInClosedCase.placementSummary == "In Case", "Closed case with both buds inside must say 'In Case'")

        let oneInEarCaseOpen = AirPodsPro3State(
            isConnected: true,
            leftBattery: 95,
            rightBattery: 100,
            caseBattery: 69,
            isLeftInEar: true,
            isRightInEar: false,
            isLeftInCase: false,
            isRightInCase: true,
            isCaseLidOpen: true,
            isCaseBeaconActive: true
        )
        check(oneInEarCaseOpen.areBothBudsInCase == false, "One bud in ear must report areBothBudsInCase=false")
        check(oneInEarCaseOpen.canControlListeningMode == true, "Must ALLOW changing transparency/ANC when one bud is in ear and case is open")
        check(oneInEarCaseOpen.placementSummary == "Left in Ear · Right in Case", "One bud in ear + one in case summary must match")

        // 13. Test AMOLED Widget Background Style & Backwards-Compatible JSON Decoding
        var amoledState = AirPodsPro3State()
        check(amoledState.effectiveWidgetBackgroundStyle == .systemGray, "Default widget background must be Default Gray")
        amoledState.widgetBackgroundStyle = .amoledBlack
        check(amoledState.effectiveWidgetBackgroundStyle == .amoledBlack, "AMOLED widget background must resolve to .amoledBlack")
        let encoded = try! JSONEncoder().encode(amoledState)
        let decoded = try! JSONDecoder().decode(AirPodsPro3State.self, from: encoded)
        check(decoded.effectiveWidgetBackgroundStyle == .amoledBlack, "AMOLED widget background must survive Codable round-trip")

        // 14. Test Instant `LidClosed` & `Plcm` Parsing from Truncated `bluetoothd` `PID 0x2027` Lines
        let lidClosedLine = "BLE Scanner Device Found: CBDevice 0CF6, Nm 'AirPods Pro³', PID 0x2027 (?), DvF 0x590 < AACP MagicPaired ClassicPaired LidClosed Connectable >, Plcm P InCase M Enabled, Prim Right"
        let lidOpenOneInEarLine = "BLE Scanner Device Found: CBDevice 0CF6, Nm 'AirPods Pro³', PID 0x2027 (?), DvF 0x588 < AACP MagicPaired ClassicPaired Connectable >, Plcm P InEar S InCase M Enabled, Prim Right"
        let strangerLine = "BLE Scanner Device Found: CBDevice 9999, Nm 'Stranger AirPods', PID 0x2027 (?), DvF 0x400 < Connectable LidClosed >, Plcm P InCase"
        let updates = AirPodsPro3BluetoothManager.parseAPP3StatusUpdates(fromLogChunk: [lidClosedLine, lidOpenOneInEarLine, strangerLine].joined(separator: "\n"))
        check(updates.count == 2, "Must parse paired APP3 lines and ignore stranger unpaired APP3 lines")
        check(updates[0].isLidOpen == false && updates[0].bothInCase == true, "LidClosed + P InCase must decode isLidOpen=false and bothInCase=true")
        check(updates[1].isLidOpen == true && updates[1].bothInCase == false, "No LidClosed + P InEar S InCase must decode isLidOpen=true and bothInCase=false")

        // 15. Test AACP Session Phase & 0x2E Adaptive Audio Round-Trip Parsing
        check(AACPSessionPhase.inactive.isActive == false && AACPSessionPhase.inactive.isInFlight == false, "Inactive phase flags")
        check(AACPSessionPhase.takingOver("Claiming…").isInFlight == true && AACPSessionPhase.takingOver("Claiming…").isActive == false, "TakingOver phase flags")
        check(AACPSessionPhase.verifying.isInFlight == true && AACPSessionPhase.verifying.isActive == false, "Verifying phase flags")
        check(AACPSessionPhase.restoring.isInFlight == true && AACPSessionPhase.restoring.isActive == false, "Restoring phase flags")
        check(AACPSessionPhase.active.isActive == true && AACPSessionPhase.active.isInFlight == false, "Active phase flags")
        check(AACPSessionPhase.rejected("ignored").isActive == false && AACPSessionPhase.rejected("ignored").isInFlight == false, "Rejected phase flags")
        let adaptive75Frame = AACPPacketBuilder.setAdaptiveANCStrength(75)
        if case .controlCommandUpdate(let id, let vals)? = AACPPacketParser.parse(adaptive75Frame) {
            check(id == .autoANCStrength && vals.first == 75, "75 Auto-ANC strength must encode/parse directly as wire byte 75")
        } else {
            check(false, "Failed to parse 0x2E Adaptive Audio frame")
        }

        // 16. Test Non-Overlapping AACP Frame Extraction on Live `04 00 04 00 04 00` Battery + Coalesced Control Frames
        let liveBatteryAndControl: [UInt8] = [
            // Battery Notification (opcode 0x0004): R=100% notCharging, L=80% charging, Case=disconnected
            0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x03,
            0x02, 0x01, 0x64, 0x02, 0x01,
            0x04, 0x01, 0x50, 0x01, 0x01,
            0x08, 0x01, 0x00, 0x04, 0x01,
            // Coalesced Control Command (0x2E Adaptive Strength = wire 25 -> 75% UI)
            0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x2E, 0x19, 0x00, 0x00, 0x00
        ]
        let splitFrames = AirPodsHardwareSwitchController.extractAACPFrames(from: liveBatteryAndControl)
        check(splitFrames.count == 2, "Must extract exactly 2 frames without mis-splitting 04 00 04 00 04 00 battery header (got \(splitFrames.count))")
        if splitFrames.count == 2 {
            if case .batteryUpdate(let readings)? = AACPPacketParser.parse(splitFrames[0]) {
                check(readings.count == 3 && readings[0].level == 100 && readings[1].level == 80, "Battery frame must preserve opcode 0x0004 and decode R=100%, L=80%")
            } else {
                check(false, "First split frame failed to parse as .batteryUpdate")
            }
            if case .controlCommandUpdate(let cmd, let vals)? = AACPPacketParser.parse(splitFrames[1]) {
                check(cmd == .autoANCStrength && vals.first == 0x19, "Second coalesced frame must parse as 0x2E=25")
            } else {
                check(false, "Second split frame failed to parse as .controlCommandUpdate")
            }
        }

        // 17. Test Real AirPods Pro 3 Conversational Awareness (`0x4B`) Ducking Parser (bytes[9] status!)
        let caSpeakStart = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x01])
        let caSpeakCont  = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x02])
        let caSpeakStop6 = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x06])
        let caSpeakStop8 = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x08])
        let caSpeakStop9 = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x09])
        let caNeutral7   = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01, 0x07])
        let caShort      = Data([0x04, 0x00, 0x04, 0x00, 0x4B, 0x00, 0x02, 0x00, 0x01])

        check(AACPPacketParser.parse(caSpeakStart) == .conversationalDucking(isSpeaking: true, rawLevel: 0x01), "0x4B bytes[9]=0x01 must trigger speaking duck")
        check(AACPPacketParser.parse(caSpeakCont) == .conversationalDucking(isSpeaking: true, rawLevel: 0x02), "0x4B bytes[9]=0x02 must keep speaking duck active")
        check(AACPPacketParser.parse(caSpeakStop6) == .conversationalDucking(isSpeaking: false, rawLevel: 0x06), "0x4B bytes[9]=0x06 must restore volume")
        check(AACPPacketParser.parse(caSpeakStop8) == .conversationalDucking(isSpeaking: false, rawLevel: 0x08), "0x4B bytes[9]=0x08 must restore volume")
        check(AACPPacketParser.parse(caSpeakStop9) == .conversationalDucking(isSpeaking: false, rawLevel: 0x09), "0x4B bytes[9]=0x09 must restore volume")
        check(AACPPacketParser.parse(caNeutral7) == nil, "0x4B bytes[9]=0x07 transitional status must be ignored")
        check(AACPPacketParser.parse(caShort) == nil, "Truncated 9-byte 0x4B frame must be ignored")

        // 18. Test Upgraded macOS Sequoia Host Capabilities (`0x4D` = `0x02FF`)
        let caps = [UInt8](AACPPacketBuilder.hostCapabilitiesPacket)
        check(caps.count == 14 && caps[4] == 0x4D && caps[6] == 0xFF && caps[7] == 0x02, "Host capabilities packet must advertise macOS Sequoia 0x02FF")

        // 19. Test 8-Byte Native Spatial Audio CoreAudio HAL Payload (`SpatialCCPayload`) & Status Labels
        check(MemoryLayout<SpatialCCPayload>.size == 8, "SpatialCCPayload MUST be exactly 8 bytes for BTAudioHALPlugin")
        func payloadBytes(_ p: SpatialCCPayload) -> [UInt8] {
            var copy = p
            return withUnsafeBytes(of: &copy) { Array($0) }
        }
        let pOff   = payloadBytes(SpatialCCPayload(clientID: 0x12345678, mode: .off))
        let pFixed = payloadBytes(SpatialCCPayload(clientID: 0x12345678, mode: .fixed))
        let pHead  = payloadBytes(SpatialCCPayload(clientID: 0x12345678, mode: .headTracked))
        check(pOff   == [0x78, 0x56, 0x34, 0x12, 0x00, 0x00, 0x00, 0x00], "Off SpatialCCPayload bytes must match ControlCenter")
        check(pFixed == [0x78, 0x56, 0x34, 0x12, 0x00, 0x01, 0x00, 0x00], "Fixed SpatialCCPayload bytes must match ControlCenter")
        check(pHead  == [0x78, 0x56, 0x34, 0x12, 0x01, 0x01, 0x00, 0x00], "Head Tracked SpatialCCPayload bytes must match ControlCenter")

        let atmosStatus = SpatialAudioStatus(isSupported: true, isAvailable: true, isMultichannel: true, isHeadTrackingAvailable: true, mode: .headTracked, channelCount: 6, formatLabel: "Dolby Atmos")
        check(atmosStatus.sectionTitle == "Spatial Audio" && atmosStatus.statusSubtitle == "Dolby Atmos", "Dolby Atmos labels must match")
        let stereoStatus = SpatialAudioStatus(isSupported: true, isAvailable: true, isMultichannel: false, isHeadTrackingAvailable: true, mode: .fixed, channelCount: 2, formatLabel: "Stereo")
        check(stereoStatus.sectionTitle == "Spatialize Stereo" && stereoStatus.statusSubtitle == "Stereo", "Spatialize Stereo labels must match")
        let idleStatus = SpatialAudioStatus(isSupported: true, isAvailable: false)
        check(idleStatus.sectionTitle == "Spatial Audio" && idleStatus.statusSubtitle == "Not Playing", "Idle Spatial Audio status must say Not Playing")

        // 20. Test Entitlement-Free Spatial Client PID Validation, Ownership State (0x06), & Adaptive Volume (0x26)
        check(SpatialAudioController.isValidSpatialClientPID(0) == false, "PID 0 must be rejected as Spatial Audio client")
        check(SpatialAudioController.isValidSpatialClientPID(UInt32(Int32.max)) == false, "Non-existent max PID must be rejected")
        let ownOn  = [UInt8](AACPPacketBuilder.setOwnershipState(owned: true))
        let ownOff = [UInt8](AACPPacketBuilder.setOwnershipState(owned: false))
        check(ownOn  == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x06, 0x01, 0x00, 0x00, 0x00], "Ownership ON must encode 0x06 = 0x01")
        check(ownOff == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00], "Ownership OFF must encode 0x06 = 0x00")
        let avOn  = [UInt8](AACPPacketBuilder.setPersonalizedVolume(enabled: true))
        let avOff = [UInt8](AACPPacketBuilder.setPersonalizedVolume(enabled: false))
        check(avOn  == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x26, 0x01, 0x00, 0x00, 0x00], "Adaptive Volume ON must encode 0x26 = 0x01")
        check(avOff == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x26, 0x02, 0x00, 0x00, 0x00], "Adaptive Volume OFF must encode 0x26 = 0x02")

        // 21. Test Stem Press-and-Hold Cycle Mask (`0x1A`) Preservation & Minimum-2-Mode Enforcement
        check(ListeningMode.off.cycleMaskBit == 0x01, "Off cycle bit is 0x01")
        check(ListeningMode.anc.cycleMaskBit == 0x02, "ANC cycle bit is 0x02")
        check(ListeningMode.transparency.cycleMaskBit == 0x04, "Transparency cycle bit is 0x04")
        check(ListeningMode.adaptive.cycleMaskBit == 0x08, "Adaptive cycle bit is 0x08")
        // Starting from Transparency + ANC (0x06):
        check(ListeningMode.toggledCycleMask(0x06, mode: .anc) == nil, "Must refuse removing a mode when only 2 modes are in the stem cycle")
        check(ListeningMode.toggledCycleMask(0x06, mode: .adaptive) == 0x0E, "Adding Adaptive to 0x06 must yield 0x0E without enabling Off")
        check(ListeningMode.toggledCycleMask(0x0F, mode: .off) == 0x0E, "Removing Off from 0x0F must yield 0x0E")
        check(ListeningMode.toggledCycleMask(0x0E, mode: .adaptive) == 0x06, "Removing Adaptive from 0x0E must yield 0x06 (Transparency + ANC)")
        check(ListeningMode.cycleMaskClearingOff(0x06) == 0x06, "Clearing Off from 0x06 must preserve 0x06 (never add Adaptive!)")
        check(ListeningMode.cycleMaskClearingOff(0x07) == 0x06, "Clearing Off from 0x07 (Off+ANC+Transp) must yield 0x06")
        check(ListeningMode.cycleMaskClearingOff(0x03) == 0x06, "Clearing Off when only Off+ANC were set must safely keep >=2 modes (0x06)")

        // 22. Test Airband Stereo HFP (48 kHz High Stereo Mic) Snapshot & BT HID Detection
        let highStereoSnap = StereoHFPHeadsetSnapshot(
            outputDeviceID: 117, inputDeviceID: 123, name: "AirPods Pro 3",
            outputUID: "F8-1E-49-B0-31-96:output", stereoHFPSupported: true, stereoHFPAllowed: true,
            formatSettable: true, currentProfileRaw: StereoHFPAudioProfile.sco.rawValue,
            nominalSampleRate: 48_000, isOutputRunning: false, isInputRunning: false
        )
        check(highStereoSnap.canUseStereoHFP == true && highStereoSnap.isHighStereo == true && highStereoSnap.isLowStereo == false, "48 kHz SCO must classify as High Stereo")
        check(highStereoSnap.formattedSampleRate == "48 kHz", "48000 Hz must format as '48 kHz'")

        let lowStereoSnap = StereoHFPHeadsetSnapshot(
            outputDeviceID: 117, inputDeviceID: 123, name: "AirPods Pro 3",
            outputUID: "F8-1E-49-B0-31-96:output", stereoHFPSupported: true, stereoHFPAllowed: true,
            formatSettable: true, currentProfileRaw: StereoHFPAudioProfile.sco.rawValue,
            nominalSampleRate: 24_000, isOutputRunning: true, isInputRunning: false
        )
        check(lowStereoSnap.isLowStereo == true && lowStereoSnap.isHighStereo == false && lowStereoSnap.isDegradedMono == false, "24 kHz SCO must classify as Low Stereo")

        let hidBlockedSnap = StereoHFPHeadsetSnapshot(
            outputDeviceID: 117, inputDeviceID: 123, name: "AirPods Pro 3",
            outputUID: "F8-1E-49-B0-31-96:output", stereoHFPSupported: true, stereoHFPAllowed: false,
            formatSettable: true, currentProfileRaw: StereoHFPAudioProfile.a2dp.rawValue,
            nominalSampleRate: 48_000, isOutputRunning: false, isInputRunning: false
        )
        check(hidBlockedSnap.isBlockedByHID == true && hidBlockedSnap.canUseStereoHFP == false, "shal=0 must mark headset HID-blocked")

        let hidRecords = [
            StereoHFPHIDDeviceRecord(product: "Magic Keyboard", transport: "Bluetooth", primaryUsagePage: 0x01, primaryUsage: 0x06),
            StereoHFPHIDDeviceRecord(product: "Magic Keyboard", transport: "Bluetooth", primaryUsagePage: 0x01, primaryUsage: 0x06),
            StereoHFPHIDDeviceRecord(product: "USB Mouse", transport: "USB", primaryUsagePage: 0x01, primaryUsage: 0x02),
            StereoHFPHIDDeviceRecord(product: "Magic Trackpad", transport: "Bluetooth Low Energy", primaryUsagePage: 0x0D, primaryUsage: 0x05)
        ]
        check(StereoHFPBluetoothHID.connectedDeviceNames(from: hidRecords) == ["Magic Keyboard", "Magic Trackpad"], "Must deduplicate Bluetooth HID keyboards/trackpads and ignore USB devices")

        // 23. Test Optimized Charge Limit (80% DEOC: AACP 0x3B, Temp Disable 0x59, Battery Status 0x05/0x06, & bluetoothd Log Sync)
        let deocOn  = [UInt8](AACPPacketBuilder.setOptimizedChargeLimit(enabled: true))
        let deocOff = [UInt8](AACPPacketBuilder.setOptimizedChargeLimit(enabled: false))
        check(deocOn  == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x3B, 0x01, 0x00, 0x00, 0x00], "Optimized Charge Limit ON must encode AACP 0x3B = 0x01")
        check(deocOff == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x3B, 0x02, 0x00, 0x00, 0x00], "Optimized Charge Limit OFF must encode AACP 0x3B = 0x02")
        if case .controlCommandUpdate(let cmd, let vals)? = AACPPacketParser.parse(Data(deocOn)) {
            check(cmd == .dynamicEndOfCharge && vals.first == 0x01, "0x3B ON frame must parse back as .dynamicEndOfCharge = 0x01")
        } else {
            check(false, "Failed to parse 0x3B ON frame")
        }
        if case .controlCommandUpdate(let cmd, let vals)? = AACPPacketParser.parse(Data(deocOff)) {
            check(cmd == .dynamicEndOfCharge && vals.first == 0x02, "0x3B OFF frame must parse back as .dynamicEndOfCharge = 0x02")
        } else {
            check(false, "Failed to parse 0x3B OFF frame")
        }

        // Verify AACP 0x0059 DEOC Temp Disable Interval (25 bytes: header + 59 00 + 11 00 + 01 + startUInt64LE + endUInt64LE)
        let startDate = Date(timeIntervalSince1970: 1_797_800_000)
        let endDate   = Date(timeIntervalSince1970: 1_797_836_400)
        let deocTempDisable = [UInt8](AACPPacketBuilder.setOptimizedChargeLimitTempDisable(from: startDate, until: endDate))
        check(deocTempDisable.count == 25, "AACP 0x0059 DEOC temp-disable packet must be exactly 25 bytes")
        check(Array(deocTempDisable[0..<9]) == [0x04, 0x00, 0x04, 0x00, 0x59, 0x00, 0x11, 0x00, 0x01], "AACP 0x0059 header/length/subtype must match macOS 27.0.1 audioaccessoryd")
        let decodedStart: UInt64 = deocTempDisable[9..<17].enumerated().reduce(0) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
        let decodedEnd: UInt64   = deocTempDisable[17..<25].enumerated().reduce(0) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
        check(decodedStart == 1_797_800_000 && decodedEnd == 1_797_836_400, "AACP 0x0059 start/end epoch UInt64LE timestamps must round-trip exactly")

        // Verify tomorrowAt6AM helper
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let sampleNow = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 23, minute: 30))!
        let tom6 = AACPPacketBuilder.tomorrowAt6AM(from: sampleNow, calendar: utcCal)
        let tomComps = utcCal.dateComponents([.year, .month, .day, .hour, .minute], from: tom6)
        check(tomComps.year == 2026 && tomComps.month == 12 && tomComps.day == 21 && tomComps.hour == 6 && tomComps.minute == 0, "tomorrowAt6AM must compute next calendar day at 06:00")

        // Verify AACP 0x0004 Battery Notification status 0x05 (DEOC) and 0x06 (OBC)
        let deocBatteryFrame = Data([
            0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x03,
            0x04, 0x01, 0x50, 0x05, 0x01, // Left: 80% DEOC (0x05)
            0x02, 0x01, 0x50, 0x06, 0x01, // Right: 80% OBC (0x06)
            0x08, 0x01, 0x50, 0x05, 0x01  // Case: 80% DEOC (0x05)
        ])
        if case .batteryUpdate(let readings)? = AACPPacketParser.parse(deocBatteryFrame) {
            check(readings.count == 3, "Expected 3 battery component readings")
            check(readings[0].status == .deocCharging && readings[0].status.isOptimizedHold, "Status 0x05 must parse as .deocCharging (isOptimizedHold=true)")
            check(readings[1].status == .obcCharging && readings[1].status.isOptimizedHold, "Status 0x06 must parse as .obcCharging (isOptimizedHold=true)")
            check(readings[2].component == .chargingCase && readings[2].status == .deocCharging, "Case status 0x05 must parse as .deocCharging")
        } else {
            check(false, "Failed to parse AACP 0x0004 battery frame with DEOC/OBC status")
        }

        // Verify passive bluetoothd `Server.AACP` `control cmd 0x3B` log parser
        let deocLogs = """
        2026-12-20 22:38:35.693 Df bluetoothd[392:2397e2] [com.apple.bluetooth:Server.AACP] Received unknown (control cmd 0x3B) as 0x00000001 from device F8:1E:49:B0:31:96
        2026-12-20 22:39:01.100 Df bluetoothd[392:2397e2] [com.apple.bluetooth:Server.AACP] Received unknown (control cmd 0x3B) as 0x00000002 from device F8:1E:49:B0:31:96
        2026-12-20 22:39:02.000 Df bluetoothd[392:2397e2] [com.apple.bluetooth:Server.AACP] Received unknown (control cmd 0x3B) as 0x00000000 from device F8:1E:49:B0:31:96
        """
        let parsedDEOC = AirPodsPro3BluetoothManager.parseAPP3DEOCSettingUpdates(fromLogChunk: deocLogs)
        check(parsedDEOC.count == 2, "Must parse valid 0x01 and 0x02 DEOC log lines and ignore 0x00")
        check(parsedDEOC[0].macAddress == "F8:1E:49:B0:31:96" && parsedDEOC[0].isEnabled == true, "0x00000001 must decode isEnabled=true")
        check(parsedDEOC[1].macAddress == "F8:1E:49:B0:31:96" && parsedDEOC[1].isEnabled == false, "0x00000002 must decode isEnabled=false")

        // Verify AirPodsPro3State Codable backwards compatibility for optimizedChargeLimitEnabled
        var oclState = AirPodsPro3State()
        check(oclState.effectiveOptimizedChargeLimitEnabled == true, "Default effectiveOptimizedChargeLimitEnabled must be true (matching AirPods Pro 3 firmware)")
        oclState.optimizedChargeLimitEnabled = false
        let oclEncoded = try! JSONEncoder().encode(oclState)
        let oclDecoded = try! JSONDecoder().decode(AirPodsPro3State.self, from: oclEncoded)
        check(oclDecoded.effectiveOptimizedChargeLimitEnabled == false, "Explicit false optimizedChargeLimitEnabled must survive Codable round-trip")

        // 24. Test Stereo Call Audio 24 kHz / 48 kHz Badge Labels & ANC Listening Mode Rename
        check(StereoHFPModeState.off.badgeText == "24 kHz", "Stereo Call Audio off state must display '24 kHz'")
        check(StereoHFPModeState.activeHighStereo.badgeText == "48 kHz", "Stereo Call Audio active state must display '48 kHz'")
        check(ListeningMode.anc.title == "ANC" && ListeningMode.anc.shortTitle == "ANC", "ANC listening mode label must be 'ANC'")
        let arkBlockedStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: true,
            isHeadTrackingAvailable: false, isHeadTrackingDisabledByAccessibility: false,
            headTrackingBlockedByAppName: "SoundSource", mode: .fixed, channelCount: 12, formatLabel: "Dolby Atmos"
        )
        check(arkBlockedStatus.headTrackingBlockedByAppName == "SoundSource", "ARK blocker app name must be preserved on SpatialAudioStatus")

        // Verify ARK virtual-device blocker parser (detects direct AirPods monitor AND default-output capture)
        let loopbackWithMonitor: [String: Any] = [
            "com.rogueamoeba.Loopback::TEST-1": [
                "name": "Loopback Audio",
                "players": [
                    ["dref": "{\"i\":false,\"uid\":\"F8-1E-49-B0-31-96:output\"}"]
                ],
                "sources": []
            ]
        ]
        check(
            SpatialAudioController.detectBlockingARKVirtualDeviceName(
                virtualDevices: loopbackWithMonitor,
                airPodsOutputUID: "F8-1E-49-B0-31-96:output",
                isAirPodsDefaultOutput: false
            ) == "Loopback Audio",
            "ARK virtual device with direct AirPods output monitor must be detected even when AirPods are not default output"
        )
        let loopbackWithDefaultOutCapture: [String: Any] = [
            "com.rogueamoeba.Loopback::TEST-2": [
                "name": "Loopback Audio",
                "players": [],
                "sources": [
                    ["dref": "{\"i\":false,\"od\":true}"]
                ]
            ]
        ]
        check(
            SpatialAudioController.detectBlockingARKVirtualDeviceName(
                virtualDevices: loopbackWithDefaultOutCapture,
                airPodsOutputUID: "F8-1E-49-B0-31-96:output",
                isAirPodsDefaultOutput: true
            ) == "Loopback Audio",
            "ARK virtual device capturing Default Output (od:true) must be detected when AirPods are default output"
        )
        check(
            SpatialAudioController.detectBlockingARKVirtualDeviceName(
                virtualDevices: loopbackWithDefaultOutCapture,
                airPodsOutputUID: "F8-1E-49-B0-31-96:output",
                isAirPodsDefaultOutput: false
            ) == nil,
            "ARK virtual device capturing Default Output (od:true) must NOT flag AirPods when another device is default output"
        )
        let loopbackUnrelated: [String: Any] = [
            "com.rogueamoeba.Loopback::TEST-3": [
                "name": "Loopback Speakers",
                "players": [
                    ["dref": "{\"i\":false,\"uid\":\"BuiltInSpeakerDevice\"}"]
                ],
                "sources": []
            ]
        ]
        check(
            SpatialAudioController.detectBlockingARKVirtualDeviceName(
                virtualDevices: loopbackUnrelated,
                airPodsOutputUID: "F8-1E-49-B0-31-96:output",
                isAirPodsDefaultOutput: true
            ) == nil,
            "ARK virtual device targeting unrelated speaker device must return nil"
        )

        // Verify Dolby logo gating (`isDolbyFormat` must be true ONLY on active Dolby tracks)
        let dolbyAtmosStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: true,
            isHeadTrackingAvailable: true, mode: .headTracked, channelCount: 12, formatLabel: "Dolby Atmos"
        )
        let dolbyAudioStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: true,
            isHeadTrackingAvailable: true, mode: .fixed, channelCount: 6, formatLabel: "Dolby Audio"
        )
        let stereoSpatialStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: false,
            isHeadTrackingAvailable: true, mode: .fixed, channelCount: 2, formatLabel: "Stereo"
        )
        let multichannelSpatialStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: true,
            isHeadTrackingAvailable: true, mode: .fixed, channelCount: 6, formatLabel: "Multichannel"
        )
        let notPlayingDolbyLabel = SpatialAudioStatus(
            isSupported: true, isAvailable: false, isMultichannel: false,
            isHeadTrackingAvailable: false, mode: .off, channelCount: 0, formatLabel: "Dolby Atmos"
        )
        let dolbyAtmosOffStatus = SpatialAudioStatus(
            isSupported: true, isAvailable: true, isMultichannel: true,
            isHeadTrackingAvailable: true, mode: .off, channelCount: 12, formatLabel: "Dolby Atmos"
        )
        check(dolbyAtmosStatus.isDolbyFormat == true && dolbyAtmosStatus.isDolbyActive == true, "Active Dolby Atmos track must show Dolby logo")
        check(dolbyAtmosStatus.statusSubtitle == "Dolby Atmos", "Active Dolby Atmos subtitle must be 'Dolby Atmos'")
        check(dolbyAtmosOffStatus.isDolbyFormat == true && dolbyAtmosOffStatus.isDolbyActive == false, "Dolby Atmos when Spatial Audio is Off must NOT show active Dolby logo")
        check(dolbyAtmosOffStatus.statusSubtitle == "Dolby Atmos Available", "Dolby Atmos when Spatial Audio is Off must say 'Dolby Atmos Available'")
        check(dolbyAudioStatus.isDolbyFormat == true && dolbyAudioStatus.isDolbyActive == true, "Active Dolby Audio track must show Dolby logo")
        check(stereoSpatialStatus.isDolbyFormat == false, "Stereo track must NOT show Dolby logo")
        var source = multichannelSpatialStatus
        for (count, expected) in [(0,"Stereo"), (1,"Mono"), (2,"Stereo"), (6,"Multichannel"), (8,"Multichannel")] {
            source.channelCount = count
            source.formatLabel = "Multichannel"
            check(source.statusSubtitle == expected, "Classify source with stale HAL override and \(count) channels")
            source.formatLabel = nil
            check(source.statusSubtitle == expected, "Classify source with no override and \(count) channels")
        }
        source.channelCount = 2
        check(source.sectionTitle == "Spatialize Stereo", "Ignore multichannel control flag for stereo title")
        check(multichannelSpatialStatus.isDolbyFormat == false, "Non-Dolby Multichannel track must NOT show Dolby logo")
        check(notPlayingDolbyLabel.isDolbyFormat == false, "Not Playing state must NOT show Dolby logo")

        // 25. Test Velocity-Gated Slider Scratching Haptic Engine (calm on slow drags, rapid on mid-to-fast flicks)
        var scratch = SliderScratchHapticEngine(
            slowScratchStep: 0.15,
            fastScratchStep: 0.018,
            slowVelocityThreshold: 0.35,
            fastVelocityThreshold: 2.20,
            minScratchInterval: 0.016,
            majorDetents: [0.0, 0.5, 1.0],
            detentTolerance: 0.004
        )
        // Initial grab on thumb where it already sits must not buzz
        check(scratch.update(value: 0.10, initialValue: 0.10, timestamp: 1.000) == .none, "Grabbing thumb in place must not emit haptic")
        // Slow deliberate drag (+0.08 over 0.5s -> v=0.16 widths/sec) must stay silent (< 0.15 slowScratchStep)
        check(scratch.update(value: 0.14, initialValue: 0.10, timestamp: 1.250) == .none, "Slow drag +4% must not chatter")
        check(scratch.update(value: 0.18, initialValue: 0.10, timestamp: 1.500) == .none, "Slow drag +8% must still stay quiet")
        // Slow drag finally crossing 0.15 emits one gentle tick
        check(scratch.update(value: 0.255, initialValue: 0.10, timestamp: 2.000) == .scratchTick, "Slow drag crossing slowScratchStep (15%) emits one calm .scratchTick")
        // Fast flick (+0.06 in 0.020s -> v=3.0 widths/sec) immediately tightens step and fires rapid ticks
        check(scratch.update(value: 0.315, initialValue: 0.10, timestamp: 2.020) == .scratchTick, "Fast flick must immediately fire .scratchTick")
        check(scratch.update(value: 0.345, initialValue: 0.10, timestamp: 2.030) == .none, "Tick inside 16ms actuator cooldown must wait")
        check(scratch.update(value: 0.375, initialValue: 0.10, timestamp: 2.040) == .scratchTick, "Fast flick after 16ms cooldown must emit rapid .scratchTick")
        // Crossing into center detent (0.50) fires .majorDetent even inside cooldown
        check(scratch.update(value: 0.500, initialValue: 0.10, timestamp: 2.045) == .majorDetent, "Hitting center detent must immediately emit .majorDetent")
        // Staying on center detent must not double-buzz
        check(scratch.update(value: 0.500, initialValue: 0.10, timestamp: 2.150) == .none, "Resting on center detent must not re-fire")
        // Hitting right edge (1.0) fires .majorDetent
        check(scratch.update(value: 1.000, initialValue: 0.10, timestamp: 2.300) == .majorDetent, "Hitting right edge must emit .majorDetent")
        scratch.end()
        // Clicking directly onto left edge from 0.5 fires .majorDetent once
        check(scratch.update(value: 0.0, initialValue: 0.5, timestamp: 3.000) == .majorDetent, "Clicking directly onto new edge detent must emit .majorDetent")

        // 26. Test LibrePods Graphical EQ (AACP 0x63) & Phone/Media EQ (AACP 0x53)
        let customEQ = CustomEQSettings(isEnabled: true, low: 78, mid: 50, high: 62)
        check(customEQ.wireStateByte == 0x02, "Enabled CustomEQ wire state byte must be 0x02")
        check(!customEQ.isFlat, "Boosted CustomEQ must not report isFlat")
        let eqPacket = AACPPacketBuilder.setCustomEQ(customEQ)
        check(
            [UInt8](eqPacket) == [0x04, 0x00, 0x04, 0x00, 0x63, 0x00, 0x05, 0x00, 0x01, 0x02, 78, 50, 62],
            "AACP 0x63 Custom EQ packet bytes must match LibrePods wire layout"
        )
        check(
            AACPPacketParser.parse(eqPacket) == .customEQUpdate(customEQ),
            "AACPPacketParser must round-trip 0x63 Custom EQ packet"
        )
        let flatOffEQ = CustomEQSettings(isEnabled: false, low: -10, mid: 50, high: 150)
        check(flatOffEQ.low == 0 && flatOffEQ.high == 100 && flatOffEQ.wireStateByte == 0x01, "CustomEQ must clamp bands to 0...100 and encode disabled state as 0x01")
        check(CustomEQSettings(isEnabled: true, low: 50, mid: 50, high: 50).matchingPreset == .flat, "Neutral 50/50/50 CustomEQ must match .flat preset")
        check(CustomEQSettings().applying(.bassBoost, enabled: true).matchingPreset == .bassBoost, "Applying .bassBoost preset must match .bassBoost")

        let phoneMediaBands: [Float] = [2.0, 1.5, 0.0, -1.0, 0.5, 1.0, 2.5, 3.0]
        let eq53Packet = AACPPacketBuilder.buildPhoneMediaEQPacket(bands: phoneMediaBands, phoneEnabled: true, mediaEnabled: false)
        check(eq53Packet.count == 140 && eq53Packet[6] == 0x84 && eq53Packet[10] == 0x01 && eq53Packet[11] == 0x02, "AACP 0x53 phone/media EQ packet header must be 140 bytes with 0x84/phone/media flags")
        if case let .headphoneAccommodationEQ(parsedBands, parsedPhone, parsedMedia) = AACPPacketParser.parse(eq53Packet) {
            check(parsedBands == phoneMediaBands && parsedPhone == true && parsedMedia == false, "AACPPacketParser must round-trip 0x53 8-band float EQ")
        } else {
            check(false, "AACPPacketParser failed to parse 0x53 phone/media EQ packet")
        }

        // 27. Test LibrePods Additional AACP Control Commands (0x1F, 0x25, 0x23, 0x17, 0x18, 0x24)
        let chimePkt = AACPPacketBuilder.setChimeVolume(85)
        check([UInt8](chimePkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x1F, 85, 0x50, 0x00, 0x00], "Chime Volume (0x1F) must include d1=0x50 matching LibrePods")
        let swipeOnPkt = AACPPacketBuilder.setVolumeSwipeEnabled(true)
        check([UInt8](swipeOnPkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x25, 0x01, 0x00, 0x00, 0x00], "Volume Swipe (0x25) ON must encode d0=0x01")
        let swipeSpeedPkt = AACPPacketBuilder.setVolumeSwipeSpeed(.longest)
        check([UInt8](swipeSpeedPkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x23, 0x02, 0x00, 0x00, 0x00], "Volume Swipe Speed (0x23) Longest must encode d0=0x02")
        let pressSpeedPkt = AACPPacketBuilder.setStemPressSpeed(.slower)
        check([UInt8](pressSpeedPkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x17, 0x01, 0x00, 0x00, 0x00], "Stem Press Speed (0x17) Slower must encode d0=0x01")
        let holdDurPkt = AACPPacketBuilder.setStemPressHoldDuration(.shortest)
        check([UInt8](holdDurPkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x18, 0x02, 0x00, 0x00, 0x00], "Press & Hold Duration (0x18) Shortest must encode d0=0x02")
        let callCtrlPkt = AACPPacketBuilder.setCallControlMapping(.flipped)
        check([UInt8](callCtrlPkt) == [0x04, 0x00, 0x04, 0x00, 0x09, 0x00, 0x24, 0x00, 0x02, 0x00, 0x00], "Call Controls (0x24) flipped must encode d0=0x00, d1=0x02")

        // 28. Test Game Mode Low Latency Models & Coexistence States
        let llSnapA2DP = LowLatencyHardwareSnapshot(
            outputDeviceID: 115, outputUID: "F8-1E-49-B0-31-96:output",
            isSupported: true, isGameModeActive: true, hasLolaProperty: true, isLolaSettable: true,
            currentProfileRaw: StereoHFPAudioProfile.a2dp.rawValue,
            nominalSampleRate: 48_000, outputLatencyFrames: 7680, dynamicJitterMs: 30, isOutputRunning: true
        )
        check(llSnapA2DP.isInA2DP && !llSnapA2DP.isInSCO, "A2DP snapshot must identify tacl profile")
        check(abs((llSnapA2DP.halLatencyMs ?? 0) - 160.0) < 0.01, "7680 frames @ 48 kHz must equal 160.0 ms HAL latency")

        var gate = LowLatencyPlaybackGate()
        func observe(_ time: Double, running: Bool = true, active: Bool = false, device: UInt32 = 138) -> LowLatencyPlaybackGate.Action {
            gate.observe(deviceID: device, eligible: running, active: active, now: time)
        }
        check(observe(0) == .confirm && observe(0.56, running: false) == .idle, "Ignore brief system sounds")
        check(observe(2, running: false) == .idle, "No low latency writes while idle")
        check(observe(3) == .confirm && observe(4) == .confirm && observe(4.3) == .enable, "Wait for sustained playback")
        check(observe(5) == .idle && observe(12) == .idle, "Do not repeat a rejected write")
        check(observe(13, active: true) == .idle && observe(14) == .idle, "Respect mid-stream fallback")
        check(observe(15, device: 139) == .confirm && observe(17, device: 139) == .enable, "Re-arm for a new route")
        check(observe(20, active: true) == .idle && observe(22) == .idle, "Let native activation win")

        let llSnapSCO = LowLatencyHardwareSnapshot(
            outputDeviceID: 115, outputUID: "F8-1E-49-B0-31-96:output",
            isSupported: true, isGameModeActive: true, hasLolaProperty: false, isLolaSettable: false,
            currentProfileRaw: StereoHFPAudioProfile.sco.rawValue,
            nominalSampleRate: 48_000, outputLatencyFrames: 240, dynamicJitterMs: nil, isOutputRunning: false
        )
        check(llSnapSCO.isInSCO && !llSnapSCO.isInA2DP, "SCO snapshot must identify tsco profile")
        check(abs((llSnapSCO.halLatencyMs ?? 0) - 5.0) < 0.01, "240 frames @ 48 kHz must equal 5.0 ms HAL latency")

        let aosState = LowLatencyGameModeState.activeA2DPLowLatency(jitterMs: 30, halLatencyMs: 160.0)
        check(aosState.isActive && aosState.badgeText == "30 ms AoS", "30 ms AoS state must format as '30 ms AoS'")
        let pausedState = LowLatencyGameModeState.pausedByStereoHFP
        check(!pausedState.isActive && pausedState.badgeText == "Paused", "Paused Stereo HFP state must format as 'Paused'")

        // 29. Test FW 9B47 RTBuddy Compact ACKs, Service Errors, Heart Rate Status & STOP_HR Report ID
        let compactStopHeadAck = Data([
            0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00, 0x10, 0x00, 0x09, 0x00,
            0x08, 0xD4, 0x0B, 0x10, 0x03, 0x4A, 0x02, 0x08, 0x0E
        ])
        check(AACPPacketParser.parse(compactStopHeadAck) == .rtBuddyServiceAck(serviceID: 0x0E), "Compact FW 9B47 4a 02 08 0e must parse as rtBuddyServiceAck(0x0E)")

        let hrRejectErr = Data([
            0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00, 0x10, 0x00, 0x0F, 0x00,
            0x08, 0xD6, 0x0B, 0x10, 0x03, 0x4A, 0x08, 0x08, 0x13, 0x10, 0xC2, 0x85, 0x80, 0x80, 0x0E
        ])
        check(AACPPacketParser.parse(hrRejectErr) == .rtBuddyServiceError(serviceID: 0x13, statusCode: 0xE000_02C2), "RTBuddy 0xE00002C2 error must parse as rtBuddyServiceError(0x13, 0xE00002C2)")

        let hrStatusPkt = Data([
            0x04, 0x00, 0x04, 0x00, 0x17, 0x00, 0x00, 0x00, 0x10, 0x00, 0x0D, 0x00,
            0x08, 0xD5, 0x0B, 0x10, 0x03, 0x3A, 0x06, 0x08, 0x13, 0x1A, 0x02, 0x02, 0x01
        ])
        check(AACPPacketParser.parse(hrStatusPkt) == .heartRateStatus(code: 0x01), "RTBuddy 3a 06 08 13 1a 02 02 01 must parse as heartRateStatus(1)")
        let v2Ack = Data([4,0,4,0,23,0,0,0,16,0,8,0,8,86,16,1,74,2,8,20])
        check(AACPPacketParser.parse(v2Ack) == .rtBuddyServiceAck(serviceID: 20), "Short sequence number on HR v2 ACK")
        let warmup: [UInt8] = [58,22,8,20,26,18,1,100,20,2,0,2,0,0,0,0,0,0,0,0,0,16,2,129]
        check(AACPPacketParser.parseHeartRateReport(from: warmup) == nil, "Ignore sensor warm-up")
        var machine = RTBuddyHeartRateMachine()
        let start = machine.activation()
        check(start.map { $0.0 } == [400,580,800,980,1200,1320,2200,2700], "HR startup timing")
        check(start.filter { $0.1.count == 30 }.map { $0.1[20] } == [84,20], "Start both candidate services")
        check(start.last!.1.suffix(4) == Data([64,66,15,0]) && start.last!.1[16] == 2, "1 Hz with sensor log type")
        check(machine.stopActivation().map { $0.count } == [30,30,11], "Stop both streams and switch HR off")
        for service: UInt8 in [19,20,84] {
            var report: [UInt8] = [58,22,8,service,26,18,1,72,192] + Array(repeating: 0, count: 12) + [32,0,0]
            check(AACPPacketParser.parseHeartRateReport(from: report)?.bpm == 72, "HR service report")
            report[8] = 0
            check(AACPPacketParser.parseHeartRateReport(from: report) == nil, "Ignore low confidence reports")
        }

        print("ALL \(passed) SEQUOIAPODS TELEMETRY, IN-EAR, OPTIMIZED CHARGING, HAPTICS, EQ, LOW LATENCY, HRM & ACCENT COLOR CHECKS PASSED.")
    }
}
