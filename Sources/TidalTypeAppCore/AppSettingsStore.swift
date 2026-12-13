import Foundation
import KeyPipeline
import LangEngine
import LayoutKit

public final class AppSettingsStore: @unchecked Sendable {
    private enum Keys {
        static let engineConfig = "tidaltype.engineConfig"
        static let globalCorrectionMode = "tidaltype.globalCorrectionMode"
        static let hotkeyBindings = "tidaltype.hotkeyBindings"
        static let hotkeySchemaVersion = "tidaltype.hotkeySchemaVersion"
        static let hasCompletedOnboarding = "tidaltype.hasCompletedOnboarding"
        static let correctionNotificationsEnabled = "tidaltype.correctionNotificationsEnabled"
        static let autoLearnEnabled = "tidaltype.autoLearnEnabled"
    }

    private static let currentHotkeySchemaVersion = 2

    private let lock = NSLock()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var engineConfig: EngineConfig {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = defaults.data(forKey: Keys.engineConfig),
                  let decoded = try? JSONDecoder().decode(EngineConfig.self, from: data) else {
                return EngineConfig()
            }
            return Self.sanitizeEngineConfig(decoded)
        }
        set {
            let sanitized = Self.sanitizeEngineConfig(newValue)
            lock.lock()
            defer { lock.unlock() }
            if let data = try? JSONEncoder().encode(sanitized) {
                defaults.set(data, forKey: Keys.engineConfig)
            }
        }
    }

    public var allowTypoCorrection: Bool {
        get { engineConfig.maxInsertDelete > 0 }
        set {
            var updated = engineConfig
            if newValue {
                if updated.maxInsertDelete <= 0 {
                    updated.maxInsertDelete = EngineConfig().maxInsertDelete
                }
            } else {
                updated.maxInsertDelete = 0
            }
            engineConfig = updated
        }
    }

    public var globalCorrectionMode: CorrectionMode {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let raw = defaults.string(forKey: Keys.globalCorrectionMode),
                  let mode = CorrectionMode(rawValue: raw) else {
                return .automatic
            }
            return mode
        }
        set {
            lock.lock()
            defaults.set(newValue.rawValue, forKey: Keys.globalCorrectionMode)
            lock.unlock()
        }
    }

    public var hotkeyBindings: [HotkeyAction: HotkeyBinding] {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let data = defaults.data(forKey: Keys.hotkeyBindings),
                  let decoded = try? JSONDecoder().decode([String: HotkeyBinding].self, from: data) else {
                defaults.set(Self.currentHotkeySchemaVersion, forKey: Keys.hotkeySchemaVersion)
                return HotkeyBinding.defaultBindings
            }
            var result = HotkeyBinding.defaultBindings
            for (rawAction, binding) in decoded {
                if let action = HotkeyAction(rawValue: rawAction) {
                    result[action] = binding
                }
            }
            let storedVersion = defaults.integer(forKey: Keys.hotkeySchemaVersion)
            if storedVersion < Self.currentHotkeySchemaVersion {
                if decoded[HotkeyAction.pushToTalk.rawValue] == HotkeyBinding.legacyDefaultPushToTalk {
                    result[.pushToTalk] = HotkeyBinding.defaultPushToTalk
                    var migratedMap: [String: HotkeyBinding] = [:]
                    for action in HotkeyAction.allCases {
                        migratedMap[action.rawValue] = result[action] ?? HotkeyBinding.defaultBindings[action]
                    }
                    if let migratedData = try? JSONEncoder().encode(migratedMap) {
                        defaults.set(migratedData, forKey: Keys.hotkeyBindings)
                    }
                }
                defaults.set(Self.currentHotkeySchemaVersion, forKey: Keys.hotkeySchemaVersion)
            }
            return result
        }
        set {
            var encodedMap: [String: HotkeyBinding] = [:]
            for action in HotkeyAction.allCases {
                encodedMap[action.rawValue] = newValue[action] ?? HotkeyBinding.defaultBindings[action]
            }
            lock.lock()
            defer { lock.unlock() }
            if let data = try? JSONEncoder().encode(encodedMap) {
                defaults.set(data, forKey: Keys.hotkeyBindings)
            }
            defaults.set(Self.currentHotkeySchemaVersion, forKey: Keys.hotkeySchemaVersion)
        }
    }

    public var hasCompletedOnboarding: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.bool(forKey: Keys.hasCompletedOnboarding)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Keys.hasCompletedOnboarding)
            lock.unlock()
        }
    }

    public var correctionNotificationsEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: Keys.correctionNotificationsEnabled) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.correctionNotificationsEnabled)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Keys.correctionNotificationsEnabled)
            lock.unlock()
        }
    }

    public var autoLearnEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: Keys.autoLearnEnabled) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.autoLearnEnabled)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Keys.autoLearnEnabled)
            lock.unlock()
        }
    }

    public func resetEngineConfig() {
        engineConfig = EngineConfig()
    }

    public func resetHotkeys() {
        hotkeyBindings = HotkeyBinding.defaultBindings
    }

    public static func sanitizeEngineConfig(_ config: EngineConfig) -> EngineConfig {
        let defaults = EngineConfig()
        var result = config
        result.addDistance = positiveFinite(config.addDistance, fallback: defaults.addDistance, max: 10.0)
        result.deleteDistance = positiveFinite(config.deleteDistance, fallback: defaults.deleteDistance, max: 10.0)
        result.epsilon = clampedFinite(config.epsilon, fallback: defaults.epsilon, min: 0.0, max: 0.1)
        result.quota = clampedFinite(config.quota, fallback: defaults.quota, min: 0.0, max: 1.0)
        result.maxDepth = min(max(config.maxDepth, 1), 16)
        result.maxInsertDelete = min(max(config.maxInsertDelete, 0), 10)
        result.suggestionSize = min(max(config.suggestionSize, 1), 10)
        result.thresholdMin = clampedFinite(config.thresholdMin, fallback: defaults.thresholdMin, min: 0.0, max: 10.0)
        result.thresholdMax = clampedFinite(config.thresholdMax, fallback: defaults.thresholdMax, min: 0.0, max: 10.0)
        if result.thresholdMax > 0.0 && result.thresholdMax < result.thresholdMin {
            result.thresholdMax = result.thresholdMin
        }
        result.distanceCosts = KeyboardDistanceCosts(
            substitution: clampedFinite(config.distanceCosts.substitution, fallback: defaults.distanceCosts.substitution, min: 0.0, max: 10.0),
            adjacentRow: clampedFinite(config.distanceCosts.adjacentRow, fallback: defaults.distanceCosts.adjacentRow, min: 0.0, max: 10.0),
            adjacentColumn: clampedFinite(config.distanceCosts.adjacentColumn, fallback: defaults.distanceCosts.adjacentColumn, min: 0.0, max: 10.0),
            shifted: clampedFinite(config.distanceCosts.shifted, fallback: defaults.distanceCosts.shifted, min: 0.0, max: 10.0)
        )
        return result
    }

    private static func positiveFinite(_ value: Double, fallback: Double, max maxVal: Double) -> Double {
        guard value.isFinite && value > 0.0 else { return fallback }
        return min(value, maxVal)
    }

    private static func clampedFinite(_ value: Double, fallback: Double, min minVal: Double, max maxVal: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, minVal), maxVal)
    }
}
