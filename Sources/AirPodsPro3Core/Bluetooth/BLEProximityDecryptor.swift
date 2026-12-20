import CommonCrypto
import Foundation

public struct DecryptedBLEBatteryState: Sendable, Equatable {
    public let modelID: UInt16          // e.g. 0x2027, 0x2028, or 0x2029 for AirPods Pro 3
    public let isCaseOnlyBeacon: Bool   // True if subType == 0x06 (U2 Case closed-lid beacon)
    public let isLeftPrimaryBud: Bool   // True if the Primary audio bud is Left (`bit5 XOR bit6`)
    public let leftBattery: Int         // 0...100 or -1
    public let rightBattery: Int        // 0...100 or -1
    public let caseBattery: Int         // 0...100 or -1
    public let isLeftCharging: Bool
    public let isRightCharging: Bool
    public let isCaseCharging: Bool
    public let isLeftPausedAt80: Bool
    public let isRightPausedAt80: Bool
    public let isCasePausedAt80: Bool
    public let isLeftInEar: Bool
    public let isRightInEar: Bool
    public let isLeftInCase: Bool
    public let isRightInCase: Bool
    public let isLidOpen: Bool
    public let isHighPrecision: Bool    // True for 1% decrypted telemetry, false for 10% unencrypted nibbles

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
        isLeftPausedAt80: Bool = false,
        isRightPausedAt80: Bool = false,
        isCasePausedAt80: Bool = false,
        isLeftInEar: Bool,
        isRightInEar: Bool,
        isLeftInCase: Bool = false,
        isRightInCase: Bool = false,
        isLidOpen: Bool,
        isHighPrecision: Bool = true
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
        self.isLeftPausedAt80 = isLeftPausedAt80
        self.isRightPausedAt80 = isRightPausedAt80
        self.isCasePausedAt80 = isCasePausedAt80
        self.isLeftInEar = isLeftInEar
        self.isRightInEar = isRightInEar
        self.isLeftInCase = isLeftInCase
        self.isRightInCase = isRightInCase
        self.isLidOpen = isLidOpen
        self.isHighPrecision = isHighPrecision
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
    ///
    /// - Parameters:
    ///   - manufacturerData: Raw manufacturer data (with or without leading `0x4C 0x00` Apple Company ID).
    ///   - encKey: Optional 16-byte AES-128-ECB key obtained from Magic Cloud keys (AACP `0x30`).
    ///   - isAlreadyDecrypted: Must be `true` ONLY when `manufacturerData` came from `bluetoothd`'s
    ///     already-decrypted `AMfD` log output. For raw over-the-air CoreBluetooth packets, keep `false`
    ///     so encrypted ciphertext bytes are never misinterpreted as plaintext battery levels.
    public static func parseProximityAdvertisement(
        manufacturerData: Data,
        encKey: Data?,
        isAlreadyDecrypted: Bool = false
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
            // In `07 11 06 <16 bytes>`, the ENTIRE 16-byte payload starting at `bytes[3]`
            // (including modelID `29 20`, flags, and battery bytes) is AES-128 encrypted over the air.
            // Never parse raw ciphertext without either `isAlreadyDecrypted == true` (from bluetoothd)
            // or an explicit `encKey` decryption.
            if isAlreadyDecrypted {
                return parseDecryptedCaseBeacon(payload: Array(bytes[3...]))
            }
            if let encKey, bytes.count >= 19 {
                let cipherBlock = Data(bytes[3..<19])
                if let decrypted = aes128ECB(block: cipherBlock, key: encKey, encrypt: false) {
                    return parseDecryptedCaseBeacon(payload: [UInt8](decrypted))
                }
            }
            return nil
        }

        guard subType == 0x01 else { return nil }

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

