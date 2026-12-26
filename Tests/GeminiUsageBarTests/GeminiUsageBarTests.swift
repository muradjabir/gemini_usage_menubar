import Foundation
import Testing
@testable import GeminiUsageBar

private func makeMountainCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: -7 * 3600)!
    return cal
}

private func makeDate(_ iso: String) -> Date {
    TimestampParsing.parseISO8601(iso)!
}

@Test func quotaBucketClampsPercentUsed() async throws {
    let low = QuotaBucket(id: "a", label: "5-Hour", usedPercent: -12)
    let high = QuotaBucket(id: "b", label: "Weekly", usedPercent: 145)
    #expect(low.usedPercent == 0)
    #expect(high.usedPercent == 100)
}

@Test func quotaBucketFormatsResetCountdown() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let in2h15m = QuotaBucket(id: "a", label: "5-Hour", usedPercent: 40, resetTime: now.addingTimeInterval(2 * 3600 + 15 * 60))
    let in3d4h = QuotaBucket(id: "b", label: "Weekly", usedPercent: 75, resetTime: now.addingTimeInterval(3 * 86400 + 4 * 3600))
    let subSecond = QuotaBucket(id: "d", label: "5-Hour", usedPercent: 50, resetTime: now.addingTimeInterval(0.5))
    let past = QuotaBucket(id: "c", label: "5-Hour", usedPercent: 100, resetTime: now.addingTimeInterval(-10))

    #expect(in2h15m.resetCountdownText(from: now) == "Resets in 2h 15m")
    #expect(in3d4h.resetCountdownText(from: now) == "Resets in 3d 4h")
    #expect(subSecond.resetCountdownText(from: now) == "Resets in <1m")
    #expect(past.resetCountdownText(from: now) == "Resets in 0m")
}

// MARK: - TimestampParsing: Clock Time & 5-Hour Window Edge Cases

@Test func fiveHourClockTimeJustPassedDoesNotWrap24Hours() async throws {
    let cal = makeMountainCalendar()
    // Sat Dec 26, 2026 09:45:21 -07:00
    let now = makeDate("2026-12-26T09:45:21-07:00")

    // Reproduces the reported "Resets in 23h 58m" bug when the displayed minute just passed.
    let reset944 = TimestampParsing.parseResetPhrase(
        "Resets at 9:44 AM",
        now: now,
        calendar: cal,
        maxExpectedDuration: TimestampParsing.fiveHourMaxWindow
    )
    #expect(reset944 == makeDate("2026-12-26T09:44:00-07:00"))
    let bucket944 = QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 41, resetTime: reset944)
    #expect(bucket944.resetCountdownText(from: now) == "Resets in 0m")

    // Exact current minute (second == 0 puts 09:45:00 <= 09:45:21) must not jump to 23h 59m.
    let reset945 = TimestampParsing.parseResetPhrase(
        "Resets at 9:45 AM",
        now: now,
        calendar: cal,
        maxExpectedDuration: TimestampParsing.fiveHourMaxWindow
    )
    #expect(reset945 == makeDate("2026-12-26T09:45:00-07:00"))

    // Normal future time in same day
    let reset243 = TimestampParsing.parseResetPhrase(
        "Resets at 2:43 PM",
        now: now,
        calendar: cal,
        maxExpectedDuration: TimestampParsing.fiveHourMaxWindow
    )
    #expect(reset243 == makeDate("2026-12-26T14:43:00-07:00"))
}

@Test func fiveHourClockTimeWrapsLegitimatelyAcrossMidnight() async throws {
    let cal = makeMountainCalendar()
    // Sat Dec 26, 2026 22:15:00 -07:00 (10:15 PM)
    let now = makeDate("2026-12-26T22:15:00-07:00")

    let reset230 = TimestampParsing.parseResetPhrase(
        "Resets at 2:30 AM",
        now: now,
        calendar: cal,
        maxExpectedDuration: TimestampParsing.fiveHourMaxWindow
    )
    #expect(reset230 == makeDate("2026-12-27T02:30:00-07:00"))
    let bucket = QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 60, resetTime: reset230)
    #expect(bucket.resetCountdownText(from: now) == "Resets in 4h 15m")
}

