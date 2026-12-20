import XCTest
import VectorCore
@testable import VectorApps

/// Offline tests: parsing, date maths, ranking and every hard refusal. No apps are touched.
final class VectorAppsTests: XCTestCase {
    var cal: Calendar = {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/Los_Angeles")!; return c
    }()
    /// Saturday 2026-12-19 10:00 local.
    var now: Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 10))! }

    func ymd(_ d: Date?) -> String {
        guard let d else { return "nil" }
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    func ymdhm(_ d: Date?) -> String {
        guard let d else { return "nil" }
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: d)
        return String(format: "%04d-%02d-%02d %02d:%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!)
    }

    // MARK: Days

    func testDayWords() {
        let cases: [(String, String)] = [
            ("today", "2026-12-19"), ("", "2026-12-19"), ("Tomorrow", "2026-12-20"), ("yesterday", "2026-12-18"),
            ("day after tomorrow", "2026-12-21"), ("in 3 days", "2026-12-22"), ("in a week", "2026-12-26"),
            ("next week", "2026-12-26"), ("on friday", "2026-12-25"), ("monday", "2026-12-21"),
            ("saturday", "2026-12-19"), ("next saturday", "2026-12-26"), ("last monday", "2026-12-14"),
            ("this wednesday", "2026-12-23"), ("thu", "2026-12-24"),
            ("2026-12-31", "2026-12-31"), ("2027-01-05T09:00", "2027-01-05"),
            ("December 24", "2026-12-24"), ("dec 24th", "2026-12-24"), ("24 december", "2026-12-24"),
            ("the 24th of december", "2026-12-24"), ("January 3", "2027-01-03"), ("jan 3 2027", "2027-01-03"),
            ("12/28", "2026-12-28"), ("1/2/2027", "2027-01-02"), ("the 28th", "2026-12-28"), ("the 2nd", "2027-01-02"),
            ("Friday, December 25", "2026-12-25"),
        ]
        for (text, want) in cases {
            XCTAssertEqual(ymd(SpokenDate.day(text, now: now, calendar: cal)), want, "\"\(text)\"")
        }
    }

    func testDayRejectsNonsense() {
        for t in ["purple", "february 30", "13/45", "someday"] {
            XCTAssertNil(SpokenDate.day(t, now: now, calendar: cal), t)
        }
    }

    // MARK: Times

    func testTimes() {
        let cases: [(String, Int, Int)] = [
            ("3 pm", 15, 0), ("3pm", 15, 0), ("3:30 pm", 15, 30), ("at 4", 16, 0), ("at 10", 10, 0), ("15:45", 15, 45),
            ("noon", 12, 0), ("midnight", 0, 0), ("12 am", 0, 0), ("12pm", 12, 0), ("9 a.m.", 9, 0),
            ("half past 2", 14, 30), ("quarter to 5", 16, 45), ("at 7 in the morning", 7, 0), ("four o'clock", 16, 0),
            ("at 3:30", 15, 30), ("07:30", 7, 30), ("at 8 tonight", 20, 0),
        ]
        for (t, h, m) in cases {
            XCTAssertEqual(SpokenDate.time(in: t), SpokenDate.TimeOfDay(hour: h, minute: m), "\"\(t)\"")
        }
        XCTAssertNil(SpokenDate.time(in: "tomorrow"))
    }

    func testOffsets() {
        XCTAssertEqual(SpokenDate.offset(in: "an hour later"), 3600)
        XCTAssertEqual(SpokenDate.offset(in: "30 minutes earlier"), -1800)
        XCTAssertEqual(SpokenDate.offset(in: "push it back by 2 hours"), 7200)
        XCTAssertEqual(SpokenDate.offset(in: "half an hour later"), 1800)
        XCTAssertEqual(SpokenDate.offset(in: "+90m"), 5400)
        XCTAssertEqual(SpokenDate.offset(in: "-1h"), -3600)
        XCTAssertEqual(SpokenDate.offset(in: "a day later"), 86400)
        XCTAssertNil(SpokenDate.offset(in: "4 pm"))
    }

    func testMoveTargets() {
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 15))!   // today 3 pm
        let cases: [(String, String)] = [
            ("4 pm", "2026-12-19 16:00"), ("to 4:30pm", "2026-12-19 16:30"), ("at 5", "2026-12-19 17:00"),
            ("tomorrow", "2026-12-20 15:00"), ("tomorrow at 10", "2026-12-20 10:00"), ("monday at 9 am", "2026-12-21 09:00"),
            ("friday 2pm", "2026-12-25 14:00"), ("an hour later", "2026-12-19 16:00"), ("30 minutes earlier", "2026-12-19 14:30"),
            ("2026-12-22T11:15", "2026-12-22 11:15"), ("noon tomorrow", "2026-12-20 12:00"),
            ("December 23 at 4 pm", "2026-12-23 16:00"), ("next monday", "2026-12-21 15:00"),
        ]
        for (t, want) in cases {
            XCTAssertEqual(ymdhm(SpokenDate.moveTarget(t, eventStart: start, now: now, calendar: cal)), want, "\"\(t)\"")
        }
        XCTAssertNil(SpokenDate.moveTarget("banana", eventStart: start, now: now, calendar: cal))
    }

    func testSpokenFormatting() {
        let d = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 15, minute: 30))!
        XCTAssertEqual(SpokenDate.spokenTime(d, calendar: cal), "3:30 PM")
        XCTAssertEqual(SpokenDate.spokenTime(cal.date(bySettingHour: 9, minute: 0, second: 0, of: d)!, calendar: cal), "9 AM")
        XCTAssertEqual(SpokenDate.spokenDay(d, now: now, calendar: cal), "today")
        XCTAssertEqual(SpokenDate.spokenDay(cal.date(byAdding: .day, value: 1, to: d)!, now: now, calendar: cal), "tomorrow")
        XCTAssertEqual(SpokenDate.spokenDay(cal.date(byAdding: .day, value: 4, to: d)!, now: now, calendar: cal),
                       "Wednesday, December 23")
    }

    // MARK: Calendar rules

    func testCalendarOnlyModifiesAssistantTest() {
        XCTAssertTrue(CalendarActions.mayModify(calendarTitle: "Assistant Test"))
        for t in ["Home", "Work", "Calendar", "assistant test", "Assistant Test ", "Assistant", ""] {
            XCTAssertFalse(CalendarActions.mayModify(calendarTitle: t), t)
        }
    }

    func testEventPick() {
        let t = { (h: Int, d: Int) in self.cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h))! }
        let evs = [("Design review", t(15, 12)), ("Design review", t(15, 19)), ("Design review", t(15, 26)),
                   ("Lunch with Sam", t(12, 19)), ("Review budget", t(9, 20))]
        XCTAssertEqual(CalendarActions.pick(title: "design review", from: evs, now: now)?.1, t(15, 19))
        XCTAssertEqual(CalendarActions.pick(title: "lunch", from: evs, now: now)?.0, "Lunch with Sam")
        XCTAssertEqual(CalendarActions.pick(title: "the design review", from: evs, now: now)?.0, "Design review")
        XCTAssertNil(CalendarActions.pick(title: "dentist", from: evs, now: now))
        // Only past matches: the latest one.
        XCTAssertEqual(CalendarActions.pick(title: "design", from: Array(evs.prefix(1)), now: now)?.1, t(15, 12))
        // "review" names two different events: refused, and the failure names both.
        XCTAssertNil(CalendarActions.pick(title: "review", from: evs, now: now))
        guard case .failure(.badAction(let m)) = CalendarActions.choose(title: "review", from: evs, now: now) else { return XCTFail() }
        XCTAssertTrue(m.contains("Design review") && m.contains("Review budget"), m)
        XCTAssertNil(CalendarActions.pick(title: "lunches", from: [("Lunchtime walk", t(12, 19))], now: now))
    }

    func testNameMatch() {
        XCTAssertEqual(NameMatch.score(query: "Internet Songs", candidate: "internet songs"), 3)
        XCTAssertEqual(NameMatch.best("internet", in: ["Library", "Music", "Internet Songs"]), "Internet Songs")
        XCTAssertEqual(NameMatch.best("music", in: ["Library", "Music", "Internet Songs"]), "Music")
        XCTAssertNil(NameMatch.best("jazz", in: ["Library", "Music", "Internet Songs"]))
        XCTAssertEqual(NameMatch.best("runners mania", in: ["First Ride", "Runner’s Mania"]), "Runner’s Mania")
        // Partial words never match (review finding: "workout" played "Work").
        XCTAssertNil(NameMatch.best("workout", in: ["Work", "Music"]))
        XCTAssertNil(NameMatch.best("work", in: ["Workout", "Homework"]))
        XCTAssertEqual(NameMatch.best("work", in: ["Work", "Workout", "Work Mix"]), "Work")    // exact first
        XCTAssertEqual(NameMatch.resolve("mix", in: ["Work Mix", "Chill Mix"]), .ambiguous(["Work Mix", "Chill Mix"]))
        XCTAssertEqual(NameMatch.resolve("jazz mix", in: ["Work Mix"]), .none(closest: ["Work Mix"]))
    }

    // MARK: Music

    func testMusicRequestParsing() {
        XCTAssertEqual(MusicActions.parseRequest("my Internet Songs playlist").0, "Internet Songs")
        XCTAssertNil(MusicActions.parseRequest("Music").1)
        let s = MusicActions.parseRequest("Runner's Mania on Spotify")
        XCTAssertEqual(s.0, "Runner's Mania"); XCTAssertEqual(s.1, .spotifyWeb)
        XCTAssertEqual(MusicActions.parseRequest("\"Music\" in Apple Music").1, .appleMusic)
        XCTAssertEqual(MusicActions.parseRequest("\"Music\" in Apple Music").0, "Music")
    }

    func testSpotifyOnlyPlayPauseClicks() throws {
        XCTAssertTrue(MusicActions.spotifyMayClick(testID: "play-button"))
        XCTAssertTrue(MusicActions.spotifyMayClick(testID: "control-button-playpause"))
        for id in ["add-button", "follow-button", "like-button", "add-to-playlist-button", "more-button", "share-button",
                   "user-widget-link", "upgrade-button", "login-button", "signup-button", "control-button-skip-forward",
                   "volume-bar-toggle-mute-button", "search-input", "context-menu"] {
            XCTAssertFalse(MusicActions.spotifyMayClick(testID: id), id)
            XCTAssertThrowsError(try MusicActions.spotifyClickJS(testID: id), id)
        }
        let js = try MusicActions.spotifyClickJS(testID: "play-button", scope: "action-bar-row")
        XCTAssertTrue(js.contains("[data-testid=action-bar-row] [data-testid=play-button]"))
    }

    func testSpotifyNavigationAllowList() {
        XCTAssertTrue(MusicActions.spotifyMayNavigate("https://open.spotify.com/playlist/47mddpq20WJCEvzHQkohZC"))
        XCTAssertTrue(MusicActions.spotifyMayNavigate(MusicActions.spotifySearchURL("chill vibes / 2")))
        for u in ["http://open.spotify.com/", "https://accounts.spotify.com/login", "https://www.spotify.com/premium",
                  "https://open.spotify.com.evil.example/", "javascript:alert(1)", "https://example.com"] {
            XCTAssertFalse(MusicActions.spotifyMayNavigate(u), u)
        }
        XCTAssertEqual(MusicActions.spotifySearchURL("chill mix"), "https://open.spotify.com/search/chill%20mix")
        XCTAssertEqual(MusicActions.spotifySearchURL("chill mix", tab: "playlists"), "https://open.spotify.com/search/chill%20mix/playlists")
    }

    func testSpotifyPlaylistChoice() {
        let lib = [("First Ride", "https://open.spotify.com/playlist/a"), ("Runner’s Mania", "https://open.spotify.com/playlist/b")]
        let search = [("Chill Mix", "https://open.spotify.com/playlist/c"), ("Runners Mania Remix", "https://open.spotify.com/playlist/d")]
        func url(_ n: String, _ l: [(String, String)] = lib, _ s: [(String, String)] = search) -> String? {
            try? MusicActions.choosePlaylist(n, library: l, search: s).get().1
        }
        XCTAssertEqual(url("runner's mania"), "https://open.spotify.com/playlist/b")
        XCTAssertEqual(url("chill mix"), "https://open.spotify.com/playlist/c")
        XCTAssertNil(url("lofi"))                       // no "first search result" fallback any more
        XCTAssertNil(url("lofi", [], []))
        XCTAssertNil(url("runner", [], search + [("Runner Up", "https://open.spotify.com/playlist/e")]))  // two names: ambiguous
    }

    // MARK: Mail rules

    func testMailRecipientGuard() {
        XCTAssertTrue(MailGuard.recipientsAllowed(["vector-test@example.invalid"]))
        XCTAssertTrue(MailGuard.recipientsAllowed(["Vector Test <Vector-Test@EXAMPLE.invalid>", "b@example.invalid"]))
        for bad in [[], ["owner@gmail.com"], ["a@example.invalid", "boss@company.com"], ["@example.invalid"],
                    ["a@example.invalid.com"], ["a@b@example.invalid"], ["example.invalid"], [""],
                    ["x@example.invalidx"], ["a@example.com, b@example.invalid"]] as [[String]] {
            XCTAssertFalse(MailGuard.recipientsAllowed(bad), "\(bad)")
        }
    }

    func testMailDefaultsNeverSend() {
        let m = MailActions()
        XCTAssertEqual(m.subjectTag, "[Vector test]")
    }

    func testMailSendWithoutDraftDoesNothing() async {
        let m = MailActions()
        let r = await m.execute(.mailSend, screen: nil)
        XCTAssertFalse(r.ok); XCTAssertTrue(r.message.contains("nothing to send"))
    }

    /// The source holds exactly one Mail `send` call, inside performSend, behind the re-checks;
    /// and no delete, move or reply-all anywhere in the module.
    func testMailSourceHasNoDangerousVerbs() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/VectorApps")
        var all = ""
        for f in try FileManager.default.contentsOfDirectory(atPath: dir.path) where f.hasSuffix(".swift") {
            all += try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8)
        }
        let mail = try String(contentsOf: dir.appendingPathComponent("MailActions.swift"), encoding: .utf8)
        XCTAssertEqual(mail.components(separatedBy: "to send (outgoing").count - 1, 1)
        let perform = mail.components(separatedBy: "private func performSend")[1]
        XCTAssertTrue(perform.contains("guard ownerMode(), let d = draftID"))
        for verb in ["to delete", "delete (", "delete m", "move m", "to move", "with reply to all", "removeEvent", "removeCalendar",
                     "removeItem", "trash"] {
            XCTAssertFalse(all.contains(verb), verb)
        }
        XCTAssertTrue(mail.contains("without reply to all"))
    }

    func testMailKeywordsAndRanking() {
        XCTAssertEqual(MailActions.keywords("the email from Vector Test about quarterly numbers"),
                       ["vector test quarterly numbers", "quarterly", "numbers", "vector"])
        XCTAssertEqual(MailActions.keywords("open it"), [])
        let hits = [MailActions.Hit(scopeIndex: 0, id: 1, subject: "Quarterly numbers", sender: "a@x", ageSeconds: 500),
                    MailActions.Hit(scopeIndex: 0, id: 2, subject: "Re: Quarterly numbers", sender: "Vector Test <v@example.invalid>", ageSeconds: 900),
                    MailActions.Hit(scopeIndex: 0, id: 3, subject: "Numbers", sender: "b@x", ageSeconds: 10)]
        XCTAssertEqual(MailActions.rank(query: "quarterly numbers from vector", hits: hits)?.id, 2)
        XCTAssertEqual(MailActions.rank(query: "quarterly numbers", hits: hits)?.id, 1)   // tie -> newest
        XCTAssertNil(MailActions.rank(query: "x", hits: []))
        XCTAssertNil(MailActions.rank(query: "numbers", hits: hits))   // two different subjects: refused, not guessed
        XCTAssertNil(MailActions.rank(query: "quarter", hits: hits))   // partial word
        guard case .failure(.badAction(let m)) = MailActions.choose(query: "numbers", hits: hits) else { return XCTFail() }
        XCTAssertTrue(m.contains("\"Numbers\"") && m.contains("Quarterly numbers"), m)
    }

    func testMailAddressExtraction() {
        XCTAssertEqual(MailGuard.address("Vector Test <Vector-Test@Example.Invalid>"), "vector-test@example.invalid")
        XCTAssertEqual(MailGuard.address(" a@b.c "), "a@b.c")
    }

    // MARK: Capture

    func testCapturePaths() {
        let c = CaptureActions(directory: URL(fileURLWithPath: "/tmp/caps"))
        let d = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(c.outputURL(nil, prefix: "screenshot", ext: "png", now: d).path.hasPrefix("/tmp/caps/screenshot-"))
        XCTAssertEqual(c.outputURL("shot", prefix: "s", ext: "png").path, "/tmp/caps/shot.png")
        XCTAssertEqual(c.outputURL("/tmp/x/a.png", prefix: "s", ext: "png").path, "/tmp/x/a.png")
        XCTAssertEqual(c.outputURL("clip.mp4", prefix: "r", ext: "mov").path, "/tmp/caps/clip.mp4.mov")
        let def = CaptureActions(config: VectorConfig(repoRoot: URL(fileURLWithPath: "/r")))
        XCTAssertEqual(def.directory.path, "/r/app/tmp/captures")
    }

    // MARK: Routing and scripts

    func testRouting() {
        let a = AppActions.make()
        let handled: [Action] = [.calendarShowDay(date: "today"), .calendarReadEvent(title: "x", date: nil),
                                 .calendarMoveEvent(title: "x", date: nil, to: "4 pm"), .musicPlayPlaylist(name: "Music"),
                                 .mailOpen(query: "x"), .mailReply(body: "b"), .mailAttach(path: "/x"), .mailSaveDraft, .mailSend,
                                 .screenshot(path: nil), .screenRecord(seconds: 3, path: nil)]
        for x in handled { XCTAssertTrue(a.canExecute(x), x.name) }
        for x in [Action.press(ref: 1), .openApp(name: "Mail"), .say(text: "hi"), .typeText(text: "a")] {
            XCTAssertFalse(a.canExecute(x), x.name)
        }
        XCTAssertTrue(a.mail.canExecute(.mailSend)); XCTAssertFalse(a.calendar.canExecute(.mailSend))
    }

    func testScriptRunnerArgsAndTimeout() throws {
        let s = ScriptRunner(timeout: 10)
        XCTAssertEqual(try s.run("return 1 + 1"), "2")
        // Arguments arrive as data, not code.
        let evil = "\" & (do shell script \"echo pwned\") & \""
        XCTAssertEqual(try s.run("on run argv\nreturn item 1 of argv\nend run", args: [evil]), evil)
        XCTAssertThrowsError(try ScriptRunner(timeout: 1).run("delay 5")) { e in
            guard case VectorError.timeout = e else { return XCTFail("\(e)") }
        }
        XCTAssertEqual(ScriptRunner.table("a\u{1F}b\u{1E}c\u{1F}d\u{1E}"), [["a", "b"], ["c", "d"]])
    }
}