        // 1. If already decrypted by `bluetoothd`, parse the plaintext 1% telemetry block (`bytes[11...]`).
        if isAlreadyDecrypted && bytes.count >= 15 {
            if let decoded = parseDecryptedProximityBlock(
                Array(bytes[11...]),
                headerFlagByte: bytes[10],
                modelID: modelID,
                isPacketLeftFirst: isPacketLeftFirst,
                isLeftPrimaryBud: isLeftPrimaryBud,
                rawLeftInEar: rawLeftInEar,
                rawRightInEar: rawRightInEar,
                isLidOpen: isLidOpen
            ) {
                return decoded
            }
        }

        // 2. If we have an explicit AES-128-ECB `encKey`, decrypt the 16-byte block (`bytes[11..<27]`).
        if !isAlreadyDecrypted, let encKey, bytes.count >= 27 {
            let cipherBlock = Data(bytes[11..<27])
            if let decrypted = aes128ECB(block: cipherBlock, key: encKey, encrypt: false),
               let decoded = parseDecryptedProximityBlock(
                   [UInt8](decrypted),
                   headerFlagByte: bytes[10],
                   modelID: modelID,
                   isPacketLeftFirst: isPacketLeftFirst,
                   isLeftPrimaryBud: isLeftPrimaryBud,
                   rawLeftInEar: rawLeftInEar,
                   rawRightInEar: rawRightInEar,
                   isLidOpen: isLidOpen
               ) {
                return decoded
            }
        }

        // 3. Fallback: unencrypted 10% nibbles from header bytes 6 & 7 (`isHighPrecision = false`).
        // Low nibble of podsByte is firstPod; High nibble is secondPod.
        let firstNibble = Int(podsByte & 0x0F)
        let secondNibble = Int((podsByte >> 4) & 0x0F)
        let caseNibble = Int(flagsCaseByte & 0x0F)
        let chargeFlags = (flagsCaseByte >> 4) & 0x0F

        let firstPct = firstNibble <= 10 ? min(100, firstNibble * 10) : -1
        let secondPct = secondNibble <= 10 ? min(100, secondNibble * 10) : -1
        let casePct = caseNibble <= 10 ? min(100, caseNibble * 10) : -1

        let firstDocked = (chargeFlags & 0x01) != 0
        let secondDocked = (chargeFlags & 0x02) != 0
        let casePlugged = (chargeFlags & 0x04) != 0

        let firstChg = firstDocked && firstPct >= 0 && firstPct < 100
        let secondChg = secondDocked && secondPct >= 0 && secondPct < 100
        let caseChg = casePlugged && casePct >= 0 && casePct < 100