@Test func weekdayOnlyResetResolvesNextOccurrenceNotNextYear() async throws {
    let cal = makeMountainCalendar()
    // Sat Dec 26, 2026 09:45:21 -07:00
    let now = makeDate("2026-12-26T09:45:21-07:00")

    let monReset = TimestampParsing.parseResetPhrase("Resets Mon at 2:30 PM", now: now, calendar: cal)
    #expect(monReset == makeDate("2026-12-28T14:30:00-07:00"))

    let friReset = TimestampParsing.parseResetPhrase("Resets Friday, 10:00 AM", now: now, calendar: cal)
    #expect(friReset == makeDate("2027-01-01T10:00:00-07:00"))
}

@Test func resetPhraseHandlesUnicodeSpacesTodayTomorrowTimeZonesAndYearRollover() async throws {
    let cal = makeMountainCalendar()
    let now = makeDate("2026-12-26T09:45:21-07:00")

    // Narrow no-break space (U+202F) from Intl.DateTimeFormat
    let nnbsp = TimestampParsing.parseResetPhrase("Resets Dec 30, 9:43\u{202F}AM", now: now, calendar: cal)
    #expect(nnbsp == makeDate("2026-12-30T09:43:00-07:00"))

    // Explicit weekday + month + day
    let withWeekday = TimestampParsing.parseResetPhrase("Resets Thu, Dec 31 at 9:44 AM", now: now, calendar: cal)
    #expect(withWeekday == makeDate("2026-12-31T09:44:00-07:00"))

    // Explicit year rollover into Jan 2027
    let nextYear = TimestampParsing.parseResetPhrase("Resets Jan 2 at 10:00 AM", now: now, calendar: cal)
    #expect(nextYear == makeDate("2027-01-02T10:00:00-07:00"))

    // Reverse boundary: viewing just-passed Dec 31 reset on Jan 1
    let jan1 = makeDate("2027-01-01T00:05:00-07:00")
    let dec31 = TimestampParsing.parseResetPhrase("Resets Dec 31 at 11:59 PM", now: jan1, calendar: cal)
    #expect(dec31 == makeDate("2026-12-31T23:59:00-07:00"))

    // Explicit "today" and "tomorrow"
    let today = TimestampParsing.parseResetPhrase("Resets today at 9:44 AM", now: now, calendar: cal)
    #expect(today == makeDate("2026-12-26T09:44:00-07:00"))

    let tomorrow = TimestampParsing.parseResetPhrase("Resets tomorrow at 1:15 AM", now: now, calendar: cal)
    #expect(tomorrow == makeDate("2026-12-27T01:15:00-07:00"))

    // Explicit UTC timezone suffix
    let utcTime = TimestampParsing.parseResetPhrase(
        "Resets at 9:43 PM UTC",
        now: now,
        calendar: cal,
        maxExpectedDuration: TimestampParsing.fiveHourMaxWindow
    )
    #expect(utcTime == makeDate("2026-12-26T21:43:00Z"))

    // Word boundary protection on relative patterns (must not parse "1 month" as 1 minute)
    let monthPhrase = TimestampParsing.parseResetPhrase("Resets in 1 month", now: now, calendar: cal)
    #expect(monthPhrase == nil)

    // Relative duration & less-than-a-minute
    let rel = TimestampParsing.parseResetPhrase("Resets in 4h 58m", now: now, calendar: cal)
    #expect(rel == now.addingTimeInterval(4 * 3600 + 58 * 60))
    let lt1m = TimestampParsing.parseResetPhrase("Resets in less than a minute", now: now, calendar: cal)
    #expect(lt1m == now.addingTimeInterval(30))
}

@Test func parseJSONTimestampHandlesISOEpochAndProtobufObjects() async throws {
    let expected = makeDate("2026-12-26T21:43:00Z")
    let epochSec = expected.timeIntervalSince1970

    #expect(TimestampParsing.parseJSONTimestamp("2026-12-26T21:43:00.000000000Z") == expected)
    #expect(TimestampParsing.parseJSONTimestamp(epochSec) == expected)
    #expect(TimestampParsing.parseJSONTimestamp(epochSec * 1000.0) == expected)
    #expect(TimestampParsing.parseJSONTimestamp(String(Int(epochSec))) == expected)
    #expect(TimestampParsing.parseJSONTimestamp(["seconds": String(Int(epochSec)), "nanos": 0]) == expected)
    #expect(TimestampParsing.parseJSONTimestamp(0) == nil)
    #expect(TimestampParsing.parseJSONTimestamp(true) == nil)
}

