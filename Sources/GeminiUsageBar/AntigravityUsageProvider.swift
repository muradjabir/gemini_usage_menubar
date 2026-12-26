import Foundation
import Darwin

public enum AntigravityUsageProvider {
    private struct HubDiscovery {
        let pid: Int32
        let modDate: Date
        let csrfToken: String?
        let httpsPort: Int?
        let httpPort: Int?
    }
    
    private struct ProcessCandidate {
        let pid: Int32
        let startDate: Date
        let csrfToken: String?
        let isCLI: Bool
    }
    
    public static func fetchUsage() async -> ProviderStatus {
        // 1. Primary: Read ~/.gemini/*/daemon/hub_*.json (Antigravity 2.34+ / agy 1.5.7+)
        if let hubStatus = await fetchFromHubDiscoveryFiles() {
            return hubStatus
        }
        
        // 2. Secondary: Probe running language_server / agy processes via ps + lsof
        if let localStatus = await fetchFromLocalLanguageServer() {
            return localStatus
        }
        
        // 3. Fallback: Run `agy usage --json` if CLI is installed
        if let cliStatus = fetchFromAgyCLI() {
            return cliStatus
        }
        
        return .unavailable(reason: "Antigravity not running or not signed in")
    }
    
    // MARK: - 1. Hub Discovery Files (~/.gemini/*/daemon/hub_*.json)
    
    private static func fetchFromHubDiscoveryFiles() async -> ProviderStatus? {
        let hubs = discoverHubFiles()
        guard !hubs.isEmpty else { return nil }
        
        let session = makeLoopbackSession()
        defer { session.invalidateAndCancel() }
        
        for hub in hubs {
            if let httpsPort = hub.httpsPort,
               let status = await probeLanguageServer(
                   session: session,
                   scheme: "https",
                   port: httpsPort,
                   csrfToken: hub.csrfToken
               ) {
                return status
            }
            if let httpPort = hub.httpPort,
               let status = await probeLanguageServer(
                   session: session,
                   scheme: "http",
                   port: httpPort,
                   csrfToken: hub.csrfToken
               ) {
                return status
            }
        }
        return nil
    }
    
    private static func discoverHubFiles() -> [HubDiscovery] {
        let fm = FileManager.default
        let geminiDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
        guard let subdirs = try? fm.contentsOfDirectory(at: geminiDir, includingPropertiesForKeys: nil) else {
            return []
        }
        
        var results: [HubDiscovery] = []
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey]
        
