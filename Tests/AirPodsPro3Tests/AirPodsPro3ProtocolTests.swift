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

        let p1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktLeftPrimary, encKey: nil)!
        let p2 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktLeftPrimaryAlt, encKey: nil)!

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

        let r1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktRightPrimary, encKey: nil)!
        let r2 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: pktRightPrimaryAlt, encKey: nil)!

        check(r1.isLeftPrimaryBud == false && r2.isLeftPrimaryBud == false, "Both alternating BLE packets must agree Right is Primary")
        check(r1.isLeftInEar == false && r1.isRightInEar == true, "Right-primary packet 1 must report Right in ear, Left out")
        check(r2.isLeftInEar == false && r2.isRightInEar == true, "Right-primary packet 2 must report Right in ear, Left out (no spazzing)")
        check(r1.leftBattery == 91 && r1.isLeftCharging == true, "Left bud must be 91% charging")
        check(r1.rightBattery == 100 && r1.isRightCharging == false, "Right bud must be 100% not charging")
        check(r1.caseBattery == 68 && r1.isCaseCharging == false, "Case must be 68% not charging")
        check(r1 == r2, "Both Right-primary BLE packets must decode to identical state")

        // 3. Test One-Bud-In-Case + One-Bud-In-Ear Automatic Split Widget Ring Logic
        let state = AirPodsPro3State(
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

        // 5. Test Inverted 0x2E AutoANCStrength Wire Encoding (UI 100% Quietest -> Wire 0; UI 0% More Sound -> Wire 100)
        let quietestPkt = AACPPacketBuilder.setAdaptiveANCStrength(100)
        let loudestPkt = AACPPacketBuilder.setAdaptiveANCStrength(0)
        check(quietestPkt[6] == 0x2E && quietestPkt[7] == 0, "UI 100% Adaptive must encode wire byte 0 (quietest)")
        check(loudestPkt[6] == 0x2E && loudestPkt[7] == 100, "UI 0% Adaptive must encode wire byte 100 (most ambient sound)")

        // 6. Test AirPods Pro 3 U2 Case (`0x2029`) Closed-Lid `subType 0x06` Beacon (`4C 00 07 11 06 29 20 09 C0 CC FF ...`)
        let closedCasePkt = Data([
            0x4C, 0x00, 0x07, 0x11, 0x06, 0x29, 0x20, 0x09,
            0xC0, // Case: 0x80 | 64% (Charging)
            0xCC, // Left in case: 0x80 | 76% (Charging)
            0xFF, // Right not in case
            0x5B, 0x02, 0x00, 0x00, 0x00, 0x00, 0xEA, 0x1A, 0x0A, 0x00
        ])
        let c1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: closedCasePkt, encKey: nil)!
        check(c1.modelID == 0x2029 && c1.isCaseOnlyBeacon == true, "Expected 0x2029 closed-lid U2 case beacon")
        check(c1.caseBattery == 64 && c1.isCaseCharging == true, "Expected Case 64% charging")
        check(c1.leftBattery == 76 && c1.isLeftCharging == true, "Expected Left bud in case 76% charging")
        check(c1.rightBattery == -1 && c1.isLidOpen == false, "Expected Right bud absent (-1) and lid closed")

        // 7. Test 100% Full Charge (`04 44 E4 E4 64` & `0x2029` `0E E4 E4 E4`) Does NOT Report as Charging
        let fullBudsInCasePkt = Data([
            0x4C, 0x00, 0x07, 0x19, 0x01, 0x27, 0x20, 0x34,
            0xAA, 0xBA, 0x3B, 0x00, 0x04, 0x44,
            0xE4, 0xE4, 0x64,
            0x97, 0xA4, 0xF7, 0xB0, 0x31, 0x96, 0x06, 0x12, 0x77, 0xD0, 0x9A, 0x66
        ])
        let f1 = BLEProximityDecryptor.parseProximityAdvertisement(manufacturerData: fullBudsInCasePkt, encKey: nil)!
        check(f1.leftBattery == 100 && f1.rightBattery == 100 && f1.caseBattery == 100, "Expected 100% on L, R, and Case")
        check(f1.isLeftCharging == false && f1.isRightCharging == false && f1.isCaseCharging == false, "100% full buds/case must not show as charging")

        print("ALL \(passed) SEQUOIAPODS TELEMETRY, IN-EAR & WIDGET CHECKS PASSED.")
    }
}
