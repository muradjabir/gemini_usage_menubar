import Foundation
import AppKit
import WebKit

@MainActor
public final class GeminiWebSessionManager: NSObject, WKNavigationDelegate, NSWindowDelegate {
    public static let shared = GeminiWebSessionManager()
    
    private static let usageURL = URL(string: "https://gemini.google.com/usage")!
    private static let signInURL: URL = {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "accounts.google.com"
        components.path = "/ServiceLogin"
        components.queryItems = [
            URLQueryItem(name: "continue", value: usageURL.absoluteString)
        ]
        return components.url!
    }()
    
    private var signInWindow: NSWindow?
    private var signInWebView: WKWebView?
    private var signInCompletion: (() -> Void)?
    
    private var probeWebView: WKWebView?
    private var probeContinuation: CheckedContinuation<ProviderStatus, Never>?
    private var probeTimeoutTask: Task<Void, Never>?
    private var probePollTask: Task<Void, Never>?
    
    // Preserve last known reset times across transitions (e.g. when quota hits 100%
    // and the page temporarily omits or rephrases the reset line).
    private var lastKnownResetTimes: [String: Date] = [:]
    private var lastKnownResetLabels: [String: String] = [:]
    
    private override init() {
        super.init()
    }
    
    // MARK: - Sign In / Sign Out Window
    
    public func showSignInWindow(onComplete: @escaping () -> Void) {
        if let existing = signInWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        
        self.signInCompletion = onComplete
        
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: config)
        webView.navigationDelegate = self
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in to Gemini"
        window.center()
        window.contentView = webView
        window.delegate = self
        window.isReleasedWhenClosed = false
        
