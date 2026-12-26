import Foundation
import AppKit

public enum GeminiUsageProvider {
    private struct OAuthCreds {
        let accessToken: String
        let refreshToken: String?
        let expiryDate: Date?
        let clientId: String?
        let clientSecret: String?
    }
    
    public static func fetchUsage() async -> ProviderStatus {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let geminiDir = home.appendingPathComponent(".gemini")
        
        // 1. Primary: Web session probe for Gemini App (gemini.google.com/usage)
        let webStatus = await GeminiWebSessionManager.shared.fetchUsage()
        switch webStatus {
        case .loaded:
            return webStatus
        case .needsSignIn, .tokenFallback, .unavailable:
            break
        }
        
        // 2. Fallback: Cloud Code Assist OAuth quota (for GCP/Enterprise Gemini CLI users)
        if let creds = loadOAuthCreds(from: geminiDir) {
            var activeToken = creds.accessToken
            var tokenExpired = false
            
            if let expiry = creds.expiryDate, expiry <= Date().addingTimeInterval(60) {
                if let refreshed = await refreshAccessToken(creds: creds) {
                    activeToken = refreshed
                } else {
                    tokenExpired = true
                }
            }
            
            if !tokenExpired {
                let codeAssist = await loadCodeAssist(token: activeToken)
                if let buckets = await retrieveUserQuota(token: activeToken, projectId: codeAssist.projectId),
                   !buckets.isEmpty {
                    let group = QuotaGroup(
                        id: "gemini-cli-models",
                        title: "Model Quotas",
                        buckets: buckets
                    )
                    return .loaded(plan: codeAssist.plan, account: nil, groups: [group])
                }
            }
        }
        
        // 3. If web session needs sign-in, surface the Sign in card (don't let stale oauth_creds block it)
        if case .needsSignIn = webStatus {
            return webStatus
        }
        
        // 4. Fallback: Local Gemini CLI session logs (~/.gemini/tmp/*/chats/)
        if let summary = scanLocalGeminiSessions(geminiDir: geminiDir) {
            return .tokenFallback(
                summary: summary,
                note: "Local token usage (API key / offline mode)"
            )
        }
        
        return webStatus
    }
    
    // MARK: - OAuth Credentials & Cloud Code Assist
    
    private static func loadOAuthCreds(from geminiDir: URL) -> OAuthCreds? {
        let credsURL = geminiDir.appendingPathComponent("oauth_creds.json")
        guard let data = try? Data(contentsOf: credsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty else {
            return nil
        }
        
        let refreshToken = json["refresh_token"] as? String
        let clientId = json["client_id"] as? String
        let clientSecret = json["client_secret"] as? String
        
        let expiryDate = TimestampParsing.parseJSONTimestamp(json["expiry_date"])
        
        return OAuthCreds(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiryDate: expiryDate,
            clientId: clientId,
            clientSecret: clientSecret
        )
    }
    
    private static func refreshAccessToken(creds: OAuthCreds) async -> String? {
        guard let refreshToken = creds.refreshToken, !refreshToken.isEmpty,
              let clientId = creds.clientId, !clientId.isEmpty,
              let url = URL(string: "https://oauth2.googleapis.com/token") else {
            return nil
        }
        
        var params = [
            "client_id=\(urlEncode(clientId))",
            "refresh_token=\(urlEncode(refreshToken))",
            "grant_type=refresh_token"
        ]
        if let secret = creds.clientSecret, !secret.isEmpty {
            params.append("client_secret=\(urlEncode(secret))")
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5.0
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(params.joined(separator: "&").utf8)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let newToken = json["access_token"] as? String, !newToken.isEmpty else {
                return nil
            }
            return newToken
        } catch {
            return nil
        }
    }
    
    private static func loadCodeAssist(token: String) async -> (projectId: String?, plan: String?) {
        guard let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist") else {
            return (nil, nil)
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5.0
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "metadata": [
                "ideType": "IDE_UNSPECIFIED",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI"
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (nil, nil)
            }
            
            let projectId = json["cloudaicompanionProject"] as? String
            var plan: String? = nil
            if let paidTier = json["paidTier"] as? [String: Any] {
                plan = (paidTier["name"] as? String) ?? (paidTier["id"] as? String)
            }
            if plan == nil, let currentTier = json["currentTier"] as? [String: Any] {
                plan = (currentTier["name"] as? String) ?? (currentTier["id"] as? String)
            }
            return (projectId, plan)
        } catch {
            return (nil, nil)
        }
    }
    