// MARK: - Gemini Web Session Parsers & Reset Cache

@Test @MainActor func geminiGraphQLParsesRealGetUsageInfoSchemaWithXSSI() async throws {
    let payload = """
    )]}'
    {
      "data": {
        "viewer": {
          "rpcs": {
            "getUsageInfo": {
              "pools": [
                {
                  "poolType": "GXU_FIVE_HOURLY",
                  "percentageUsed": 0.41,
                  "gxu": {
                    "windowRefreshesAt": "2026-12-26T21:43:00Z"
                  }
                },
                {
                  "poolType": "GXU_WEEKLY",
                  "percentageUsed": 0.18,
                  "gxu": {
                    "windowRefreshesAt": "2027-01-02T16:00:00Z"
                  }
                }
              ]
            }
          }
        }
      }
    }
    """

    let status = GeminiWebSessionManager.parseGraphQLPayload(payload)
    guard case .loaded(_, _, let groups, _) = status else {
        Issue.record("Expected loaded status from GraphQL payload")
        return
    }
    let buckets = groups.flatMap(\.buckets)
    #expect(buckets.count == 2)
    #expect(buckets[0].id == "gemini-app-5h")
    #expect(buckets[0].usedPercent == 41.0)
    #expect(buckets[0].resetTime == makeDate("2026-12-26T21:43:00Z"))
    #expect(buckets[1].id == "gemini-app-weekly")
    #expect(buckets[1].usedPercent == 18.0)
    #expect(buckets[1].resetTime == makeDate("2027-01-02T16:00:00Z"))
}

@Test @MainActor func geminiRenderedTextPreventsCrossSectionLeakAndProseHijack() async throws {
    let cal = makeMountainCalendar()
    let now = makeDate("2026-12-26T09:45:21-07:00")

    let pageText = """
    PRO
    Usage limits
    Usage limits reset every 5 hours and weekly based on your current plan.
    Current usage
    41% used
    Resets at 9:44 AM
    Weekly limit
    18% used
    Resets Thu, Dec 31 at 9:44 AM
    """

    let status = GeminiWebSessionManager.parseRenderedUsageText(pageText, now: now, calendar: cal)
    guard case .loaded(let plan, _, let groups, _) = status else {
        Issue.record("Expected loaded status from rendered DOM text")
        return
    }
    #expect(plan == "PRO")
    let buckets = groups.flatMap(\.buckets)
    #expect(buckets.count == 2)
    #expect(buckets[0].id == "gemini-app-5h")
    #expect(buckets[0].usedPercent == 41)
    #expect(buckets[0].resetTime == makeDate("2026-12-26T09:44:00-07:00"))
    #expect(buckets[0].resetCountdownText(from: now) == "Resets in 0m")

    #expect(buckets[1].id == "gemini-app-weekly")
    #expect(buckets[1].usedPercent == 18)
    #expect(buckets[1].resetTime == makeDate("2026-12-31T09:44:00-07:00"))
    #expect(buckets[1].resetCountdownText(from: now) == "Resets in 4d 23h")
}

@Test @MainActor func geminiResetCachePurgesExpiredEntriesAndRejectsOversizedFiveHour() async throws {
    let manager = GeminiWebSessionManager.shared
    manager.resetCachedResetsForTesting()
    defer { manager.resetCachedResetsForTesting() }

    let now = makeDate("2026-12-26T09:45:21-07:00")

    // 1. A bogus 23h 58m reset on 5-hour must be rejected and not cached.
    let bogus = ProviderStatus.loaded(
        plan: "PRO",
        account: nil,
        groups: [QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: [
            QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 41, resetTime: now.addingTimeInterval(23 * 3600 + 58 * 60))
        ])]
    )
    let sanitized = manager.applyCachedResets(to: bogus, now: now)
    if case .loaded(_, _, let groups, _) = sanitized {
        #expect(groups[0].buckets[0].resetTime == nil)
    } else {
        Issue.record("Expected loaded status")
    }

    // 2. Valid 5h reset is cached when present and preserved when quota hits 100% and omits the line.
    let validReset = now.addingTimeInterval(2 * 3600)
    let validStatus = ProviderStatus.loaded(
        plan: "PRO",
        account: nil,
        groups: [QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: [
            QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 80, resetTime: validReset, resetLabel: "Resets at 11:45 AM")
        ])]
    )
    _ = manager.applyCachedResets(to: validStatus, now: now)

    let exhaustedNoReset = ProviderStatus.loaded(
        plan: "PRO",
        account: nil,
        groups: [QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: [
            QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 100, resetTime: nil, resetLabel: nil)
        ])]
    )
    let preserved = manager.applyCachedResets(to: exhaustedNoReset, now: now.addingTimeInterval(300))
    if case .loaded(_, _, let groups, _) = preserved {
        #expect(groups[0].buckets[0].resetTime == validReset)
    } else {
        Issue.record("Expected loaded status")
    }

    // 3. After the reset time expires, both cached date AND cached label must be purged (not resurrected).
    let afterExpiry = manager.applyCachedResets(
        to: ProviderStatus.loaded(
            plan: "PRO",
            account: nil,
            groups: [QuotaGroup(id: "gemini-app", title: "Usage Limits", buckets: [
                QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 10, resetTime: nil, resetLabel: nil)
            ])]
        ),
        now: validReset.addingTimeInterval(600)
    )
    if case .loaded(_, _, let groups, _) = afterExpiry {
        #expect(groups[0].buckets[0].resetTime == nil)
        #expect(groups[0].buckets[0].resetLabel == nil)
    } else {
        Issue.record("Expected loaded status")
    }
}

