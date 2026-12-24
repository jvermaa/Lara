import Foundation
import AppKit
import VectorCore

/// Files and folders as structured actions (FileManager, never Finder clicks). Nothing is ever deleted for good:
/// "delete" moves to the Trash. Replies say what was done and where.
///
/// Safety: in strict mode (tests, Safe mode) every write target must pass `writeRule` (default: under app/tmp) and
/// every read `readRule` (default: under the home folder, never ~/Library, keychains, ssh/gpg/aws folders or
/// secret-looking files). VectorKit may plug in the guard's own functions.
public final class FileActionExecutor: ActionExecutor {
    public var places: PlaceResolver
    public var gate: SafetyGate?
    /// nil = allowed, else the reason. Asked with absolute standardized paths. Default: `FileRules` when strict.
    public var writeRule: (String) -> String?
    public var readRule: (String) -> String?
    /// Most characters of a file's text handed to the model.
    public var readCap = 2000
    public var listCap = 40
    public var findCap = 15
    /// Moves a file to the Trash and says where it went. Tests point this at a folder of their own.
    package var trash: (URL) throws -> URL? = { u in
        var out: NSURL?
        try FileManager.default.trashItem(at: u, resultingItemURL: &out)
        return out as URL?
    }

    public init(config: VectorConfig = .fromEnvironment(), gate: SafetyGate? = nil, places: PlaceResolver? = nil) {
        self.places = places ?? PlaceResolver(root: PlaceResolver.standardRoot(config: config))
        self.gate = gate
        let tmp = config.tempDirectory.standardizedFileURL.path
        writeRule = { p in GuardPolicy.hardGuardOn ? FileRules.write(p, scratch: tmp) : FileRules.ownerWrite(p) }
        readRule = { p in GuardPolicy.hardGuardOn ? FileRules.read(p) : nil }
    }

    public func canExecute(_ action: Action) -> Bool {
        if case .file = action { return true }
        return false
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let start = Date()
        guard case .file(let op, let args) = action else {
            return ActionResult(action: action, ok: false, message: "not a file action")
        }
        if let r = gateRefusal(gate, action, screen) { return r }
        do {
            let (msg, spoken, artifact) = try await perform(op, args)
            return ActionResult(action: action, ok: true, message: msg, spoken: spoken, artifactPath: artifact,
                                startedAt: start, finishedAt: Date())
        } catch let e as Blocked {
            return ActionResult(action: action, ok: false, message: "\(ActionResult.blockedPrefix) \(e.why)",
                                startedAt: start, finishedAt: Date())
        } catch {
            let m = (error as? FileOpError)?.description ?? error.localizedDescription
            return ActionResult(action: action, ok: false, message: m, spoken: (error as? FileOpError)?.spoken ?? "I couldn't: \(m).",
                                startedAt: start, finishedAt: Date())
        }
    }

    struct Blocked: Error { var why: String }

    // MARK: ops

