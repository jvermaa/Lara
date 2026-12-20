import Foundation
import EventKit
import VectorCore

/// calendar_show_day, calendar_read_event, calendar_move_event, calendar_add_event, calendar_edit_event,
/// calendar_delete_event through EventKit (works offline). Reading covers every calendar. Safe mode (tests, every
/// agent's proof; `GuardPolicy`): writes only in the calendar named "Assistant Test", deletes only events Vector created,
/// no invitees. Owner mode: any calendar, any event. Every created, changed or deleted event is logged to
/// created_events.jsonl, which is also how "undo that" finds the last event Vector created across processes.
public final class CalendarActions: ActionExecutor {
    /// The only calendar whose events may ever be changed. Not configurable (owner's rule).
    public static let writableCalendarName = "Assistant Test"

    public let store: EKEventStore
    /// Calendar titles to read from; nil = every event calendar.
    public var readableCalendars: Set<String>?
    /// Also show the day in Calendar.app (AppleScript) for calendar_show_day.
    public var revealInCalendarApp: Bool
    public var now: () -> Date = { Date() }
    /// Evaluated on every write, never cached: true = owner mode (full access).
    public var ownerMode: () -> Bool
    /// Where created events are logged (nil = not logged).
    public var createdLog: URL?
    /// Events this process created, newest last: (event identifier, title).
    public private(set) var createdThisSession: [(id: String, title: String)] = []
    let script = ScriptRunner(timeout: 15)
    private var accessChecked = false

