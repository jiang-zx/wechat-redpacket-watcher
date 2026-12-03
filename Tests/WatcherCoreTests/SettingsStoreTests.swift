import Foundation
import Testing
@testable import WatcherCore

@Suite("SettingsStore 持久化测试")
struct SettingsStoreTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.jiang.wechat-redpacket-watcher.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("默认值正确且关键词默认为标准红包词表")
    func testDefaultValues() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.groups.isEmpty)
        #expect(store.keywords == ["[微信红包]", "收到红包", "[红包]"])
        #expect(store.soundPath == SettingsStore.defaultSoundPath)
        #expect(store.activateWeChat == true)
        #expect(store.showPopup == true)
        #expect(store.isPaused == false)
    }

    @Test("配置项读写持久化与空关键词回退")
    func testReadWriteAndEmptyKeywordFallback() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        store.groups = ["家庭群", "摸鱼群"]
        store.keywords = ["[微信红包]", "专享红包"]
        store.soundPath = "/System/Library/Sounds/Ping.aiff"
        store.activateWeChat = false
        store.showPopup = false
        store.isPaused = true

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.groups == ["家庭群", "摸鱼群"])
        #expect(reloaded.keywords == ["[微信红包]", "专享红包"])
        #expect(reloaded.soundPath == "/System/Library/Sounds/Ping.aiff")
        #expect(reloaded.activateWeChat == false)
        #expect(reloaded.showPopup == false)
        #expect(reloaded.isPaused == true)
        #expect(reloaded.snapshot() == WatcherSettingsSnapshot(
            groups: ["家庭群", "摸鱼群"],
            keywords: ["[微信红包]", "专享红包"]
        ))

        reloaded.keywords = []
        #expect(reloaded.keywords == SettingsStore.defaultKeywords)
    }
}
