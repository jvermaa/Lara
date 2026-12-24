import XCTest
import AppKit
import VectorCore
@testable import VectorActions

/// FileActionExecutor, PlaceResolver and FileRules inside a temporary folder. Finder is replaced by closures, and only
/// paths that never reach the Trash, Finder, Spotlight or another app are run.
final class FileActionsTests: XCTestCase {
    var root: URL!
    var front: String?
    var selected: [String] = []
    var files: FileActionExecutor!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("file-actions-\(UUID().uuidString)").standardizedFileURL
        for d in ["Desktop", "Documents", "Downloads", "scratch"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        front = nil; selected = []
        files = executor()
        files.readRule = { _ in nil }
        files.writeRule = { _ in nil }
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    // MARK: helpers

    private func resolver() -> PlaceResolver {
        PlaceResolver(root: root, finderFolder: { [unowned self] in self.front }, finderSelection: { [unowned self] in self.selected })
    }

    private func executor(gate: SafetyGate? = nil) -> FileActionExecutor {
        FileActionExecutor(config: VectorConfig(repoRoot: root, tempDirectory: root.appendingPathComponent("scratch")),
                           gate: gate, places: resolver())
    }

    private func at(_ p: String) -> URL { root.appendingPathComponent(p) }

    @discardableResult
    private func make(_ p: String, _ text: String = "x", modified: Date? = nil) throws -> URL {
        let u = at(p)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
        if let modified { try fm.setAttributes([.modificationDate: modified], ofItemAtPath: u.path) }
        return u
    }

    private func folder(_ p: String) throws { try fm.createDirectory(at: at(p), withIntermediateDirectories: true) }
    private func text(_ p: String) throws -> String { try String(contentsOf: at(p), encoding: .utf8) }
    private func exists(_ p: String) -> Bool { fm.fileExists(atPath: at(p).path) }

    private func call(_ op: String, _ args: [String: String], line: Int? = nil) -> Action {
        var a = args.mapValues { JSONValue.string($0) }
        if let line { a["line"] = .int(line) }
        return .file(op: op, arguments: a)
    }

    private func run(_ op: String, _ args: [String: String], line: Int? = nil, on e: FileActionExecutor? = nil) async -> ActionResult {
        await (e ?? files).execute(call(op, args, line: line), screen: nil)
    }

    /// The path the executor's "read_file" ended up at, nil when nothing matched.
    private func found(_ name: String) async -> String? {
        let r = await run("read_file", ["path": name])
        guard r.ok, let p = r.artifactPath else { return nil }
        let base = root.resolvingSymlinksInPath().path + "/"
        let full = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : full
    }

    // MARK: places

    private func path(_ raw: String, defaultFolder: String = "Desktop") -> String? {
        guard case .success(let u) = resolver().resolve(raw, defaultFolder: defaultFolder) else { return nil }
        return u.path
    }

    private func reason(_ raw: String) -> String? {
        guard case .failure(let e) = resolver().resolve(raw) else { return nil }
        return e.description
    }

    func testResolvesSpokenPlaces() {
        XCTAssertEqual(path("Desktop"), at("Desktop").path)
        XCTAssertEqual(path("my documents folder"), at("Documents").path)
        XCTAssertEqual(path("the downloads directory"), at("Downloads").path)
        XCTAssertEqual(path("docs/a/b.txt"), at("Documents/a/b.txt").path)
        XCTAssertEqual(path("home"), root.path)
        XCTAssertEqual(path("\"Desktop/notes.txt\"."), at("Desktop/notes.txt").path)
        XCTAssertEqual(path("notes.txt"), at("Desktop/notes.txt").path)
        XCTAssertEqual(path("notes.txt", defaultFolder: "Documents"), at("Documents/notes.txt").path)
    }

    func testResolvesAbsoluteTildeAndFileURLs() {
        XCTAssertEqual(path("/var/example/a.txt"), URL(fileURLWithPath: "/var/example/a.txt").standardizedFileURL.path)
        XCTAssertEqual(path("~/Desktop/x.txt"), at("Desktop/x.txt").path)
        XCTAssertEqual(path("~"), root.path)
        XCTAssertEqual(path(NSHomeDirectory() + "/Desktop/x.txt"), at("Desktop/x.txt").path)
        XCTAssertEqual(path(at("Desktop/a b.txt").absoluteString), at("Desktop/a b.txt").path)
    }

    func testResolvesFinderFolderUpAndSelection() {
        front = at("Documents/Work").path
        XCTAssertEqual(path("this folder"), at("Documents/Work").path)
        XCTAssertEqual(path("here/a.txt"), at("Documents/Work/a.txt").path)
        XCTAssertEqual(path("go back up"), at("Documents").path)
        selected = [at("Desktop/s.txt").path]
        XCTAssertEqual(path("the selected file"), at("Desktop/s.txt").path)
        ActionContext.$command.withValue("make a file in this folder") {
            XCTAssertEqual(path("new.txt"), at("Documents/Work/new.txt").path)
        }
    }

    func testPlaceRefusalText() {
        XCTAssertEqual(reason("  "), "no file or folder was named")
        XCTAssertEqual(reason("this folder"), "no Finder window is open, so \"this folder\" is unknown")
        XCTAssertEqual(reason("up"), "no Finder window is open, so \"up\" is unknown")
        XCTAssertEqual(reason("selection"), "nothing is selected in Finder")
        selected = [at("a").path, at("b").path]
        XCTAssertEqual(reason("selection"), "2 items are selected in Finder; name one")
    }

    func testSpokenPathsAndStandardRoot() {
        let r = resolver()
        XCTAssertEqual(r.spoken(at("Desktop")), "Desktop")
        XCTAssertEqual(r.spoken(at("Documents/a/b.txt")), "Documents/a/b.txt")
        XCTAssertEqual(r.spoken(at("other.txt")), "~/other.txt")
        XCTAssertEqual(r.spoken(URL(fileURLWithPath: "/usr/share/dict")), "/usr/share/dict")
        XCTAssertEqual(PlaceResolver(root: nil, finderFolder: { nil }, finderSelection: { [] }).base("Applications").path, "/Applications")
        if ProcessInfo.processInfo.environment["VECTOR_LOCATION_ROOT"] == nil {
            let config = VectorConfig(repoRoot: root, tempDirectory: at("scratch"))
            XCTAssertEqual(PlaceResolver.standardRoot(config: config)?.path, at("scratch/owner-proof").path)
        }
    }

    // MARK: finding by spoken name

    func testFindsExactAndFuzzyNames() async throws {
        try make("Desktop/Meeting Notes.txt")
        try make("Desktop/Invoices.txt")
        try make("Desktop/quarterly-report-final.md")
        var hit = await found("Desktop/Meeting Notes.txt"); XCTAssertEqual(hit, "Desktop/Meeting Notes.txt")
        hit = await found("meeting-notes.TXT"); XCTAssertEqual(hit, "Desktop/Meeting Notes.txt")
        hit = await found("meeting notes"); XCTAssertEqual(hit, "Desktop/Meeting Notes.txt")
        hit = await found("quarterly"); XCTAssertEqual(hit, "Desktop/quarterly-report-final.md")
        hit = await found("report"); XCTAssertEqual(hit, "Desktop/quarterly-report-final.md")
        hit = await found("invoice"); XCTAssertEqual(hit, "Desktop/Invoices.txt")
    }

    func testAnExtensionIsNeverMatchedByAnotherKind() async throws {
        try folder("Desktop/main-branch")
        try make("Desktop/sub/main.swift")
        let hit = await found("main.swift")
        XCTAssertEqual(hit, "Desktop/sub/main.swift")
    }

    func testSearchOrderFrontFolderThenMainPlaces() async throws {
        try make("Downloads/list.txt")
        try make("Documents/list.txt")
        var hit = await found("list.txt"); XCTAssertEqual(hit, "Documents/list.txt")
        try make("Desktop/list.txt")
        hit = await found("list.txt"); XCTAssertEqual(hit, "Desktop/list.txt")
        try make("Documents/Work/list.txt")
        front = at("Documents/Work").path
        // The resolved path (Desktop/list.txt) exists, so it wins before any search.
        hit = await found("list.txt"); XCTAssertEqual(hit, "Desktop/list.txt")
        hit = await found("list"); XCTAssertEqual(hit, "Documents/Work/list.txt")
    }

    func testDeepSearchTakesTheNewestExactName() async throws {
        try make("Documents/a/deep.txt", modified: Date(timeIntervalSince1970: 1_000_000))
        try make("Downloads/b/deep.txt", modified: Date(timeIntervalSince1970: 2_000_000))
        let hit = await found("deep.txt")
        XCTAssertEqual(hit, "Downloads/b/deep.txt")
    }

    func testDeepSearchSkipsUnreadableAndLibrary() async throws {
        try make("Documents/a/hidden-away.txt")
        try make("Library/x/in-library.txt")
        files.readRule = { $0.hasSuffix("hidden-away.txt") ? "no" : nil }
        var hit = await found("hidden-away.txt"); XCTAssertNil(hit)
        hit = await found("in-library.txt"); XCTAssertNil(hit)
    }

    func testAmbiguousAndMissingNames() async throws {
        try make("Desktop/plan-a.txt")
        try make("Desktop/plan-b.txt")
        let many = await run("read_file", ["path": "plan"])
        XCTAssertFalse(many.ok)
        XCTAssertEqual(many.message, "I couldn't find a folder called plan in Desktop (also looked next to it, in Desktop, Documents, Downloads and the whole home folder)")
        XCTAssertEqual(many.spoken, "I couldn't find a folder called plan in Desktop.")
        let none = await run("read_file", ["path": "Documents/nothing.txt"])
        XCTAssertEqual(none.message, "I couldn't find a file called nothing.txt in Documents")
        XCTAssertEqual(none.spoken, "I couldn't find a file called nothing.txt in Documents.")
    }

    // MARK: create, read, write

    func testCreateFolder() async throws {
        let r = await run("create_folder", ["path": "Projects"])
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(r.message, "created the folder Desktop/Projects (\(at("Desktop/Projects").path))")
        XCTAssertEqual(r.spoken, "Created the folder Projects in Desktop.")
        let again = await run("create_folder", ["path": "Projects"])
        XCTAssertTrue(again.ok)
        XCTAssertEqual(again.message, "the folder Desktop/Projects already exists (\(at("Desktop/Projects").path))")
        XCTAssertEqual(again.spoken, "The folder Projects is already there.")
        try make("Desktop/taken")
        let file = await run("create_folder", ["path": "taken"])
        XCTAssertEqual(file.message, "a file named Desktop/taken is already there; nothing created")
    }

    func testCreateFile() async throws {
        let r = await run("create_file", ["path": "Documents/todo", "content": "milk"])
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(try text("Documents/todo.txt"), "milk")
        XCTAssertEqual(r.message, "created the file Documents/todo.txt (\(at("Documents/todo.txt").path)) with 4 characters")
        XCTAssertEqual(r.spoken, "Created todo.txt in Documents with your text.")
        let again = await run("create_file", ["path": "Documents/todo.txt"])
        XCTAssertFalse(again.ok)
        XCTAssertEqual(again.message, "Documents/todo.txt already exists; use write_file with mode overwrite or append to change it")
        XCTAssertEqual(again.spoken, "I couldn't: \(again.message).")
    }

    func testReadTextLinesAndCap() async throws {
        try make("Desktop/r.txt", "one\n two \n\n")
        let all = await run("read_file", ["path": "r.txt"])
        XCTAssertEqual(all.message, "text of Desktop/r.txt:\none\n two \n\n")
        XCTAssertEqual(all.spoken, "one\n two \n\n")
        let line = await run("read_file", ["path": "r.txt"], line: 2)
        XCTAssertEqual(line.message, "line 2 of Desktop/r.txt: two")
        XCTAssertEqual(line.spoken, "Line 2 of r.txt: two")
        let empty = await run("read_file", ["path": "r.txt"], line: 3)
        XCTAssertEqual(empty.spoken, "Line 3 of r.txt: empty.")
        let past = await run("read_file", ["path": "r.txt"], line: 9)
        XCTAssertEqual(past.message, "r.txt has 4 lines; there is no line 9")
        files.readCap = 3
        let capped = await run("read_file", ["path": "r.txt"])
        XCTAssertEqual(capped.message, "text of Desktop/r.txt (first 3 of 11 characters):\none")
    }

    func testRichTextRoundTripAndBadPDF() async throws {
        let made = await run("create_file", ["path": "doc.rtf", "content": "hello there"])
        XCTAssertTrue(made.ok, made.message)
        XCTAssertTrue(try text("Desktop/doc.rtf").hasPrefix("{\\rtf"))
        let back = await run("read_file", ["path": "doc.rtf"])
        XCTAssertTrue(back.message.contains("hello there"), back.message)
        // Today's behaviour: a .docx is written as its unzipped parts, a folder, so reading it back lists them.
        let docx = await run("create_file", ["path": "doc.docx", "content": "hello there"])
        XCTAssertTrue(docx.ok, docx.message)
        let parts = await run("read_file", ["path": "doc.docx"])
        XCTAssertTrue(parts.message.hasPrefix("Desktop/doc.docx holds "), parts.message)
        try make("Desktop/broken.pdf", "not a pdf")
        let r = await run("read_file", ["path": "broken.pdf"])
        XCTAssertEqual(r.message, "cannot open the PDF Desktop/broken.pdf")
    }

    func testWriteFileAppendsAndReplaces() async throws {
        try make("Desktop/w.txt", "a")
        let added = await run("write_file", ["path": "w.txt", "content": "b"])
        XCTAssertEqual(added.spoken, "Added that to w.txt.")
        XCTAssertEqual(try text("Desktop/w.txt"), "a\nb")
        let over = await run("write_file", ["path": "w.txt", "content": "new", "mode": "overwrite"])
        XCTAssertEqual(over.spoken, "Replaced the text of w.txt.")
        XCTAssertEqual(try text("Desktop/w.txt"), "new")
        try folder("Desktop/dir")
        let dir = await run("write_file", ["path": "dir", "content": "b"])
        XCTAssertEqual(dir.message, "Desktop/dir is a folder, not a file")
        let missing = await run("write_file", [:])
        XCTAssertEqual(missing.message, "missing \"path\"")
    }

    func testReplaceText() async throws {
        try make("Desktop/c.swift", "Orange orange")
        let r = await run("replace_text", ["path": "c.swift", "find": "orange", "with": "red"])
        XCTAssertEqual(r.spoken, "Changed orange to red in c.swift.")
        XCTAssertEqual(try text("Desktop/c.swift"), "Orange red")
        let loose = await run("replace_text", ["path": "c.swift", "find": "RED", "with": "blue"])
        XCTAssertTrue(loose.ok, loose.message)
        XCTAssertEqual(try text("Desktop/c.swift"), "Orange blue")
        let none = await run("replace_text", ["path": "c.swift", "find": "green", "with": "red"])
        XCTAssertEqual(none.message, "\"green\" is not in Desktop/c.swift; nothing changed")
        XCTAssertEqual(none.spoken, "I couldn't find \"green\" in c.swift, so I changed nothing.")
        let empty = await run("replace_text", ["path": "c.swift"])
        XCTAssertEqual(empty.message, "missing \"find\"")
        try make("Desktop/c.html")
        let rich = await run("replace_text", ["path": "c.html", "find": "x", "with": "y"])
        XCTAssertEqual(rich.message, "replace_text changes plain text and code files only, not c.html")
    }

    // MARK: rename, move, copy, trash

    func testRename() async throws {
        try make("Desktop/old.txt")
        try make("Desktop/other.txt")
        let taken = await run("rename_file", ["path": "old.txt", "to": "other"])
        XCTAssertEqual(taken.message, "Desktop/other.txt already exists; nothing renamed")
        let r = await run("rename_file", ["path": "old.txt", "to": "somewhere/new"])
        XCTAssertEqual(r.spoken, "Renamed old.txt to new.txt.")
        XCTAssertTrue(exists("Desktop/new.txt"))
        XCTAssertFalse(exists("Desktop/old.txt"))
    }

    func testMoveAndCopy() async throws {
        try make("Desktop/m.txt")
        let copy = await run("copy_file", ["path": "m.txt", "to": "Documents"])
        XCTAssertEqual(copy.spoken, "Copied m.txt to Documents.")
        XCTAssertTrue(exists("Desktop/m.txt") && exists("Documents/m.txt"))
        let again = await run("copy_file", ["path": "Desktop/m.txt", "to": "Documents"])
        XCTAssertEqual(again.message, "Documents/m.txt already exists; nothing copied")
        let there = await run("move_file", ["path": "Desktop/m.txt", "to": "Documents"])
        XCTAssertEqual(there.message, "Documents/m.txt already exists; nothing moved")
        let move = await run("move_file", ["path": "Desktop/m.txt", "to": "Downloads/renamed.txt"])
        XCTAssertEqual(move.spoken, "Moved m.txt to Downloads.")
        XCTAssertTrue(exists("Downloads/renamed.txt"))
        XCTAssertFalse(exists("Desktop/m.txt"))
        let nowhere = await run("move_file", ["path": "Downloads/renamed.txt", "to": "Desktop/no/where.txt"])
        XCTAssertEqual(nowhere.message, "there is no folder Desktop/no")
    }

    /// Only refusals: a successful trash_file would reach the real Trash.
    func testTrashRefusals() async throws {
        for main in ["Desktop", "Documents", "Downloads"] {
            let r = await run("trash_file", ["path": main])
            XCTAssertEqual(r.message, "\(main) is a main folder; I won't move it to the Trash")
            XCTAssertTrue(exists(main))
        }
        let gone = await run("trash_file", ["path": "Desktop/nothing.txt"])
        XCTAssertFalse(gone.ok)
        try make("Desktop/keep.txt")
        files.writeRule = { _ in "no writes" }
        let blocked = await run("trash_file", ["path": "keep.txt"])
        XCTAssertEqual(blocked.message, "\(ActionResult.blockedPrefix) no writes")
        XCTAssertTrue(exists("Desktop/keep.txt"))
    }

    // MARK: open and reveal (refusals only: success drives Finder or another app)

    func testOpenAndRevealRefusals() async throws {
        try make("Desktop/o.txt")
        try make("Desktop/run.sh")
        files.readRule = { _ in "no reads" }
        for op in ["open_file", "reveal_file"] {
            let r = await run(op, ["path": "Desktop/o.txt"])
            XCTAssertEqual(r.message, "\(ActionResult.blockedPrefix) no reads")
        }
        files.readRule = { _ in nil }
        // Tests always run with the hard guard on.
        let script = await run("open_file", ["path": "run.sh"])
        XCTAssertEqual(script.message, "\(ActionResult.blockedPrefix) hard guard: not opening a program or script (run.sh)")
        files.writeRule = { _ in "no writes" }
        let outside = await run("open_file", ["path": "o.txt"])
        XCTAssertEqual(outside.message, "\(ActionResult.blockedPrefix) no writes")
    }

    // MARK: list and find

    func testListFolder() async throws {
        let empty = await run("list_folder", ["path": "Downloads"])
        XCTAssertEqual(empty.message, "Downloads is empty")
        XCTAssertEqual(empty.spoken, "Downloads is empty.")
        try make("Downloads/b.txt")
        let one = await run("list_folder", ["path": "Downloads"])
        XCTAssertEqual(one.spoken, "Downloads has one item: b.txt.")
        try folder("Downloads/a")
        try make("Downloads/.hidden")
        front = at("Downloads").path
        let two = await run("list_folder", [:])
        XCTAssertEqual(two.message, "Downloads holds 2 items: a/, b.txt")
        files.listCap = 1
        let capped = await run("read_file", ["path": "Downloads"])
        XCTAssertEqual(capped.message, "Downloads holds 2 items: a/ and 1 more")
    }

    /// Only searches that the folder walk answers: with no hit, find_files goes on to ask Spotlight.
    func testFindFiles() async throws {
        try make("Documents/tax-2025.pdf", modified: Date(timeIntervalSince1970: 1_000_000))
        try make("Documents/sub/tax-2026.pdf")
        try make("Documents/tax.txt")
        let r = await run("find_files", ["query": "tax", "kind": "pdf", "in": "Documents"])
        XCTAssertEqual(r.message, "found 2 matching \"tax\", pdf in Documents, newest first: Documents/sub/tax-2026.pdf; Documents/tax-2025.pdf")
        XCTAssertEqual(r.spoken, "I found 2. The newest: Documents/sub/tax-2026.pdf, Documents/tax-2025.pdf.")
        let recent = await run("find_files", ["kind": "pdf", "modified": "today", "in": "Documents"])
        XCTAssertEqual(recent.spoken, "I found Documents/sub/tax-2026.pdf.")
        files.findCap = 1
        let capped = await run("find_files", ["query": "tax", "kind": "pdf", "in": "Documents"])
        XCTAssertTrue(capped.message.hasSuffix("; and 1 more"), capped.message)
        let nothing = await run("find_files", ["in": "Downloads"])
        XCTAssertEqual(nothing.message, "say what to look for: a name, a kind or a date")
    }

    func testSearchClauses() {
        XCTAssertEqual(FileActionExecutor.kindClause("Photos"), "kMDItemContentTypeTree == \"public.image\"")
        XCTAssertNil(FileActionExecutor.kindClause("zzz"))
        XCTAssertEqual(FileActionExecutor.dateClause("this week")?.0, "$time.today(-7)")
        XCTAssertEqual(FileActionExecutor.dateClause("2026-01-05")?.0, "$time.iso(2026-01-05)")
        XCTAssertNil(FileActionExecutor.dateClause("soon"))
    }

    // MARK: dispatch, rules and the gate

    func testDispatchRefusals() async {
        XCTAssertTrue(files.canExecute(.file(op: "read_file", arguments: [:])))
        XCTAssertFalse(files.canExecute(.menu(path: "File > New")))
        let other = await files.execute(.menu(path: "File > New"), screen: nil)
        XCTAssertEqual(other.message, "not a file action")
        let unknown = await run("shred", [:])
        XCTAssertEqual(unknown.message, "unknown file action shred")
    }

    func testDefaultRulesInATestRun() async throws {
        let strict = executor()
        let inside = await run("create_file", ["path": at("scratch/ok.txt").path], on: strict)
        XCTAssertTrue(inside.ok, inside.message)
        let write = await run("create_file", ["path": "Desktop/no.txt"], on: strict)
        let target = at("Desktop/no.txt").resolvingSymlinksInPath().path
        XCTAssertEqual(write.message, "\(ActionResult.blockedPrefix) hard guard: in safe mode files may only be changed inside vector/app/tmp, not \(target)")
        XCTAssertFalse(exists("Desktop/no.txt"))
        try make("Desktop/r.txt")
        let read = await run("read_file", ["path": "Desktop/r.txt"], on: strict)
        XCTAssertTrue(read.message.hasPrefix("\(ActionResult.blockedPrefix) hard guard: reading only inside the home folder, not "), read.message)
    }

    func testRulesJudgeTheSymlinkTarget() async throws {
        try make("Downloads/real.txt")
        try fm.createSymbolicLink(at: at("Desktop/link.txt"), withDestinationURL: at("Downloads/real.txt"))
        files.readRule = { $0.hasSuffix("real.txt") ? "no reads" : nil }
        let r = await run("read_file", ["path": "Desktop/link.txt"])
        XCTAssertEqual(r.message, "\(ActionResult.blockedPrefix) no reads")
    }

    func testBlockingGateStopsBeforeAnything() async {
        let gate = MockGate()
        gate.verdict = { _, _ in .block(reason: "never") }
        let r = await run("create_file", ["path": "Desktop/g.txt"], on: executor(gate: gate))
        XCTAssertEqual(r.message, "\(ActionResult.blockedPrefix) never")
        XCTAssertFalse(r.ok)
        XCTAssertFalse(exists("Desktop/g.txt"))
        gate.isStopped = true
        let stopped = await run("create_file", ["path": "Desktop/g.txt"], on: executor(gate: gate))
        XCTAssertEqual(stopped.message, "\(ActionResult.blockedPrefix) the user stopped the assistant")
    }

    func testConfirmingGateNeedsApproval() async {
        let gate = MockGate()
        gate.verdict = { _, _ in .confirm(prompt: "Make it?") }
        let e = executor(gate: gate)
        e.writeRule = { _ in nil }
        let action = call("create_folder", ["path": "Desktop/c"])
        let asked = await e.execute(action, screen: nil)
        XCTAssertEqual(asked.message, "needs confirmation: Make it?")
        XCTAssertTrue(asked.needsConfirmation)
        XCTAssertFalse(exists("Desktop/c"))
        let done = await ActionApproval.$approved.withValue(action) { await e.execute(action, screen: nil) }
        XCTAssertTrue(done.ok, done.message)
    }

    func testReadRuleSecretNames() {
        let names = [".env", "credentials", "id_rsa", "id_ed25519", "id_ecdsa", ".pem", ".p12", ".key", ".keychain",
                     "keychain", ".netrc", ".npmrc", ".pgpass", "secret", "token"]
        XCTAssertEqual(FileRules.secretNames, names)
        let home = NSHomeDirectory()
        for n in names {
            let file = "my-\(n.uppercased())-file"
            XCTAssertEqual(FileRules.read("\(home)/Documents/\(file)"), "hard guard: \(file.lowercased()) looks like it holds secrets", n)
        }
        XCTAssertNil(FileRules.read("\(home)/Documents/notes.txt"))
        XCTAssertNil(FileRules.read(home))
    }

    func testReadRuleSecretFolders() {
        let dirs = ["/Library/", "/.ssh", "/.gnupg", "/.aws", "/Keychains", "/.config/gcloud", "/.kube", "/.docker"]
        XCTAssertEqual(FileRules.secretDirs, dirs)
        let home = NSHomeDirectory()
        for d in dirs {
            let folder = d.hasSuffix("/") ? String(d.dropLast()) : d
            var paths = ["\(home)\(folder)/a.txt"]
            if !d.hasSuffix("/") { paths += ["\(home)/sub\(d)/a.txt", "\(home)/sub\(d)"] }
            for p in paths { XCTAssertEqual(FileRules.read(p), "hard guard: \(p) is in a private system or key folder", p) }
        }
        XCTAssertNotNil(FileRules.read("\(home)/Library"))
        XCTAssertEqual(FileRules.read("/etc/hosts"), "hard guard: reading only inside the home folder, not /etc/hosts")
    }

    func testWriteRules() {
        XCTAssertNil(FileRules.write("/s/tmp", scratch: "/s/tmp"))
        XCTAssertNil(FileRules.write("/s/tmp/a", scratch: "/s/tmp"))
        for p in ["/s/tmpx/a", "/s/tmp/../a", "/s/a"] {
            XCTAssertEqual(FileRules.write(p, scratch: "/s/tmp"), "hard guard: in safe mode files may only be changed inside vector/app/tmp, not \(p)")
        }
        let home = NSHomeDirectory()
        XCTAssertNil(FileRules.ownerWrite("\(home)/Documents/a.txt"))
        XCTAssertNil(FileRules.ownerWrite("/Volumes/Disk/a.txt"))
        XCTAssertEqual(FileRules.ownerWrite("/etc/hosts"), "I only change files inside your home folder, not /etc/hosts")
        for d in ["/Library", "/Library/", "/.ssh", "/.gnupg", "/.aws", "/Keychains", "/.config/gcloud", "/.kube", "/.docker"] {
            let p = "\(home)\(d.hasSuffix("/") ? String(d.dropLast()) : d)/a"
            XCTAssertEqual(FileRules.ownerWrite(p), "\(p) is in a system or key folder; I won't change it", d)
        }
    }

    // MARK: menus (only paths that stop before any menu is read)

    func testMenuPathParsing() {
        XCTAssertEqual(MenuActionExecutor.split("File > Export… -> PDF | A › B » C → D"), ["File", "Export…", "PDF", "A", "B", "C", "D"])
        XCTAssertEqual(MenuActionExecutor.norm(" Export… "), "export")
        XCTAssertEqual(MenuActionExecutor.norm("Open..."), "open")
    }

    func testMenuRefusals() async throws {
        let gate = MockGate()
        gate.verdict = { _, _ in .block(reason: "never") }
        let menus = MenuActionExecutor(gate: gate)
        let other = await menus.execute(.file(op: "read_file", arguments: [:]), screen: nil)
        XCTAssertEqual(other.message, "not a menu action")
        let short = await menus.execute(.menu(path: "File"), screen: nil)
        XCTAssertEqual(short.message, "menu path needs at least two parts, like \"File > New\"")
        XCTAssertEqual(gate.checks, 0)
        try XCTSkipIf(NSWorkspace.shared.frontmostApplication == nil, "no app in front (headless)")
        // Made-up titles, so nothing could be chosen even if the gate were passed.
        let blocked = await menus.execute(.menu(path: "No Such Menu > No Such Item"), screen: nil)
        XCTAssertEqual(blocked.message, "\(ActionResult.blockedPrefix) never")
    }
}
