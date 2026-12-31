import Darwin
import Foundation
import IOKit.ps
import WidgetKit

public final class SharedBatteryStore: @unchecked Sendable {
    public static let shared = SharedBatteryStore()

    public static let appGroupIdentifier = "group.com.saku.AirPodsPro3Sequoia"
    public static let widgetKind = "AirPodsPro3BatteriesWidget"
    private static let stateDefaultsKey = "airpods_pro_3_sequoia_state_v2"
    private static let magicKeysIRKKey = "airpods_pro_3_irk_v1"
    private static let magicKeysEncKey = "airpods_pro_3_enckey_v1"

    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()

    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    private var realUserHomeDirectory: String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    private var sharedDirectoryURL: URL {
        let dir = URL(fileURLWithPath: realUserHomeDirectory)
            .appendingPathComponent("Library/Application Support/AirPodsPro3Sequoia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public var sharedStateFileURL: URL {
        sharedDirectoryURL.appendingPathComponent("state.json")
    }

    private var lastCaseBatteryFileURL: URL {
        sharedDirectoryURL.appendingPathComponent("last_case_battery.txt")
    }

    private var lastLeftBatteryFileURL: URL {
        sharedDirectoryURL.appendingPathComponent("last_left_battery.txt")
    }

    private var lastRightBatteryFileURL: URL {
        sharedDirectoryURL.appendingPathComponent("last_right_battery.txt")
    }

    public func saveLastCaseBattery(_ pct: Int) {
        guard (0...100).contains(pct) else { return }
        try? "\(pct)".data(using: .utf8)?.write(to: lastCaseBatteryFileURL, options: .atomic)
        UserDefaults.standard.set(pct, forKey: "sequoiapods_last_case_battery_v1")
    }

    public func loadLastCaseBattery() -> Int {
        if let str = try? String(contentsOf: lastCaseBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (0...100).contains(val) {
            return val
        }
        if let num = UserDefaults.standard.object(forKey: "sequoiapods_last_case_battery_v1") as? Int,
           (0...100).contains(num) {
            return num
        }
        return -1
    }

    public func saveLastBudBattery(left: Int? = nil, right: Int? = nil) {
        if let left, (0...100).contains(left) {
            try? "\(left)".data(using: .utf8)?.write(to: lastLeftBatteryFileURL, options: .atomic)
        }
        if let right, (0...100).contains(right) {
            try? "\(right)".data(using: .utf8)?.write(to: lastRightBatteryFileURL, options: .atomic)
        }
    }

    public func loadLastLeftBattery() -> Int {
        if let str = try? String(contentsOf: lastLeftBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (0...100).contains(val) {
            return val
        }
        return -1
    }

    public func loadLastRightBattery() -> Int {
        if let str = try? String(contentsOf: lastRightBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (0...100).contains(val) {
            return val
        }
        return -1
    }

    private init() {}

    // MARK: - Save & Load State

    public func saveState(_ state: AirPodsPro3State, reloadWidget: Bool = true) {
        var mutable = state
        // Overlay live host Mac battery without clobbering already-merged L2CAP/BLE accessory state.
        Self.applyLiveIOKitPowerSources(to: &mutable, includeAccessories: false, persistLastKnown: false)
        mutable.lastUpdated = Date()

        guard let data = try? encoder.encode(mutable) else { return }

        // Write only to ~/Library/Application Support/AirPodsPro3Sequoia/state.json and UserDefaults.standard
        // (Never touch ~/Library/Containers/ or ~/Library/Group Containers/, which triggers TCC "access data from other apps"!)
        try? data.write(to: sharedStateFileURL, options: .atomic)
        UserDefaults.standard.set(data, forKey: Self.stateDefaultsKey)

        if reloadWidget {
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
        }
    }

    /// Reads the latest state and overlays live kernel IOKit power sources (`IOPSCopyPowerSourcesByType(0)`)
    /// so the widget always reflects up-to-the-second battery percentages and connection state.
    public func loadCachedStateOnly() -> AirPodsPro3State {
        return loadState(persistLastKnown: false)
    }

    public func loadState(persistLastKnown: Bool = true) -> AirPodsPro3State {
        // 1. Try App Support JSON file
        if let data = try? Data(contentsOf: sharedStateFileURL),
           var decoded = try? decoder.decode(AirPodsPro3State.self, from: data) {
            decoded.migrateLegacyPPELimit()
            Self.applyLiveIOKitPowerSources(to: &decoded, includeAccessories: true, persistLastKnown: persistLastKnown)
            return decoded
        }

        // 2. Try standard UserDefaults
        if let data = UserDefaults.standard.data(forKey: Self.stateDefaultsKey),
           var decoded = try? decoder.decode(AirPodsPro3State.self, from: data) {
            decoded.migrateLegacyPPELimit()
            Self.applyLiveIOKitPowerSources(to: &decoded, includeAccessories: true, persistLastKnown: persistLastKnown)
            return decoded
        }

        // 3. Build live state directly from IOKit power sources
        var fallback = AirPodsPro3State()
        Self.applyLiveIOKitPowerSources(to: &fallback, includeAccessories: true, persistLastKnown: persistLastKnown)
        return fallback
    }

    // MARK: - Persist Magic Cloud Keys (IRK & ENC_KEY)

    public func saveMagicKeys(irk: Data?, encKey: Data?) {
        let defaults = UserDefaults.standard
        if let irk, irk.count == 16 {
            defaults.set(irk, forKey: Self.magicKeysIRKKey)
        }
        if let encKey, encKey.count == 16 {
            defaults.set(encKey, forKey: Self.magicKeysEncKey)
        }
    }

    public func loadMagicKeys() -> (irk: Data?, encKey: Data?) {
        let defaults = UserDefaults.standard
        return (
            irk: defaults.data(forKey: Self.magicKeysIRKKey),
            encKey: defaults.data(forKey: Self.magicKeysEncKey)
        )
    }

    // MARK: - Live Kernel Power Sources (`IOPSCopyPowerSourcesByType(kIOPSSourceAll)`)

    private typealias CopyPowerSourcesByTypeFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    /// Resolved once so periodic polls never repeatedly `dlopen`/`dlsym` IOKit.
    private static let copyPowerSourcesByType: CopyPowerSourcesByTypeFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let sym = dlsym(handle, "IOPSCopyPowerSourcesByType") else {
            return nil
        }
        return unsafeBitCast(sym, to: CopyPowerSourcesByTypeFn.self)
    }()

    /// Reads both the internal MacBook battery AND all connected AirPods Pro 3 (`0x2027`/`0x2028`/`0x2029`)
    /// accessory power sources (`Left`, `Right`, `Case`) directly from `IOPSCopyPowerSourcesByType(0)`.
    /// Returns `true` if at least one AirPods Pro 3 accessory power source is currently active in IOKit.
    @discardableResult
    public static func applyLiveIOKitPowerSources(
        to state: inout AirPodsPro3State,
        includeAccessories: Bool = true,
        persistLastKnown: Bool = true
    ) -> Bool {
        let hostName = Host.current().localizedName ?? "MacBook Pro"
        state.macName = hostName

        let snapshot: CFTypeRef? = {
            if let fn = copyPowerSourcesByType, let allBlob = fn(0)?.takeRetainedValue() {
                return allBlob
            }
            return IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        }()

        guard let snapshot,
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }

        let prevLeft = state.leftBattery
        let prevRight = state.rightBattery
        let prevCase = state.caseBattery
        let prevLeftChg = state.isLeftCharging
        let prevRightChg = state.isRightCharging
        let prevCaseChg = state.isCaseCharging
        let prevLeftPaused = state.isLeftPausedAt80
        let prevRightPaused = state.isRightPausedAt80
        let prevCasePaused = state.isCasePausedAt80

        var foundLeftAccessory = false
        var foundRightAccessory = false
        var foundCaseAccessory = false

        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            let type = desc[kIOPSTypeKey as String] as? String ?? ""
            let current = desc[kIOPSCurrentCapacityKey as String] as? Int ?? 0
            let maxCap = max(1, desc[kIOPSMaxCapacityKey as String] as? Int ?? 100)
            let pct = max(0, min(100, Int((Double(current) / Double(maxCap)) * 100.0)))
            let rawIsCharging = (desc[kIOPSIsChargingKey as String] as? Int ?? 0) != 0
                || (desc[kIOPSIsChargingKey as String] as? Bool == true)
            let powerSourceState = desc[kIOPSPowerSourceStateKey as String] as? String ?? ""
            let isOnACPower = (powerSourceState == (kIOPSACPowerValue as String))
            let optimizedEngaged = (desc["Optimized Battery Charging Engaged"] as? Int ?? 0) != 0
                || (desc["Optimized Battery Charging Engaged"] as? Bool == true)
            let isPausedAt80 = (isOnACPower && !rawIsCharging && (75...85).contains(pct)) || optimizedEngaged
            let isCharging = rawIsCharging && pct < 100 && !isPausedAt80

            if type == (kIOPSInternalBatteryType as String) {
                state.macBattery = pct
                state.isMacCharging = isCharging
                state.isMacOnACPower = isOnACPower
                state.isMacPausedAt80 = isPausedAt80
            } else if includeAccessories && type == "Accessory Source" {
                let pid = desc["Product ID"] as? Int ?? 0
                let name = desc[kIOPSNameKey as String] as? String ?? ""
                let partID = desc["Part Identifier"] as? String ?? ""
                let category = desc["Accessory Category"] as? String ?? ""
                let address = desc["Accessory Identifier"] as? String ?? ""

                // Strictly match AirPods Pro 3 (`0x2027`, `0x2028`, `0x2029`) only —
                // never match legacy AirPods Pro 1/2 or unrelated AirPods by name.
                guard AirPodsPro3Hardware.isAirPodsPro3(productID: pid),
                      let pidU16 = UInt16(exactly: pid) else {
                    continue
                }

                state.productID = pidU16
                if !address.isEmpty {
                    state.macAddress = address
                }
                if !name.isEmpty && name != "AirPods Case" {
                    state.deviceName = name
                }
                state.isConnected = true
                state.isSimulatedHardware = false

                if partID.caseInsensitiveCompare("Left") == .orderedSame {
                    foundLeftAccessory = true
                    let preservedPaused80 = !rawIsCharging && (78...82).contains(pct) && !state.isLeftInEar && prevLeftPaused
                    let effectivePaused80 = isPausedAt80 || preservedPaused80
                    state.leftBattery = pct
                    state.isLeftCharging = isCharging && !effectivePaused80
                    state.isLeftPausedAt80 = effectivePaused80
                    // IOKit does not distinguish "in case at 100%" from "out of case" when not charging;
                    // only promote `isLeftInCase` to `true` when charging/AC/80%-held and let CBClassicPeer / BLE clear it.
                    if state.isLeftCharging || isOnACPower || effectivePaused80 {
                        state.isLeftInCase = true
                        state.isLeftInEar = false
                    }
                    if persistLastKnown {
                        SharedBatteryStore.shared.saveLastBudBattery(left: pct)
                    }
                } else if partID.caseInsensitiveCompare("Right") == .orderedSame {
                    foundRightAccessory = true
                    let preservedPaused80 = !rawIsCharging && (78...82).contains(pct) && !state.isRightInEar && prevRightPaused
                    let effectivePaused80 = isPausedAt80 || preservedPaused80
                    state.rightBattery = pct
                    state.isRightCharging = isCharging && !effectivePaused80
                    state.isRightPausedAt80 = effectivePaused80
                    if state.isRightCharging || isOnACPower || effectivePaused80 {
                        state.isRightInCase = true
                        state.isRightInEar = false
                    }
                    if persistLastKnown {
                        SharedBatteryStore.shared.saveLastBudBattery(right: pct)
                    }
                } else if partID.caseInsensitiveCompare("Case") == .orderedSame
                    || category.localizedCaseInsensitiveContains("Case") {
                    foundCaseAccessory = true
                    let preservedPaused80 = !rawIsCharging && (78...82).contains(pct) && prevCasePaused
                    let effectivePaused80 = isPausedAt80 || preservedPaused80
                    state.caseBattery = pct
                    state.isCaseCharging = isCharging && !effectivePaused80
                    state.isCasePausedAt80 = effectivePaused80
                    state.isCaseBeaconActive = true
                    if persistLastKnown {
                        SharedBatteryStore.shared.saveLastCaseBattery(pct)
                    }
                }
            }
        }

        guard includeAccessories else { return false }

        let foundAnyAccessory = foundLeftAccessory || foundRightAccessory || foundCaseAccessory

        if !foundLeftAccessory {
            state.leftBattery = (0...100).contains(prevLeft)
                ? prevLeft
                : SharedBatteryStore.shared.loadLastLeftBattery()
            state.isLeftPausedAt80 = prevLeftPaused && (78...82).contains(state.leftBattery)
            state.isLeftCharging = prevLeftChg && state.leftBattery >= 0 && state.leftBattery < 100 && !state.isLeftPausedAt80
        }
        if !foundRightAccessory {
            state.rightBattery = (0...100).contains(prevRight)
                ? prevRight
                : SharedBatteryStore.shared.loadLastRightBattery()
            state.isRightPausedAt80 = prevRightPaused && (78...82).contains(state.rightBattery)
            state.isRightCharging = prevRightChg && state.rightBattery >= 0 && state.rightBattery < 100 && !state.isRightPausedAt80
        }
        if !foundCaseAccessory {
            let fallbackCase = (0...100).contains(prevCase)
                ? prevCase
                : SharedBatteryStore.shared.loadLastCaseBattery()
            state.caseBattery = fallbackCase
            state.isCasePausedAt80 = prevCasePaused && (78...82).contains(fallbackCase)
            state.isCaseCharging = prevCaseChg && fallbackCase >= 0 && fallbackCase < 100 && !state.isCasePausedAt80
            if fallbackCase >= 0 {
                state.isCaseBeaconActive = true
            }
        }

        return foundAnyAccessory
    }
}
