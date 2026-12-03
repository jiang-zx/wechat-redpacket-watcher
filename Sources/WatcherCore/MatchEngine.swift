import Foundation

/// 解析逗号（支持中英文逗号及顿号）分隔的配置列表，自动去空白并保序去重
public func splitCommaList(_ raw: String) -> [String] {
    let normalized = raw
        .replacingOccurrences(of: "，", with: ",")
        .replacingOccurrences(of: "、", with: ",")

    var seen = Set<String>()
    var result: [String] = []
    for part in normalized.split(separator: ",") {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
        seen.insert(trimmed)
        result.append(trimmed)
    }
    return result
}

/// 通知匹配判定结果
public enum MatchDecision: String, Equatable, Sendable {
    case matched
    case stale
    case groupMismatch
    case keywordMismatch
}

/// 红包通知匹配引擎
public enum NotificationMatcher {
    /// 评估通知内容是否满足时效、群聊过滤与红包关键词要求，并返回具体判定结果
    public static func evaluate(
        _ content: NotificationContent,
        groups: [String],
        keywords: [String],
        now: Date = Date(),
        maxAge: TimeInterval? = 300
    ) -> MatchDecision {
        // 1. 时效校验：跳过系统休眠唤醒前积压的旧通知；允许小幅时钟超前
        if let maxAge, let deliveredDate = content.deliveredDate {
            if now.timeIntervalSince(deliveredDate) > maxAge {
                return .stale
            }
        }

        // 2. 群聊 / 联系人过滤（留空时匹配全部）
        let groupMatch: Bool
        if groups.isEmpty {
            groupMatch = true
        } else {
            let groupTarget = "\(content.title) \(content.subtitle)"
            groupMatch = groups.contains { groupTarget.localizedCaseInsensitiveContains($0) }
        }
        guard groupMatch else { return .groupMismatch }

        // 3. 关键词匹配：仅检索 body 与 subtitle，排除 title，防止群名自带“红包”引起误报
        let effectiveKeywords = keywords.isEmpty ? SettingsStore.defaultKeywords : keywords
        let keywordTarget = "\(content.body) \(content.subtitle)"
        return effectiveKeywords.contains { keywordTarget.localizedCaseInsensitiveContains($0) }
            ? .matched
            : .keywordMismatch
    }

    /// 判断通知内容是否满足全部监听条件
    public static func matches(
        _ content: NotificationContent,
        groups: [String],
        keywords: [String],
        now: Date = Date(),
        maxAge: TimeInterval? = 300
    ) -> Bool {
        evaluate(content, groups: groups, keywords: keywords, now: now, maxAge: maxAge) == .matched
    }
}