// MARK: - Antigravity Window Classification & Timestamp Logic

@Test func antigravityWeeklyBucketUnder24HoursIsNotMislabeledFiveHour() async throws {
    let now = makeDate("2026-12-26T09:45:00-07:00")
    let candidates = [
        QuotaBucket(id: "model-a", label: "Gemini Pro", usedPercent: 30, resetTime: now.addingTimeInterval(3 * 3600)),
        QuotaBucket(id: "model-b", label: "Gemini Pro Pool", usedPercent: 65, resetTime: now.addingTimeInterval(18 * 3600))
    ]

    let buckets = AntigravityUsageProvider.buildWindowedBuckets(
        poolName: "Gemini",
        poolId: "agy-gemini-pool",
        candidates: candidates,
        now: now
    )

    #expect(buckets.count == 2)
    #expect(buckets[0].id == "agy-gemini-pool-5h")
    #expect(buckets[0].label == "Gemini (5-Hour)")
    #expect(buckets[0].usedPercent == 30)
    #expect(buckets[1].id == "agy-gemini-pool-weekly")
    #expect(buckets[1].label == "Gemini (Weekly)")
    #expect(buckets[1].usedPercent == 65)
}

@Test func antigravityDailyBucketIsNotMislabeledFiveHourAndPreservesTieResetTime() async throws {
    let now = makeDate("2026-12-26T09:45:00-07:00")
    let expectedReset = now.addingTimeInterval(4 * 3600)
    let candidates = [
        QuotaBucket(id: "gem-5h-a", label: "Gemini 5h", usedPercent: 0, resetTime: nil),
        QuotaBucket(id: "gem-5h-b", label: "Gemini 5-hour", usedPercent: 0, resetTime: expectedReset),
        QuotaBucket(id: "gem-daily", label: "Gemini Daily", usedPercent: 25, resetTime: now.addingTimeInterval(20 * 3600))
    ]

    let buckets = AntigravityUsageProvider.buildWindowedBuckets(
        poolName: "Gemini",
        poolId: "agy-gemini-pool",
        candidates: candidates,
        now: now
    )

    #expect(buckets.count == 2)
    #expect(buckets[0].id == "agy-gemini-pool-5h")
    #expect(buckets[0].resetTime == expectedReset)
    #expect(buckets[1].id == "agy-gemini-pool-daily")
    #expect(buckets[1].label == "Gemini (Daily)")
}

@Test func antigravityDoesNotDropUnknownWeeklyBucketWhenHourlyLabelExists() async throws {
    let now = makeDate("2026-12-26T09:45:00-07:00")
    let candidates = [
        QuotaBucket(id: "gem-5h", label: "Gemini 5-hour", usedPercent: 20, resetTime: now.addingTimeInterval(2 * 3600)),
        QuotaBucket(id: "gem-cap", label: "Gemini Pro", usedPercent: 55, resetTime: now.addingTimeInterval(4 * 86400))
    ]

    let buckets = AntigravityUsageProvider.buildWindowedBuckets(
        poolName: "Gemini",
        poolId: "agy-gemini-pool",
        candidates: candidates,
        now: now
    )

    #expect(buckets.count == 2)
    #expect(buckets[0].id == "agy-gemini-pool-5h")
    #expect(buckets[1].id == "agy-gemini-pool-weekly")
    #expect(buckets[1].usedPercent == 55)
}

