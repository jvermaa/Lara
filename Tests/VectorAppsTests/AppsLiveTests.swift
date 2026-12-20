import XCTest
import EventKit
import CoreGraphics
import VectorCore
@testable import VectorApps

/// Live tests (VECTOR_LIVE=1). They hold app/tmp/screen.lock while they drive real apps, run each action
/// 5 times, and append pass counts and latency to app/tmp/numbers/apps.md.
/// Rules kept: only the "Assistant Test" calendar is touched; Mail ends at a tagged draft to @example.invalid;
/// Apple Music runs at volume 0 and its state is restored; Spotify is only navigated, played and paused.
final class AppsLiveTests: XCTestCase {
    static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static var tmp: URL { appDir.appendingPathComponent("tmp") }
    static var lock: URL { tmp.appendingPathComponent("screen.lock") }
    let runs = 5
    var holdsLock = false

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1", "set VECTOR_LIVE=1 for live app tests")
        let deadline = Date().addingTimeInterval(1200)
        while true {
            do {
                // Take the lock only when it is free AND nobody has touched the Mac for 60 s.
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                                   eventType: CGEventType(rawValue: ~0)!)
                guard idle >= 60 else { throw VectorError.other("not idle (\(Int(idle)) s)") }
                try FileManager.default.createDirectory(at: Self.lock, withIntermediateDirectories: false)
                try "apps".write(to: Self.lock.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                holdsLock = true
                break
            } catch {
                if Date() > deadline { throw XCTSkip("screen lock busy or Mac not idle for 20 minutes") }
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    override func tearDown() async throws {
        if holdsLock {
            try? FileManager.default.removeItem(at: Self.lock.appendingPathComponent("owner"))
            try? FileManager.default.removeItem(at: Self.lock)   // the directory is empty now (rmdir)
            holdsLock = false
        }
    }

    /// One timed attempt; returns ok and seconds.
    func timed(_ body: () async throws -> Bool) async -> (Bool, Double) {
        let t0 = Date()
        let ok = (try? await body()) ?? false
        return (ok, Date().timeIntervalSince(t0))
    }

    func record(_ name: String, _ samples: [(Bool, Double)], note: String = "") {
        let ok = samples.filter(\.0).count
        let secs = samples.map(\.1).sorted()
        let median = secs.isEmpty ? 0 : secs[secs.count / 2]
        let line = String(format: "| %@ | %d/%d | %.2f | %.2f | %.2f | %@ |\n", name, ok, samples.count, median,
                          secs.first ?? 0, secs.last ?? 0, note)
        let dir = Self.tmp.appendingPathComponent("numbers")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("apps.md")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? "# apps live numbers\n\n| action | pass | median s | min s | max s | note |\n|---|---|---|---|---|---|\n"
                .write(to: file, atomically: true, encoding: .utf8)
        }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        }
        print("LIVE " + line, terminator: "")
        XCTAssertEqual(ok, samples.count, "\(name): \(ok)/\(samples.count)")
    }

    // MARK: Calendar

    func testCalendarLive() async throws {
        let cal = CalendarActions(readableCalendars: [CalendarActions.writableCalendarName])
        try await cal.ensureAccess()
        let testCal = try cal.ensureTestCalendar()
        XCTAssertEqual(testCal.title, "Assistant Test")
        _ = try cal.seedTestEvents()

        var show: [(Bool, Double)] = [], read: [(Bool, Double)] = [], move: [(Bool, Double)] = []
        for _ in 0..<runs {
            show.append(await timed {
                let r = await cal.execute(.calendarShowDay(date: "today"), screen: nil)
                return r.ok && r.message.contains("Design review") && r.message.contains("shown in Calendar.app")
            })
            read.append(await timed {
                let r = await cal.execute(.calendarReadEvent(title: "design review", date: "today"), screen: nil)
                return r.ok && r.message.contains("3 PM") && r.message.contains("Room 4")
            })
            move.append(await timed {
                let r = await cal.execute(.calendarMoveEvent(title: "Design review", date: "today", to: "4 pm"), screen: nil)
                guard r.ok, let ev = try cal.findEvent(title: "Design review", date: "today"),
                      Calendar.current.component(.hour, from: ev.startDate) == 16,
                      ev.endDate.timeIntervalSince(ev.startDate) == 1800 else { return false }
                let back = await cal.execute(.calendarMoveEvent(title: "Design review", date: "today", to: "3 pm"), screen: nil)
                return back.ok
            })
        }
        record("calendar show day (EventKit + Calendar.app day view)", show)
        record("calendar read event", read)
        record("calendar move event and move back", move, note: "two saves + read-back per run")
    }

