import Foundation

public struct QuotaBucket: Identifiable, Equatable {
    public let id: String
    public let label: String
    public let usedPercent: Double
    public let resetTime: Date?
    public let resetLabel: String?
    
    public init(id: String, label: String, usedPercent: Double, resetTime: Date? = nil, resetLabel: String? = nil) {
        self.id = id
        self.label = label
        self.usedPercent = min(max(usedPercent, 0.0), 100.0)
        self.resetTime = resetTime
        self.resetLabel = resetLabel
    }
    
    public func resetCountdownText(from now: Date = Date()) -> String? {
        guard let resetTime = resetTime else { return resetLabel }
        let interval = resetTime.timeIntervalSince(now)
        if interval <= 0 {
            return "Resets in 0m"
        }
        let seconds = Int(interval)
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60
        
        if days > 0 {
            return "Resets in \(days)d \(hours)h"
        } else if hours > 0 {
            return "Resets in \(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "Resets in \(minutes)m"
        } else {
            return "Resets in <1m"
        }
    }
}

public struct QuotaGroup: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let buckets: [QuotaBucket]
    
    public init(id: String, title: String, buckets: [QuotaBucket]) {
        self.id = id
        self.title = title
        self.buckets = buckets
    }
}

public struct TokenUsageSummary: Equatable {
    public let todayTokens: Int
    public let weeklyTokens: Int
    public let todayRequests: Int
    public let weeklyRequests: Int
    
    public init(todayTokens: Int, weeklyTokens: Int, todayRequests: Int, weeklyRequests: Int) {
        self.todayTokens = todayTokens
        self.weeklyTokens = weeklyTokens
        self.todayRequests = todayRequests
        self.weeklyRequests = weeklyRequests
    }
}

public enum ProviderStatus: Equatable {
    case loaded(plan: String?, account: String?, groups: [QuotaGroup], note: String? = nil)
    case tokenFallback(summary: TokenUsageSummary, note: String)
    case needsSignIn(message: String)
    case unavailable(reason: String)
    
    public var maxUsedPercent: Double? {
        switch self {
        case .loaded(_, _, let groups, _):
            let values = groups.flatMap(\.buckets).map(\.usedPercent)
            return values.max() ?? 0.0
        case .tokenFallback, .needsSignIn, .unavailable:
            return nil
        }
    }
    
    /// Menu bar percentage for Antigravity, scoped to Gemini models (preferring the 5-hour bucket)
    /// so Claude quota usage and slow-moving weekly quotas do not dominate the indicator.
    public var antigravityMenuBarUsedPercent: Double? {
        switch self {
        case .loaded(_, _, let groups, _):
            let buckets = groups.flatMap(\.buckets)
            let geminiBuckets = buckets.filter { bucket in
                bucket.id.hasPrefix("agy-gemini-pool") || bucket.label.lowercased().contains("gemini")
            }
            guard !geminiBuckets.isEmpty else { return nil }
            if let fiveHour = geminiBuckets.first(where: {
                let text = "\($0.id) \($0.label)".lowercased()
                return $0.id == "agy-gemini-pool-5h" || text.contains("5-hour") || text.contains("5h")
            }) {
                return fiveHour.usedPercent
            }
            return geminiBuckets.map(\.usedPercent).max()
        case .tokenFallback, .needsSignIn, .unavailable:
            return nil
        }
    }
    
    /// Menu bar percentage for Gemini, preferring the 5-hour bucket over weekly.
    public var geminiMenuBarUsedPercent: Double? {
        switch self {
        case .loaded(_, _, let groups, _):
            let buckets = groups.flatMap(\.buckets)
            guard !buckets.isEmpty else { return 0.0 }
            if let fiveHour = buckets.first(where: {
                let text = "\($0.id) \($0.label)".lowercased()
                return $0.id == "gemini-app-5h" || text.contains("5-hour") || text.contains("5h")
            }) {
                return fiveHour.usedPercent
            }
            return buckets.map(\.usedPercent).max()
        case .tokenFallback, .needsSignIn, .unavailable:
            return nil
        }
    }
}

public struct UsageResult: Equatable {
    public let antigravity: ProviderStatus
    public let gemini: ProviderStatus
    
    public init(antigravity: ProviderStatus, gemini: ProviderStatus) {
        self.antigravity = antigravity
        self.gemini = gemini
    }
}
