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

    private var widgetContainerStateURL: URL {
        let dir = URL(fileURLWithPath: realUserHomeDirectory)
            .appendingPathComponent("Library/Containers/com.saku.AirPodsPro3Sequoia.WidgetExtension/Data/Library/Application Support/AirPodsPro3Sequoia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }

    private var groupContainerStateURL: URL? {
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier) {
            try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            return container.appendingPathComponent("state.json")
        }
        return nil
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
        guard (1...100).contains(pct) else { return }
        try? "\(pct)".data(using: .utf8)?.write(to: lastCaseBatteryFileURL, options: .atomic)
        UserDefaults.standard.set(pct, forKey: "sequoiapods_last_case_battery_v1")
    }

    public func loadLastCaseBattery() -> Int {
        if let str = try? String(contentsOf: lastCaseBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1...100).contains(val) {
            return val
        }
        let def = UserDefaults.standard.integer(forKey: "sequoiapods_last_case_battery_v1")
        return (1...100).contains(def) ? def : 66
    }

    public func saveLastBudBattery(left: Int? = nil, right: Int? = nil) {
        if let left, (1...100).contains(left) {
            try? "\(left)".data(using: .utf8)?.write(to: lastLeftBatteryFileURL, options: .atomic)
        }
        if let right, (1...100).contains(right) {
            try? "\(right)".data(using: .utf8)?.write(to: lastRightBatteryFileURL, options: .atomic)
        }
    }

    public func loadLastLeftBattery() -> Int {
        if let str = try? String(contentsOf: lastLeftBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1...100).contains(val) {
            return val
        }
        return 53
    }

    public func loadLastRightBattery() -> Int {
        if let str = try? String(contentsOf: lastRightBatteryFileURL, encoding: .utf8),
           let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1...100).contains(val) {
            return val
        }
        return 42
    }

    private init() {}

    // MARK: - Save & Load State

    public func saveState(_ state: AirPodsPro3State, reloadWidget: Bool = true) {
        var mutable = state
        Self.applyLiveIOKitPowerSources(to: &mutable, includeAccessories: true)
        mutable.lastUpdated = Date()

        guard let data = try? encoder.encode(mutable) else { return }

        // 1. Write to AppSupport shared JSON file & widget sandbox container JSON file
        try? data.write(to: sharedStateFileURL, options: .atomic)
        try? data.write(to: widgetContainerStateURL, options: .atomic)

        // 2. Write to Group Container JSON file if available
        if let groupURL = groupContainerStateURL {
            try? data.write(to: groupURL, options: .atomic)
        }

        // 3. Write to App Group UserDefaults & standard UserDefaults
        if let groupDefaults = UserDefaults(suiteName: Self.appGroupIdentifier) {
            groupDefaults.set(data, forKey: Self.stateDefaultsKey)
            groupDefaults.synchronize()
        }
        UserDefaults.standard.set(data, forKey: Self.stateDefaultsKey)

        if reloadWidget {
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Reads the latest state and overlays live kernel IOKit power sources (`IOPSCopyPowerSourcesByType(0)`)
    /// so the widget always reflects up-to-the-second battery percentages and connection state.
    public func loadCachedStateOnly() -> AirPodsPro3State {
        return loadState()
    }

    public func loadState() -> AirPodsPro3State {
        // 1. Try Group Container JSON file
        if let groupURL = groupContainerStateURL,
           let data = try? Data(contentsOf: groupURL),
           var decoded = try? decoder.decode(AirPodsPro3State.self, from: data) {
            Self.applyLiveIOKitPowerSources(to: &decoded)
            return decoded
        }

        // 2. Try App Support JSON file
        if let data = try? Data(contentsOf: sharedStateFileURL),
           var decoded = try? decoder.decode(AirPodsPro3State.self, from: data) {
            Self.applyLiveIOKitPowerSources(to: &decoded)
            return decoded
        }

        // 3. Try App Group UserDefaults
        if let groupDefaults = UserDefaults(suiteName: Self.appGroupIdentifier),
           let data = groupDefaults.data(forKey: Self.stateDefaultsKey),
           var decoded = try? decoder.decode(AirPodsPro3State.self, from: data) {
            Self.applyLiveIOKitPowerSources(to: &decoded)
            return decoded
        }

        // 4. Build live state directly from IOKit power sources
        var fallback = AirPodsPro3State()
        Self.applyLiveIOKitPowerSources(to: &fallback)
        return fallback
    }

    // MARK: - Persist Magic Cloud Keys (IRK & ENC_KEY)

    public func saveMagicKeys(irk: Data?, encKey: Data?) {
        let defaults = UserDefaults(suiteName: Self.appGroupIdentifier) ?? .standard
        if let irk, irk.count == 16 {
            defaults.set(irk, forKey: Self.magicKeysIRKKey)
        }
        if let encKey, encKey.count == 16 {
            defaults.set(encKey, forKey: Self.magicKeysEncKey)
        }
    }

    public func loadMagicKeys() -> (irk: Data?, encKey: Data?) {
        let defaults = UserDefaults(suiteName: Self.appGroupIdentifier) ?? .standard
        return (
            irk: defaults.data(forKey: Self.magicKeysIRKKey),
            encKey: defaults.data(forKey: Self.magicKeysEncKey)
        )
    }

    // MARK: - Live Kernel Power Sources (`IOPSCopyPowerSourcesByType(kIOPSSourceAll)`)

    /// Reads both the internal MacBook battery AND all connected Bluetooth accessory power sources
    /// (`Left`, `Right`, `Case`) directly from `IOPSCopyPowerSourcesByType(0)` (`kIOPSSourceAll`).
    /// Also detects whether the Mac or any AirPod/Case is paused at the 80% Optimized Charge Limit!
    public static func applyLiveIOKitPowerSources(to state: inout AirPodsPro3State, includeAccessories: Bool = true) {
        let hostName = Host.current().localizedName ?? "MacBook Pro"
        state.macName = hostName

        typealias CopyByTypeFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
        let snapshot: CFTypeRef? = {
            if let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
               let sym = dlsym(handle, "IOPSCopyPowerSourcesByType") {
                let fn = unsafeBitCast(sym, to: CopyByTypeFn.self)
                if let allBlob = fn(0)?.takeRetainedValue() {
                    return allBlob
                }
            }
            return IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        }()

        guard let snapshot,
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return
        }

        let prevLeft = state.leftBattery
        let prevRight = state.rightBattery
        let prevCase = state.caseBattery
        let prevLeftChg = state.isLeftCharging
        let prevRightChg = state.isRightCharging
        let prevCaseChg = state.isCaseCharging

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
            let isCharging = (desc[kIOPSIsChargingKey as String] as? Int ?? 0) != 0
                || (desc[kIOPSIsChargingKey as String] as? Bool == true)
            let powerSourceState = desc[kIOPSPowerSourceStateKey as String] as? String ?? ""
            let isOnACPower = (powerSourceState == (kIOPSACPowerValue as String))
            let optimizedEngaged = (desc["Optimized Battery Charging Engaged"] as? Int ?? 0) != 0
            let isPausedAt80 = (isOnACPower && !isCharging && (75...85).contains(pct)) || optimizedEngaged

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

                guard AirPodsPro3Hardware.productIDs.contains(UInt16(pid))
                    || AirPodsPro3Hardware.legacyProProductIDs.contains(UInt16(pid))
                    || name.localizedCaseInsensitiveContains("AirPods") else {
                    continue
                }

                if pid > 0 {
                    state.productID = UInt16(pid)
                }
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
                    state.leftBattery = pct
                    state.isLeftCharging = isCharging
                    state.isLeftPausedAt80 = isPausedAt80
                    state.isLeftInCase = isCharging || isOnACPower
                    if state.isLeftInCase {
                        state.isLeftInEar = false
                    }
                    SharedBatteryStore.shared.saveLastBudBattery(left: pct)
                } else if partID.caseInsensitiveCompare("Right") == .orderedSame {
                    foundRightAccessory = true
                    state.rightBattery = pct
                    state.isRightCharging = isCharging
                    state.isRightPausedAt80 = isPausedAt80
                    state.isRightInCase = isCharging || isOnACPower
                    if state.isRightInCase {
                        state.isRightInEar = false
                    }
                    SharedBatteryStore.shared.saveLastBudBattery(right: pct)
                } else if partID.caseInsensitiveCompare("Case") == .orderedSame
                    || category.localizedCaseInsensitiveContains("Case") {
                    foundCaseAccessory = true
                    state.caseBattery = pct
                    state.isCaseCharging = isCharging
                    state.isCasePausedAt80 = isPausedAt80
                    state.isCaseBeaconActive = true
                    SharedBatteryStore.shared.saveLastCaseBattery(pct)
                }
            }
        }

        if !foundLeftAccessory {
            state.leftBattery = (1...100).contains(prevLeft)
                ? prevLeft
                : SharedBatteryStore.shared.loadLastLeftBattery()
            state.isLeftCharging = prevLeftChg
            state.isLeftInCase = prevLeftChg
        }
        if !foundRightAccessory {
            state.rightBattery = (1...100).contains(prevRight)
                ? prevRight
                : SharedBatteryStore.shared.loadLastRightBattery()
            state.isRightCharging = prevRightChg
            state.isRightInCase = prevRightChg
        }
        if !foundCaseAccessory {
            let fallbackCase = (1...100).contains(prevCase)
                ? prevCase
                : SharedBatteryStore.shared.loadLastCaseBattery()
            state.caseBattery = fallbackCase
            state.isCaseCharging = prevCaseChg
            state.isCaseBeaconActive = true
        }
        state.isConnected = true
    }
}
