import CommonCrypto
import Foundation

public struct DecryptedBLEBatteryState: Sendable, Equatable {
    public let modelID: UInt16          // e.g. 0x2027 or 0x2028 for AirPods Pro 3
    public let isCaseOnlyBeacon: Bool   // True if subType == 0x06 (U2 Case closed-lid beacon)
    public let isLeftPrimaryBud: Bool   // True if the Primary audio bud is Left (`bit5 XOR bit6`)
    public let leftBattery: Int         // 0...100 or -1
    public let rightBattery: Int        // 0...100 or -1
    public let caseBattery: Int         // 0...100 or -1
    public let isLeftCharging: Bool
    public let isRightCharging: Bool
    public let isCaseCharging: Bool
    public let isLeftInEar: Bool
    public let isRightInEar: Bool
    public let isLidOpen: Bool

    public init(
        modelID: UInt16,
        isCaseOnlyBeacon: Bool,
        isLeftPrimaryBud: Bool = true,
        leftBattery: Int,
        rightBattery: Int,
        caseBattery: Int,
        isLeftCharging: Bool,
        isRightCharging: Bool,
        isCaseCharging: Bool,
        isLeftInEar: Bool,
        isRightInEar: Bool,
        isLidOpen: Bool
    ) {
        self.modelID = modelID
        self.isCaseOnlyBeacon = isCaseOnlyBeacon
        self.isLeftPrimaryBud = isLeftPrimaryBud
        self.leftBattery = leftBattery
        self.rightBattery = rightBattery
        self.caseBattery = caseBattery
        self.isLeftCharging = isLeftCharging
        self.isRightCharging = isRightCharging
        self.isCaseCharging = isCaseCharging
        self.isLeftInEar = isLeftInEar
        self.isRightInEar = isRightInEar
        self.isLidOpen = isLidOpen
    }
}

public enum BLEProximityDecryptor {
    /// Performs a single 16-byte block AES-128-ECB operation via CommonCrypto.
    public static func aes128ECB(block: Data, key: Data, encrypt: Bool) -> Data? {
        guard block.count == kCCBlockSizeAES128, key.count == kCCKeySizeAES128 else {
            return nil
        }
        var outBuffer = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLength: size_t = 0

        let status = block.withUnsafeBytes { blockPtr in
            key.withUnsafeBytes { keyPtr in
                CCCrypt(
                    CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    blockPtr.baseAddress,
                    kCCBlockSizeAES128,
                    &outBuffer,
                    outBuffer.count,
                    &outLength
                )
            }
        }

        guard status == kCCSuccess, outLength == kCCBlockSizeAES128 else {
            return nil
        }
        return Data(outBuffer)
    }

    /// Resolves a Bluetooth LE Resolvable Private Address (RPA) against the 16-byte Identity Resolving Key (`IRK`)
    /// obtained from AirPods Pro 3 over AACP opcode `0x30`.
    public static func verifyRPA(macAddress: String, irk: Data) -> Bool {
        guard irk.count == 16 else { return false }
        let parts = macAddress
            .replacingOccurrences(of: "-", with: ":")
            .split(separator: ":")
            .compactMap { UInt8($0, radix: 16) }
        guard parts.count == 6 else { return false }

        guard (parts[0] & 0xC0) == 0x40 else { return false }

        let prand = Array(parts[0..<3])
        let expectedHash = Array(parts[3..<6])

        var padded = [UInt8](repeating: 0, count: 16)
        padded[13] = prand[0]
        padded[14] = prand[1]
        padded[15] = prand[2]

        let reversedIRK = Data(irk.reversed())
        guard let encrypted = aes128ECB(block: Data(padded), key: reversedIRK, encrypt: true) else {
            return false
        }
        let encryptedBytes = [UInt8](encrypted)
        return Array(encryptedBytes[13..<16]) == expectedHash
    }

