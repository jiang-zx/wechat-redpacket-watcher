import Foundation
import Testing
@testable import WatcherCore

@Suite("匹配引擎与列表解析测试")
struct MatchEngineTests {
    @Test("splitCommaList 支持中英文逗号、顿号并保序去重")
    func testSplitCommaList() {
        let raw = " 家庭群 ， 摸鱼大队、家庭群, ,  测试群 ， "
        #expect(splitCommaList(raw) == ["家庭群", "摸鱼大队", "测试群"])
    }

    @Test("空群聊列表时匹配任意群聊或私聊")
    func testEmptyGroupsMatchesAll() {
        let content = NotificationContent(
            title: "任意群聊",
            subtitle: "",
            body: "张三: [微信红包]恭喜发财"
        )
        #expect(NotificationMatcher.matches(content, groups: [], keywords: ["[微信红包]"]))
    }

    @Test("群名过滤支持 title 与 subtitle 且不区分大小写")
    func testGroupFilterCaseInsensitive() {
        let content = NotificationContent(
            title: "VIP Alpha Group",
            subtitle: "副标题",
            body: "[微信红包] 大吉大利"
        )
        #expect(NotificationMatcher.matches(content, groups: ["alpha group"], keywords: ["[微信红包]"]))
        #expect(NotificationMatcher.matches(content, groups: ["副标题"], keywords: ["[微信红包]"]))
        #expect(!NotificationMatcher.matches(content, groups: ["摸鱼群"], keywords: ["[微信红包]"]))
    }

    @Test("回归：群名包含“红包”但正文无关键词时绝不误报")
    func testGroupNameContainingRedPacketDoesNotFalsePositive() {
        let content = NotificationContent(
            title: "公司红包群",
            subtitle: "",
            body: "大家早上好，今天开会吗"
        )
        #expect(!NotificationMatcher.matches(content, groups: [], keywords: ["红包"]))
        #expect(!NotificationMatcher.matches(content, groups: ["公司红包群"], keywords: ["红包"]))
        #expect(!NotificationMatcher.matches(content, groups: ["公司红包群"], keywords: ["[微信红包]"]))
    }

    @Test("默认关键词列表识别常见红包格式并过滤口头提及")
    func testDefaultKeywordStrictness() {
        let bracketPacket = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "张三: [微信红包]恭喜发财，大吉大利"
        )
        let macWeChatPacket = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "李四: 收到红包，请在手机上查看"
        )
        let shortBracketPacket = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[红包] 恭喜发财"
        )
        let casualChat = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "今天发红包了吗？"
        )
        #expect(NotificationMatcher.matches(bracketPacket, groups: [], keywords: SettingsStore.defaultKeywords))
        #expect(NotificationMatcher.matches(macWeChatPacket, groups: [], keywords: SettingsStore.defaultKeywords))
        #expect(NotificationMatcher.matches(shortBracketPacket, groups: [], keywords: SettingsStore.defaultKeywords))
        #expect(!NotificationMatcher.matches(casualChat, groups: [], keywords: SettingsStore.defaultKeywords))
    }

    @Test("evaluate 返回精确的匹配或过滤原因")
    func testEvaluateDecision() {
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let stale = NotificationContent(
            title: "自媒体",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: now.addingTimeInterval(-600)
        )
        let wrongGroup = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: now
        )
        let wrongKeyword = NotificationContent(
            title: "自媒体",
            subtitle: "",
            body: "大家下午好",
            deliveredDate: now
        )
        let matched = NotificationContent(
            title: "自媒体",
            subtitle: "",
            body: "收到红包，请在手机上查看",
            deliveredDate: now
        )

        #expect(NotificationMatcher.evaluate(stale, groups: ["自媒体"], keywords: SettingsStore.defaultKeywords, now: now, maxAge: 300) == .stale)
        #expect(NotificationMatcher.evaluate(wrongGroup, groups: ["自媒体"], keywords: SettingsStore.defaultKeywords, now: now, maxAge: 300) == .groupMismatch)
        #expect(NotificationMatcher.evaluate(wrongKeyword, groups: ["自媒体"], keywords: SettingsStore.defaultKeywords, now: now, maxAge: 300) == .keywordMismatch)
        #expect(NotificationMatcher.evaluate(matched, groups: ["自媒体"], keywords: SettingsStore.defaultKeywords, now: now, maxAge: 300) == .matched)
    }

    @Test("关键词列表为空时自动回退至默认关键词")
    func testEmptyKeywordsFallbackToDefault() {
        let content = NotificationContent(title: "测试群", subtitle: "", body: "[微信红包] 恭喜发财")
        #expect(NotificationMatcher.matches(content, groups: [], keywords: []))
    }

    @Test("时效校验过滤休眠前的过期通知并允许小幅时钟超前")
    func testMaxAgeFreshnessGuard() {
        let now = Date(timeIntervalSince1970: 1_700_000_100)

        let fresh = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: now.addingTimeInterval(-10)
        )
        let stale = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: now.addingTimeInterval(-120)
        )
        let noDate = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: nil
        )
        let slightFuture = NotificationContent(
            title: "家庭群",
            subtitle: "",
            body: "[微信红包]",
            deliveredDate: now.addingTimeInterval(5)
        )

        #expect(NotificationMatcher.matches(fresh, groups: [], keywords: ["[微信红包]"], now: now, maxAge: 60))
        #expect(!NotificationMatcher.matches(stale, groups: [], keywords: ["[微信红包]"], now: now, maxAge: 60))
        #expect(NotificationMatcher.matches(noDate, groups: [], keywords: ["[微信红包]"], now: now, maxAge: 60))
        #expect(NotificationMatcher.matches(slightFuture, groups: [], keywords: ["[微信红包]"], now: now, maxAge: 60))
    }
}