// MARK: - Gemini CLI Quota Parsing

@Test func geminiCLIQuotaPrefersNonNilEarlierResetOnTie() async throws {
    let now = makeDate("2026-12-26T16:45:00Z")
    let json = """
    {
      "buckets": [
        { "modelId": "gemini-2.5-pro", "remainingFraction": 0.6 },
        { "modelId": "gemini-2.5-pro", "remainingFraction": 0.6, "resetTime": "2026-12-26T20:00:00Z" },
        { "modelId": "gemini-2.5-pro", "remainingFraction": 0.6, "resetTime": "2026-12-26T18:00:00Z" }
      ]
    }
    """
    let buckets = GeminiUsageProvider.parseUserQuotaBuckets(from: Data(json.utf8), now: now)
    #expect(buckets?.count == 1)
    #expect(buckets?[0].resetTime == makeDate("2026-12-26T18:00:00Z"))
}

// MARK: - Menu Bar Percentage Selection

@Test func antigravityMenuBarPrefersGeminiFiveHourAndIgnoresClaude() async throws {
    let group = QuotaGroup(
        id: "agy-pools",
        title: "Quota Pools",
        buckets: [
            QuotaBucket(id: "agy-gemini-pool-5h", label: "Gemini (5-Hour)", usedPercent: 18),
            QuotaBucket(id: "agy-gemini-pool-weekly", label: "Gemini (Weekly)", usedPercent: 45),
            QuotaBucket(id: "agy-claude-pool-5h", label: "Claude (5-Hour)", usedPercent: 0),
            QuotaBucket(id: "agy-claude-pool-weekly", label: "Claude (Weekly)", usedPercent: 80)
        ]
    )
    let status = ProviderStatus.loaded(plan: "Pro", account: nil, groups: [group])
    #expect(status.antigravityMenuBarUsedPercent == 18)
    #expect(status.maxUsedPercent == 80)
}

@Test func antigravityMenuBarFallsBackToGeminiWeeklyWhenFiveHourMissing() async throws {
    let group = QuotaGroup(
        id: "agy-pools",
        title: "Quota Pools",
        buckets: [
            QuotaBucket(id: "agy-gemini-pool-weekly", label: "Gemini (Weekly)", usedPercent: 22),
            QuotaBucket(id: "agy-claude-pool-5h", label: "Claude (5-Hour)", usedPercent: 80)
        ]
    )
    let status = ProviderStatus.loaded(plan: "Pro", account: nil, groups: [group])
    #expect(status.antigravityMenuBarUsedPercent == 22)
}

@Test func antigravityMenuBarReturnsNilWhenOnlyClaudeExists() async throws {
    let group = QuotaGroup(
        id: "agy-pools",
        title: "Quota Pools",
        buckets: [
            QuotaBucket(id: "agy-claude-pool-weekly", label: "Claude (Weekly)", usedPercent: 50)
        ]
    )
    let status = ProviderStatus.loaded(plan: "Pro", account: nil, groups: [group])
    #expect(status.antigravityMenuBarUsedPercent == nil)
}

@Test func geminiMenuBarPrefersFiveHourBucket() async throws {
    let group = QuotaGroup(
        id: "gemini-app",
        title: "Usage Limits",
        buckets: [
            QuotaBucket(id: "gemini-app-5h", label: "5-Hour", usedPercent: 12),
            QuotaBucket(id: "gemini-app-weekly", label: "Weekly", usedPercent: 64)
        ]
    )
    let status = ProviderStatus.loaded(plan: "Pro", account: nil, groups: [group])
    #expect(status.geminiMenuBarUsedPercent == 12)
}

@Test func geminiMenuBarFallsBackToMaxWhenFiveHourMissing() async throws {
    let group = QuotaGroup(
        id: "gemini-app",
        title: "Usage Limits",
        buckets: [
            QuotaBucket(id: "gemini-app-weekly", label: "Weekly", usedPercent: 64)
        ]
    )
    let status = ProviderStatus.loaded(plan: "Pro", account: nil, groups: [group])
    #expect(status.geminiMenuBarUsedPercent == 64)
}