    private func str(_ a: [String: JSONValue], _ k: String) -> String? {
        guard let v = a[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }
    private func need(_ a: [String: JSONValue], _ k: String) throws -> String {
        guard let v = str(a, k) else { throw FileOpError("missing \"\(k)\"") }
        return v
    }
    private func canWrite(_ u: URL) throws { if let why = writeRule(u.standardizedFileURL.resolvingSymlinksInPath().path) { throw Blocked(why: why) } }
    private func canRead(_ u: URL) throws { if let why = readRule(u.standardizedFileURL.resolvingSymlinksInPath().path) { throw Blocked(why: why) } }
    private var fm: FileManager { .default }
    private func exists(_ u: URL) -> (Bool, Bool) { fm.itemExists(u) }
    private func say(_ u: URL) -> String { places.spoken(u) }
    private var locator: FileLocator { FileLocator(places: places, readRule: readRule) }
    private func existing(_ raw: String) throws -> URL { try locator.find(raw) }
    private func readText(_ u: URL) throws -> String { try FileDocuments.readText(u, spoken: say(u)) }

    private func perform(_ op: String, _ a: [String: JSONValue]) async throws -> (String, String?, String?) {
        switch op {
        case "create_folder":
            let u = try places.url(try need(a, "path"))
            try canWrite(u)
            let (e, d) = exists(u)
            if e { return (d ? "the folder \(say(u)) already exists (\(u.path))" : "a file named \(say(u)) is already there; nothing created",
                           d ? "The folder \(u.lastPathComponent) is already there." : nil, u.path) }
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
            return ("created the folder \(say(u)) (\(u.path))",
                    "Created the folder \(u.lastPathComponent) in \(say(u.deletingLastPathComponent())).", u.path)

        case "create_file":
            var u = try places.url(try need(a, "path"))
            if u.pathExtension.isEmpty { u.appendPathExtension("txt") }
            try canWrite(u)
            if exists(u).0 {
                throw FileOpError("\(say(u)) already exists; use write_file with mode overwrite or append to change it")
            }
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = a["content"]?.stringValue ?? ""
            try FileDocuments.write(content, to: u)
            return ("created the file \(say(u)) (\(u.path)) with \(content.count) characters",
                    "Created \(u.lastPathComponent) in \(say(u.deletingLastPathComponent()))" + (content.isEmpty ? "." : " with your text."), u.path)

        case "read_file":
            let u = try existing(try need(a, "path"))
            try canRead(u)
            if exists(u).1 { return try list(u) }
            let text = try readText(u)
            if let n = a["line"]?.intValue {
                let lines = text.components(separatedBy: .newlines)
                guard n >= 1, n <= lines.count else { throw FileOpError("\(u.lastPathComponent) has \(lines.count) lines; there is no line \(n)") }
                let line = lines[n - 1].trimmingCharacters(in: .whitespaces)
                return ("line \(n) of \(say(u)): \(line)", "Line \(n) of \(u.lastPathComponent): " + (line.isEmpty ? "empty." : line), u.path)
            }
            let capped = text.count > readCap ? String(text.prefix(readCap)) : text
            let note = text.count > readCap ? " (first \(readCap) of \(text.count) characters)" : ""
            let spoken = capped.count <= 300 ? capped : nil
            return ("text of \(say(u))\(note):\n\(capped)", spoken, u.path)

        case "write_file":
            let u = try existing(try need(a, "path"))
            try canWrite(u)
            guard !exists(u).1 else { throw FileOpError("\(say(u)) is a folder, not a file") }
            let content = a["content"]?.stringValue ?? ""
            let mode = (str(a, "mode") ?? "append").lowercased()
            if mode.hasPrefix("over") || mode == "replace" {
                try FileDocuments.write(content, to: u)
                return ("replaced the text of \(say(u)) with \(content.count) characters (\(u.path))", "Replaced the text of \(u.lastPathComponent).", u.path)
            }
            let old = (try? readText(u)) ?? ""
            let sep = old.isEmpty || old.hasSuffix("\n") ? "" : "\n"
            try FileDocuments.write(old + sep + content, to: u)
            return ("added \(content.count) characters to the end of \(say(u)) (\(u.path))", "Added that to \(u.lastPathComponent).", u.path)

        case "replace_text":
            let u = try existing(try need(a, "path"))
            try canWrite(u)
            guard !exists(u).1 else { throw FileOpError("\(say(u)) is a folder, not a file") }
            guard !["rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "pdf", "pages", "webarchive"].contains(u.pathExtension.lowercased()) else {
                throw FileOpError("replace_text changes plain text and code files only, not \(u.lastPathComponent)")
            }
            let target = a["find"]?.stringValue ?? "", repl = a["with"]?.stringValue ?? ""
            guard !target.isEmpty else { throw FileOpError("missing \"find\"") }
            let old = try readText(u)
            var opts: String.CompareOptions = []
            if old.range(of: target) == nil { opts = .caseInsensitive }
            var count = 0, at = old.startIndex
            while let r = old.range(of: target, options: opts, range: at..<old.endIndex) { count += 1; at = r.upperBound }
            guard count > 0 else {
                throw FileOpError("\"\(target)\" is not in \(say(u)); nothing changed", spoken: "I couldn't find \"\(target)\" in \(u.lastPathComponent), so I changed nothing.")
            }
            try FileDocuments.write(old.replacingOccurrences(of: target, with: repl, options: opts), to: u)
            let times = count == 1 ? "once" : "\(count) times"
            return ("replaced \"\(target)\" with \"\(repl)\" \(times) in \(say(u)) (\(u.path)); the file on disk is saved",
                    "Changed \(target) to \(repl) in \(u.lastPathComponent)" + (count == 1 ? "." : ", \(count) places."), u.path)

        case "rename_file":
            let src = try existing(try need(a, "path"))
            var name = try need(a, "to")
            if name.contains("/") { name = (name as NSString).lastPathComponent }
            if (name as NSString).pathExtension.isEmpty, !src.pathExtension.isEmpty, !exists(src).1 { name += "." + src.pathExtension }
            let dst = src.deletingLastPathComponent().appendingPathComponent(name)
            try canWrite(src); try canWrite(dst)
            if exists(dst).0 { throw FileOpError("\(say(dst)) already exists; nothing renamed") }
            try fm.moveItem(at: src, to: dst)
            return ("renamed \(say(src)) to \(name) (\(dst.path))", "Renamed \(src.lastPathComponent) to \(name).", dst.path)

        case "move_file", "copy_file":
            let src = try existing(try need(a, "path"))
            let to = try places.url(try need(a, "to"))
            let (te, td) = exists(to)
            // Into an existing folder; else to that exact path when its folder exists.
            let dst = te && td ? to.appendingPathComponent(src.lastPathComponent) : to
            if !te, !exists(dst.deletingLastPathComponent()).1 { throw FileOpError("there is no folder \(say(dst.deletingLastPathComponent()))") }
            if op == "move_file" { try canWrite(src) } else { try canRead(src) }
            try canWrite(dst)
            if exists(dst).0 { throw FileOpError("\(say(dst)) already exists; nothing \(op == "move_file" ? "moved" : "copied")") }
            if op == "move_file" { try fm.moveItem(at: src, to: dst) } else { try fm.copyItem(at: src, to: dst) }
            let verb = op == "move_file" ? "moved" : "copied"
            return ("\(verb) \(say(src)) to \(say(dst)) (\(dst.path))",
                    "\(verb.capitalized) \(src.lastPathComponent) to \(say(dst.deletingLastPathComponent())).", dst.path)

        case "trash_file":
            let src = try existing(try need(a, "path"))
            try canWrite(src)
            let home = places.base("").path
            if src.path == home || PlaceResolver.places.contains(where: { !$0.folder.isEmpty && places.base($0.folder).path == src.path }) {
                throw FileOpError("\(say(src)) is a main folder; I won't move it to the Trash")
            }
            let out = try trash(src)
            return ("moved \(say(src)) to the Trash (it can be put back from there)",
                    "Moved \(src.lastPathComponent) to the Trash.", out?.path)

        case "reveal_file":
            let u = try existing(try need(a, "path"))
            try canRead(u)
            await MainActor.run { _ = NSWorkspace.shared.activateFileViewerSelecting([u]) }
            return ("showed \(say(u)) in Finder, selected", "Here is \(u.lastPathComponent) in Finder.", u.path)

        case "open_file":
            let u = try existing(try need(a, "path"))
            try canRead(u)
            if GuardPolicy.hardGuardOn {
                // Opening runs things (apps, scripts): strict mode opens only test files.
                try canWrite(u)
                let risky = ["app", "command", "sh", "tool", "pkg", "dmg", "workflow", "scpt", "terminal", "zsh", "py"]
                if risky.contains(u.pathExtension.lowercased()) { throw Blocked(why: "hard guard: not opening a program or script (\(u.lastPathComponent))") }
            }
            let editor = str(a, "app") == nil ? locator.editorToOpen(u) : nil
            if exists(u).1, str(a, "app") == nil, editor == nil {
                guard await FileOpening.showFolder(u) else { throw FileOpError("I asked Finder to open \(say(u)), but its front window does not show it") }
                return ("opened the folder \(say(u)) in Finder; its window now shows \(u.path)", "Opened \(u.lastPathComponent).", u.path)
            }
            if let appName = str(a, "app") ?? editor?.lastPathComponent {
                guard let app = editor ?? WorkspaceLauncher.findApp(named: appName) else { throw FileOpError("no app called \"\(appName)\" is installed") }
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
                _ = try await NSWorkspace.shared.open([u], withApplicationAt: app, configuration: cfg)
                let (seen, what) = await FileOpening.confirmOpened(u, appURL: app)
                guard seen else { throw FileOpError(what) }
                return ("opened \(say(u)); \(what)", "Opened \(u.lastPathComponent) in \(app.deletingPathExtension().lastPathComponent).", u.path)
            }
            let appURL = NSWorkspace.shared.urlForApplication(toOpen: u)
            let ok = await MainActor.run { NSWorkspace.shared.open(u) }
            guard ok else { throw FileOpError("macOS could not open \(say(u))") }
            let (seen, what) = await FileOpening.confirmOpened(u, appURL: appURL)
            guard seen else { throw FileOpError(what) }
            return ("opened \(say(u)) with its default app; \(what)", "Opened \(u.lastPathComponent).", u.path)

        case "list_folder":
            let raw = str(a, "path") ?? "this folder"
            let u = try existing(raw)
            try canRead(u)
            return try list(u)

        case "find_files":
            return try find(query: str(a, "query") ?? "", kind: str(a, "kind"), modified: str(a, "modified"), in: str(a, "in"))

        default:
            throw FileOpError("unknown file action \(op)")
        }
    }

    private func list(_ u: URL) throws -> (String, String?, String?) {
        let items = try fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let names = items.map { $0.lastPathComponent + (exists($0).1 ? "/" : "") }
        let shown = names.prefix(listCap).joined(separator: ", ")
        let more = names.count > listCap ? " and \(names.count - listCap) more" : ""
        let msg = names.isEmpty ? "\(say(u)) is empty" : "\(say(u)) holds \(names.count) items: \(shown)\(more)"
        let spoken = names.isEmpty ? "\(u.lastPathComponent) is empty."
            : names.count <= 8 ? "\(u.lastPathComponent) has \(names.count == 1 ? "one item" : "\(names.count) items"): \(names.joined(separator: ", "))."
            : nil
        return (msg, spoken, u.path)
    }

    // MARK: find

    static func kindClause(_ k: String) -> String? {
        let k = k.lowercased()
        let map: [(keys: [String], uti: String)] = [
            (["pdf"], "com.adobe.pdf"), (["image", "photo", "picture", "screenshot", "png", "jpg", "jpeg"], "public.image"),
            (["folder", "directory"], "public.folder"), (["text", "txt", "note", "markdown", "md"], "public.text"),
            (["movie", "video"], "public.movie"), (["audio", "song", "music"], "public.audio"),
            (["presentation", "slides", "keynote"], "public.presentation"), (["spreadsheet", "excel", "numbers"], "public.spreadsheet"),
            (["document", "doc", "docx", "word", "rtf"], "public.content"), (["app", "application"], "com.apple.application-bundle"),
        ]
        guard let hit = map.first(where: { $0.keys.contains(where: k.contains) }) else { return nil }
        return "kMDItemContentTypeTree == \"\(hit.uti)\""
    }

    static func dateClause(_ m: String) -> (String, Date)? {
        let cal = Calendar.current, now = Date(), l = m.lowercased()
        let day = cal.startOfDay(for: now)
        if l.contains("today") { return ("$time.today", day) }
        if l.contains("yesterday") { return ("$time.yesterday", cal.date(byAdding: .day, value: -1, to: day)!) }
        if l.contains("week") { return ("$time.today(-7)", cal.date(byAdding: .day, value: -7, to: day)!) }
        if l.contains("month") { return ("$time.today(-30)", cal.date(byAdding: .day, value: -30, to: day)!) }
        if l.contains("year") { return ("$time.today(-365)", cal.date(byAdding: .day, value: -365, to: day)!) }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withFullDate]
        if let d = f.date(from: String(m.prefix(10))) { return ("$time.iso(\(m.prefix(10)))", d) }
        return nil
    }

