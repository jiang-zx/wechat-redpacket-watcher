import Foundation

/// 微信 macOS 客户端 Bundle Identifier
public let wechatBundleID = "com.tencent.xinWeChat"

/// 从通知中心数据库解析出的通知内容
public struct NotificationContent: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let body: String
    public let deliveredDate: Date?

    public init(
        title: String,
        subtitle: String,
        body: String,
        deliveredDate: Date? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.deliveredDate = deliveredDate
    }
}

/// 通知中心数据库中读取到的原始记录行
public struct RecordRow: Equatable, Sendable {
    public let recID: Int64
    public let data: Data

    public init(recID: Int64, data: Data) {
        self.recID = recID
        self.data = data
    }
}

/// 菜单栏「最近捕获的红包」历史记录项
public struct AlertRecord: Equatable, Sendable {
    public let time: String
    public let title: String
    public let body: String

    public init(time: String, title: String, body: String) {
        self.time = time
        self.title = title
        self.body = body
    }
}

/// 监听匹配所需的配置快照
public struct WatcherSettingsSnapshot: Equatable, Sendable {
    public let groups: [String]
    public let keywords: [String]

    public init(groups: [String], keywords: [String]) {
        self.groups = groups
        self.keywords = keywords
    }
}

/// 读取到的微信通知诊断事件，用于排障展示命中或被过滤原因
public struct WeChatDiagnosticEvent: Equatable, Sendable {
    public let recID: Int64
    public let content: NotificationContent
    public let decision: MatchDecision

    public init(recID: Int64, content: NotificationContent, decision: MatchDecision) {
        self.recID = recID
        self.content = content
        self.decision = decision
    }
}
