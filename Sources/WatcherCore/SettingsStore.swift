import Foundation

/// 基于 UserDefaults 的持久化配置存储
public final class SettingsStore {
    public static let shared = SettingsStore()
    public static let defaultKeywords = ["[微信红包]", "收到红包", "[红包]"]
    public static let defaultSoundPath = "/System/Library/Sounds/Glass.aiff"

    private let defaults: UserDefaults

    private enum Keys {
        static let groups = "watched_groups"
        static let keywords = "watched_keywords"
        static let soundPath = "alert_sound_path"
        static let activateWeChat = "activate_wechat"
        static let showPopup = "show_popup"
        static let isPaused = "is_paused"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.groups: [String](),
            Keys.keywords: Self.defaultKeywords,
            Keys.soundPath: Self.defaultSoundPath,
            Keys.activateWeChat: true,
            Keys.showPopup: true,
            Keys.isPaused: false
        ])
    }

    public var groups: [String] {
        get { defaults.stringArray(forKey: Keys.groups) ?? [] }
        set { defaults.set(newValue, forKey: Keys.groups) }
    }

    public var keywords: [String] {
        get {
            let arr = defaults.stringArray(forKey: Keys.keywords) ?? Self.defaultKeywords
            return arr.isEmpty ? Self.defaultKeywords : arr
        }
        set { defaults.set(newValue, forKey: Keys.keywords) }
    }

    public var soundPath: String {
        get { defaults.string(forKey: Keys.soundPath) ?? Self.defaultSoundPath }
        set { defaults.set(newValue, forKey: Keys.soundPath) }
    }

    public var activateWeChat: Bool {
        get { defaults.bool(forKey: Keys.activateWeChat) }
        set { defaults.set(newValue, forKey: Keys.activateWeChat) }
    }

    public var showPopup: Bool {
        get { defaults.bool(forKey: Keys.showPopup) }
        set { defaults.set(newValue, forKey: Keys.showPopup) }
    }

    public var isPaused: Bool {
        get { defaults.bool(forKey: Keys.isPaused) }
        set { defaults.set(newValue, forKey: Keys.isPaused) }
    }

    public func snapshot() -> WatcherSettingsSnapshot {
        WatcherSettingsSnapshot(groups: groups, keywords: keywords)
    }
}