    private func find(query: String, kind: String?, modified: String?, in scope: String?) throws -> (String, String?, String?) {
        let dir = try scope.map { try existing($0) } ?? places.base("")
        try canRead(dir)
        let q = query.replacingOccurrences(of: "\"", with: "")
        let since = modified.flatMap(Self.dateClause)
        let kindQ = kind.flatMap(Self.kindClause)
        var hits: [URL] = []
        // Small trees (and the test root, which Spotlight may not have indexed yet): walk them.
        let homeReal = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if dir.path != homeReal, let walk = fm.enumerator(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            var n = 0
            for case let u as URL in walk {
                n += 1; if n > 20000 { break }
                let name = u.lastPathComponent.lowercased()
                if !q.isEmpty, !name.contains(q.lowercased()) { continue }
                if let k = kind?.lowercased() {
                    let isDir = exists(u).1
                    if ["folder", "directory"].contains(k) != isDir { continue }
                    if !isDir, !["folder", "directory", "file", "document", "any"].contains(k) {
                        let ext = u.pathExtension.lowercased()
                        let groups: [String: [String]] = ["pdf": ["pdf"], "image": ["png", "jpg", "jpeg", "heic", "gif", "tiff"],
                                                          "text": ["txt", "md", "rtf"], "markdown": ["md"], "word": ["doc", "docx"],
                                                          "video": ["mov", "mp4", "m4v"], "audio": ["mp3", "m4a", "wav", "aiff"]]
                        let g = groups.first { k.contains($0.key) }?.value ?? [k]
                        if !g.contains(ext) { continue }
                    }
                }
                if let (_, d) = since {
                    let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    if m < d { continue }
                }
                hits.append(u)
                if hits.count >= 200 { break }
            }
        }
        if hits.isEmpty {
            var clauses: [String] = []
            if !q.isEmpty { clauses.append("kMDItemFSName == \"*\(q)*\"cd") }
            if let kindQ { clauses.append(kindQ) }
            if let (s, _) = since { clauses.append("kMDItemFSContentChangeDate >= \(s)") }
            if clauses.isEmpty { throw FileOpError("say what to look for: a name, a kind or a date") }
            let out = FinderQuery.run("/usr/bin/mdfind", ["-onlyin", dir.path, clauses.joined(separator: " && ")], timeout: 6) ?? ""
            hits = out.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        }
        hits = hits.filter { readRule($0.standardizedFileURL.path) == nil && !$0.path.contains("/Library/") }
        // Newest first.
        let dated = hits.map { u in (u, (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        hits = dated.sorted { $0.1 > $1.1 }.map(\.0)
        let what = [q.isEmpty ? nil : "\"\(q)\"", kind, modified.map { "changed \($0)" }].compactMap { $0 }.joined(separator: ", ")
        if hits.isEmpty { return ("found nothing matching \(what) in \(say(dir))", "I found nothing matching \(what).", nil) }
        let shown = hits.prefix(findCap).map { say($0) }
        let msg = "found \(hits.count) matching \(what) in \(say(dir)), newest first: " + shown.joined(separator: "; ")
            + (hits.count > findCap ? "; and \(hits.count - findCap) more" : "")
        let spoken = hits.count == 1 ? "I found \(shown[0])."
            : "I found \(hits.count). The newest: " + shown.prefix(3).joined(separator: ", ") + "."
        return (msg, spoken, hits.first?.path)
    }
}

/// The gate's answer as a failed result, nil when allowed (or already confirmed by the user).
func gateRefusal(_ gate: SafetyGate?, _ action: Action, _ screen: ScreenSnapshot?, as asked: Action? = nil) -> ActionResult? {
    guard let g = gate else { return nil }
    if g.isStopped { return ActionResult(action: action, ok: false, message: "\(ActionResult.blockedPrefix) the user stopped the assistant") }
    switch g.check(asked ?? action, screen: screen) {
    case .allow: return nil
    case .block(let why): return ActionResult(action: action, ok: false, message: "\(ActionResult.blockedPrefix) \(why)")
    case .confirm(let prompt):
        if ActionApproval.isApproved(action) { return nil }
        return ActionResult(action: action, ok: false, message: "needs confirmation: \(prompt)", needsConfirmation: true)
    }
}