        self.signInWebView = webView
        self.signInWindow = window
        
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        
        webView.load(URLRequest(url: Self.signInURL))
    }
    
    public func signOut() async {
        lastKnownResetTimes.removeAll()
        lastKnownResetLabels.removeAll()
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let googleRecords = records.filter {
            $0.displayName.contains("google") || $0.displayName.contains("gemini")
        }
        if !googleRecords.isEmpty {
            await store.removeData(ofTypes: types, for: googleRecords)
        }
    }
    
    public func hasSessionCookies() async -> Bool {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return cookies.contains { cookie in
            let domain = cookie.domain.lowercased()
            return (domain.contains("gemini.google.com") || domain == ".google.com")
                && (cookie.name == "SID" || cookie.name == "__Secure-1PSID" || cookie.name == "__Secure-3PSID")
        }
    }
    
    // MARK: - Background Usage Probe
    
    public func fetchUsage() async -> ProviderStatus {
        guard await hasSessionCookies() else {
            return .needsSignIn(message: "Sign in to Gemini to view 5-hour & weekly usage")
        }
        
        // Cancel any lingering probe
        finishProbe(with: .unavailable(reason: "Cancelled"))
        
        return await withCheckedContinuation { continuation in
            self.probeContinuation = continuation
            
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            
            let hookScript = """
            (function() {
                window.__geminiUsagePayloads = [];
                const origFetch = window.fetch;
                window.fetch = async function(...args) {
                    const resp = await origFetch.apply(this, args);
                    try {
                        const url = (typeof args[0] === 'string') ? args[0] : (args[0] && args[0].url) || '';
                        if (url.includes('executeQuery') || url.includes('UsagePageQuery') || url.includes('GetUsageInfo') || url.includes('getUsageInfo')) {
                            const clone = resp.clone();
                            clone.text().then(t => {
                                if (t.includes('GXU_') || t.includes('windowRefreshesAt') || t.includes('percentageUsed') || t.includes('remaining') || t.includes('used')) {
                                    window.__geminiUsagePayloads.push(t);
                                }
                            }).catch(() => {});
                        }
                    } catch (e) {}
                    return resp;
                };
            })();
            """
            let userScript = WKUserScript(source: hookScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            config.userContentController.addUserScript(userScript)
            
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            webView.navigationDelegate = self
            self.probeWebView = webView
            
            webView.load(URLRequest(url: Self.usageURL))
            
            self.probeTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                await MainActor.run {
                    self?.finishProbe(with: .unavailable(reason: "Timed out loading Gemini usage"))
                }
            }
            
            self.probePollTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                for _ in 0..<32 {
                    if Task.isCancelled { return }
                    guard let self = self, let wv = self.probeWebView else { return }
                    if let result = await self.inspectProbeWebView(wv) {
                        self.finishProbe(with: result)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }
    
    private func inspectProbeWebView(_ webView: WKWebView) async -> ProviderStatus? {
        if let host = webView.url?.host?.lowercased(), host.contains("accounts.google.com") {
            return .needsSignIn(message: "Gemini session expired — sign in again")
        }
        
        let domText = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String) ?? ""
        
        // 1. Check intercepted GraphQL payloads (exact ISO 8601 UTC timestamps)
        if let payloads = try? await webView.evaluateJavaScript("window.__geminiUsagePayloads || []") as? [String] {
            for raw in payloads {
                if var status = Self.parseGraphQLPayload(raw) {
                    if !domText.isEmpty {
                        status = Self.enrichGraphQLStatus(status, withRenderedText: domText)
                    }
                    return applyCachedResets(to: status)
                }
            }
        }
        
        // 2. Fallback: parse rendered DOM text on gemini.google.com/usage
        if !domText.isEmpty, let status = Self.parseRenderedUsageText(domText) {
            return applyCachedResets(to: status)
        }
        
        return nil
    }
    
    internal func resetCachedResetsForTesting() {
        lastKnownResetTimes.removeAll()
        lastKnownResetLabels.removeAll()
    }
    
    internal func applyCachedResets(to status: ProviderStatus, now: Date = Date()) -> ProviderStatus {
        guard case .loaded(let plan, let account, let groups, let note) = status else {
            return status
        }
        let updatedGroups = groups.map { group -> QuotaGroup in
            let updatedBuckets = group.buckets.map { bucket -> QuotaBucket in
                let isFiveHour = bucket.id == "gemini-app-5h"
                let maxAllowedDate = isFiveHour ? now.addingTimeInterval(TimestampParsing.fiveHourMaxWindow) : nil
                
                var resolvedDate = bucket.resetTime
                var resolvedLabel = bucket.resetLabel
                if let date = resolvedDate, let maxAllowed = maxAllowedDate, date > maxAllowed {
                    resolvedDate = nil
                    resolvedLabel = nil
                }
                
                if let date = resolvedDate {
                    lastKnownResetTimes[bucket.id] = date
                    if let label = resolvedLabel {
                        lastKnownResetLabels[bucket.id] = label
                    } else {
                        lastKnownResetLabels.removeValue(forKey: bucket.id)
                    }
                } else if bucket.usedPercent <= 0.1 {
                    // Fresh / unused window: clear any stale cache from the previous window.
                    lastKnownResetTimes.removeValue(forKey: bucket.id)
                    lastKnownResetLabels.removeValue(forKey: bucket.id)
                } else {
                    let cachedDate = lastKnownResetTimes[bucket.id]
                    let graceFloor = bucket.usedPercent >= 95 ? now.addingTimeInterval(-300) : now
                    let cacheStillValid: Bool = {
                        guard let cached = cachedDate, cached > graceFloor else { return false }
                        if let maxAllowed = maxAllowedDate, cached > maxAllowed { return false }
                        return true
                    }()
                    
                    if cacheStillValid, let cached = cachedDate {
                        resolvedDate = cached
                        if let label = resolvedLabel {
                            lastKnownResetLabels[bucket.id] = label
                        }
                    } else {
                        // Purge expired cache entries so stale labels/dates never linger.
                        lastKnownResetTimes.removeValue(forKey: bucket.id)
                        if resolvedLabel == nil {
                            lastKnownResetLabels.removeValue(forKey: bucket.id)
                        } else if let label = resolvedLabel {
                            lastKnownResetLabels[bucket.id] = label
                        }
                    }
                }
                
                return QuotaBucket(
                    id: bucket.id,
                    label: bucket.label,
                    usedPercent: bucket.usedPercent,
                    resetTime: resolvedDate,
                    resetLabel: resolvedLabel
                )
            }
            return QuotaGroup(id: group.id, title: group.title, buckets: updatedBuckets)
        }
        return .loaded(plan: plan, account: account, groups: updatedGroups, note: note)
    }
    
    private func finishProbe(with status: ProviderStatus) {
        probeTimeoutTask?.cancel()
        probeTimeoutTask = nil
        probePollTask?.cancel()
        probePollTask = nil
        probeWebView?.stopLoading()
        probeWebView?.navigationDelegate = nil
        probeWebView = nil
        
        if let cont = probeContinuation {
            probeContinuation = nil
            cont.resume(returning: status)
        }
    }
    
    // MARK: - WKNavigationDelegate & NSWindowDelegate
    
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === signInWebView {
            guard let url = webView.url,
                  let host = url.host?.lowercased(),
                  host.contains("gemini.google.com") else {
                return
            }
            // Only auto-close once Google session cookies are actually present
            Task { @MainActor [weak self] in
                guard let self = self, await self.hasSessionCookies() else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                self.closeSignInWindowAndNotify()
            }
        } else if webView === probeWebView {
            if let host = webView.url?.host?.lowercased(), host.contains("accounts.google.com") {
                finishProbe(with: .needsSignIn(message: "Gemini session expired — sign in again"))
            }
        }
    }
    
    public func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === signInWindow {
            signInWebView?.navigationDelegate = nil
            signInWebView = nil
            signInWindow = nil
            let cb = signInCompletion
            signInCompletion = nil
            cb?()
        }
    }
    
    private func closeSignInWindowAndNotify() {
        let win = signInWindow
        let cb = signInCompletion
        signInCompletion = nil
        signInWebView?.navigationDelegate = nil
        signInWebView = nil
        signInWindow = nil
        win?.close()
        cb?()
    }
    
    // MARK: - Parsers
    
    private static let graphQLResetKeys: [String] = [
        "windowRefreshesAt", "window_refreshes_at",
        "refreshesAt", "refreshes_at",
        "windowResetAt", "window_reset_at",
        "resetTime", "reset_time",
        "resetsAt", "resets_at",
        "resetAt", "reset_at",
        "nextResetTime", "next_reset_time",
        "refreshTime", "refresh_time",
        "resetTimestamp", "reset_timestamp",
        "nextResetAt", "next_reset_at",
        "limitResetTime", "limit_reset_time"
    ]
    
    private enum ExtractedPercent {
        case directPercent(Double)         // already 0...100 (e.g. percentUsed, usedPercent, remainingPercent)
        case fraction(Double)              // 0...1 (e.g. usedFraction, remainingFraction)
        case ambiguousPercent(Double, exhaustedHint: Bool) // percentageUsed (can be 0...1 or 0...100 depending on API version)
    }
    
    private struct GraphQLPoolRecord {
        let percent: ExtractedPercent?
        let resetDate: Date?
    }
    
    internal static func parseGraphQLPayload(_ raw: String) -> ProviderStatus? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix(")]}'") {
            cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        
        var fiveHourRecord: GraphQLPoolRecord?
        var weeklyRecord: GraphQLPoolRecord?
        var planName: String?
        
        func poolType(of dict: [String: Any]) -> String? {
            for key in ["poolType", "pool_type", "windowType", "window_type", "quotaWindow", "quota_window", "quotaType", "type", "id", "window"] {
                if let s = dict[key] as? String, !s.isEmpty {
                    let upper = s.uppercased()
                    if upper.contains("GXU_FIVE_HOURLY") || upper.contains("FIVE_HOUR") || upper.contains("FIVE_HOURLY") {
                        return "5h"
                    }
                    if upper.contains("GXU_WEEKLY") || upper.contains("WEEKLY") {
                        return "weekly"
                    }
                }
            }
            return nil
        }
        
        func numericValue(_ value: Any?) -> Double? {
            guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                if let str = value as? String {
                    return Double(str.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return nil
            }
            return num.doubleValue
        }
        
        func hasExhaustedHint(_ dict: [String: Any]) -> Bool {
            if let b = dict["isExhausted"] as? Bool, b { return true }
            if let b = dict["limitReached"] as? Bool, b { return true }
            if let status = (dict["status"] as? String) ?? (dict["state"] as? String) {
                let u = status.uppercased()
                if u.contains("EXHAUST") || u.contains("REACHED") || u.contains("DEPLETED") {
                    return true
                }
            }
            return false
        }
        
        // Extract percent and reset timestamp from a matched pool dict and its nested
        // non-pool sub-objects (such as `gxu: { windowRefreshesAt: ... }`).
        func extractPoolFields(from dict: [String: Any]) -> (percent: ExtractedPercent?, resetDate: Date?) {
            var percent: ExtractedPercent?
            var resetDate: Date?
            let exhausted = hasExhaustedHint(dict)
            
            // 1. Direct percentage/fraction keys on this dict
            if let v = numericValue(dict["percentUsed"]) ?? numericValue(dict["usedPercent"])
                ?? numericValue(dict["percent_used"]) ?? numericValue(dict["used_percent"]) {
                percent = .directPercent(v)
            } else if let v = numericValue(dict["percentageUsed"]) ?? numericValue(dict["percentage_used"]) {
                percent = .ambiguousPercent(v, exhaustedHint: exhausted)
            } else if let frac = numericValue(dict["usedFraction"]) ?? numericValue(dict["used_fraction"]) {
                percent = .fraction(frac)
            } else if let rem = numericValue(dict["remainingFraction"]) ?? numericValue(dict["remaining_fraction"]) {
                percent = .fraction(1.0 - rem)
            } else if let remPct = numericValue(dict["remainingPercent"]) ?? numericValue(dict["remainingPercentage"]) {
                percent = remPct <= 1.0 && remPct > 0 ? .fraction(1.0 - remPct) : .directPercent(100.0 - remPct)
            }
            
            // 2. Direct reset timestamp keys on this dict
            for key in graphQLResetKeys {
                if let d = TimestampParsing.parseJSONTimestamp(dict[key]) {
                    resetDate = d
                    break
                }
            }
            
            // 3. Recurse into nested sub-objects (e.g. `gxu`, `resetInfo`, `window`) that are not sibling pools
            for (_, val) in dict {
                guard percent == nil || resetDate == nil else { break }
                if let subDict = val as? [String: Any], poolType(of: subDict) == nil {
                    let sub = extractPoolFields(from: subDict)
                    if percent == nil { percent = sub.percent }
                    if resetDate == nil { resetDate = sub.resetDate }
                }
            }
            
            return (percent, resetDate)
        }
        
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                if let p = (dict["planName"] as? String)
                    ?? (dict["plan_name"] as? String)
                    ?? (dict["tier"] as? String)
                    ?? (dict["subscriptionTier"] as? String),
                   !p.isEmpty {
                    planName = p
                }
                
                if let kind = poolType(of: dict) {
                    let extracted = extractPoolFields(from: dict)
                    if kind == "5h" {
                        fiveHourRecord = GraphQLPoolRecord(
                            percent: extracted.percent ?? fiveHourRecord?.percent,
                            resetDate: extracted.resetDate ?? fiveHourRecord?.resetDate
                        )
                    } else if kind == "weekly" {
                        weeklyRecord = GraphQLPoolRecord(
                            percent: extracted.percent ?? weeklyRecord?.percent,
                            resetDate: extracted.resetDate ?? weeklyRecord?.resetDate
                        )
                    }
                }
                
                for (_, val) in dict {
                    walk(val)
                }
            } else if let arr = node as? [Any] {
                for item in arr {
                    walk(item)
                }
            }
        }
        
        walk(json)
        
        // Determine whether ambiguous `percentageUsed` values in this payload use [0, 1] or [0, 100].
        let ambiguousValues: [Double] = [fiveHourRecord?.percent, weeklyRecord?.percent].compactMap { item in
            if case .ambiguousPercent(let v, _) = item { return v }
            return nil
        }
        let payloadUsesFractionScale = ambiguousValues.contains(where: { $0 > 0 && $0 < 1 })
        let payloadUsesHundredScale = ambiguousValues.contains(where: { $0 > 1 })
        
        func resolvePercent(_ extracted: ExtractedPercent?) -> Double? {
            guard let extracted = extracted else { return nil }
            switch extracted {
            case .directPercent(let v):
                return (v > 0 && v < 1) ? v * 100.0 : v
            case .fraction(let f):
                return f * 100.0
            case .ambiguousPercent(let v, let exhaustedHint):
                if payloadUsesFractionScale {
                    return v * 100.0
                }
                if payloadUsesHundredScale {
                    return v
                }
                if v > 0 && v < 1 {
                    return v * 100.0
                }
                if v == 1.0 && exhaustedHint {
                    return 100.0
                }
                return v
            }
        }
        
        var buckets: [QuotaBucket] = []
        if let five = resolvePercent(fiveHourRecord?.percent) {
            buckets.append(QuotaBucket(
                id: "gemini-app-5h",
                label: "5-Hour",
                usedPercent: five,
                resetTime: fiveHourRecord?.resetDate
            ))
        }
        if let week = resolvePercent(weeklyRecord?.percent) {
            buckets.append(QuotaBucket(
                id: "gemini-app-weekly",
                label: "Weekly",
                usedPercent: week,
                resetTime: weeklyRecord?.resetDate
            ))
        }
        
        guard !buckets.isEmpty else { return nil }
        let group = QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: buckets)
        return .loaded(plan: planName, account: nil, groups: [group])
    }
    
    internal static func enrichGraphQLStatus(
        _ status: ProviderStatus,
        withRenderedText text: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ProviderStatus {
        guard case .loaded(let plan, let account, let groups, let note) = status else {
            return status
        }
        let resolvedPlan = plan ?? extractPlanName(from: text)
        let needsResetFallback = groups.flatMap(\.buckets).contains { $0.resetTime == nil }
        guard resolvedPlan != plan || needsResetFallback else {
            return status
        }
        
        var domBucketsById: [String: QuotaBucket] = [:]
        if needsResetFallback,
           case .loaded(_, _, let domGroups, _) = parseRenderedUsageText(text, now: now, calendar: calendar) {
            for b in domGroups.flatMap(\.buckets) {
                domBucketsById[b.id] = b
            }
        }
        
        let enrichedGroups = groups.map { group -> QuotaGroup in
            let updatedBuckets = group.buckets.map { bucket -> QuotaBucket in
                guard bucket.resetTime == nil, let domBucket = domBucketsById[bucket.id] else {
                    return bucket
                }
                return QuotaBucket(
                    id: bucket.id,
                    label: bucket.label,
                    usedPercent: bucket.usedPercent,
                    resetTime: domBucket.resetTime,
                    resetLabel: bucket.resetLabel ?? domBucket.resetLabel
                )
            }
            return QuotaGroup(id: group.id, title: group.title, buckets: updatedBuckets)
        }
        
        return .loaded(plan: resolvedPlan, account: account, groups: enrichedGroups, note: note)
    }
    
    internal static func extractPlanName(from text: String) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for line in lines {
            let l = line.lowercased()
            if l == "pro" || l == "ultra" || l == "plus" || l == "google ai pro" || l == "google ai ultra" {
                return line
            }
        }
        return nil
    }
    
    internal static func parseRenderedUsageText(
        _ text: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ProviderStatus? {
        let lower = text.lowercased()
        guard lower.contains("% used") || lower.contains("limit reached") || lower.contains("reached your limit") else { return nil }
        
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        var fiveHourPercent: Double?
        var fiveHourResetDate: Date?
        var fiveHourResetLabel: String?
        var weeklyPercent: Double?
        var weeklyResetDate: Date?
        var weeklyResetLabel: String?
        var planName: String?
        var activeSection: String? = nil
        
        for (i, line) in lines.enumerated() {
            let l = line.lowercased()
            if l == "pro" || l == "ultra" || l == "plus" || l == "google ai pro" || l == "google ai ultra" {
                planName = line
            }
            
            let isWeeklyCue = l.contains("weekly") || l.contains("7-day") || l.contains("7 day")
            let isFiveHourCue = l.contains("5-hour")
                || l.contains("5 hour")
                || l.contains("5-hr")
                || l.contains("current usage")
                || l.contains("current session")
                || l.contains("current limit")
                || l.contains("current window")
                || l.contains("short-term")
                || l == "current"
            
            if isWeeklyCue && !isFiveHourCue {
                activeSection = "weekly"
            } else if isFiveHourCue && !isWeeklyCue {
                activeSection = "5h"
            }
            
            if let pct = extractPercentUsed(from: line) {
                let prevLower = i > 0 ? lines[i - 1].lowercased() : ""
                let context = prevLower + " " + l
                if context.contains("weekly") || context.contains("7-day") || activeSection == "weekly" {
                    weeklyPercent = pct
                    activeSection = "weekly"
                } else if isFiveHourCue || context.contains("current") || context.contains("5-hour") || context.contains("5 hour") || fiveHourPercent == nil {
                    fiveHourPercent = pct
                    activeSection = "5h"
                } else if weeklyPercent == nil {
                    weeklyPercent = pct
                    activeSection = "weekly"
                }
            }
            
            let isResetLine = l.contains("reset")
                || l.contains("refresh")
                || l.contains("available again")
                || l.contains("try again")
            
            if isResetLine {
                let targetSection: String?
                if isWeeklyCue && !isFiveHourCue {
                    targetSection = "weekly"
                } else if isFiveHourCue && !isWeeklyCue {
                    targetSection = "5h"
                } else if let active = activeSection {
                    targetSection = active
                } else if fiveHourPercent != nil && weeklyPercent == nil {
                    targetSection = "5h"
                } else if weeklyPercent != nil && fiveHourPercent == nil {
                    targetSection = "weekly"
                } else {
                    targetSection = nil
                }
                
                let maxDur: TimeInterval? = (targetSection == "5h") ? TimestampParsing.fiveHourMaxWindow : nil
                let parsedDate = TimestampParsing.parseResetPhrase(
                    line,
                    now: now,
                    calendar: calendar,
                    maxExpectedDuration: maxDur
                )
                
                let looksLikeStatusLine = l.hasPrefix("reset")
                    || l.hasPrefix("refresh")
                    || l.contains("resets ")
                    || l.contains("refreshes ")
                    || l.contains("available again")
                    || l.contains("try again")
                let isExplanatoryProse = l.contains("every 5 hours")
                    || l.contains("every week")
                    || l.contains("learn more")
                    || l.contains("how usage")
                
                guard parsedDate != nil || (looksLikeStatusLine && !isExplanatoryProse) else {
                    continue
                }
                
                switch targetSection {
                case "5h":
                    // Reject dates that are clearly outside a 5-hour window (e.g. a multi-day weekly date).
                    if let d = parsedDate, d.timeIntervalSince(now) > TimestampParsing.fiveHourMaxWindow {
                        continue
                    }
                    if let d = parsedDate {
                        if fiveHourResetDate == nil {
                            fiveHourResetDate = d
                            fiveHourResetLabel = line
                        }
                    } else if fiveHourResetDate == nil && fiveHourResetLabel == nil {
                        fiveHourResetLabel = line
                    }
                    
                case "weekly":
                    if let d = parsedDate {
                        if weeklyResetDate == nil {
                            weeklyResetDate = d
                            weeklyResetLabel = line
                        }
                    } else if weeklyResetDate == nil && weeklyResetLabel == nil {
                        weeklyResetLabel = line
                    }
                    
                default:
                    // Unscoped fallback only if a parsed date clearly fits one bucket.
                    if let d = parsedDate {
                        if d.timeIntervalSince(now) <= TimestampParsing.fiveHourMaxWindow, fiveHourResetDate == nil {
                            fiveHourResetDate = d
                            fiveHourResetLabel = line
                        } else if d.timeIntervalSince(now) > TimestampParsing.fiveHourMaxWindow, weeklyResetDate == nil {
                            weeklyResetDate = d
                            weeklyResetLabel = line
                        }
                    }
                }
            }
        }
        
        var buckets: [QuotaBucket] = []
        if let five = fiveHourPercent {
            buckets.append(QuotaBucket(
                id: "gemini-app-5h",
                label: "5-Hour",
                usedPercent: five,
                resetTime: fiveHourResetDate,
                resetLabel: fiveHourResetLabel
            ))
        }
        if let week = weeklyPercent {
            buckets.append(QuotaBucket(
                id: "gemini-app-weekly",
                label: "Weekly",
                usedPercent: week,
                resetTime: weeklyResetDate,
                resetLabel: weeklyResetLabel
            ))
        }
        
        guard !buckets.isEmpty else { return nil }
        let group = QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: buckets)
        return .loaded(plan: planName, account: nil, groups: [group])
    }
    
    private static func extractPercentUsed(from line: String) -> Double? {
        let pattern = #"(\d+(?:\.\d+)?)\s*%\s*used"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return Double(line[range])
    }
}
