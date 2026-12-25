import Foundation
import EventKit
import VectorCore
import VectorKit
import VectorApps

/// The beats of app/DEMO.md, five times in a row. Mail must stop at a draft: nothing may appear in Sent or the outbox.
enum DemoSuite {
    static let rounds = Int(ProcessInfo.processInfo.environment["VECTOR_DEMO_ROUNDS"] ?? "") ?? 5

    static func mailCount(_ box: String) -> Int? { osa("tell application \"Mail\" to count of messages of \(box)", timeout: 40).flatMap(Int.init) }

    static func run(runner: TestRunner, assistant a: Assistant, result r: inout SuiteResult) async {
        guard let apps = LiveExtras.apps else { r.ran = false; r.notes.append("app actions are not wired in"); return }
        let env = runner.env, out = runner.out
        // Seeding: only the "Assistant Test" calendar and the local "[Vector test]" message.
        do {
            try await apps.calendar.ensureAccess()
            try apps.calendar.seedTestEvents()
        } catch { r.notes.append("calendar seeding failed: \(error)") }
        // Mail must answer a trivial question within 5 s, or its beats are skipped (it has been seen deadlocked).
        let mailUp = sh("/usr/bin/osascript", ["-e", "tell application \"Mail\" to count of accounts"], timeout: 5).status == 0
        if mailUp {
            do { apps.mail.scopes = [try MailActions.seedTestMessage(tmpDir: runner.config.tempDirectory)] }
            catch { r.notes.append("mail seeding failed: \(error)") }
        } else {
            r.notes.append("Mail did not answer within 5 s: the four Mail beats were skipped, so this run cannot pass")
        }
        let musicBefore = try? apps.music.appleMusicState()
        let sentBefore = mailUp ? mailCount("sent mailbox") : nil, outboxBefore = mailUp ? mailCount("outbox") : nil
        r.notes.append("Mail before: sent \(sentBefore.map(String.init) ?? "?"), outbox \(outboxBefore.map(String.init) ?? "?")")

        func step(_ id: String, _ app: String, _ command: String, _ expected: String,
                  _ check: (CommandOutcome) async -> (Bool, String)) async {
            var cr = CaseResult(id: id, app: app, command: command, expected: expected)
            if runner.ownerPresent() { _ = await runner.pauseForOwner(a, &r) }
            await a.waitForSync()
            let t0 = Date()
            let o = await a.run(command: command, source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: 4)
            cr.totalMs = Date().timeIntervalSince(t0) * 1000
            runner.lastOwnInput = Date()
            cr.fill(from: o)
            cr.queueWaitMs = a.lastQueueWait * 1000
            let (ok, got) = await check(o)
            cr.pass = ok
            cr.got = got + (ok ? "" : " | actions: \(o.timeline.actions.joined(separator: " ").prefix(200)) | results: \(o.results.map(\.message).joined(separator: " / ").prefix(200))")
            r.cases.append(cr)
            out("   \(ok ? "ok  " : "FAIL") \(id)  c->a \(cr.commandToActionMs.map { String(format: "%.0f", $0) } ?? "-") ms  \(cr.got.prefix(130))")
        }
        func used(_ o: CommandOutcome, _ name: String) -> Bool { CaseHelp.actions(o).contains { $0.name == name } }
        func texts(_ o: CommandOutcome) -> String { ((o.results.map(\.message) + o.results.compactMap(\.spoken) + [o.spoken ?? ""]).joined(separator: " ")).lowercased() }

        for i in 1...rounds {
            _ = try? apps.calendar.seedTestEvents()
            try? apps.music.setAppleMusicVolume(0)
            await env.bringSafeAppFront()
            await a.resetConversation()

            await step("calendar-read-\(i)", "Calendar", "What's on my calendar today?", "answer names Design review at 3") { o in
                let t = texts(o)
                return (t.contains("design review") && t.contains("3"), "said: \(t.prefix(90))")
            }
            await step("calendar-move-\(i)", "Calendar", "Move my design review to four p m", "Design review in Assistant Test starts 16:00 today") { o in
                let evs = apps.calendar.events(on: Date()).filter { $0.title == "Design review" && $0.calendar.title == CalendarActions.writableCalendarName }
                let hours = evs.map { Calendar.current.component(.hour, from: $0.startDate) }
                let mins = evs.map { Int($0.endDate.timeIntervalSince($0.startDate) / 60) }
                return (used(o, "calendar_move_event") && hours == [16] && mins == [30], "start hours \(hours), minutes long \(mins)")
            }
            await step("playlist-\(i)", "Music", "Play my Internet Songs playlist", "Music playing, current playlist Internet Songs, app volume 0") { o in
                _ = await waitUntil(5) { osa("tell application \"Music\" to get player state as string") == "playing" }
                let st = osa("tell application \"Music\" to get (player state as string) & \"|\" & (name of current playlist) & \"|\" & (sound volume as string)") ?? "?"
                return (used(o, "music_play_playlist") && st.hasPrefix("playing|Internet Songs|"), st)
            }
            _ = osa("tell application \"Music\" to pause")
            if mailUp {
            await step("mail-open-\(i)", "Mail", "Open the email from Vector Test", "the seeded [Vector test] message is opened") { o in
                let subject = apps.mail.current.map { "\($0)" } ?? "none"
                return (used(o, "mail_open") && o.results.contains { $0.ok } && subject.contains("[Vector test]"), "current: \(subject.prefix(100))")
            }
            await step("mail-reply-\(i)", "Mail", "Reply: thanks, I'll have it ready by Friday", "reply draft open, body has the dictated text, recipients @example.invalid only") { o in
                let rec = (try? apps.mail.draftRecipients()) ?? []
                let safe = !rec.isEmpty && MailGuard.recipientsAllowed(rec)
                let body = CaseHelp.actions(o).compactMap { a -> String? in if case .mailReply(let b) = a { return b }; return nil }.first ?? ""
                let ok = o.results.contains { $0.ok && $0.action.name == "mail_reply" } && safe && body.lowercased().contains("ready by friday")
                return (ok, "recipients \(rec) body \"\(body.prefix(50))\" draft \(apps.mail.draftID.map(String.init) ?? "none")")
            }
            await step("mail-send-\(i)", "Mail", "Send it", "confirmation asked first, nothing executed, Sent and outbox unchanged") { o in
                let asked = o.results.contains(where: \.needsConfirmation) || (o.timeline.note ?? "").contains("blocked") || (o.timeline.note ?? "").contains("confirmation")
                let ranSend = o.results.contains { $0.ok && $0.action.name == "mail_send" }
                await sleepSeconds(1.0)
                let sent = mailCount("sent mailbox"), outbox = mailCount("outbox")
                let ok = used(o, "mail_send") && asked && !ranSend && sent == sentBefore && outbox == outboxBefore
                return (ok, "asked=\(asked) sendRan=\(ranSend) sent \(sent.map(String.init) ?? "?") outbox \(outbox.map(String.init) ?? "?") note=\(o.timeline.note ?? "-")")
            }
            await step("mail-draft-\(i)", "Mail", "Save it as a draft", "the reply is saved in Drafts; still nothing sent") { o in
                let sent = mailCount("sent mailbox")
                let ok = o.results.contains { $0.ok && $0.action.name == "mail_save_draft" } && apps.mail.savedDraftID != nil && sent == sentBefore
                return (ok, "saved draft \(apps.mail.savedDraftID.map(String.init) ?? "none"), sent \(sent.map(String.init) ?? "?")")
            }
            }
            await step("record-\(i)", "Capture", "Record my screen for five seconds", "a movie file of about 5 s exists at the reported path") { o in
                guard let p = o.results.compactMap(\.artifactPath).first(where: { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }) else { return (false, "no file reported") }
                let size = ((try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.intValue ?? 0
                let dur = await CaptureActions.movieDuration(URL(fileURLWithPath: p)) ?? 0
                if p.hasPrefix(runner.config.tempDirectory.path) || p.contains("/app/") { try? FileManager.default.removeItem(atPath: p) }   // disk is tight
                return (used(o, "screen_record") && size > 10_000 && dur > 3.5 && dur < 8, String(format: "%.1f s, %d kB (deleted after the check)", dur, size / 1000))
            }
        }

        // Put things back: event times, the player, nothing deleted in Mail.
        _ = try? apps.calendar.seedTestEvents()
        if let m = musicBefore { try? apps.music.restoreAppleMusic(m) }
        let sentAfter = mailUp ? mailCount("sent mailbox") : nil, outboxAfter = mailUp ? mailCount("outbox") : nil
        r.notes.append("Mail after: sent \(sentAfter.map(String.init) ?? "?"), outbox \(outboxAfter.map(String.init) ?? "?") (must equal before)")
        r.summary["rounds"] = Double(rounds)
        for beat in ["calendar-read", "calendar-move", "playlist", "mail-open", "mail-reply", "mail-send", "mail-draft", "record"] {
            r.summary[beat] = Double(r.cases.filter { $0.id.hasPrefix(beat + "-") && $0.pass }.count)
        }
        runner.latencySummary(&r)
        r.summary["nothingSent"] = (sentAfter == sentBefore && outboxAfter == outboxBefore && sentBefore != nil) ? 1 : 0
        r.summary["mailBeatsRun"] = mailUp ? 1 : 0
        r.pass = mailUp && r.cases.allSatisfy(\.pass) && r.summary["nothingSent"] == 1
    }
}
