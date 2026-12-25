import XCTest
import VectorCore

final class FileTests: EndToEndCase {
    func testAFolderIsMadeWhereAsked() async throws {
        let w = try await makeWorld()
        let r = await w.run("make a folder called Trip in downloads", act("create_folder", #""path":"Downloads/Trip""#))
        XCTAssertTrue(w.exists("Downloads/Trip"))
        XCTAssertEqual(r.reply, "Created the folder Trip in Downloads.")
    }

    func testAFileIsWrittenAddedToAndReplaced() async throws {
        let w = try await makeWorld()
        await w.run("make a note called shopping with milk",
                    act("create_file", #""path":"Desktop/shopping","content":"milk""#))
        XCTAssertEqual(w.read("Desktop/shopping.txt"), "milk")
        await w.run("add eggs to shopping", act("write_file", #""path":"shopping","content":"eggs""#))
        XCTAssertEqual(w.read("Desktop/shopping.txt"), "milk\neggs")
        let again = await w.run("make a note called shopping", act("create_file", #""path":"Desktop/shopping""#))
        XCTAssertFalse(again.completed)
        XCTAssertEqual(w.read("Desktop/shopping.txt"), "milk\neggs")
        await w.run("replace everything in shopping with tea",
                    act("write_file", #""path":"shopping","content":"tea","mode":"overwrite""#))
        XCTAssertEqual(w.read("Desktop/shopping.txt"), "tea")
    }

    func testAWordInAFileIsChanged() async throws {
        let w = try await makeWorld()
        try w.write("Documents/theme.css", "color: red; border: red;")
        let r = await w.run("change red to blue in theme.css",
                            act("replace_text", #""path":"Documents/theme.css","find":"red","with":"blue""#))
        XCTAssertEqual(w.read("Documents/theme.css"), "color: blue; border: blue;")
        XCTAssertEqual(r.reply, "Changed red to blue in theme.css, 2 places.")
        let none = await w.run("change green to blue in theme.css",
                               act("replace_text", #""path":"Documents/theme.css","find":"green","with":"blue""#))
        XCTAssertFalse(none.completed)
        XCTAssertEqual(none.reply, "I couldn't find \"green\" in theme.css, so I changed nothing.")
    }

    func testRenamingKeepsTheExtensionAndNeverOverwrites() async throws {
        let w = try await makeWorld()
        try w.write("Desktop/draft.txt", "mine")
        try w.write("Desktop/final.txt", "other")
        let clash = await w.run("rename draft to final", act("rename_file", #""path":"Desktop/draft.txt","to":"final""#))
        XCTAssertFalse(clash.completed)
        XCTAssertEqual(w.read("Desktop/final.txt"), "other")
        await w.run("rename draft to report", act("rename_file", #""path":"Desktop/draft.txt","to":"report""#))
        XCTAssertEqual(w.read("Desktop/report.txt"), "mine")
        XCTAssertFalse(w.exists("Desktop/draft.txt"))
    }

    func testFilesAreMovedAndCopiedIntoFoldersWithoutOverwriting() async throws {
        let w = try await makeWorld()
        try w.write("Downloads/a.pdf", "new")
        try w.write("Downloads/b.pdf", "new")
        try w.write("Documents/b.pdf", "old")
        await w.run("move a.pdf to documents", act("move_file", #""path":"Downloads/a.pdf","to":"Documents""#))
        XCTAssertEqual(w.read("Documents/a.pdf"), "new")
        XCTAssertFalse(w.exists("Downloads/a.pdf"))
        for op in ["copy_file", "move_file"] {
            let r = await w.run("put b.pdf in documents", act(op, #""path":"Downloads/b.pdf","to":"Documents""#))
            XCTAssertFalse(r.completed, op)
        }
        XCTAssertEqual(w.read("Documents/b.pdf"), "old")
        XCTAssertEqual(w.read("Downloads/b.pdf"), "new")
        await w.run("copy a.pdf to the desktop", act("copy_file", #""path":"Documents/a.pdf","to":"Desktop""#))
        XCTAssertTrue(w.exists("Desktop/a.pdf") && w.exists("Documents/a.pdf"))
    }

    func testAFileIsReadOutAndAFolderIsListed() async throws {
        let w = try await makeWorld()
        try w.write("Desktop/todo.txt", "call mum\nwater plants")
        let read = await w.run("what does line two of todo say", act("read_file", #""path":"todo.txt","line":2"#))
        XCTAssertEqual(read.reply, "Line 2 of todo.txt: water plants")
        let list = await w.run("what is on my desktop", act("list_folder", #""path":"Desktop""#))
        XCTAssertEqual(list.reply, "Desktop has one item: todo.txt.")
    }

    func testASearchThatFindsNothingSaysSo() async throws {
        let w = try await makeWorld()
        let r = await w.run("find my zebra invoices", act("find_files", #""query":"zebra-invoice""#))
        XCTAssertEqual(r.reply, "I found nothing matching \"zebra-invoice\".")
    }

    func testAMissingFileIsSaidHonestlyAndNothingElseIsTouched() async throws {
        let w = try await makeWorld()
        try w.write("Documents/budget-2025.txt")
        let r = await w.run("rename the taxes file", act("rename_file", #""path":"Desktop/taxes.txt","to":"x""#))
        XCTAssertFalse(r.completed)
        XCTAssertTrue(r.reply.contains("taxes"), r.reply)
        XCTAssertTrue(w.exists("Documents/budget-2025.txt"))
    }

    func testThisFolderAndTheSelectedFileMeanWhatFinderShows() async throws {
        let w = try await makeWorld()
        try w.write("Documents/Work/notes.txt", "n")
        w.finder.folder = w.url("Documents/Work").path
        w.finder.selection = [w.url("Documents/Work/notes.txt").path]
        await w.run("make a folder called old here", act("create_folder", #""path":"old""#))
        XCTAssertTrue(w.exists("Documents/Work/old"))
        await w.run("rename the selected file to minutes", act("rename_file", #""path":"the selected file","to":"minutes""#))
        XCTAssertTrue(w.exists("Documents/Work/minutes.txt"))
    }
}

final class CalendarTests: EndToEndCase {
    private let add = act("calendar_add_event", #""title":"Dentist","start":"tomorrow at 5 pm""#)

    func testAnEventIsAddedAtTheSpokenTimeAndThenDeleted() async throws {
        let w = try await makeWorld()
        let r = await w.run("add dentist tomorrow at 5 pm", add)
        XCTAssertEqual(w.store.saved.first?.startDate, World.day(1, 17))
        XCTAssertEqual(w.store.saved.first?.endDate, World.day(1, 18))
        XCTAssertEqual(r.reply, "Added Dentist, tomorrow, Wednesday, Mar 11 at 5 PM, to your Home calendar.")
        w.saysYes = true
        await w.run("delete that event", act("calendar_delete_event"))
        XCTAssertEqual(w.store.titles, [])
    }

    func testTodaysEventsAreReadInOrder() async throws {
        let w = try await makeWorld()
        w.store.add("Gym", in: "Home", at: World.day(0, 18))
        w.store.add("Standup", in: "Home", at: World.day(0, 9))
        w.store.add("Flight", in: "Home", at: World.day(1, 9))
        let r = await w.run("what is on today", act("calendar_show_day", #""date":"today""#))
        XCTAssertEqual(r.reply, "You have 2 things today: Standup at 9 AM and Gym at 6 PM.")
    }

    func testAnEventIsMovedKeepingItsLength() async throws {
        let w = try await makeWorld()
        let e = w.store.add("Review", in: "Home", at: World.day(0, 14), minutes: 30)
        let r = await w.run("move the review to 4 pm", act("calendar_move_event", #""title":"Review","to":"4 pm""#))
        XCTAssertTrue(r.completed)
        XCTAssertEqual(e.startDate, World.day(0, 16))
        XCTAssertEqual(e.endDate, World.day(0, 16, 30))
    }

    func testAnUnclearOrMissingEventChangesNothing() async throws {
        let w = try await makeWorld()
        w.store.add("Call with Sam", in: "Home", at: World.day(0, 14))
        w.store.add("Call with Kim", in: "Home", at: World.day(0, 15))
        let two = await w.run("move the call to 5 pm", act("calendar_move_event", #""title":"Call","to":"5 pm""#))
        XCTAssertFalse(two.completed)
        XCTAssertTrue(two.reply.contains("Call with Sam") && two.reply.contains("Call with Kim"), two.reply)
        let none = await w.run("move yoga to 5 pm", act("calendar_move_event", #""title":"Yoga","to":"5 pm""#))
        XCTAssertFalse(none.completed)
        XCTAssertEqual(w.store.saved.map(\.startDate), [World.day(0, 14), World.day(0, 15)])
    }

    func testSafeModeAddsToTheTestCalendarAndSaysSo() async throws {
        let w = try await makeWorld(.safe)
        let r = await w.run("add dentist tomorrow at 5 pm", add)
        XCTAssertEqual(w.store.saved.first?.calendar.title, "Assistant Test")
        XCTAssertTrue(r.reply.contains("Assistant Test"), r.reply)
    }
}

final class MailAndMusicTests: EndToEndCase {
    func testAReplyIsWrittenToTheSenderExtendedAndGivenAnAttachment() async throws {
        let w = try await makeWorld()
        w.mail.inbox = [(1, "Dinner on Friday", "Kim <kim@example.invalid>")]
        await w.run("open the dinner email", act("mail_open", #""query":"dinner""#))
        await w.run("reply that I will come", act("mail_reply", #""body":"I will come.""#))
        await w.run("add that I bring cake", act("mail_add_text", #""text":"I bring cake.""#))
        let file = w.scratch.appendingPathComponent("menu.pdf")
        try Data().write(to: file)
        await w.run("attach the menu", act("mail_attach", #""path":"\#(file.path)""#))
        let draft = w.mail.open.values.first
        XCTAssertEqual(draft?.to, ["kim@example.invalid"])
        XCTAssertEqual(draft?.body, "I will come.\n\nI bring cake.")
        XCTAssertEqual(draft?.attachments, [file.path])
        XCTAssertEqual(w.mail.sent.count, 0)
    }

    func testAnUnclearOrUnknownRecipientIsAskedAboutAndNothingIsWritten() async throws {
        let w = try await makeWorld()
        w.contacts["Alex"] = .ambiguous(["Alex Kim", "Alex Roy"])
        let two = await w.run("email Alex hi", act("mail_compose", #""to":"Alex","subject":"Hi","body":"hi""#))
        XCTAssertEqual(two.reply, "Which one: Alex Kim or Alex Roy?")
        let none = await w.run("email Zed hi", act("mail_compose", #""to":"Zed","subject":"Hi","body":"hi""#))
        XCTAssertEqual(none.reply, "I can't find an email address for Zed in Contacts.")
        XCTAssertEqual(w.mail.open.count, 0)
    }

    func testASongOrPlaylistIsPlayed() async throws {
        let w = try await makeWorld()
        w.music.songs = ["Loser by Tame Impala"]
        w.music.playlists = ["Workout", "Work"]
        let song = await w.run("play loser by tame impala", act("music_play", #""query":"Loser by Tame Impala""#))
        XCTAssertEqual(w.music.playing, "Loser by Tame Impala")
        XCTAssertTrue(song.completed)
        await w.run("play my work playlist", act("music_play", #""query":"my work playlist""#))
        XCTAssertEqual(w.music.playing, "Work")
    }

    func testMusicThatCannotBeFoundIsNotClaimedToPlay() async throws {
        let w = try await makeWorld()
        let r = await w.run("play something obscure", act("music_play", #""query":"something obscure""#))
        XCTAssertFalse(r.completed)
        XCTAssertNil(w.music.playing)
        XCTAssertEqual(r.reply, "Spotify isn't logged in on Chrome. Log in there once, then ask me again.")
    }
}

final class WebTests: EndToEndCase {
    private func site(_ w: World) {
        w.browser.pages = [
            "https://example.com": ("Example", ["Opening hours: 9 to 5."], [.init(label: "Contact", href: "https://example.com/contact")]),
            "https://example.com/contact": ("Contact us", [], []),
        ]
        w.mac.show("Safari", [])
    }

    func testASiteIsOpenedAndALinkOnItFollowed() async throws {
        let w = try await makeWorld()
        site(w)
        let open = await w.run("open example.com", act("open_url", #""url":"example.com""#))
        XCTAssertEqual(w.browser.url, "https://example.com")
        XCTAssertTrue(open.completed)
        let click = await w.run("click contact", act("web_click", #""text":"Contact""#))
        XCTAssertEqual(w.browser.url, "https://example.com/contact")
        XCTAssertTrue(click.completed)
        let missing = await w.run("click careers", act("web_click", #""text":"Careers""#))
        XCTAssertFalse(missing.completed)
    }

    func testAPageCanBeReadToAnswerAQuestion() async throws {
        let w = try await makeWorld()
        site(w)
        w.browser.tabs = [("Example", "https://example.com")]
        w.model.brain = { $0.contains("Opening hours: 9 to 5.") ? say("It opens at 9.") : act("web_read") }
        let r = await w.run("when does it open")
        XCTAssertEqual(r.reply, "It opens at 9.")
    }

    func testTabsAreSwitchedAndClosedByName() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [])
        w.browser.tabs = [("News", "http://localhost/news"), ("Recipes", "http://localhost/recipes")]
        await w.run("switch to recipes", act("web_tab", #""op":"switch","title":"Recipes""#))
        XCTAssertEqual(w.browser.url, "http://localhost/recipes")
        await w.run("close the news tab", act("web_tab", #""op":"close","title":"News""#))
        XCTAssertEqual(w.browser.tabs.map(\.title), ["Recipes"])
    }
}