    public init(store: EKEventStore = EKEventStore(), readableCalendars: Set<String>? = nil, revealInCalendarApp: Bool = true,
                ownerMode: @escaping () -> Bool = { GuardPolicy.ownerMode }, createdLog: URL? = nil) {
        self.store = store; self.readableCalendars = readableCalendars; self.revealInCalendarApp = revealInCalendarApp
        self.ownerMode = ownerMode; self.createdLog = createdLog
    }

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .calendarShowDay, .calendarReadEvent, .calendarMoveEvent, .calendarAddEvent, .calendarEditEvent,
             .calendarDeleteEvent: return true
        default: return false
        }
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let clock = Clock()
        do {
            try await ensureAccess()
            switch action {
            case .calendarShowDay(let date): return try showDay(action, date, clock)
            case .calendarReadEvent(let title, let date):
                // No title is the model asking about a day: list it instead of failing.
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return try showDay(action, date ?? "today", clock) }
                return try readEvent(action, title, date, clock)
            case .calendarAddEvent(let f): return try addEvent(action, f, clock)
            case .calendarEditEvent(let t, let d, let f): return try editEvent(action, title: t, date: d, f, clock)
            case .calendarDeleteEvent(let t, let d): return try deleteEvent(action, title: t, date: d, clock)
            case .calendarMoveEvent(let title, let date, let to): return try moveEvent(action, title, date, to, clock)
            default: return clock.result(action, ok: false, "CalendarActions cannot run \(action.name)")
            }
        } catch VectorError.badAction(let m) {
            return clock.result(action, ok: false, m)
        } catch {
            return clock.result(action, ok: false, "Calendar: \(error)")
        }
    }

    // MARK: Access

    public func ensureAccess() async throws {
        if accessChecked { return }
        let status = EKEventStore.authorizationStatus(for: .event)
        if status != .fullAccess {
            let ok = try await store.requestFullAccessToEvents()
            guard ok else { throw VectorError.permission("Calendar full access (System Settings > Privacy > Calendars)") }
        }
        accessChecked = true
    }

    var calendars: [EKCalendar] {
        let all = store.calendars(for: .event)
        guard let r = readableCalendars else { return all }
        return all.filter { r.contains($0.title) }
    }

    // MARK: Queries

    public func events(on day: Date) -> [EKEvent] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day), end = cal.date(byAdding: .day, value: 1, to: start)!
        let cals = calendars
        guard !cals.isEmpty else { return [] }
        return store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: cals))
            .sorted { ($0.isAllDay ? 0 : 1, $0.startDate) < ($1.isAllDay ? 0 : 1, $1.startDate) }
    }

    /// Best title match. With a date, only that day; without, the next 30 days first, then the last 7.
    public func findEvent(title: String, date: String?) throws -> EKEvent? {
        let cals = calendars
        guard !cals.isEmpty else { return nil }
        let cal = Calendar.current, n = now()
        var windows: [(Date, Date)] = []
        if let date, let d = SpokenDate.day(date, now: n) {
            windows = [(d, cal.date(byAdding: .day, value: 1, to: d)!)]
        } else if date != nil {
            throw VectorError.badAction("could not understand the date \"\(date!)\"")
        } else {
            let today = cal.startOfDay(for: n)
            windows = [(today, cal.date(byAdding: .day, value: 30, to: today)!),
                       (cal.date(byAdding: .day, value: -7, to: today)!, today)]
        }
        var lastFailure: VectorError?
        for (s, e) in windows {
            let evs = store.events(matching: store.predicateForEvents(withStart: s, end: e, calendars: cals))
            switch Self.choose(title: title, from: evs.map { ($0.title ?? "", $0.startDate!) }, now: n) {
            case .success(let pick): return evs.first { $0.title == pick.0 && $0.startDate == pick.1 }
            case .failure(let err):
                if case .badAction(let m) = err, m.hasPrefix("Several") { throw err }   // ambiguous: never guess
                lastFailure = err
            }
        }
        if let lastFailure { throw lastFailure }
        return nil
    }

    /// Pure ranking: highest match score, then the soonest upcoming, then the latest past.
    public static func pick(title: String, from evs: [(String, Date)], now: Date) -> (String, Date)? {
        if case .success(let e) = choose(title: title, from: evs, now: now) { return e }
        return nil
    }

    /// One event title must match (exact or whole words); among events with that title the next upcoming
    /// (from an hour ago) wins, else the latest past one. Several different titles: a failure naming them.
    public static func choose(title: String, from evs: [(String, Date)], now: Date) -> Result<(String, Date), VectorError> {
        let res = NameMatch.resolve(title, in: evs.map(\.0))
        guard case .match(let name) = res else {
            return .failure(.badAction(NameMatch.explain(res, query: title, kind: "event")))
        }
        let key = NameMatch.normalize(name)
        let same = evs.filter { NameMatch.normalize($0.0) == key }
        let upcoming = same.filter { $0.1 >= now.addingTimeInterval(-3600) }.sorted { $0.1 < $1.1 }
        guard let e = upcoming.first ?? same.sorted(by: { $0.1 > $1.1 }).first else {
            return .failure(.badAction(NameMatch.explain(res, query: title, kind: "event")))
        }
        return .success(e)
    }

    // MARK: Actions

    func describe(_ e: EKEvent, withDay: Bool) -> String {
        let n = now()
        var s = "\(e.title ?? "Untitled")"
        if e.isAllDay { s += " all day" }
        else { s += " at \(SpokenDate.spokenTime(e.startDate))" }
        if withDay { s += " \(SpokenDate.spokenDay(e.startDate, now: n))" }
        return s
    }

    /// A span of days asked about: "this week", "next week", "this weekend", "the next 3 days", "today and tomorrow".
    /// nil = not a range (a single day). Returns (first day, number of days, how to say it).
    func range(_ text: String) -> (Date, Int, String)? {
        let cal = Calendar.current, n = now(), today = cal.startOfDay(for: n)
        var t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["for ", "on ", "over "] where t.hasPrefix(p) { t.removeFirst(p.count) }
        func add(_ d: Int) -> Date { cal.date(byAdding: .day, value: d, to: today)! }
        let wd = cal.component(.weekday, from: today) - 1          // 0 = Sunday
        switch t {
        case "this week", "the week", "week", "rest of the week", "the rest of the week", "rest of this week":
            return (today, 7 - wd, "this week")                    // through Saturday
        case "next week":
            let mon = add((8 - wd) % 7 == 0 ? 7 : (8 - wd) % 7)
            return (mon, 7, "next week")
        case "this weekend", "the weekend", "weekend", "this coming weekend":
            if wd == 0 { return (today, 1, "this weekend") }
            return (add(6 - wd), 2, "this weekend")
        case "next weekend":
            return (add(6 - wd + 7), 2, "next weekend")
        case "today and tomorrow", "next two days", "the next two days", "next 2 days", "the next 2 days":
            return (today, 2, "today and tomorrow")
        default: break
        }
        if let m = t.firstMatch(of: #/^(?:the )?next (\w+) days$/#), let k = SpokenDate.number(String(m.1)), k > 0, k <= 31 {
            return (today, k, "in the next \(k) days")
        }
        if t == "next few days" || t == "the next few days" || t == "coming days" { return (today, 3, "in the next few days") }
        return nil
    }

    /// Events from `first` for `days` days, all-day first within each day.
    public func events(from first: Date, days: Int) -> [EKEvent] {
        let cal = Calendar.current, cals = calendars
        guard !cals.isEmpty, let end = cal.date(byAdding: .day, value: days, to: first) else { return [] }
        return store.events(matching: store.predicateForEvents(withStart: first, end: end, calendars: cals))
            .sorted { (cal.startOfDay(for: $0.startDate), $0.isAllDay ? 0 : 1, $0.startDate)
                    < (cal.startOfDay(for: $1.startDate), $1.isAllDay ? 0 : 1, $1.startDate) }
    }

    /// "A, B and C" (spoken list).
    static func spokenList(_ xs: [String]) -> String {
        switch xs.count {
        case 0: return ""
        case 1: return xs[0]
        case 2: return xs[0] + " and " + xs[1]
        default: return xs.dropLast().joined(separator: ", ") + ", and " + xs.last!
        }
    }

    /// One event as said in a list: "Happy birthday, all day", "Call Rocky at 5 PM".
    func spokenItem(_ e: EKEvent) -> String {
        let t = (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = t.isEmpty ? "an untitled event" : t
        return e.isAllDay ? "\(name), all day" : "\(name) at \(SpokenDate.spokenTime(e.startDate))"
    }

    func showDay(_ a: Action, _ date: String, _ clock: Clock) throws -> ActionResult {
        let maxSpoken = 8
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withFullDate]; iso.timeZone = .current
        func detail(_ e: EKEvent) -> String {
            var d = describe(e, withDay: false) + " (\(Self.speakableCalendar(e.calendar.title) ?? "calendar")"
            if let l = e.location, !l.isEmpty { d += ", \(l)" }
            return d + ")"
        }
        if let (first, days, said) = range(date) {
            let evs = events(from: first, days: days)
            var revealNote = ""
            if revealInCalendarApp { do { try reveal(first) } catch { revealNote = " (Calendar.app not shown: \(error))" } }
            let spoken: String
            if evs.isEmpty { spoken = "Nothing on your calendar \(said)." }
            else {
                let cal = Calendar.current
                var groups: [(Date, [EKEvent])] = []
                for e in evs.prefix(maxSpoken) {
                    let d = cal.startOfDay(for: e.startDate)
                    if let i = groups.firstIndex(where: { $0.0 == d }) { groups[i].1.append(e) } else { groups.append((d, [e])) }
                }
                let parts = groups.map { d, es -> String in
                    let day = SpokenDate.spokenDay(d, now: now())
                    return day.prefix(1).uppercased() + day.dropFirst() + ": " + Self.spokenList(es.map(spokenItem))
                }
                let more = evs.count > maxSpoken ? " And \(evs.count - maxSpoken) more." : ""
                spoken = "You have \(evs.count) event\(evs.count == 1 ? "" : "s") \(said). " + parts.joined(separator: ". ") + "." + more
            }
            return clock.result(a, ok: true, "Days \(iso.string(from: first)) +\(days): \(evs.count) events [\(evs.map(detail).joined(separator: "; "))]"
                                + (revealInCalendarApp && revealNote.isEmpty ? "; shown in Calendar.app" : revealNote), spoken: spoken)
        }
        guard let day = SpokenDate.day(date, now: now()) else {
            return clock.result(a, ok: false, "Could not understand the day \"\(date)\".", spoken: "Which day do you mean?")
        }
        let evs = events(on: day)
        let dayName = SpokenDate.spokenDay(day, now: now())
        let when = dayName == "today" || dayName == "tomorrow" ? dayName : "on " + dayName
        var revealNote = ""
        if revealInCalendarApp {
            do { try reveal(day) } catch { revealNote = " (Calendar.app not shown: \(error))" }
        }
        let spoken: String
        if evs.isEmpty { spoken = "Nothing on your calendar \(when)." }
        else if evs.count == 1 { spoken = "You have one thing \(when): \(spokenItem(evs[0]))." }
        else {
            let items = evs.prefix(maxSpoken).map(spokenItem)
            let more = evs.count > maxSpoken ? ", and \(evs.count - maxSpoken) more" : ""
            spoken = "You have \(evs.count) things \(when): " + (more.isEmpty ? Self.spokenList(items) : items.joined(separator: ", ") + more) + "."
        }
        return clock.result(a, ok: true, "Day \(iso.string(from: day)): \(evs.count) events [\(evs.map(detail).joined(separator: "; "))]"
                            + (revealInCalendarApp && revealNote.isEmpty ? "; shown in Calendar.app" : revealNote),
                            spoken: spoken)
    }

    /// Show the day in Calendar.app's day view.
    public func reveal(_ day: Date) throws {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: day)
        try script.run("""
        on run argv
            set d to current date
            set day of d to 1
            set year of d to (item 1 of argv as integer)
            set month of d to (item 2 of argv as integer)
            set day of d to (item 3 of argv as integer)
            set time of d to 12 * 3600
            tell application "Calendar"
                activate
                switch view to day view
                view calendar at d
            end tell
        end run
        """, args: [String(c.year!), String(c.month!), String(c.day!)])
    }

    func readEvent(_ a: Action, _ title: String, _ date: String?, _ clock: Clock) throws -> ActionResult {
        guard let e = try findEvent(title: title, date: date) else {
            return clock.result(a, ok: false, "No event matching \"\(title)\"\(date.map { " on \($0)" } ?? "").")
        }
        var parts = [describe(e, withDay: true)]
        if !e.isAllDay { parts[0] += " until \(SpokenDate.spokenTime(e.endDate))" }
        if let l = e.location, !l.isEmpty { parts.append("in \(l)") }
        var spoken = parts.joined(separator: " ") + "."
        if let notes = e.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            spoken += " Notes: \(notes.prefix(300))"
        }
        return clock.result(a, ok: true, "Event \"\(e.title ?? "")\" in \(e.calendar.title): \(spoken)", spoken: spoken,
                            artifact: e.eventIdentifier)
    }

    /// The hard rule, kept pure so tests can assert it: only "Assistant Test" events may change.
    public static func mayModify(calendarTitle: String) -> Bool { calendarTitle == writableCalendarName }

    func moveEvent(_ a: Action, _ title: String, _ date: String?, _ to: String, _ clock: Clock) throws -> ActionResult {
        guard let e = try findEvent(title: title, date: date) else {
            return clock.result(a, ok: false, "No event matching \"\(title)\"\(date.map { " on \($0)" } ?? "").")
        }
        guard ownerMode() || Self.mayModify(calendarTitle: e.calendar.title) else {
            return clock.result(a, ok: false, "Refused: \"\(e.title ?? "")\" is in calendar \"\(e.calendar.title)\"; "
                                + "only events in \"\(Self.writableCalendarName)\" may be changed.",
                                spoken: "I can only move events in the \(Self.writableCalendarName) calendar.")
        }
        guard let newStart = SpokenDate.moveTarget(to, eventStart: e.startDate, now: now()) else {
            return clock.result(a, ok: false, "Could not understand the new time \"\(to)\".")
        }
        let oldStart = e.startDate!
        let duration = e.endDate.timeIntervalSince(e.startDate)
        e.startDate = newStart
        e.endDate = newStart.addingTimeInterval(duration)
        try store.save(e, span: .thisEvent, commit: true)
        logEvent("edit", e, extra: ["changes": "moved from \(ISO8601DateFormatter().string(from: oldStart))"])
        // Verify by reading it back.
        let check = store.event(withIdentifier: e.eventIdentifier)
        let ok = check.map { abs($0.startDate.timeIntervalSince(newStart)) < 1 } ?? false
        let what = "\"\(e.title ?? "")\" from \(SpokenDate.spokenTime(oldStart)) \(SpokenDate.spokenDay(oldStart, now: now())) "
            + "to \(SpokenDate.spokenTime(newStart)) \(SpokenDate.spokenDay(newStart, now: now()))"
        return clock.result(a, ok: ok, ok ? "Moved \(what)." : "Saved but read-back did not match for \(what).",
                            spoken: ok ? "Moved \(e.title ?? "it") to \(SpokenDate.spokenTime(newStart)) \(SpokenDate.spokenDay(newStart, now: now()))." : nil,
                            artifact: e.eventIdentifier)
    }

    // MARK: Create / delete

    /// A calendar name worth saying aloud: not an email address.
    static func speakableCalendar(_ title: String) -> String? {
        title.contains("@") || title.isEmpty ? nil : title
    }

    /// Start of a new event from ISO ("2026-12-22T17:00", "2026-12-22" = all day) or speech ("tuesday december 22 5 pm",
    /// "tomorrow at 5"). A day without a time is all day.
    func parseStart(_ text: String) -> (Date, allDay: Bool)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = SpokenDate.isoDateTime(t) { return (d, false) }
        if t.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil, let d = SpokenDate.day(t, now: now()) {
            return (d, true)
        }
        let cleaned = t.lowercased().replacingOccurrences(of: "all day", with: "").trimmingCharacters(in: .whitespaces)
        let n = now(), cal = Calendar.current
        let base = cal.date(bySettingHour: 9, minute: 0, second: 0, of: n)!
        if SpokenDate.time(in: cleaned) == nil {
            guard let d = SpokenDate.day(cleaned, now: n) else { return nil }
            return (d, true)
        }
        guard let d = SpokenDate.moveTarget(cleaned, eventStart: base, now: n) else { return nil }
        // A bare time that already passed today means tomorrow.
        if d < n.addingTimeInterval(-60), SpokenDate.day(cleaned, now: n) == nil,
           !cleaned.contains("today") { return (cal.date(byAdding: .day, value: 1, to: d)!, false) }
        return (d, false)
    }

    /// The calendar to write to. Safe mode: always "Assistant Test" (created if missing), whatever was asked.
    /// Owner mode: the named calendar if one matches (writable ones only), else VECTOR_EVENT_CALENDAR, else the default
    /// calendar for new events.
    func targetCalendar(named want: String?) throws -> EKCalendar {
        if !ownerMode() { return try ensureTestCalendar() }
        let writable = store.calendars(for: .event).filter(\.allowsContentModifications)
        if let want, case .match(let t) = NameMatch.resolve(want.replacingOccurrences(of: " calendar", with: ""), in: writable.map(\.title)),
           let c = writable.first(where: { $0.title == t }) { return c }
        if let name = ProcessInfo.processInfo.environment["VECTOR_EVENT_CALENDAR"],
           let c = writable.first(where: { $0.title == name }) { return c }
        guard let c = store.defaultCalendarForNewEvents else { throw VectorError.badAction("No default calendar for new events.") }
        return c
    }

    /// End of an event that starts at `s`: ISO date-time, a spoken time or day+time ("6 pm"), or a duration
    /// ("30 minutes", "2 hours", "PT90M"). nil = not understood or not after the start.
    func parseEnd(_ text: String, start s: Date) -> Date? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = SpokenDate.isoDateTime(t) { return d > s ? d : nil }
        if let m = t.uppercased().firstMatch(of: #/^PT(?:(\d+)H)?(?:(\d+)M)?$/#), m.1 != nil || m.2 != nil {
            let secs = Double(Int(m.1 ?? "0") ?? 0) * 3600 + Double(Int(m.2 ?? "0") ?? 0) * 60
            return secs > 0 ? s.addingTimeInterval(secs) : nil
        }
        let l = t.lowercased()
        if l.range(of: #"^(for )?(\d+|an?|one|two|three|four|five|six|ten|fifteen|twenty|thirty|forty-five|ninety|half an?) ?(minutes?|mins?|hours?|hrs?|hour)$"#,
                   options: .regularExpression) != nil, let off = SpokenDate.offset(in: l.replacingOccurrences(of: "for ", with: "") + " later"), off > 0 {
            return s.addingTimeInterval(off)
        }
        if let d = SpokenDate.moveTarget(t, eventStart: s, now: now()), d > s { return d }
        return nil
    }

    func addEvent(_ a: Action, _ f: EventFields, _ clock: Clock) throws -> ActionResult {
        let name = (f.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return clock.result(a, ok: false, "The new event needs a title.", spoken: "What should I call the event?") }
        let people = (f.invitees ?? "").split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !people.isEmpty && !ownerMode() {
            return clock.result(a, ok: false, "Refused: inviting people emails them; not in safe mode.", spoken: "I can't invite people in safe mode.")
        }
        guard let startText = f.start, let (s0, dayOnly) = parseStart(startText) else {
            return clock.result(a, ok: false, "Could not understand the start \"\(f.start ?? "")\".", spoken: "When should \(name) start?")
        }
        let cal = Calendar.current
        let allDay = f.allDay ?? dayOnly
        let s = allDay ? cal.startOfDay(for: s0) : s0
        var e0 = allDay ? cal.date(byAdding: .day, value: 1, to: s)! : s.addingTimeInterval(3600)
        if let end = f.end {
            if allDay, let d = SpokenDate.day(end, now: now()), d >= s { e0 = cal.date(byAdding: .day, value: 1, to: d)! }
            else if !allDay, let d = parseEnd(end, start: s) { e0 = d }
        }
        let c = try targetCalendar(named: f.calendar)
        guard ownerMode() || Self.mayModify(calendarTitle: c.title) else {
            return clock.result(a, ok: false, "Refused: safe mode writes only to \(Self.writableCalendarName).")
        }
        let e = EKEvent(eventStore: store)
        e.calendar = c; e.title = name; e.isAllDay = allDay; e.startDate = s; e.endDate = e0
        if let l = f.location, !l.isEmpty { e.location = l }
        var notes = f.notes ?? ""
        // EventKit cannot send invitations (attendees are read-only): owner mode keeps the names in the notes and says so.
        if !people.isEmpty { notes += (notes.isEmpty ? "" : "\n") + "Invitees: " + people.joined(separator: ", ") }
        if !notes.isEmpty { e.notes = notes }
        try store.save(e, span: .thisEvent, commit: true)
        guard let id = e.eventIdentifier, let back = store.event(withIdentifier: id), back.title == name else {
            return clock.result(a, ok: false, "Saved \"\(name)\" but could not read it back.")
        }
        createdThisSession.append((id, name))
        logEvent("create", back)
        let when = allDay ? "\(Self.spokenDate(s, now: now())), all day"
                          : "\(Self.spokenDate(s, now: now())) at \(SpokenDate.spokenTime(s))"
        let where_ = Self.speakableCalendar(c.title).map { "your \($0) calendar" } ?? "your calendar"
        var spoken = "Added \(name), \(when), to \(where_)."
        if let asked = f.calendar, !ownerMode(), NameMatch.normalize(asked) != NameMatch.normalize(c.title) {
            spoken += " Safe mode only writes to \(Self.writableCalendarName)."
        }
        if !people.isEmpty { spoken += " I noted \(Self.spokenList(people)) in it, but I can't send invitations; add them in Calendar." }
        if revealInCalendarApp { try? reveal(s) }
        return clock.result(a, ok: true, "Created \"\(name)\" \(when) in calendar \"\(c.title)\" (id \(id)).",
                            spoken: spoken, artifact: id)
    }

    /// "Tuesday, Dec 22" (or today / tomorrow): the confirmation form.
    static func spokenDate(_ d: Date, now: Date) -> String {
        let day = SpokenDate.spokenDay(d, now: now)
        if day == "today" || day == "tomorrow" {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEEE, MMM d"
            return "\(day), \(f.string(from: d))"
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEEE, MMM d"
        return f.string(from: d)
    }

    /// May Vector change or delete this event? Owner mode: yes. Safe mode: only events in "Assistant Test".
    func mayChange(_ e: EKEvent) -> Bool { ownerMode() || Self.mayModify(calendarTitle: e.calendar.title) }

    func editEvent(_ a: Action, title: String, date: String?, _ f: EventFields, _ clock: Clock) throws -> ActionResult {
        guard !f.isEmpty else { return clock.result(a, ok: false, "Nothing to change was given.", spoken: "What should I change?") }
        var target: EKEvent?
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || ["it", "that", "this", "the event", "that event"].contains(t.lowercased()) {
            target = lastCreated().flatMap { store.event(withIdentifier: $0.id) }
        } else { target = try findEvent(title: t, date: date) }
        guard let e = target else {
            return clock.result(a, ok: false, "No event matching \"\(title)\"\(date.map { " on \($0)" } ?? "").")
        }
        guard mayChange(e) else {
            return clock.result(a, ok: false, "Refused: \"\(e.title ?? "")\" is in calendar \"\(e.calendar.title)\"; safe mode changes only \(Self.writableCalendarName).",
                                spoken: "In safe mode I can only change events in the \(Self.writableCalendarName) calendar.")
        }
        if let i = f.invitees, !i.isEmpty, !ownerMode() {
            return clock.result(a, ok: false, "Refused: inviting people emails them; not in safe mode.", spoken: "I can't invite people in safe mode.")
        }
        let cal = Calendar.current
        let oldName = e.title ?? "the event"
        let duration = e.endDate.timeIntervalSince(e.startDate)
        var changed: [String] = []
        if let n = f.title, !n.isEmpty, n != e.title { e.title = n; changed.append("renamed to \(n)") }
        if let st = f.start {
            if let (d, dayOnly) = parseStart(st) ?? SpokenDate.moveTarget(st, eventStart: e.startDate, now: now()).map({ ($0, false) }) {
                let allDay = f.allDay ?? (dayOnly ? true : (e.isAllDay && !dayOnly ? false : e.isAllDay))
                e.isAllDay = allDay
                e.startDate = allDay ? cal.startOfDay(for: d) : d
                e.endDate = allDay ? cal.date(byAdding: .day, value: 1, to: e.startDate)! : d.addingTimeInterval(e.isAllDay ? 3600 : max(duration, 900))
                changed.append(allDay ? "moved to \(Self.spokenDate(e.startDate, now: now())), all day"
                                      : "moved to \(Self.spokenDate(d, now: now())) at \(SpokenDate.spokenTime(d))")
            } else { return clock.result(a, ok: false, "Could not understand the new start \"\(st)\".", spoken: "When should it start?") }
        } else if let ad = f.allDay, ad != e.isAllDay {
            e.isAllDay = ad
            if ad { e.startDate = cal.startOfDay(for: e.startDate); e.endDate = cal.date(byAdding: .day, value: 1, to: e.startDate)! }
            else { let s9 = cal.date(bySettingHour: 9, minute: 0, second: 0, of: e.startDate)!; e.startDate = s9; e.endDate = s9.addingTimeInterval(3600) }
            changed.append(ad ? "made all day" : "made a timed event at 9 AM")
        }
        if let en = f.end, !e.isAllDay {
            guard let d = parseEnd(en, start: e.startDate) else {
                return clock.result(a, ok: false, "Could not understand the new end \"\(en)\".", spoken: "When should it end?")
            }
            e.endDate = d; changed.append("ending at \(SpokenDate.spokenTime(d))")
        }
        if let l = f.location { e.location = l; changed.append("location \(l)") }
        if let n = f.notes { e.notes = n; changed.append("notes updated") }
        if let i = f.invitees, !i.isEmpty {
            e.notes = (e.notes.map { $0 + "\n" } ?? "") + "Invitees: " + i
            changed.append("noted invitees \(i) (I can't send invitations)")
        }
        guard !changed.isEmpty else { return clock.result(a, ok: true, "Nothing changed on \"\(oldName)\".", spoken: "\(oldName) already looks like that.") }
        try store.save(e, span: .thisEvent, commit: true)
        let ok = store.event(withIdentifier: e.eventIdentifier) != nil
        logEvent("edit", e, extra: ["changes": changed.joined(separator: "; ")])
        let msg = "\(oldName): " + changed.joined(separator: ", ")
        return clock.result(a, ok: ok, ok ? "Changed \(msg)." : "Saved but could not read back \(oldName).",
                            spoken: ok ? "Done. \(msg.prefix(1).uppercased() + msg.dropFirst())." : nil, artifact: e.eventIdentifier)
    }

    /// One line per created / changed / deleted event in created_events.jsonl.
    func logEvent(_ op: String, _ e: EKEvent, extra: [String: String] = [:]) {
        guard let url = createdLog else { return }
        let iso = ISO8601DateFormatter()
        var entry: [String: Any] = ["time": iso.string(from: Date()), "op": op, "id": e.eventIdentifier ?? "", "title": e.title ?? "",
                                    "calendar": e.calendar?.title ?? "", "start": e.startDate.map { iso.string(from: $0) } ?? "",
                                    "end": e.endDate.map { iso.string(from: $0) } ?? "", "allDay": e.isAllDay,
                                    "mode": ownerMode() ? "owner" : "safe"]
        if let l = e.location, !l.isEmpty { entry["location"] = l }
        for (k, v) in extra { entry[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data + Data("\n".utf8))
    }

    /// The newest event Vector created that still exists: this process first, then the log (another process, e.g. the
    /// app after a `vector run`, or the CLI without a daemon). Log entries count only from the last 24 hours.
    func lastCreated() -> (id: String, title: String)? {
        if let m = createdThisSession.last(where: { store.event(withIdentifier: $0.id) != nil }) { return m }
        guard let url = createdLog, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let iso = ISO8601DateFormatter()
        var deleted = Set<String>()
        for line in text.split(separator: "\n").reversed() {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = o["id"] as? String, let op = o["op"] as? String ?? (o["mode"] != nil ? "create" : nil) else { continue }
            if let t = (o["time"] as? String).flatMap(iso.date), Date().timeIntervalSince(t) > 86400 { break }
            if op == "delete" { deleted.insert(id); continue }
            if op == "create", !deleted.contains(id), store.event(withIdentifier: id) != nil { return (id, o["title"] as? String ?? "") }
        }
        return nil
    }

    /// Ids Vector created (this process or logged), for the safe-mode delete rule.
    func createdIDs() -> Set<String> {
        var ids = Set(createdThisSession.map(\.id))
        if let url = createdLog, let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   (o["op"] as? String ?? "create") == "create", let id = o["id"] as? String { ids.insert(id) }
            }
        }
        return ids
    }

    /// Safe mode: only an event Vector created, in "Assistant Test" (no title = the newest one). Owner mode: any event.
    func deleteEvent(_ a: Action, title: String?, date: String?, _ clock: Clock) throws -> ActionResult {
        var target: EKEvent?
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !t.isEmpty && !["it", "that", "this", "the event", "that event"].contains(t.lowercased()) {
            let mine = createdThisSession.filter { NameMatch.score(query: t, candidate: $0.title) >= 2 }
            if let m = mine.last { target = store.event(withIdentifier: m.id) }
            if target == nil { target = try findEvent(title: t, date: date) }
        } else {
            guard let m = lastCreated() else {
                return clock.result(a, ok: false, "No event created by Lara to remove.", spoken: "I haven't created any event to undo.")
            }
            target = store.event(withIdentifier: m.id)
        }
        guard let e = target else { return clock.result(a, ok: false, "That event is already gone.", spoken: "That event is already gone.") }
        guard ownerMode() || (createdIDs().contains(e.eventIdentifier) && Self.mayModify(calendarTitle: e.calendar.title)) else {
            return clock.result(a, ok: false, "Refused: safe mode deletes only events Lara created in \(Self.writableCalendarName).",
                                spoken: "In safe mode I can only delete an event I created.")
        }
        let name = e.title ?? "the event", id = e.eventIdentifier ?? ""
        let when = e.isAllDay ? Self.spokenDate(e.startDate, now: now()) : "\(Self.spokenDate(e.startDate, now: now())) at \(SpokenDate.spokenTime(e.startDate))"
        logEvent("delete", e)
        try store.remove(e, span: .thisEvent, commit: true)
        createdThisSession.removeAll { $0.id == id }
        let gone = store.event(withIdentifier: id) == nil
        return clock.result(a, ok: gone, gone ? "Deleted \"\(name)\" (id \(id))." : "Remove did not take for \"\(name)\".",
                            spoken: gone ? "Removed \(name), \(when)." : nil, artifact: id)
    }

    // MARK: Test calendar

    /// Find or create the "Assistant Test" calendar (iCloud source if present, else local, else the default source).
    @discardableResult
    public func ensureTestCalendar() throws -> EKCalendar {
        if let c = store.calendars(for: .event).first(where: { $0.title == Self.writableCalendarName }) { return c }
        let c = EKCalendar(for: .event, eventStore: store)
        c.title = Self.writableCalendarName
        let sources = store.sources
        c.source = sources.first { $0.sourceType == .local }
            ?? sources.first { $0.sourceType == .calDAV && $0.title == "iCloud" }
            ?? store.defaultCalendarForNewEvents?.source
        try store.saveCalendar(c, commit: true)
        return c
    }

    /// Seed (or reset to their original times) a few events in "Assistant Test":
    /// "Design review" 3–3:30 pm today, "Lunch with Sam" 12:30–1:30 pm today, "Team sync" 10–10:30 am tomorrow.
    @discardableResult
    public func seedTestEvents() throws -> [EKEvent] {
        let c = try ensureTestCalendar()
        let cal = Calendar.current, today = cal.startOfDay(for: now())
        let specs: [(String, Int, Int, Int, Int, String?)] = [   // title, dayOffset, hour, minute, minutes, location
            ("Design review", 0, 15, 0, 30, "Room 4"), ("Lunch with Sam", 0, 12, 30, 60, nil), ("Team sync", 1, 10, 0, 30, nil)]
        let window = store.predicateForEvents(withStart: cal.date(byAdding: .day, value: -30, to: today)!,
                                              end: cal.date(byAdding: .day, value: 60, to: today)!, calendars: [c])
        let existing = store.events(matching: window)
        var out: [EKEvent] = []
        for (title, off, h, m, mins, loc) in specs {
            guard Self.mayModify(calendarTitle: c.title) else { break }
            let day = cal.date(byAdding: .day, value: off, to: today)!
            let start = cal.date(bySettingHour: h, minute: m, second: 0, of: day)!
            let e = existing.first { $0.title == title } ?? EKEvent(eventStore: store)
            e.calendar = c; e.title = title; e.startDate = start; e.endDate = start.addingTimeInterval(Double(mins) * 60)
            e.location = loc; e.notes = title == "Design review" ? "Vector test event. Bring the mockups." : "Vector test event."
            try store.save(e, span: .thisEvent, commit: true)
            out.append(e)
        }
        return out
    }
}