    private static func retrieveUserQuota(token: String, projectId: String?) async -> [QuotaBucket]? {
        guard let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota") else {
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5.0
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let projectId = projectId, !projectId.isEmpty {
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["project": projectId])
        } else {
            request.httpBody = Data("{}".utf8)
        }
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return parseUserQuotaBuckets(from: data)
        } catch {
            return nil
        }
    }
    
    internal static func parseUserQuotaBuckets(from data: Data, now: Date = Date()) -> [QuotaBucket]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawBuckets = json["buckets"] as? [[String: Any]] else {
            return nil
        }
        
        var byModel: [String: QuotaBucket] = [:]
        for obj in rawBuckets {
            guard let modelId = obj["modelId"] as? String, !modelId.isEmpty else { continue }
            guard let rf = obj["remainingFraction"] as? Double else { continue }
            
            let usedPercent = (1.0 - rf) * 100.0
            let resetDate = ["resetTime", "reset_time", "resetsAt", "resetAt"]
                .lazy
                .compactMap { TimestampParsing.parseJSONTimestamp(obj[$0]) }
                .first
            let candidate = QuotaBucket(
                id: modelId,
                label: modelId,
                usedPercent: usedPercent,
                resetTime: resetDate
            )
            
            // Keep highest usedPercent if multiple tokenType buckets share a modelId;
            // on ties, prefer a non-nil resetTime and the earliest upcoming reset.
            if let existing = byModel[modelId] {
                if shouldPrefer(candidate, over: existing, now: now) {
                    byModel[modelId] = candidate
                }
            } else {
                byModel[modelId] = candidate
            }
        }
        
        return byModel.values.sorted { a, b in
            let rankA = modelSortRank(a.label)
            let rankB = modelSortRank(b.label)
            if rankA != rankB { return rankA < rankB }
            return a.label < b.label
        }
    }
    
    private static func shouldPrefer(_ candidate: QuotaBucket, over existing: QuotaBucket, now: Date) -> Bool {
        if candidate.usedPercent != existing.usedPercent {
            return candidate.usedPercent > existing.usedPercent
        }
        switch (candidate.resetTime, existing.resetTime) {
        case (.some, nil):
            return true
        case (nil, .some), (nil, nil):
            return false
        case (let candDate?, let existDate?):
            let candFuture = candDate > now
            let existFuture = existDate > now
            if candFuture != existFuture {
                return candFuture
            }
            return candFuture ? (candDate < existDate) : (candDate > existDate)
        }
    }
    
    private static func modelSortRank(_ modelId: String) -> Int {
        let lower = modelId.lowercased()
        if lower.contains("pro") { return 0 }
        if lower.contains("flash") && !lower.contains("lite") { return 1 }
        if lower.contains("lite") { return 2 }
        return 3
    }
    
    // MARK: - Local Gemini CLI Session Fallback (~/.gemini/tmp/*/chats/)
    
    private static func scanLocalGeminiSessions(geminiDir: URL) -> TokenUsageSummary? {
        let tmpDir = geminiDir.appendingPathComponent("tmp")
        let fm = FileManager.default
        guard fm.fileExists(atPath: tmpDir.path),
              let projectDirs = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        
        let now = Date()
        let todayStart = Calendar.current.startOfDay(for: now)
        let sevenDaysAgo = now.addingTimeInterval(-7 * 86400)
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey]
        
        var todayTokens = 0
        var weeklyTokens = 0
        var todayRequests = 0
        var weeklyRequests = 0
        var foundAnyFile = false
        
        for projectDir in projectDirs {
            let chatsDir = projectDir.appendingPathComponent("chats")
            guard let files = try? fm.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
                continue
            }
            
            for file in files {
                let ext = file.pathExtension.lowercased()
                guard ext == "jsonl" || ext == "json" else { continue }
                guard let vals = try? file.resourceValues(forKeys: resourceKeys),
                      let modDate = vals.contentModificationDate,
                      modDate >= sevenDaysAgo else {
                    continue
                }
                foundAnyFile = true
                
                if ext == "jsonl" {
                    parseJSONLSession(
                        file: file,
                        todayStart: todayStart,
                        sevenDaysAgo: sevenDaysAgo,
                        fallbackDate: modDate,
                        todayTokens: &todayTokens,
                        weeklyTokens: &weeklyTokens,
                        todayRequests: &todayRequests,
                        weeklyRequests: &weeklyRequests
                    )
                } else {
                    parseWholeJSONSession(
                        file: file,
                        todayStart: todayStart,
                        sevenDaysAgo: sevenDaysAgo,
                        fallbackDate: modDate,
                        todayTokens: &todayTokens,
                        weeklyTokens: &weeklyTokens,
                        todayRequests: &todayRequests,
                        weeklyRequests: &weeklyRequests
                    )
                }
            }
        }
        
        guard foundAnyFile, (weeklyTokens > 0 || weeklyRequests > 0) else {
            return nil
        }
        
        return TokenUsageSummary(
            todayTokens: todayTokens,
            weeklyTokens: weeklyTokens,
            todayRequests: todayRequests,
            weeklyRequests: weeklyRequests
        )
    }
    
    private static func parseJSONLSession(
        file: URL,
        todayStart: Date,
        sevenDaysAgo: Date,
        fallbackDate: Date,
        todayTokens: inout Int,
        weeklyTokens: inout Int,
        todayRequests: inout Int,
        weeklyRequests: inout Int
    ) {
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return }
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let ts = extractTimestamp(from: obj) ?? fallbackDate
            guard ts >= sevenDaysAgo else { continue }
            
            let tokens = extractTokenCount(from: obj)
            let isModelTurn = tokens > 0 || (obj["type"] as? String) == "gemini" || (obj["role"] as? String) == "model"
            if isModelTurn {
                weeklyTokens += tokens
                weeklyRequests += 1
                if ts >= todayStart {
                    todayTokens += tokens
                    todayRequests += 1
                }
            }
        }
    }
    
    private static func parseWholeJSONSession(
        file: URL,
        todayStart: Date,
        sevenDaysAgo: Date,
        fallbackDate: Date,
        todayTokens: inout Int,
        weeklyTokens: inout Int,
        todayRequests: inout Int,
        weeklyRequests: inout Int
    ) {
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = root["messages"] as? [[String: Any]] else {
            return
        }
        
        for msg in messages {
            let ts = extractTimestamp(from: msg) ?? fallbackDate
            guard ts >= sevenDaysAgo else { continue }
            let tokens = extractTokenCount(from: msg)
            let isModelTurn = tokens > 0 || (msg["type"] as? String) == "gemini" || (msg["role"] as? String) == "model"
            if isModelTurn {
                weeklyTokens += tokens
                weeklyRequests += 1
                if ts >= todayStart {
                    todayTokens += tokens
                    todayRequests += 1
                }
            }
        }
    }
    
    private static func extractTimestamp(from obj: [String: Any]) -> Date? {
        for key in ["timestamp", "created_at", "createdAt", "time"] {
            if let d = TimestampParsing.parseJSONTimestamp(obj[key]) {
                return d
            }
        }
        return nil
    }
    
    private static func extractTokenCount(from obj: [String: Any]) -> Int {
        if let tokensObj = obj["tokens"] as? [String: Any] {
            if let total = tokensObj["total"] as? Int, total > 0 { return total }
            let sum = (tokensObj["input"] as? Int ?? 0)
                + (tokensObj["output"] as? Int ?? 0)
                + (tokensObj["thoughts"] as? Int ?? 0)
            if sum > 0 { return sum }
        }
        if let meta = obj["usageMetadata"] as? [String: Any] {
            if let total = meta["totalTokenCount"] as? Int, total > 0 { return total }
            let sum = (meta["promptTokenCount"] as? Int ?? 0)
                + (meta["candidatesTokenCount"] as? Int ?? 0)
                + (meta["thoughtsTokenCount"] as? Int ?? 0)
            if sum > 0 { return sum }
        }
        return 0
    }
    
    // MARK: - Helpers
    
    private static func urlEncode(_ str: String) -> String {
        str.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? str
    }
}