    /// Parses an Apple Continuity `0x07` Proximity Pairing / Case BLE advertisement.
    public static func parseProximityAdvertisement(
        manufacturerData: Data,
        encKey: Data?
    ) -> DecryptedBLEBatteryState? {
        var bytes = [UInt8](manufacturerData)

        // Strip leading 2-byte Apple Company ID (0x4C 0x00) if present in CoreBluetooth payload
        if bytes.count >= 2 && bytes[0] == 0x4C && bytes[1] == 0x00 {
            bytes.removeFirst(2)
        }

        // Continuity Proximity Pairing type is 0x07
        guard bytes.count >= 11, bytes[0] == 0x07 else { return nil }

        let subType = bytes[2] // 0x01 = Full Proximity Pairing, 0x06 = Independent Case Beacon (APP3 A3122)

        if subType == 0x06 {
            let modelID = UInt16(bytes[3]) | (UInt16(bytes[4]) << 8)
            let flags = bytes[5]
            let isLidOpen = (flags & 0x01) == 0

            // Plaintext / bluetoothd-decrypted `07 11 06 29 20 <flags> <case_raw> <left_raw> <right_raw> ...`
            if bytes.count >= 9 {
                let caseRaw = bytes[6]
                let leftRaw = bytes[7]
                let rightRaw = bytes[8]

                let casePct = (caseRaw != 0xFF && (caseRaw & 0x7F) <= 100) ? Int(caseRaw & 0x7F) : -1
                let leftPct = (leftRaw != 0xFF && (leftRaw & 0x7F) <= 100) ? Int(leftRaw & 0x7F) : -1
                let rightPct = (rightRaw != 0xFF && (rightRaw & 0x7F) <= 100) ? Int(rightRaw & 0x7F) : -1

                let isOptimizedHold = (flags & 0x40) != 0
                let caseChg = (casePct >= 0 && casePct < 100) && ((caseRaw & 0x80) != 0) && !(isOptimizedHold && casePct == 80)
                let leftChg = (leftPct >= 0 && leftPct < 100) && ((leftRaw & 0x80) != 0) && !(isOptimizedHold && leftPct == 80)
                let rightChg = (rightPct >= 0 && rightPct < 100) && ((rightRaw & 0x80) != 0) && !(isOptimizedHold && rightPct == 80)

                if casePct >= 0 || leftPct >= 0 || rightPct >= 0 {
                    return DecryptedBLEBatteryState(
                        modelID: modelID,
                        isCaseOnlyBeacon: true,
                        leftBattery: leftPct,
                        rightBattery: rightPct,
                        caseBattery: casePct,
                        isLeftCharging: leftChg,
                        isRightCharging: rightChg,
                        isCaseCharging: caseChg,
                        isLeftInEar: false,
                        isRightInEar: false,
                        isLidOpen: isLidOpen
                    )
                }
            }

            if let encKey, bytes.count >= 20 {
                let cipherBlock = Data(bytes.suffix(16))
                if let decrypted = aes128ECB(block: cipherBlock, key: encKey, encrypt: false) {
                    let dec = [UInt8](decrypted)
                    let rawCase = dec[0]
                    let casePct = Int(rawCase & 0x7F)
                    let isCaseChg = (rawCase & 0x80) != 0
                    return DecryptedBLEBatteryState(
                        modelID: modelID,
                        isCaseOnlyBeacon: true,
                        leftBattery: -1,
                        rightBattery: -1,
                        caseBattery: casePct <= 100 ? casePct : -1,
                        isLeftCharging: false,
                        isRightCharging: false,
                        isCaseCharging: isCaseChg,
                        isLeftInEar: false,
                        isRightInEar: false,
                        isLidOpen: isLidOpen
                    )
                }
            }
            return nil
        }

        let modelID = UInt16(bytes[3]) | (UInt16(bytes[4]) << 8)
        let statusByte = bytes[5]
        let podsByte = bytes[6]
        let flagsCaseByte = bytes[7]
        let lidByte = bytes[8]

        // Bit 5 (0x20) indicates whether this packet's battery fields are ordered [Left, Right] (`true`) or [Right, Left] (`false`).
        let isPacketLeftFirst = (statusByte & 0x20) != 0
        // Bit 6 (0x40) indicates whether this packet was transmitted by the Secondary bud (`true`) or Primary bud (`false`).
        let isPacketFromSecondaryBud = (statusByte & 0x40) != 0
        // Therefore, whether Left is the Primary bud overall is invariant across both buds' BLE packets (`bit5 XOR bit6`):
        let isLeftPrimaryBud = (isPacketLeftFirst != isPacketFromSecondaryBud)

        // Lower nibble of statusByte:
        // Bit 1 (0x02) = Primary bud in ear; Bit 3 (0x08) = Secondary bud in ear
        let primaryInEar = (statusByte & 0x02) != 0
        let secondaryInEar = (statusByte & 0x08) != 0
        let rawLeftInEar = isLeftPrimaryBud ? primaryInEar : secondaryInEar
        let rawRightInEar = isLeftPrimaryBud ? secondaryInEar : primaryInEar
        let isLidOpen = (lidByte & 0x08) == 0

        // 1. If we have an explicit AES-128-ECB `encKey`, decrypt the 16-byte block
        if let encKey, bytes.count >= 27 {
            let cipherBlock = Data(bytes.suffix(16))
            if let decrypted = aes128ECB(block: cipherBlock, key: encKey, encrypt: false) {
                let dec = [UInt8](decrypted)
                let firstPodRaw = dec[1]
                let secondPodRaw = dec[2]
                let caseRaw = dec[3]

                let firstPct = Int(firstPodRaw & 0x7F)
                let secondPct = Int(secondPodRaw & 0x7F)
                let casePct = Int(caseRaw & 0x7F)

                let firstChg = (firstPodRaw & 0x80) != 0
                let secondChg = (secondPodRaw & 0x80) != 0
                let caseChg = (caseRaw & 0x80) != 0

                if firstPct <= 100 || secondPct <= 100 {
                    let leftPct = (isPacketLeftFirst ? firstPct : secondPct) <= 100 ? (isPacketLeftFirst ? firstPct : secondPct) : -1
                    let rightPct = (isPacketLeftFirst ? secondPct : firstPct) <= 100 ? (isPacketLeftFirst ? secondPct : firstPct) : -1
                    let validCasePct = casePct <= 100 ? casePct : -1
                    let leftChg = isPacketLeftFirst ? firstChg : secondChg
                    let rightChg = isPacketLeftFirst ? secondChg : firstChg

                    return DecryptedBLEBatteryState(
                        modelID: modelID,
                        isCaseOnlyBeacon: false,
                        isLeftPrimaryBud: isLeftPrimaryBud,
                        leftBattery: leftPct,
                        rightBattery: rightPct,
                        caseBattery: validCasePct,
                        isLeftCharging: leftChg,
                        isRightCharging: rightChg,
                        isCaseCharging: caseChg,
                        isLeftInEar: leftChg ? false : rawLeftInEar,
                        isRightInEar: rightChg ? false : rawRightInEar,
                        isLidOpen: isLidOpen
                    )
                }
            }
        }

        // 2. AirPods Pro 3 (`0x2027` / `0x2028`) plaintext 1% telemetry block when connected
        // (`bytes[10] == (bytes[11] & 0x3F)`, e.g. `05 05`, `09 09`, or `04 44` where bit 0x40 indicates charge complete / 80% optimized hold)
        if bytes.count >= 15 && bytes[10] != 0 && (bytes[10] == (bytes[11] & 0x3F)) {
            let isChargeCompleteOrPaused = (bytes[11] & 0x40) != 0
            let firstPodRaw = bytes[12]
            let secondPodRaw = bytes[13]
            let caseRaw = bytes[14]

            let firstPct = Int(firstPodRaw & 0x7F)
            let secondPct = Int(secondPodRaw & 0x7F)
            let casePct = Int(caseRaw & 0x7F)

            let firstDocked = (firstPodRaw & 0x80) != 0
            let secondDocked = (secondPodRaw & 0x80) != 0
            let casePlugged = (caseRaw & 0x80) != 0

            let firstChg = firstDocked && firstPct < 100 && !isChargeCompleteOrPaused
            let secondChg = secondDocked && secondPct < 100 && !isChargeCompleteOrPaused
            let caseChg = casePlugged && casePct < 100 && !(isChargeCompleteOrPaused && casePct == 80)

            if firstPct <= 100 || secondPct <= 100 {
                let leftPct = (isPacketLeftFirst ? firstPct : secondPct) <= 100 ? (isPacketLeftFirst ? firstPct : secondPct) : -1
                let rightPct = (isPacketLeftFirst ? secondPct : firstPct) <= 100 ? (isPacketLeftFirst ? secondPct : firstPct) : -1
                let validCasePct = casePct <= 100 ? casePct : -1
                let leftChg = isPacketLeftFirst ? firstChg : secondChg
                let rightChg = isPacketLeftFirst ? secondChg : firstChg
                let leftDocked = isPacketLeftFirst ? firstDocked : secondDocked
                let rightDocked = isPacketLeftFirst ? secondDocked : firstDocked

                return DecryptedBLEBatteryState(
                    modelID: modelID,
                    isCaseOnlyBeacon: false,
                    isLeftPrimaryBud: isLeftPrimaryBud,
                    leftBattery: leftPct,
                    rightBattery: rightPct,
                    caseBattery: validCasePct,
                    isLeftCharging: leftChg,
                    isRightCharging: rightChg,
                    isCaseCharging: caseChg,
                    isLeftInEar: leftDocked ? false : rawLeftInEar,
                    isRightInEar: rightDocked ? false : rawRightInEar,
                    isLidOpen: isLidOpen
                )
            }
        }

        // 3. Fallback: unencrypted 10% nibbles from header bytes 6 & 7
        // Low nibble of podsByte is firstPod; High nibble is secondPod
        let firstNibble = Int(podsByte & 0x0F)
        let secondNibble = Int((podsByte >> 4) & 0x0F)
        let caseNibble = Int(flagsCaseByte & 0x0F)
        let chargeFlags = (flagsCaseByte >> 4) & 0x0F

        let firstPct = firstNibble <= 10 ? min(100, firstNibble * 10) : -1
        let secondPct = secondNibble <= 10 ? min(100, secondNibble * 10) : -1
        let casePct = caseNibble <= 10 ? min(100, caseNibble * 10) : -1

        let firstChg = (chargeFlags & 0x01) != 0
        let secondChg = (chargeFlags & 0x02) != 0
        let caseChg = (chargeFlags & 0x04) != 0
        let leftChg = isPacketLeftFirst ? firstChg : secondChg
        let rightChg = isPacketLeftFirst ? secondChg : firstChg

        return DecryptedBLEBatteryState(
            modelID: modelID,
            isCaseOnlyBeacon: false,
            isLeftPrimaryBud: isLeftPrimaryBud,
            leftBattery: isPacketLeftFirst ? firstPct : secondPct,
            rightBattery: isPacketLeftFirst ? secondPct : firstPct,
            caseBattery: casePct,
            isLeftCharging: leftChg,
            isRightCharging: rightChg,
            isCaseCharging: caseChg,
            isLeftInEar: leftChg ? false : rawLeftInEar,
            isRightInEar: rightChg ? false : rawRightInEar,
            isLidOpen: isLidOpen
        )
    }
}