    // MARK: Music

    func testAppleMusicLive() async throws {
        let m = MusicActions(provider: .appleMusic)
        let before = try m.appleMusicState()
        print("MUSIC before: \(before)")
        defer {
            do { try m.restoreAppleMusic(before) } catch { XCTFail("restore: \(error)") }
            if let after = try? m.appleMusicState() {
                print("MUSIC after: \(after)")
                XCTAssertEqual(after.volume, before.volume, "volume restored")
                XCTAssertEqual(after.state, before.state, "player state restored")
            }
        }
        try m.setAppleMusicVolume(0)
        var samples: [(Bool, Double)] = []
        for i in 0..<runs {
            let name = i % 2 == 0 ? "Music" : "internet songs playlist"
            samples.append(await timed {
                let r = await m.execute(.musicPlayPlaylist(name: name), screen: nil)
                let st = try m.appleMusicState()
                let ok = r.ok && st.state == "playing" && st.volume == 0
                if !ok { print("MUSIC FAIL run \(i + 1): \(r.message) state=\(st)") }
                return ok
            })
            _ = try? ScriptRunner().run("tell application \"Music\" to pause")
        }
        record("music play Apple Music playlist (volume 0)", samples, note: "\"Music\" / \"Internet Songs\" alternating")
    }

    /// Review finding: names match exactly or by whole words only; partial words and ties are refused
    /// with the candidates named, and nothing is played, opened or changed.
    func testStrictMatchingLive() async throws {
        let m = MusicActions(provider: .appleMusic)
        let before = try m.appleMusicState()
        defer { try? m.restoreAppleMusic(before) }
        try m.setAppleMusicVolume(0)
        let cal = CalendarActions(readableCalendars: [CalendarActions.writableCalendarName])
        try await cal.ensureAccess()
        _ = try cal.ensureTestCalendar()
        _ = try cal.seedTestEvents()
        let scope = try MailActions.seedTestMessage(tmpDir: Self.tmp)
        var samples: [(Bool, Double)] = []
        for _ in 0..<runs {
            samples.append(await timed {
                let partial = await m.execute(.musicPlayPlaylist(name: "inter"), screen: nil)        // not "Internet Songs"
                let workout = await m.execute(.musicPlayPlaylist(name: "workout"), screen: nil)
                let st = try m.appleMusicState()
                let musicOK = !partial.ok && !workout.ok && st.state == before.state
                let word = await cal.execute(.calendarReadEvent(title: "review", date: "today"), screen: nil)
                let part = await cal.execute(.calendarReadEvent(title: "lunc", date: "today"), screen: nil)
                let calOK = word.ok && word.message.contains("Design review") && !part.ok
                let mail = MailActions(scopes: [scope])
                defer { mail.closeWindows() }
                let q = await mail.execute(.mailOpen(query: "quarter"), screen: nil)
                let mailOK = !q.ok && mail.current == nil
                print("MATCH music: \(partial.message) | \(workout.message)\nMATCH calendar: \(word.ok) | \(part.message)\nMATCH mail: \(q.message)")
                return musicOK && calOK && mailOK
            })
        }
        record("strict name matching (partial words refused)", samples,
               note: "Apple Music \"inter\"/\"workout\", event \"lunc\", mail \"quarter\" refused; \"review\" -> Design review")
    }

    func testSpotifyWebLive() async throws {
        let m = MusicActions(provider: .spotifyWeb)
        var samples: [(Bool, Double)] = []
        for _ in 0..<runs {
            samples.append(await timed {
                let r = await m.execute(.musicPlayPlaylist(name: "Runner's Mania on Spotify"), screen: nil)
                if r.message.contains("not logged in") { throw XCTSkip(r.message) }
                let playing = m.spotifyIsPlaying()
                if !(r.ok && playing) { print("SPOTIFY FAIL: ok=\(r.ok) playing=\(playing) \(r.message)") }
                return r.ok && playing
            })
            try? m.pauseSpotifyIfPlaying()   // pause right away
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertFalse(m.spotifyIsPlaying(), "paused")
        }
        record("music play Spotify web playlist (Chrome)", samples, note: "paused right after each run")
    }

