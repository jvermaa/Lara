import Foundation

/// Turns spoken or ISO dates and times into `Date`s. Pure: every function takes `now` and a calendar.
public enum SpokenDate {
    public struct TimeOfDay: Equatable, Sendable {
        public var hour: Int, minute: Int
        public init(hour: Int, minute: Int) { self.hour = hour; self.minute = minute }
    }

    static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    static let weekdayShort = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                         "october", "november", "december"]
    static let numberWords: [String: Int] = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
                                             "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11,
                                             "twelve": 12, "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40,
                                             "forty-five": 45, "fortyfive": 45, "ninety": 90]

    static func clean(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "a.m.", with: "am").replacingOccurrences(of: "p.m.", with: "pm")
            .replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "?", with: " ")
        while t.hasSuffix(".") || t.hasSuffix("!") { t.removeLast() }
        return t.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).joined(separator: " ")
    }

    static func number(_ w: String) -> Int? { Int(w) ?? numberWords[w] }

    // MARK: ISO

    static let isoFormats = ["yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
                             "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"]

    /// Full ISO date-time, e.g. `2026-12-20T16:00` (local time unless an offset is given).
    public static func isoDateTime(_ s: String, calendar: Calendar = .current) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces)
        for f in isoFormats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX"); df.timeZone = calendar.timeZone; df.dateFormat = f
            if let d = df.date(from: t) { return d }
        }
        if let d = ISO8601DateFormatter().date(from: t) { return d }
        return nil
    }

    // MARK: Day

    /// Start of the named day, or nil. Handles today/tomorrow/yesterday, weekdays ("friday", "next friday",
    /// "last monday"), ISO dates, "december 20", "20 dec", "12/20", "the 20th", "in 3 days", "next week".
    public static func day(_ text: String, now: Date = Date(), calendar cal: Calendar = .current) -> Date? {
        var t = clean(text)
        if t.isEmpty { return cal.startOfDay(for: now) }
        for p in ["on ", "for ", "the "] where t.hasPrefix(p) { t.removeFirst(p.count) }
        let today = cal.startOfDay(for: now)
        func add(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: today)! }

        if let d = isoDateTime(t, calendar: cal) { return cal.startOfDay(for: d) }
        if let m = t.firstMatch(of: #/^(\d{4})-(\d{1,2})-(\d{1,2})/#) {
            return cal.date(from: DateComponents(year: Int(m.1), month: Int(m.2), day: Int(m.3)))
        }
        switch t {
        case "today", "tonight", "this morning", "this afternoon", "this evening", "now": return today
        case "tomorrow", "tomorrow morning", "tomorrow afternoon", "tomorrow evening", "tomorrow night": return add(1)
        case "yesterday": return add(-1)
        case "day after tomorrow", "the day after tomorrow": return add(2)
        case "next week": return add(7)
        default: break
        }
        if let m = t.firstMatch(of: #/^in (\w+) (day|days|week|weeks)$/#), let n = number(String(m.1)) {
            return add(m.2.hasPrefix("week") ? 7 * n : n)
        }
        // Weekday names with an optional this/next/last.
        let words = t.split(separator: " ").map(String.init)
        var modifier = ""
        var rest = words
        if let f = rest.first, ["this", "next", "last", "coming", "upcoming"].contains(f) { modifier = f; rest.removeFirst() }
        if rest.count == 1, let wd = weekdayIndex(rest[0]) {
            let current = cal.component(.weekday, from: today) - 1   // 0 = Sunday
            var delta = (wd - current + 7) % 7
            switch modifier {
            case "next": if delta == 0 { delta = 7 }
            case "last": delta = delta == 0 ? -7 : delta - 7
            default: break
            }
            return add(delta)
        }
        // US numeric 12/20 or 12/20/2026
        if let m = t.firstMatch(of: #/^(\d{1,2})\/(\d{1,2})(?:\/(\d{2,4}))?$/#) {
            var y = m.3.flatMap { Int($0) } ?? cal.component(.year, from: today)
            if y < 100 { y += 2000 }
            return dateOrNextYear(month: Int(m.1)!, day: Int(m.2)!, year: m.3 == nil ? nil : y, today: today, cal: cal)
        }
        // "december 20(th)( 2026)" or "20(th) (of) december( 2026)"
        if let m = t.firstMatch(of: #/^(?:\w+day )?([a-z]+) (\d{1,2})(?:st|nd|rd|th)?(?: (\d{4}))?$/#), let mo = monthIndex(String(m.1)) {
            return dateOrNextYear(month: mo, day: Int(m.2)!, year: m.3.flatMap { Int($0) }, today: today, cal: cal)
        }
        if let m = t.firstMatch(of: #/^(\d{1,2})(?:st|nd|rd|th)?(?: of)? ([a-z]+)(?: (\d{4}))?$/#), let mo = monthIndex(String(m.2)) {
            return dateOrNextYear(month: mo, day: Int(m.1)!, year: m.3.flatMap { Int($0) }, today: today, cal: cal)
        }
        // "the 20th": this month, or next month if already past.
        if let m = t.firstMatch(of: #/^(\d{1,2})(st|nd|rd|th)$/#), let d = Int(m.1) {
            var c = cal.dateComponents([.year, .month], from: today); c.day = d
            guard let x = cal.date(from: c) else { return nil }
            return x < today ? cal.date(byAdding: .month, value: 1, to: x) : x
        }
        return nil
    }

    static func weekdayIndex(_ w: String) -> Int? {
        if let i = weekdays.firstIndex(of: w) { return i }
        let w3 = String(w.prefix(3))
        if w.count >= 3, let i = weekdayShort.firstIndex(of: w3), weekdays[i].hasPrefix(w) || w.count == 3 || w.hasSuffix("s") {
            return i
        }
        return nil
    }

    static func monthIndex(_ w: String) -> Int? {
        guard w.count >= 3 else { return nil }
        if let i = months.firstIndex(where: { $0.hasPrefix(w) || (w == "sept" && $0 == "september") }) { return i + 1 }
        return nil
    }

    static func dateOrNextYear(month: Int, day: Int, year: Int?, today: Date, cal: Calendar) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        let y = year ?? cal.component(.year, from: today)
        guard let d = cal.date(from: DateComponents(year: y, month: month, day: day)),
              cal.component(.day, from: d) == day else { return nil }
        // A date without a year that has already passed this year means next year (spoken "january 3" in December).
        if year == nil, d < cal.date(byAdding: .day, value: -1, to: today)! {
            return cal.date(from: DateComponents(year: y + 1, month: month, day: day))
        }
        return d
    }

    // MARK: Time

    /// A time of day found anywhere in the text: "3 pm", "3:30pm", "15:00", "at 4", "noon", "midnight",
    /// "half past 3". A bare hour 1–7 means PM, 8–11 means AM (working hours).
    public static func time(in text: String) -> TimeOfDay? {
        let t = clean(text)
        if t.contains("noon") || t.contains("midday") { return TimeOfDay(hour: 12, minute: 0) }
        if t.contains("midnight") { return TimeOfDay(hour: 0, minute: 0) }
        if let m = t.firstMatch(of: #/(?:^|\D)(\d{1,2})(?::(\d{2}))? ?(am|pm|a m|p m)/#) {
            var h = Int(m.1)!, mi = m.2.flatMap { Int($0) } ?? 0
            guard h <= 12, mi < 60 else { return nil }
            let pm = m.3.hasPrefix("p")
            if pm && h < 12 { h += 12 } else if !pm && h == 12 { h = 0 }
            if h == 24 { h = 12 }
            mi = min(mi, 59)
            return TimeOfDay(hour: h, minute: mi)
        }
        if let m = t.firstMatch(of: #/(?:^|\D)([01]?\d|2[0-3]):([0-5]\d)(?!\d)/#) {
            var h = Int(m.1)!
            if (1...7).contains(h) && !m.1.hasPrefix("0") { h += 12 }  // "at 3:30" -> 15:30; "07:30" stays morning
            return TimeOfDay(hour: h, minute: Int(m.2)!)
        }
        if let m = t.firstMatch(of: #/half past (\w+)/#), let h = number(String(m.1)), h <= 12 { return bare(h, 30) }
        if let m = t.firstMatch(of: #/quarter past (\w+)/#), let h = number(String(m.1)), h <= 12 { return bare(h, 15) }
        if let m = t.firstMatch(of: #/quarter to (\w+)/#), let h = number(String(m.1)), h <= 12 { return bare(h == 1 ? 12 : h - 1, 45) }
        if let m = t.firstMatch(of: #/(?:at|to|for|until) (\w+)(?: o'?clock)?(?: (morning|afternoon|evening|tonight|in the \w+))?(?:\s|$)/#),
           let h = number(String(m.1)), (1...12).contains(h) {
            if let part = m.2 {
                if part.contains("morning") { return TimeOfDay(hour: h == 12 ? 0 : h, minute: 0) }
                return TimeOfDay(hour: h == 12 ? 12 : h + 12, minute: 0)
            }
            return bare(h, 0)
        }
        if let m = t.firstMatch(of: #/(\w+) o'?clock/#), let h = number(String(m.1)), (1...12).contains(h) { return bare(h, 0) }
        if let m = t.firstMatch(of: #/^(\d{1,2})$/#), let h = Int(m.1), (1...12).contains(h) { return bare(h, 0) }
        return nil
    }

    static func bare(_ h: Int, _ m: Int) -> TimeOfDay {
        let hour = (1...7).contains(h) ? h + 12 : (h == 12 ? 12 : h)
        return TimeOfDay(hour: hour, minute: m)
    }

    /// Relative shift: "an hour later", "30 minutes earlier", "push back by 2 hours", "+90m", "a day later".
    public static func offset(in text: String) -> TimeInterval? {
        let t = clean(text)
        if let m = t.firstMatch(of: #/^([+-])\s?(\d+)\s?(m|min|mins|h|hr|hrs|d)$/#), let n = Double(m.2) {
            let unit: Double = m.3.hasPrefix("h") ? 3600 : (m.3 == "d" ? 86400 : 60)
            return (m.1 == "-" ? -1 : 1) * n * unit
        }
        var amount: Double?
        var unit: Double = 60
        if t.contains("half an hour") || t.contains("half hour") { amount = 30; unit = 60 }
        else if let m = t.firstMatch(of: #/(\d+|an|a|one|two|three|four|five|six|ten|fifteen|twenty|thirty|forty-five|ninety) ?(minutes?|mins?|hours?|hrs?|days?|weeks?)/#) {
            amount = Double(number(String(m.1)) ?? 0)
            let u = m.2
            unit = u.hasPrefix("h") ? 3600 : u.hasPrefix("d") ? 86400 : u.hasPrefix("w") ? 604800 : 60
        }
        guard let a = amount, a > 0 else { return nil }
        let earlier = t.contains("earlier") || t.contains("forward by") || t.contains("move up") || t.contains("sooner")
            || t.contains("before")
        let later = t.contains("later") || t.contains("back") || t.contains("delay") || t.contains("push")
            || t.contains("after") || t.hasPrefix("by ")
        guard earlier || later else { return nil }
        return (earlier && !later ? -1 : 1) * a * unit
    }

    /// The new start for an event that now starts at `start`, from text such as "4 pm", "tomorrow at 10",
    /// "friday", "2026-12-20T16:00", "an hour later". A day without a time keeps the time of day;
    /// a time without a day keeps the event's day.
    public static func moveTarget(_ text: String, eventStart start: Date, now: Date = Date(),
                                  calendar cal: Calendar = .current) -> Date? {
        let t = clean(text)
        if let d = isoDateTime(text, calendar: cal) { return d }
        if let off = offset(in: t) { return start.addingTimeInterval(off) }
        let tod = time(in: t)
        // Strip the time words to find the day part.
        var dayPart = t
        let strip: [Regex<Substring>] = [
            try! Regex(#"(?:at|to|for|until)?\s?\d{1,2}(?::\d{2})?\s?(?:am|pm|a m|p m)"#),
            try! Regex(#"(?:at|to|for|until)?\s?\d{1,2}:\d{2}"#),
            try! Regex(#"(?:at|to|for|until)?\s?(?:noon|midday|midnight)"#),
            try! Regex(#"(?:half past|quarter past|quarter to) \w+"#),
            try! Regex(#"(?:at|to|for|until) \w+(?: o'?clock)?(?: (?:in the )?(?:morning|afternoon|evening|tonight))?$"#),
            try! Regex(#"\w+ o'?clock"#),
        ]
        for r in strip { dayPart = dayPart.replacing(r, with: "") }
        dayPart = dayPart.replacingOccurrences(of: "move it", with: "")
        dayPart = dayPart.split(separator: " ").filter { !["to", "at", "on", "it", "move", "the", "same", "day"].contains($0) }
            .joined(separator: " ")
        let day: Date?
        if dayPart.isEmpty { day = nil }
        else if let d = SpokenDate.day(dayPart, now: now, calendar: cal) { day = d }
        else if tod == nil { return nil }
        else { day = nil }
        if day == nil && tod == nil { return nil }
        let baseDay = day ?? cal.startOfDay(for: start)
        let hm = tod ?? TimeOfDay(hour: cal.component(.hour, from: start), minute: cal.component(.minute, from: start))
        return cal.date(bySettingHour: hm.hour, minute: hm.minute, second: 0, of: baseDay)
    }

    // MARK: Speaking

    public static func spokenTime(_ d: Date, calendar cal: Calendar = .current) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.timeZone = cal.timeZone
        f.dateFormat = cal.component(.minute, from: d) == 0 ? "h a" : "h:mm a"
        return f.string(from: d)
    }

    public static func spokenDay(_ d: Date, now: Date = Date(), calendar cal: Calendar = .current) -> String {
        let a = cal.startOfDay(for: d), b = cal.startOfDay(for: now)
        let diff = cal.dateComponents([.day], from: b, to: a).day ?? 0
        switch diff {
        case 0: return "today"
        case 1: return "tomorrow"
        case -1: return "yesterday"
        default:
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.timeZone = cal.timeZone
            f.dateFormat = "EEEE, MMMM d"
            return f.string(from: d)
        }
    }
}
