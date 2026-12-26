import Foundation

enum TimestampParsing {
    static let fiveHourMaxWindow: TimeInterval = 6 * 3600

    // MARK: - ISO 8601 & JSON Timestamps

    static func parseISO8601(_ str: String) -> Date? {
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: trimmed) { return d }

        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: trimmed)
    }

    static func parseJSONTimestamp(_ value: Any?) -> Date? {
        guard let value = value else { return nil }

        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let iso = parseISO8601(trimmed) {
                return iso
            }
            if let numeric = Double(trimmed), let date = epochDate(from: numeric) {
                return date
            }
            return nil
        }

        if let num = value as? NSNumber {
            // Avoid bridging JSON booleans (`true`/`false`) into NSNumber(1)/NSNumber(0).
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return nil
            }
            return epochDate(from: num.doubleValue)
        }

        // Protobuf Timestamp object: { "seconds": 1798303459, "nanos": 0 }
        if let dict = value as? [String: Any] {
            let seconds: Double? = {
                if let n = dict["seconds"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                    return n.doubleValue
                }
                if let s = dict["seconds"] as? String {
                    return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return nil
            }()
            if let sec = seconds, sec > 0 {
                let nanos: Double = {
                    if let n = dict["nanos"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                        return n.doubleValue
                    }
                    if let s = dict["nanos"] as? String {
                        return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                    }
                    return 0
                }()
                return epochDate(from: sec + nanos / 1_000_000_000.0)
            }
        }

        return nil
    }

    private static func epochDate(from raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        if raw >= 1e15 {
            // Microseconds
            return Date(timeIntervalSince1970: raw / 1_000_000.0)
        } else if raw >= 1e12 {
            // Milliseconds
            return Date(timeIntervalSince1970: raw / 1_000.0)
        } else if raw >= 1e9 {
            // Seconds (post-2001, prevents small integers like 0/1/5 from being parsed as 1970)
            return Date(timeIntervalSince1970: raw)
        }
        return nil
    }

    // MARK: - Rendered Reset Phrase Parsing

    static func parseResetPhrase(
        _ line: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        maxExpectedDuration: TimeInterval? = nil
    ) -> Date? {
        let normalizedLine = normalizeWhitespaceAndMeridiem(line)
        guard !normalizedLine.isEmpty else { return nil }
        let lower = normalizedLine.lowercased()

        // 1. Relative durations (e.g. "Resets in 2d 5h", "Resets in 1h 45m", "in 30 minutes", "< 1 minute")
        if lower.contains("less than a minute")
            || lower.contains("less than 1 minute")
            || lower.contains("< 1 minute")
            || lower.contains("< 1 min")
            || lower.contains("<1m") {
            return now.addingTimeInterval(30)
        }

        let hasRelativeCue = lower.contains(" in ")
            || lower.hasPrefix("in ")
            || (!lower.contains(":") && (lower.contains("remaining") || lower.contains("left") || lower.contains("until")))

        if hasRelativeCue {
            let relPatterns: [(String, Double)] = [
                (#"\b(\d+)\s*(?:days?|d)\b"#, 86400),
                (#"\b(\d+)\s*(?:hours?|hrs?|h)\b"#, 3600),
                (#"\b(\d+)\s*(?:minutes?|mins?|m)\b"#, 60),
                (#"\b(\d+)\s*(?:seconds?|secs?|s)\b"#, 1)
            ]
            var totalSeconds: Double = 0
            var matchedAny = false
            for (pattern, multiplier) in relPatterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                   let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
                   let range = Range(match.range(at: 1), in: lower),
                   let val = Double(lower[range]) {
                    totalSeconds += val * multiplier
                    matchedAny = true
                }
            }
            if matchedAny && totalSeconds > 0 {
                return now.addingTimeInterval(totalSeconds)
            }
        }

        // 2. Strip common leading phrases and surrounding punctuation
        var cleaned = normalizedLine
        for prefix in [
            "Resets at ", "Resets on ", "Resets ",
            "Refreshes at ", "Refreshes on ", "Refreshes ",
            "Available again at ", "Available again on ", "Available again ",
            "Try again at ", "Try again on ", "Try again "
        ] {
            if let range = cleaned.range(of: prefix, options: .caseInsensitive) {
                cleaned = String(cleaned[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:()")))
                break
            }
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:()")))
        guard !cleaned.isEmpty else { return nil }

        // 3. Extract optional trailing timezone token (e.g. "UTC", "PST", "GMT-7", "GMT+05:30")
        var parseCalendar = calendar
        if let (withoutTZ, tz) = stripTrailingTimeZone(from: cleaned) {
            cleaned = withoutTZ
            parseCalendar.timeZone = tz
        }

        let parseTimeZone = parseCalendar.timeZone

        // 4. Relative day keywords: "today ..." / "tomorrow ..."
        if let date = parseRelativeDayPhrase(cleaned, now: now, calendar: parseCalendar) {
            return date
        }

        // 5. Explicit-year date-time formats (preserve parsed year)
        let explicitYearFormats = [
            "EEE, MMM d, yyyy 'at' h:mm a",
            "EEE, MMM d, yyyy, h:mm a",
            "EEEE, MMMM d, yyyy 'at' h:mm a",
            "EEEE, MMMM d, yyyy, h:mm a",
            "MMM d, yyyy 'at' h:mm a",
            "MMMM d, yyyy 'at' h:mm a",
            "MMM d, yyyy, h:mm a",
            "MMMM d, yyyy, h:mm a",
            "MMM d, yyyy h:mm a",
            "MMMM d, yyyy h:mm a",
            "MMM d, yyyy 'at' HH:mm",
            "MMMM d, yyyy 'at' HH:mm",
            "MMM d, yyyy, HH:mm",
            "MMMM d, yyyy, HH:mm",
            "yyyy-MM-dd 'at' h:mm a",
            "yyyy-MM-dd HH:mm",
            "M/d/yyyy 'at' h:mm a",
            "M/d/yyyy, h:mm a",
            "M/d/yyyy HH:mm"
        ]
        for fmt in explicitYearFormats {
            if let parsed = makeFormatter(fmt, timeZone: parseTimeZone).date(from: cleaned) {
                return parsed
            }
        }

        // 6. Month+day (no year) date-time formats (with optional leading weekday)
        let monthDayFormats = [
            "EEE, MMM d 'at' h:mm a",
            "EEE, MMM d, h:mm a",
            "EEE, MMM d h:mm a",
            "EEE MMM d 'at' h:mm a",
            "EEE MMM d, h:mm a",
            "EEEE, MMMM d 'at' h:mm a",
            "EEEE, MMMM d, h:mm a",
            "EEEE, MMM d 'at' h:mm a",
            "EEEE, MMM d, h:mm a",
            "MMM d 'at' h:mm a",
            "MMMM d 'at' h:mm a",
            "MMM d, h:mm a",
            "MMMM d, h:mm a",
            "MMM d h:mm a",
            "MMMM d h:mm a",
            "MMM d 'at' h a",
            "MMMM d 'at' h a",
            "MMM d, h a",
            "MMMM d, h a",
            "EEE, MMM d 'at' HH:mm",
            "EEE, MMM d, HH:mm",
            "MMM d 'at' HH:mm",
            "MMMM d 'at' HH:mm",
            "MMM d, HH:mm",
            "MMMM d, HH:mm",
            "h:mm a 'on' MMM d",
            "h:mm a 'on' MMMM d",
            "h:mm a, MMM d",
            "h:mm a, MMMM d",
            "M/d 'at' h:mm a",
            "M/d, h:mm a",
            "M/d HH:mm"
        ]
        // Use a leap-year default date so Feb 29 parses cleanly before resolving the actual year.
        let leapRefDate = parseCalendar.date(from: DateComponents(year: 2024, month: 1, day: 1)) ?? now
        let currentYear = parseCalendar.component(.year, from: now)
        for fmt in monthDayFormats {
            let df = makeFormatter(fmt, timeZone: parseTimeZone)
            df.defaultDate = leapRefDate
            if let parsed = df.date(from: cleaned) {
                let comps = parseCalendar.dateComponents([.month, .day, .hour, .minute], from: parsed)
                if let resolved = resolveMonthDay(
                    month: comps.month ?? 1,
                    day: comps.day ?? 1,
                    hour: comps.hour ?? 0,
                    minute: comps.minute ?? 0,
                    currentYear: currentYear,
                    now: now,
                    calendar: parseCalendar
                ) {
                    return resolved
                }
            }
        }

        // 7. Weekday-only + clock time formats (e.g. "Mon at 2:30 PM", "Monday, 14:30")
        let weekdayFormats = [
            "EEE 'at' h:mm a",
            "EEEE 'at' h:mm a",
            "EEE, h:mm a",
            "EEEE, h:mm a",
            "EEE h:mm a",
            "EEEE h:mm a",
            "EEE 'at' h a",
            "EEEE 'at' h a",
            "EEE 'at' HH:mm",
            "EEEE 'at' HH:mm",
            "EEE, HH:mm",
            "EEEE, HH:mm",
            "EEE HH:mm",
            "EEEE HH:mm"
        ]
        for fmt in weekdayFormats {
            let df = makeFormatter(fmt, timeZone: parseTimeZone)
            df.defaultDate = now
            if let parsed = df.date(from: cleaned) {
                let comps = parseCalendar.dateComponents([.weekday, .hour, .minute], from: parsed)
                if let weekday = comps.weekday,
                   let resolved = resolveWeekdayTime(
                       weekday: weekday,
                       hour: comps.hour ?? 0,
                       minute: comps.minute ?? 0,
                       now: now,
                       calendar: parseCalendar
                   ) {
                    return resolved
                }
            }
        }

        // 8. Clock-time-only formats (e.g. "2:30 PM", "14:30", "3 PM")
        if let (hour, minute) = parseClockTime(cleaned, timeZone: parseTimeZone) {
            return resolveClockTime(
                hour: hour,
                minute: minute,
                now: now,
                calendar: parseCalendar,
                maxExpectedDuration: maxExpectedDuration
            )
        }

        // 9. Last resort: extract an inline clock time like "10:30 AM" inside a longer sentence,
        //    ONLY when no explicit date/weekday/tomorrow token is present (so we never drop a date).
        if !containsDateCue(cleaned) {
            let inlineTimePattern = #"\b(\d{1,2}:\d{2}\s*[APap][Mm])(?:\s+([A-Z]{2,5}|GMT[+-]\d{1,2}(?::\d{2})?))?\b"#
            if let regex = try? NSRegularExpression(pattern: inlineTimePattern),
               let match = regex.firstMatch(in: normalizedLine, range: NSRange(normalizedLine.startIndex..., in: normalizedLine)),
               let timeRange = Range(match.range(at: 1), in: normalizedLine) {
                let timeStr = String(normalizedLine[timeRange])
                var inlineCal = calendar
                if match.range(at: 2).location != NSNotFound,
                   let tzRange = Range(match.range(at: 2), in: normalizedLine),
                   let tz = parseTimeZoneToken(String(normalizedLine[tzRange])) {
                    inlineCal.timeZone = tz
                }
                if let (hour, minute) = parseClockTime(timeStr, timeZone: inlineCal.timeZone) {
                    return resolveClockTime(
                        hour: hour,
                        minute: minute,
                        now: now,
                        calendar: inlineCal,
                        maxExpectedDuration: maxExpectedDuration
                    )
                }
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func normalizeWhitespaceAndMeridiem(_ str: String) -> String {
        var s = str.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #"\ba\.m\.?"#, with: "AM", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"\bp\.m\.?"#, with: "PM", options: [.regularExpression, .caseInsensitive])
        return s
    }

    private static func makeFormatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = format
        return df
    }

    private static func stripTrailingTimeZone(from str: String) -> (String, TimeZone)? {
        let pattern = #"^(.*?)\s+([A-Za-z]{2,5}|GMT[+-]\d{1,2}(?::\d{2})?|UTC[+-]\d{1,2}(?::\d{2})?)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: str, range: NSRange(str.startIndex..., in: str)),
              let headRange = Range(match.range(at: 1), in: str),
              let tzRange = Range(match.range(at: 2), in: str) else {
            return nil
        }
        let token = String(str[tzRange])
        let upper = token.uppercased()
        // Never treat AM/PM or lowercase English words (like "at", "cat", "eat") as timezone abbreviations.
        if upper == "AM" || upper == "PM" { return nil }
        guard token == upper || upper.hasPrefix("GMT") || upper.hasPrefix("UTC") else { return nil }
        guard let tz = parseTimeZoneToken(upper) else { return nil }
        let head = String(str[headRange]).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
        guard !head.isEmpty else { return nil }
        return (head, tz)
    }

    private static func parseTimeZoneToken(_ token: String) -> TimeZone? {
        let upper = token.uppercased()
        if upper == "UTC" || upper == "GMT" || upper == "Z" {
            return TimeZone(secondsFromGMT: 0)
        }
        if upper.hasPrefix("GMT") || upper.hasPrefix("UTC") {
            let offsetPart = String(upper.dropFirst(3))
            if let tz = parseGMTOffset(offsetPart) {
                return tz
            }
        }
        return TimeZone(abbreviation: upper)
    }

    private static func parseGMTOffset(_ offset: String) -> TimeZone? {
        guard offset.hasPrefix("+") || offset.hasPrefix("-") else { return nil }
        let sign = offset.hasPrefix("-") ? -1 : 1
        let rest = offset.dropFirst()
        let parts = rest.split(separator: ":")
        guard let hours = Int(parts[0]) else { return nil }
        let minutes = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }

    private static func parseRelativeDayPhrase(_ cleaned: String, now: Date, calendar: Calendar) -> Date? {
        let lower = cleaned.lowercased()
        let dayOffset: Int
        let rest: String

        if lower.hasPrefix("today") {
            dayOffset = 0
            rest = String(cleaned.dropFirst("today".count))
        } else if lower.hasPrefix("tomorrow") {
            dayOffset = 1
            rest = String(cleaned.dropFirst("tomorrow".count))
        } else {
            return nil
        }

        var timePart = rest.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
        if timePart.lowercased().hasPrefix("at ") {
            timePart = String(timePart.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }

        guard let (hour, minute) = parseClockTime(timePart, timeZone: calendar.timeZone),
              let targetDay = calendar.date(byAdding: .day, value: dayOffset, to: now) else {
            return nil
        }

        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: targetDay)
    }

    private static func parseClockTime(_ str: String, timeZone: TimeZone) -> (hour: Int, minute: Int)? {
        let formats = ["h:mm a", "h:mma", "h a", "ha", "HH:mm", "H:mm"]
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        for fmt in formats {
            if let parsed = makeFormatter(fmt, timeZone: timeZone).date(from: str) {
                let comps = cal.dateComponents([.hour, .minute], from: parsed)
                if let h = comps.hour, let m = comps.minute {
                    return (h, m)
                }
            }
        }
        return nil
    }

    private static func resolveClockTime(
        hour: Int,
        minute: Int,
        now: Date,
        calendar: Calendar,
        maxExpectedDuration: TimeInterval?
    ) -> Date? {
        guard let todayCandidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) else {
            return nil
        }
        if todayCandidate > now {
            return todayCandidate
        }

        // Clock strings only have minute precision (second == 0). If the parsed time is within
        // the current minute (e.g., 9:45:00 when now is 9:45:21), treat it as now rather than +24h.
        let secondsAgo = now.timeIntervalSince(todayCandidate)
        if secondsAgo < 60 {
            return todayCandidate
        }

        let tomorrowCandidate = calendar.date(byAdding: .day, value: 1, to: todayCandidate) ?? todayCandidate

        if let maxDur = maxExpectedDuration {
            // For a short window (e.g. 5-hour), only wrap across midnight when tomorrow's time
            // is actually within the window (e.g. 10:00 PM -> 2:30 AM = 4h 30m). Never turn a
            // just-passed reset (e.g. 9:44 AM at 9:45 AM) into +23h 58m.
            if tomorrowCandidate.timeIntervalSince(now) <= maxDur {
                return tomorrowCandidate
            }
            return todayCandidate
        }

        // Without an explicit window bound, allow a short grace window (5 min) for slightly
        // stale page timestamps before assuming the reset is tomorrow.
        if secondsAgo <= 5 * 60 {
            return todayCandidate
        }

        return tomorrowCandidate
    }

    private static func resolveMonthDay(
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        currentYear: Int,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        func makeDate(year: Int) -> Date? {
            var comps = DateComponents()
            comps.year = year
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let date = calendar.date(from: comps) else { return nil }
            // Reject rolled-over dates (e.g. Feb 29 in a non-leap year becoming Mar 1).
            let check = calendar.dateComponents([.month, .day], from: date)
            guard check.month == month && check.day == day else { return nil }
            return date
        }

        // Handle Jan 1 <-> Dec 31 rollover when a just-passed Dec 31 reset is viewed on Jan 1.
        if let prevYearDate = makeDate(year: currentYear - 1),
           prevYearDate >= now.addingTimeInterval(-86400),
           prevYearDate <= now.addingTimeInterval(86400) {
            return prevYearDate
        }

        if let thisYearDate = makeDate(year: currentYear),
           thisYearDate >= now.addingTimeInterval(-86400) {
            return thisYearDate
        }

        if let nextYearDate = makeDate(year: currentYear + 1) {
            return nextYearDate
        }

        return makeDate(year: currentYear)
    }

    private static func resolveWeekdayTime(
        weekday: Int,
        hour: Int,
        minute: Int,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        let todayWeekday = calendar.component(.weekday, from: now)
        if weekday == todayWeekday,
           let todayCandidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now),
           todayCandidate >= now.addingTimeInterval(-60) {
            return todayCandidate
        }

        var comps = DateComponents()
        comps.weekday = weekday
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return calendar.nextDate(after: now, matching: comps, matchingPolicy: .nextTime)
    }

    private static func containsDateCue(_ str: String) -> Bool {
        let pattern = #"\b(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?|mon(?:day)?|tue(?:s(?:day)?)?|wed(?:nesday)?|thu(?:rs(?:day)?)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|tomorrow)\b|\b\d{1,2}/\d{1,2}\b|\b\d{4}-\d{2}-\d{2}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return false
        }
        return regex.firstMatch(in: str, range: NSRange(str.startIndex..., in: str)) != nil
    }
}