    // MARK: Mail

    func testMailLive() async throws {
        let scope = try MailActions.seedTestMessage(tmpDir: Self.tmp)
        let attachment = Self.tmp.appendingPathComponent("mail-seed/numbers.txt")
        try FileManager.default.createDirectory(at: attachment.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Q4: 42\n".write(to: attachment, atomically: true, encoding: .utf8)
        var open: [(Bool, Double)] = [], reply: [(Bool, Double)] = [], attach: [(Bool, Double)] = []
        var draft: [(Bool, Double)] = [], send: [(Bool, Double)] = []
        for i in 0..<runs {
            // Safe mode (every test run): "send it" is always a saved draft.
            let m = MailActions(scopes: [scope])
            defer { m.closeWindows() }
            open.append(await timed {
                let r = await m.execute(.mailOpen(query: "quarterly numbers"), screen: nil)
                if !r.ok { print("MAIL FAIL open: \(r.message)") }
                return r.ok && m.current?.subject == MailActions.seedSubject
            })
            reply.append(await timed {
                let r = await m.execute(.mailReply(body: "Here are the numbers (run \(i + 1))."), screen: nil)
                if !r.ok { print("MAIL FAIL reply: \(r.message)") }
                let recips = try m.draftRecipients()
                let ok = r.ok && recips.map(MailGuard.address) == [MailActions.seedSender] && (m.draftSubject ?? "").contains("[Vector test]")
                if !ok { print("MAIL FAIL reply check: \(recips) \(m.draftSubject ?? "-")") }
                return ok
            })
            attach.append(await timed {
                let r = await m.execute(.mailAttach(path: attachment.path), screen: nil)
                if !r.ok { print("MAIL FAIL attach: \(r.message)") }
                return r.ok
            })
            draft.append(await timed { await m.execute(.mailSaveDraft, screen: nil).ok && m.savedDraftID != nil })
            // "Send it" on the same reply: must end as a saved draft, saying so.
            send.append(await timed {
                let r = await m.execute(.mailSend, screen: nil)
                if i == 0 { print("MAIL send result: ok=\(r.ok) \(r.message) | spoken: \(r.spoken ?? "")") }
                return r.ok && r.message.contains("Saved as a draft instead of sending") && m.savedDraftID != nil
            })
        }
        record("mail open message (search + window)", open)
        record("mail reply (no reply-all, recipient read-back)", reply)
        record("mail attach file", attach)
        record("mail save draft", draft)
        record("mail \"send it\" -> saved draft", send, note: "send disabled; gate not asked")
    }

    // MARK: Capture

    func testCaptureLive() async throws {
        let dir = Self.tmp.appendingPathComponent("captures/live-test")
        let c = CaptureActions(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }   // keep nothing: these hold real screen content
        var shots: [(Bool, Double)] = [], recs: [(Bool, Double)] = []
        var durations: [Double] = []
        for i in 0..<runs {
            shots.append(await timed {
                let r = await c.execute(.screenshot(path: "shot-\(i)"), screen: nil)
                guard r.ok, let p = r.artifactPath, let size = CaptureActions.imageSize(URL(fileURLWithPath: p)) else { return false }
                return size.width > 100
            })
            recs.append(await timed {
                let r = await c.execute(.screenRecord(seconds: 2, path: "rec-\(i)"), screen: nil)
                guard r.ok, let p = r.artifactPath, let d = await CaptureActions.movieDuration(URL(fileURLWithPath: p)) else { return false }
                durations.append(d)
                return abs(d - 2) < 1
            })
            try? FileManager.default.removeItem(at: dir)
        }
        record("capture screenshot", shots)
        record("capture 2 s screen recording", recs,
               note: "durations " + durations.map { String(format: "%.2f", $0) }.joined(separator: ", "))
    }

    // MARK: Setup

    func testSetupAutomationLive() async throws {
        let t0 = Date()
        let steps = await AppSetup.setupAutomation()
        let total = Date().timeIntervalSince(t0)
        for s in steps { print("SETUP \(s.name) ok=\(s.ok) \(String(format: "%.2f", s.seconds))s \(s.detail)") }
        record("setupAutomation (all apps once)", [(steps.allSatisfy(\.ok), total)],
               note: steps.filter { !$0.ok }.map(\.name).joined(separator: ", "))
    }
}