        for appDir in subdirs {
            let daemonDir = appDir.appendingPathComponent("daemon")
            guard let files = try? fm.contentsOfDirectory(at: daemonDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
                continue
            }
            
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix("hub_"), name.hasSuffix(".json") else { continue }
                guard let data = try? Data(contentsOf: file),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                
                let pid = (json["pid"] as? Int).map(Int32.init) ?? 0
                if pid > 0 && !isProcessAlive(pid) {
                    continue
                }
                
                let csrfToken = (json["csrfToken"] as? String) ?? (json["csrf_token"] as? String)
                let httpsPort = (json["httpsPort"] as? Int) ?? (json["https_port"] as? Int)
                var httpPort = (json["httpPort"] as? Int) ?? (json["http_port"] as? Int) ?? (json["port"] as? Int)
                
                // Fallback: parse port from filename `hub_<port>.json` if not in JSON
                if httpPort == nil && httpsPort == nil {
                    let stem = name.dropFirst("hub_".count).dropLast(".json".count)
                    if let parsed = Int(stem) {
                        httpPort = parsed
                    }
                }
                
                let modDate = (try? file.resourceValues(forKeys: resourceKeys))?.contentModificationDate ?? Date.distantPast
                
                if httpsPort != nil || httpPort != nil {
                    results.append(HubDiscovery(
                        pid: pid,
                        modDate: modDate,
                        csrfToken: csrfToken,
                        httpsPort: httpsPort,
                        httpPort: httpPort
                    ))
                }
            }
        }
        
        return results.sorted { $0.modDate > $1.modDate }
    }
    
    private static func isProcessAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
    
    // MARK: - 2. Local Language Server RPC (ps + lsof fallback)
    
    private static func fetchFromLocalLanguageServer() async -> ProviderStatus? {
        let candidates = findCandidateProcesses()
        guard !candidates.isEmpty else { return nil }
        
        let session = makeLoopbackSession()
        defer { session.invalidateAndCancel() }
        
        for candidate in candidates {
            let ports = listeningPorts(for: candidate.pid)
            for port in ports {
                if let status = await probeLanguageServer(
                    session: session,
                    scheme: "https",
                    port: port,
                    csrfToken: candidate.csrfToken
                ) {
                    return status
                }
                if let status = await probeLanguageServer(
                    session: session,
                    scheme: "http",
                    port: port,
                    csrfToken: candidate.csrfToken
                ) {
                    return status
                }
            }
        }
        return nil
    }
    
    private static func probeLanguageServer(
        session: URLSession,
        scheme: String,
        port: Int,
        csrfToken: String?
    ) async -> ProviderStatus? {
        let summaryData = await postConnectRPC(
            session: session,
            urlString: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
            csrfToken: csrfToken
        )
        
        let userStatusData = await postConnectRPC(
            session: session,
            urlString: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/GetUserStatus",
            csrfToken: csrfToken
        )
        
        let (plan, account) = parseUserStatusMeta(userStatusData)
        
        if let summaryData = summaryData,
           let groups = parseQuotaSummaryResponse(summaryData),
           !groups.isEmpty {
            return .loaded(plan: plan, account: account, groups: groups)
        }
        
        if let userStatusData = userStatusData,
           let groups = parseUserStatusFallbackGroups(userStatusData),
           !groups.isEmpty {
            return .loaded(plan: plan, account: account, groups: groups)
        }
        
        return nil
    }
    
    private static func postConnectRPC(
        session: URLSession,
        urlString: String,
        csrfToken: String?
    ) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 2.5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if let token = csrfToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        }
        request.httpBody = Data("{}".utf8)
        
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
    
    // MARK: - 3. `agy usage --json` CLI Fallback
    
    private static func fetchFromAgyCLI() -> ProviderStatus? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidatePaths = [
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(home)/.local/bin/agy"
        ]
        
        var agyPath = candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
        if agyPath == nil, let which = runProcess("/usr/bin/which", arguments: ["agy"], timeout: 2.0), which.status == 0 {
            let trimmed = which.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, FileManager.default.isExecutableFile(atPath: trimmed) {
                agyPath = trimmed
            }
        }
        
        guard let executable = agyPath,
              let result = runProcess(executable, arguments: ["usage", "--json"], timeout: 6.0),
              result.status == 0,
              let data = result.stdout.data(using: .utf8) else {
            return nil
        }
        
        if let groups = parseQuotaSummaryResponse(data), !groups.isEmpty {
            let (plan, account) = parseUserStatusMeta(data)
            return .loaded(plan: plan, account: account, groups: groups)
        }
        return nil
    }
    
    // MARK: - JSON Parsers
    
    private static func parseUserStatusMeta(_ data: Data?) -> (plan: String?, account: String?) {
        guard let data = data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        
        let userStatus = (root["userStatus"] as? [String: Any]) ?? root
        let account = userStatus["email"] as? String
        
        var plan: String? = nil
        if let planStatus = userStatus["planStatus"] as? [String: Any],
           let planInfo = planStatus["planInfo"] as? [String: Any] {
            plan = (planInfo["planName"] as? String) ?? (planInfo["teamsTier"] as? String)
        }
        if plan == nil, let tier = userStatus["userTier"] as? [String: Any] {
            plan = (tier["name"] as? String) ?? (tier["id"] as? String)
        }
        
        return (plan, account)
    }
    
    internal static func parseQuotaSummaryResponse(_ data: Data, now: Date = Date()) -> [QuotaGroup]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        
        let payload = (root["response"] as? [String: Any])
            ?? (root["quotaSummary"] as? [String: Any])
            ?? (root["data"] as? [String: Any])
            ?? root
        
        var geminiCandidates: [QuotaBucket] = []
        var claudeCandidates: [QuotaBucket] = []
        
        let rawGroups = (payload["groups"] as? [[String: Any]])
            ?? (payload["quotaGroups"] as? [[String: Any]])
            ?? (payload["modelGroups"] as? [[String: Any]])
            ?? (root["groups"] as? [[String: Any]])
            ?? (root["quotaGroups"] as? [[String: Any]])
            ?? (root["modelGroups"] as? [[String: Any]])
        
        if let rawGroups = rawGroups {
            for groupObj in rawGroups {
                let title = ((groupObj["displayName"] as? String)
                    ?? (groupObj["groupName"] as? String)
                    ?? (groupObj["name"] as? String)
                    ?? "").lowercased()
                let rawBuckets = (groupObj["buckets"] as? [[String: Any]]) ?? []
                for bucketObj in rawBuckets {
                    guard let bucket = parseSingleBucket(bucketObj) else { continue }
                    let combined = "\(title) \(bucket.id) \(bucket.label)".lowercased()
                    if combined.contains("claude") || combined.contains("3p") || combined.contains("gpt") {
                        claudeCandidates.append(bucket)
                    } else {
                        geminiCandidates.append(bucket)
                    }
                }
            }
        }
        
        if geminiCandidates.isEmpty && claudeCandidates.isEmpty {
            let flatBuckets = (payload["buckets"] as? [[String: Any]])
                ?? (root["buckets"] as? [[String: Any]])
                ?? []
            for bucketObj in flatBuckets {
                guard let bucket = parseSingleBucket(bucketObj) else { continue }
                let combined = "\(bucket.id) \(bucket.label)".lowercased()
                if combined.contains("claude") || combined.contains("3p") || combined.contains("gpt") {
                    claudeCandidates.append(bucket)
                } else {
                    geminiCandidates.append(bucket)
                }
            }
        }
        
        return buildPoolGroup(geminiCandidates: geminiCandidates, claudeCandidates: claudeCandidates, now: now)
    }
    
    private static func parseSingleBucket(_ obj: [String: Any]) -> QuotaBucket? {
        let id = (obj["bucketId"] as? String)
            ?? (obj["id"] as? String)
            ?? (obj["displayName"] as? String)
            ?? UUID().uuidString
        
        let remainingFraction: Double
        if let rf = obj["remainingFraction"] as? Double {
            remainingFraction = rf
        } else if let rf = obj["remaining_fraction"] as? Double {
            remainingFraction = rf
        } else if let rf = obj["remainingFraction"] as? Int {
            remainingFraction = Double(rf)
        } else if let rf = obj["remaining_fraction"] as? Int {
            remainingFraction = Double(rf)
        } else {
            return nil
        }
        
        let displayName = (obj["displayName"] as? String) ?? ""
        let windowHint = (obj["window"] as? String)
            ?? (obj["windowType"] as? String)
            ?? (obj["quotaWindow"] as? String)
            ?? ""
        let rawName: String
        if !displayName.isEmpty && !windowHint.isEmpty && !displayName.lowercased().contains(windowHint.lowercased()) {
            rawName = "\(displayName) \(windowHint)"
        } else if !displayName.isEmpty {
            rawName = displayName
        } else if !windowHint.isEmpty {
            rawName = windowHint
        } else {
            rawName = id
        }
        
        let resetDate = ["resetTime", "reset_time", "resetsAt", "resetAt", "windowRefreshesAt", "refreshTime"]
            .lazy
            .compactMap { TimestampParsing.parseJSONTimestamp(obj[$0]) }
            .first
        
        return QuotaBucket(
            id: id,
            label: rawName,
            usedPercent: (1.0 - remainingFraction) * 100.0,
            resetTime: resetDate
        )
    }
    
    internal static func parseUserStatusFallbackGroups(_ data: Data, now: Date = Date()) -> [QuotaGroup]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let userStatus = (root["userStatus"] as? [String: Any]) ?? root
        guard let configData = userStatus["cascadeModelConfigData"] as? [String: Any],
              let configs = configData["clientModelConfigs"] as? [[String: Any]] else {
            return nil
        }
        
        var geminiCandidates: [QuotaBucket] = []
        var claudeCandidates: [QuotaBucket] = []
        
        for cfg in configs {
            guard let label = cfg["label"] as? String,
                  let quotaInfo = cfg["quotaInfo"] as? [String: Any],
                  let rf = quotaInfo["remainingFraction"] as? Double else {
                continue
            }
            let resetDate = ["resetTime", "reset_time", "resetsAt", "resetAt"]
                .lazy
                .compactMap { TimestampParsing.parseJSONTimestamp(quotaInfo[$0]) }
                .first
            let bucket = QuotaBucket(
                id: label,
                label: label,
                usedPercent: (1.0 - rf) * 100.0,
                resetTime: resetDate
            )
            
            let lower = label.lowercased()
            if lower.contains("claude") || lower.contains("opus") || lower.contains("sonnet") || lower.contains("haiku") || lower.contains("gpt") {
                claudeCandidates.append(bucket)
            } else {
                geminiCandidates.append(bucket)
            }
        }
        
        return buildPoolGroup(geminiCandidates: geminiCandidates, claudeCandidates: claudeCandidates, now: now)
    }
    
    private enum PoolWindow {
        case hourly
        case daily
        case weekly
        case unknown
    }
    
    private static func classifyWindow(for bucket: QuotaBucket) -> PoolWindow {
        let text = "\(bucket.id) \(bucket.label)".lowercased()
        if text.contains("week") || text.contains("7d") || text.contains("7-day") {
            return .weekly
        }
        if text.contains("daily") || text.contains("1d") || text.contains("24h") || text.contains("24-hour") || text.contains("24 hour") {
            return .daily
        }
        if text.contains("hour") || text.contains("5h") || text.contains("5-h") || text.contains("1h") {
            return .hourly
        }
        return .unknown
    }
    
    private static func selectRepresentativeBucket(from buckets: [QuotaBucket], now: Date) -> QuotaBucket? {
        buckets.max { a, b in
            if a.usedPercent != b.usedPercent {
                return a.usedPercent < b.usedPercent
            }
            switch (a.resetTime, b.resetTime) {
            case (nil, .some):
                return true
            case (.some, nil):
                return false
            case (nil, nil):
                return false
            case (let da?, let db?):
                // Prefer the earliest upcoming reset time; if both are past, prefer the most recent.
                let aFuture = da > now
                let bFuture = db > now
                if aFuture != bFuture {
                    return !aFuture && bFuture
                }
                return aFuture ? (da > db) : (da < db)
            }
        }
    }
    
    internal static func buildWindowedBuckets(
        poolName: String,
        poolId: String,
        candidates: [QuotaBucket],
        now: Date = Date()
    ) -> [QuotaBucket] {
        guard !candidates.isEmpty else { return [] }
        
        var hourly: [QuotaBucket] = []
        var daily: [QuotaBucket] = []
        var weekly: [QuotaBucket] = []
        var unknownNoDate: [QuotaBucket] = []
        
        for candidate in candidates {
            switch classifyWindow(for: candidate) {
            case .hourly:
                hourly.append(candidate)
            case .daily:
                daily.append(candidate)
            case .weekly:
                weekly.append(candidate)
            case .unknown:
                if let reset = candidate.resetTime {
                    // A 5-hour window cannot reset more than ~6 hours from now.
                    // Anything beyond 6 hours (including a weekly bucket in its final 24h)
                    // belongs to the weekly window, not 5-Hour.
                    if reset.timeIntervalSince(now) <= TimestampParsing.fiveHourMaxWindow {
                        hourly.append(candidate)
                    } else {
                        weekly.append(candidate)
                    }
                } else {
                    unknownNoDate.append(candidate)
                }
            }
        }
        
        var results: [QuotaBucket] = []
        if let maxHourly = selectRepresentativeBucket(from: hourly, now: now) {
            results.append(QuotaBucket(
                id: "\(poolId)-5h",
                label: "\(poolName) (5-Hour)",
                usedPercent: maxHourly.usedPercent,
                resetTime: maxHourly.resetTime
            ))
        }
        if let maxDaily = selectRepresentativeBucket(from: daily, now: now) {
            results.append(QuotaBucket(
                id: "\(poolId)-daily",
                label: "\(poolName) (Daily)",
                usedPercent: maxDaily.usedPercent,
                resetTime: maxDaily.resetTime
            ))
        }
        if let maxWeekly = selectRepresentativeBucket(from: weekly, now: now) {
            results.append(QuotaBucket(
                id: "\(poolId)-weekly",
                label: "\(poolName) (Weekly)",
                usedPercent: maxWeekly.usedPercent,
                resetTime: maxWeekly.resetTime
            ))
        }
        
        if results.isEmpty, let maxUnknown = selectRepresentativeBucket(from: unknownNoDate, now: now) {
            results.append(QuotaBucket(
                id: poolId,
                label: poolName,
                usedPercent: maxUnknown.usedPercent,
                resetTime: maxUnknown.resetTime
            ))
        }
        
        return results
    }
    
    private static func buildPoolGroup(
        geminiCandidates: [QuotaBucket],
        claudeCandidates: [QuotaBucket],
        now: Date = Date()
    ) -> [QuotaGroup]? {
        var poolBuckets: [QuotaBucket] = []
        poolBuckets.append(contentsOf: buildWindowedBuckets(
            poolName: "Gemini",
            poolId: "agy-gemini-pool",
            candidates: geminiCandidates,
            now: now
        ))
        poolBuckets.append(contentsOf: buildWindowedBuckets(
            poolName: "Claude",
            poolId: "agy-claude-pool",
            candidates: claudeCandidates,
            now: now
        ))
        
        guard !poolBuckets.isEmpty else { return nil }
        return [QuotaGroup(id: "agy-pools", title: "Quota Pools", buckets: poolBuckets)]
    }
    
    // MARK: - Process & Port Discovery
    
    private static func findCandidateProcesses() -> [ProcessCandidate] {
        guard let ps = runProcess("/bin/ps", arguments: ["-axo", "pid=,lstart=,command="], timeout: 3.0),
              ps.status == 0 else {
            return []
        }
        
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        
        var candidates: [ProcessCandidate] = []
        
        for line in ps.stdout.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            
            let parts = trimmed.split(maxSplits: 6, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 7, let pid = Int32(parts[0]) else { continue }
            
            let dateStr = "\(parts[1]) \(parts[2]) \(parts[3]) \(parts[4]) \(parts[5])"
            let startDate = formatter.date(from: dateStr) ?? Date.distantPast
            let command = String(parts[6])
            let cmdLower = command.lowercased()
            
            let isLanguageServer = cmdLower.contains("language_server") &&
                (cmdLower.contains("antigravity") || cmdLower.contains("codeium") || cmdLower.contains("exa"))
            let isAgyCLI = cmdLower.contains("/agy ") || cmdLower.hasSuffix("/agy") || cmdLower.hasPrefix("agy ")
                || cmdLower.contains("antigravity-cli") || cmdLower.contains("antigravity_cli")
            
            guard isLanguageServer || isAgyCLI else { continue }
            
            var csrfToken = extractCsrfToken(from: command)
            if csrfToken == nil && isLanguageServer {
                csrfToken = extractCsrfTokenFromEnv(pid: pid)
            }
            
            candidates.append(ProcessCandidate(
                pid: pid,
                startDate: startDate,
                csrfToken: csrfToken,
                isCLI: isAgyCLI
            ))
        }
        
        return candidates.sorted { $0.startDate > $1.startDate }
    }
    
    private static func extractCsrfToken(from command: String) -> String? {
        let tokens = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        for (i, tok) in tokens.enumerated() {
            if tok == "--csrf_token", i + 1 < tokens.count {
                return tokens[i + 1]
            }
            if tok.hasPrefix("--csrf_token=") {
                return String(tok.dropFirst("--csrf_token=".count))
            }
        }
        return nil
    }
    
    private static func extractCsrfTokenFromEnv(pid: Int32) -> String? {
        guard let psEnv = runProcess("/bin/ps", arguments: ["eww", "-p", "\(pid)"], timeout: 2.0),
              psEnv.status == 0 else {
            return nil
        }
        let needle = "ANTIGRAVITY_SERVER_CSRF_TOKEN="
        guard let range = psEnv.stdout.range(of: needle) else { return nil }
        let after = psEnv.stdout[range.upperBound...]
        let value = after.prefix { !$0.isWhitespace }
        return value.isEmpty ? nil : String(value)
    }
    
    private static func listeningPorts(for pid: Int32) -> [Int] {
        guard let lsof = runProcess("/usr/sbin/lsof", arguments: ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN", "-Fn"], timeout: 3.0),
              lsof.status == 0 else {
            return []
        }
        
        var ports: [Int] = []
        var seen = Set<Int>()
        for line in lsof.stdout.split(separator: "\n") {
            guard line.hasPrefix("n") else { continue }
            if let colonIdx = line.lastIndex(of: ":") {
                let portStr = line[line.index(after: colonIdx)...]
                if let port = Int(portStr), !seen.contains(port) {
                    seen.insert(port)
                    ports.append(port)
                }
            }
        }
        return ports
    }
    
    // MARK: - Helpers
    
    private static func makeLoopbackSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3.0
        return URLSession(configuration: config, delegate: LoopbackTrustDelegate(), delegateQueue: nil)
    }
    
    private static func runProcess(_ executable: String, arguments: [String], timeout: TimeInterval) -> (status: Int32, stdout: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        
        do {
            try process.run()
        } catch {
            return nil
        }
        
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, out)
    }
}

private final class LoopbackTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           (host == "127.0.0.1" || host == "localhost"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}