        let leftChg = isPacketLeftFirst ? firstChg : secondChg
        let rightChg = isPacketLeftFirst ? secondChg : firstChg
        let leftDocked = isPacketLeftFirst ? firstDocked : secondDocked
        let rightDocked = isPacketLeftFirst ? secondDocked : firstDocked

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
            isLeftPausedAt80: false,
            isRightPausedAt80: false,
            isCasePausedAt80: false,
            isLeftInEar: leftDocked ? false : rawLeftInEar,
            isRightInEar: rightDocked ? false : rawRightInEar,
            isLeftInCase: leftDocked,
            isRightInCase: rightDocked,
            isLidOpen: isLidOpen,
            isHighPrecision: false
        )
    }

    // MARK: - Decrypted Payload Helpers

    /// Parses a decrypted `subType == 0x06` AccessoryStatus case beacon payload (`<modelID 2B> <flags> <case> <left> <right> ...`).
    private static func parseDecryptedCaseBeacon(payload: [UInt8]) -> DecryptedBLEBatteryState? {
        guard payload.count >= 6 else { return nil }
        let modelID = UInt16(payload[0]) | (UInt16(payload[1]) << 8)
        guard AirPodsPro3Hardware.isAirPodsPro3(productID: modelID) else { return nil }

        let flags = payload[2]
        // In AccessoryStatus (`0x06`), `bytes[5]` encodes:
        // - bits 0..2 (`0x07`): `asLO` (lid open counter)
        // - bit  3    (`0x08`): `asFl` bit 0 (`LidClosed`: 1 = closed, 0 = open)
        // - bit  4    (`0x10`): `asFl` bit 1 (`NeedsCnx`)
        // - bit  5    (`0x20`): `asFl` bit 2 (`Sound`)
        // - bit  6    (`0x40`): optimized / charge-hold flag
        let isLidOpen = (flags & 0x08) == 0

        let caseRaw = payload[3]
        let leftRaw = payload[4]
        let rightRaw = payload[5]

        // Strict validation: every battery byte must be either 0xFF (absent) or have low 7 bits <= 100.
        // Rejects accidental ciphertext matches where one or more bytes fall in 101...126.
        func isValidBatteryByte(_ raw: UInt8) -> Bool {
            raw == 0xFF || (raw & 0x7F) == 0x7F || (raw & 0x7F) <= 100
        }
        guard isValidBatteryByte(caseRaw),
              isValidBatteryByte(leftRaw),
              isValidBatteryByte(rightRaw) else {
            return nil
        }

        let casePct = (caseRaw != 0xFF && (caseRaw & 0x7F) <= 100) ? Int(caseRaw & 0x7F) : -1
        let leftPct = (leftRaw != 0xFF && (leftRaw & 0x7F) <= 100) ? Int(leftRaw & 0x7F) : -1
        let rightPct = (rightRaw != 0xFF && (rightRaw & 0x7F) <= 100) ? Int(rightRaw & 0x7F) : -1

        guard casePct >= 0 || leftPct >= 0 || rightPct >= 0 else { return nil }

        let isOptimizedHoldFlag = (flags & 0x40) != 0
        let caseBit7 = (caseRaw & 0x80) != 0
        let leftBit7 = (leftRaw & 0x80) != 0
        let rightBit7 = (rightRaw & 0x80) != 0

        // Any bud present in a `0x2029` case beacon (`pct >= 0`) is physically docked in the case.
        // If the case has power and a docked bud is held at ~80% either with the optimized-hold flag
        // or with its charging bit cleared, Optimized Battery Charging is holding it at 80%.
        let caseHasPower = (casePct >= 10) || caseBit7

        let isCasePausedAt80 = (casePct >= 0 && (78...82).contains(casePct)) && caseBit7 && isOptimizedHoldFlag
        let isLeftPausedAt80 = (leftPct >= 0 && (78...82).contains(leftPct))
            && ((isOptimizedHoldFlag && leftBit7) || (!leftBit7 && caseHasPower))
        let isRightPausedAt80 = (rightPct >= 0 && (78...82).contains(rightPct))
            && ((isOptimizedHoldFlag && rightBit7) || (!rightBit7 && caseHasPower))

        let caseChg = (casePct >= 0 && casePct < 100) && caseBit7 && !isCasePausedAt80
        let leftChg = (leftPct >= 0 && leftPct < 100) && leftBit7 && !isLeftPausedAt80
        let rightChg = (rightPct >= 0 && rightPct < 100) && rightBit7 && !isRightPausedAt80

        return DecryptedBLEBatteryState(
            modelID: modelID,
            isCaseOnlyBeacon: true,
            leftBattery: leftPct,
            rightBattery: rightPct,
            caseBattery: casePct,
            isLeftCharging: leftChg,
            isRightCharging: rightChg,
            isCaseCharging: caseChg,
            isLeftPausedAt80: isLeftPausedAt80,
            isRightPausedAt80: isRightPausedAt80,
            isCasePausedAt80: isCasePausedAt80,
            isLeftInEar: false,
            isRightInEar: false,
            isLeftInCase: leftPct >= 0,
            isRightInCase: rightPct >= 0,
            isLidOpen: isLidOpen,
            isHighPrecision: true
        )
    }

    /// Parses the decrypted 16-byte telemetry block (`bytes[11...]`) of a `subType == 0x01` Proximity Pairing packet.
    private static func parseDecryptedProximityBlock(
        _ dec: [UInt8],
        headerFlagByte: UInt8,
        modelID: UInt16,
        isPacketLeftFirst: Bool,
        isLeftPrimaryBud: Bool,
        rawLeftInEar: Bool,
        rawRightInEar: Bool,
        isLidOpen: Bool
    ) -> DecryptedBLEBatteryState? {
        // Valid decrypted AirPods Pro 3 blocks echo `bytes[10]` in `dec[0] & 0x3F`
        // (e.g. `05 05`, `09 09`, or `04 44` where bit 0x40 indicates charge complete / 80% optimized hold).
        guard dec.count >= 4,
              headerFlagByte != 0,
              (dec[0] & 0x3F) == headerFlagByte else {
            return nil
        }

        let isChargeCompleteOrPaused = (dec[0] & 0x40) != 0
        let firstPodRaw = dec[1]
        let secondPodRaw = dec[2]
        let caseRaw = dec[3]

        func isValidBatteryByte(_ raw: UInt8) -> Bool {
            raw == 0xFF || (raw & 0x7F) == 0x7F || (raw & 0x7F) <= 100
        }
        guard isValidBatteryByte(firstPodRaw),
              isValidBatteryByte(secondPodRaw),
              isValidBatteryByte(caseRaw) else {
            return nil
        }

        let firstPct = (firstPodRaw != 0xFF && (firstPodRaw & 0x7F) <= 100) ? Int(firstPodRaw & 0x7F) : -1
        let secondPct = (secondPodRaw != 0xFF && (secondPodRaw & 0x7F) <= 100) ? Int(secondPodRaw & 0x7F) : -1
        let casePct = (caseRaw != 0xFF && (caseRaw & 0x7F) <= 100) ? Int(caseRaw & 0x7F) : -1

        guard firstPct >= 0 || secondPct >= 0 else { return nil }

        let firstDocked = (firstPodRaw & 0x80) != 0
        let secondDocked = (secondPodRaw & 0x80) != 0
        let casePlugged = (caseRaw & 0x80) != 0

        let firstPaused80 = firstDocked && isChargeCompleteOrPaused && (78...82).contains(firstPct)
        let secondPaused80 = secondDocked && isChargeCompleteOrPaused && (78...82).contains(secondPct)
        let casePaused80 = casePlugged && isChargeCompleteOrPaused && (78...82).contains(casePct)

        let firstChg = firstDocked && firstPct >= 0 && firstPct < 100 && !isChargeCompleteOrPaused
        let secondChg = secondDocked && secondPct >= 0 && secondPct < 100 && !isChargeCompleteOrPaused
        let caseChg = casePlugged && casePct >= 0 && casePct < 100 && !casePaused80

        let leftPct = isPacketLeftFirst ? firstPct : secondPct
        let rightPct = isPacketLeftFirst ? secondPct : firstPct
        let leftChg = isPacketLeftFirst ? firstChg : secondChg
        let rightChg = isPacketLeftFirst ? secondChg : firstChg
        let leftDocked = isPacketLeftFirst ? firstDocked : secondDocked
        let rightDocked = isPacketLeftFirst ? secondDocked : firstDocked
        let leftPaused80 = isPacketLeftFirst ? firstPaused80 : secondPaused80
        let rightPaused80 = isPacketLeftFirst ? secondPaused80 : firstPaused80

        return DecryptedBLEBatteryState(
            modelID: modelID,
            isCaseOnlyBeacon: false,
            isLeftPrimaryBud: isLeftPrimaryBud,
            leftBattery: leftPct,
            rightBattery: rightPct,
            caseBattery: casePct,
            isLeftCharging: leftChg,
            isRightCharging: rightChg,
            isCaseCharging: caseChg,
            isLeftPausedAt80: leftPaused80,
            isRightPausedAt80: rightPaused80,
            isCasePausedAt80: casePaused80,
            isLeftInEar: leftDocked ? false : rawLeftInEar,
            isRightInEar: rightDocked ? false : rawRightInEar,
            isLeftInCase: leftDocked,
            isRightInCase: rightDocked,
            isLidOpen: isLidOpen,
            isHighPrecision: true
        )
    }
}
