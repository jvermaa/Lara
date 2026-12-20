import Foundation
import AppKit
import PDFKit
import ApplicationServices
import VectorCore

/// Spoken places -> real folders. "Desktop", "Documents", "Downloads", "home", "this folder" (Finder's front
/// window), "the selected file" (Finder's selection), absolute and ~ paths, and "<place>/<name>" under any of them.
///
/// Location override: with VECTOR_LOCATION_ROOT set, or in any test run, Desktop / Documents / Downloads / home map to
/// <root>/Desktop, <root>/Documents, ... (default root app/tmp/owner-proof), so a test's "Desktop" never is the real one.
public struct PlaceResolver {
    public var root: URL?
    public var finderFolder: () -> String?
    public var finderSelection: () -> [String]

    public init(root: URL?, finderFolder: @escaping () -> String? = FinderQuery.frontFolder,
                finderSelection: @escaping () -> [String] = FinderQuery.selection) {
        self.root = root; self.finderFolder = finderFolder; self.finderSelection = finderSelection
    }

    /// Root for this process: VECTOR_LOCATION_ROOT, else app/tmp/owner-proof in test runs, else nil (the real home).
    public static func standardRoot(config: VectorConfig = .fromEnvironment()) -> URL? {
        if let r = ProcessInfo.processInfo.environment["VECTOR_LOCATION_ROOT"], !r.isEmpty {
            return URL(fileURLWithPath: (r as NSString).expandingTildeInPath).standardizedFileURL
        }
        if GuardPolicy.isTestRun { return config.tempDirectory.appendingPathComponent("owner-proof").standardizedFileURL }
        return nil
    }

    static let places: [(words: [String], folder: String)] = [
        (["desktop"], "Desktop"), (["documents", "document", "docs"], "Documents"),
        (["downloads", "download"], "Downloads"), (["home", "home folder", "my home folder"], ""),
        (["applications", "apps", "application"], "Applications"), (["pictures"], "Pictures"), (["music"], "Music"), (["movies"], "Movies"),
    ]
    static let hereWords = ["this folder", "current folder", "the current folder", "the front folder", "this window",
                            "here", "the folder", "the open folder", "this finder window", "finder"]
    static let upWords = ["..", "up", "back up", "back", "go back up", "the parent folder", "parent folder", "parent",
                          "the folder above", "the enclosing folder", "one folder up", "up one folder", "up a folder"]
    static let selectedWords = ["the selected file", "selected file", "the selection", "selection", "this file",
                                "the selected folder", "selected folder", "the selected item", "selected item", "it",
                                "the file", "selected"]

    public func base(_ folder: String) -> URL {
        if folder == "Applications", root == nil { return URL(fileURLWithPath: "/Applications") }
        let home = root ?? FileManager.default.homeDirectoryForCurrentUser
        let u = folder.isEmpty ? home : home.appendingPathComponent(folder)
        if root != nil { try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        return u.standardizedFileURL
    }

    /// Where a spoken place name points, or a reason it cannot be resolved.
    public func resolve(_ raw: String, defaultFolder: String = "Desktop") -> Result<URL, FileOpError> {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’."))
        if s.isEmpty { return .failure(.init("no file or folder was named")) }
        if s.hasPrefix("file://"), let u = URL(string: s) { s = u.path }
        // Absolute or ~ paths. In a test run "~/Desktop/x" means the mapped Desktop.
        if s.hasPrefix("~") {
            let rest = s.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return resolve(rest.isEmpty ? "home" : rest, defaultFolder: "")
        }
        if s.hasPrefix("/") {
            if let root, s.hasPrefix(NSHomeDirectory() + "/") {
                // Real home path inside a test run: map it under the root too.
                return .success(root.appendingPathComponent(String(s.dropFirst(NSHomeDirectory().count + 1))).standardizedFileURL)
            }
            return .success(URL(fileURLWithPath: s).standardizedFileURL)
        }
        var parts = s.split(separator: "/", omittingEmptySubsequences: true).map { String($0).trimmingCharacters(in: .whitespaces) }
        let head = Self.clean(parts.first ?? "")
        // "this folder/notes.txt", "the selected file"
        if Self.hereWords.contains(head) {
            guard let f = finderFolder() else { return .failure(.init("no Finder window is open, so \"this folder\" is unknown")) }
            parts.removeFirst()
            return .success(parts.reduce(URL(fileURLWithPath: f)) { $0.appendingPathComponent($1) }.standardizedFileURL)
        }
        // "go back up": the folder above Finder's front folder.
        if Self.upWords.contains(head) {
            guard let f = finderFolder() else { return .failure(.init("no Finder window is open, so \"up\" is unknown")) }
            parts.removeFirst()
            return .success(parts.reduce(URL(fileURLWithPath: f).deletingLastPathComponent()) { $0.appendingPathComponent($1) }.standardizedFileURL)
        }
        if Self.selectedWords.contains(head), parts.count == 1 {
            let sel = finderSelection()
            guard let first = sel.first else { return .failure(.init("nothing is selected in Finder")) }
            if sel.count > 1 { return .failure(.init("\(sel.count) items are selected in Finder; name one")) }
            return .success(URL(fileURLWithPath: first).standardizedFileURL)
        }
        if let p = Self.places.first(where: { $0.words.contains(head) }) {
            parts.removeFirst()
            return .success(parts.reduce(base(p.folder)) { $0.appendingPathComponent($1) }.standardizedFileURL)
        }
        // A bare name: Finder's front folder when the command is about "here", else the default place.
        let c = (ActionContext.command ?? "").lowercased()
        if c.range(of: #"\b(here|this (finder )?(folder|window)|the (current|open) folder)\b"#, options: .regularExpression) != nil,
           let f = finderFolder() {
            return .success(parts.reduce(URL(fileURLWithPath: f)) { $0.appendingPathComponent($1) }.standardizedFileURL)
        }
        return .success(parts.reduce(base(defaultFolder)) { $0.appendingPathComponent($1) }.standardizedFileURL)
    }

    static func clean(_ s: String) -> String {
        var t = s.lowercased().trimmingCharacters(in: .whitespaces)
        for p in ["my ", "the "] where t.hasPrefix(p) && !hereWords.contains(t) && !selectedWords.contains(t) { t = String(t.dropFirst(p.count)) }
        for suf in [" folder", " directory"] where t.hasSuffix(suf) && !hereWords.contains(t) { t = String(t.dropLast(suf.count)) }
        return t
    }

    /// "Desktop/Projects" for a path under a known place (the mapped one in tests), else the path with ~.
    public func spoken(_ u: URL) -> String {
        let p = u.standardizedFileURL.path
        for (_, folder) in Self.places where !folder.isEmpty {
            let b = base(folder).path
            if p == b { return folder }
            if p.hasPrefix(b + "/") { return folder + "/" + p.dropFirst(b.count + 1) }
        }
        let home = (root ?? FileManager.default.homeDirectoryForCurrentUser).standardizedFileURL.path
        if p.hasPrefix(home + "/") { return "~/" + p.dropFirst(home.count + 1) }
        return p
    }
}

public struct FileOpError: Error, CustomStringConvertible {
    public var description: String
    /// What the user hears, when the description is not already plain words.
    public var spoken: String?
    public init(_ s: String, spoken: String? = nil) { description = s; self.spoken = spoken }
}

/// Finder's front folder and selection, asked by Apple event (osascript, 3 s cap).
public enum FinderQuery {
    public static func frontFolder() -> String? {
        let r = osa("""
        tell application "Finder"
            if (count of Finder windows) is 0 then return ""
            return POSIX path of (target of front Finder window as alias)
        end tell
        """)
        guard let r, !r.isEmpty else { return nil }
        return r.hasSuffix("/") && r.count > 1 ? String(r.dropLast()) : r
    }

    public static func selection() -> [String] {
        let r = osa("""
        tell application "Finder"
            set out to ""
            repeat with i in (get selection)
                set out to out & POSIX path of (i as alias) & linefeed
            end repeat
            return out
        end tell
        """) ?? ""
        return r.split(separator: "\n").map { s in s.hasSuffix("/") && s.count > 1 ? String(s.dropLast()) : String(s) }
    }

    static func osa(_ script: String, timeout: TimeInterval = 3) -> String? {
        run("/usr/bin/osascript", ["-e", script], timeout: timeout)
    }

    /// Run a tool, return its stdout (trimmed), nil on failure or timeout.
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        let h = out.fileHandleForReading
        // Read while waiting so a large output cannot fill the pipe and stall the child.
        let reader = DispatchQueue(label: "vector.files.read")
        let lock = NSLock()
        reader.async { let d = h.readDataToEndOfFile(); lock.lock(); data = d; lock.unlock() }
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate(); return nil }
        reader.sync {}
        lock.lock(); defer { lock.unlock() }
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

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

    public init(config: VectorConfig = .fromEnvironment(), gate: SafetyGate? = nil, places: PlaceResolver? = nil) {
        self.places = places ?? PlaceResolver(root: PlaceResolver.standardRoot(config: config))
        self.gate = gate
        let tmp = config.tempDirectory.standardizedFileURL.path
        writeRule = { p in GuardPolicy.hardGuardOn ? FileRules.write(p, scratch: tmp) : FileRules.ownerWrite(p) }
        readRule = { p in GuardPolicy.hardGuardOn ? FileRules.read(p) : nil }
    }

    /// File actions that never change the screen: the loop need not wait for a screen change after them.
    public static func isOffScreen(_ a: Action) -> Bool {
        if case .file(let op, _) = a { return !["reveal_file", "open_file"].contains(op) }
        return false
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

    /// open_file named no app, but the command opens it "inside" an editor or as a project, and an editor is in front
    /// (open_app just brought it there): that editor, so "open VS Code and the project Helix inside it" is not Finder.
    private func editorInFront() -> URL? {
        let c = (ActionContext.command ?? "").lowercased()
        guard !Set(c.split { !$0.isLetter }.map(String.init)).isDisjoint(with: ["inside", "project", "workspace"]) || c.contains(" in it"),
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier?.lowercased(),
              Self.editorIDs.contains(where: id.hasPrefix) else { return nil }
        return app.bundleURL
    }

    static let editorIDs = ["com.microsoft.vscode", "com.todesktop.230313mzl4w4u92", "com.apple.dt.xcode", "com.sublimetext",
                            "dev.zed", "com.jetbrains", "com.vscodium"]

    /// The code editor in front: its app, the file its window shows and the project folder it has open. The window's
    /// document path when it gives one, else its title ("● main.swift — Helix": file main.swift of the folder Helix,
    /// looked for in the main places, then by name).
    private func frontEditor() -> (app: URL?, file: URL?, project: URL?)? {
        // Mapped places (test runs) never reach into a real project.
        guard places.root == nil, let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier?.lowercased(),
              Self.editorIDs.contains(where: id.hasPrefix) else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        func attr(_ e: AXUIElement, _ k: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
        }
        guard let w = attr(ax, kAXFocusedWindowAttribute) ?? attr(ax, kAXMainWindowAttribute),
              CFGetTypeID(w) == AXUIElementGetTypeID() else { return (app.bundleURL, nil, nil) }
        let win = w as! AXUIElement
        var file = (attr(win, kAXDocumentAttribute) as? String).flatMap { URL(string: $0) }.flatMap { $0.isFileURL ? $0.standardizedFileURL : nil }
        let parts = ((attr(win, kAXTitleAttribute) as? String) ?? "").replacingOccurrences(of: "●", with: "")
            .components(separatedBy: " — ").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != app.localizedName && !$0.hasPrefix("Visual Studio Code") }
        let fileName = file?.lastPathComponent ?? parts.first { !($0 as NSString).pathExtension.isEmpty } ?? ""
        let rootName = parts.last { $0 != fileName }
        var project: URL?
        if let rootName {
            var d = file?.deletingLastPathComponent()
            while let x = d, x.pathComponents.count > 1, project == nil {
                if x.lastPathComponent.caseInsensitiveCompare(rootName) == .orderedSame { project = x }
                d = x.deletingLastPathComponent()
            }
            let home = places.base("")
            project = project ?? recentWorkspace(named: rootName, editorID: id)
            project = project ?? ["Desktop", "Documents", "Downloads", "", "Developer", "development", "Projects", "Code"]
                .map { home.appendingPathComponent($0).appendingPathComponent(rootName) }.first { exists($0).1 }
                ?? byName(rootName).flatMap { exists($0).1 ? $0 : nil }
        }
        project = project ?? file?.deletingLastPathComponent()
        if file == nil, let p = project, !fileName.isEmpty { file = find(named: fileName, under: p) }
        return (app.bundleURL, file, project)
    }

    /// VS Code and its forks note each folder a window opens in User/workspaceStorage/<id>/workspace.json: the most
    /// recently used one with this name is the window's folder (a copy of "Helix" is not ~/Desktop/Helix).
    private func recentWorkspace(named name: String, editorID: String) -> URL? {
        let support = [("com.microsoft.vscode", "Code"), ("com.todesktop.230313mzl4w4u92", "Cursor"), ("com.vscodium", "VSCodium")]
            .first { editorID.hasPrefix($0.0) }?.1
        guard let support else { return nil }
        let store = places.base("").appendingPathComponent("Library/Application Support/\(support)/User/workspaceStorage")
        let used = { (d: URL) -> Date in
            [d, d.appendingPathComponent("state.vscdb")].compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max() ?? .distantPast
        }
        let folders = ((try? fm.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? []).compactMap { d -> (URL, Date)? in
            guard let data = try? Data(contentsOf: d.appendingPathComponent("workspace.json")),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let f = (o["folder"] as? String).flatMap(URL.init(string:)), f.isFileURL,
                  f.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame, exists(f).1 else { return nil }
            return (f.standardizedFileURL, used(d))
        }
        return folders.max { $0.1 < $1.1 }?.0
    }

    /// A file named in a command while a code editor is in front: the file it shows ("this file", "main.swift"), else
    /// one inside the project it has open, before any other place (so "main.swift" is never a folder "NeoBank-main").
    private func inEditor(_ raw: String) -> URL? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’"))
        guard !t.isEmpty, !t.hasPrefix("/"), !t.hasPrefix("~"), !t.hasPrefix("file:") else { return nil }
        let l = t.lowercased()
        let head = PlaceResolver.clean(String(l.split(separator: "/").first ?? ""))
        let openWords = ["this file", "the file", "it", "the open file", "open file", "the current file", "current file", "this code", "the code"]
        guard openWords.contains(l) || !(PlaceResolver.places.contains { $0.words.contains(head) } || PlaceResolver.hereWords.contains(head)
              || PlaceResolver.upWords.contains(head) || PlaceResolver.selectedWords.contains(head)),
              let ed = frontEditor() else { return nil }
        if openWords.contains(l) { return ed.file }
        if let f = ed.file, [f.lastPathComponent, f.deletingPathExtension().lastPathComponent].contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
            return f
        }
        guard let p = ed.project, p.path != places.base("").path else { return nil }
        let direct = p.appendingPathComponent(t)
        if exists(direct).0 { return direct }
        return t.contains("/") || (t as NSString).pathExtension.isEmpty ? nil : find(named: t, under: p)
    }

    /// The file called `name` under a project folder (build and package folders skipped), the shallowest first.
    private func find(named name: String, under dir: URL) -> URL? {
        let skip: Set<String> = ["node_modules", ".build", "build", "Pods", "DerivedData", "dist", "target", "vendor"]
        let walk = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var best: URL?, n = 0
        while let u = walk?.nextObject() as? URL, n < 20000 {
            n += 1
            if skip.contains(u.lastPathComponent) { walk?.skipDescendants(); continue }
            guard u.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame, !exists(u).1 else { continue }
            if best == nil || u.pathComponents.count < best!.pathComponents.count { best = u }
        }
        return best
    }

    private func str(_ a: [String: JSONValue], _ k: String) -> String? {
        guard let v = a[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }
    private func need(_ a: [String: JSONValue], _ k: String) throws -> String {
        guard let v = str(a, k) else { throw FileOpError("missing \"\(k)\"") }
        return v
    }
    private func url(_ raw: String, defaultFolder: String = "Desktop") throws -> URL {
        switch places.resolve(raw, defaultFolder: defaultFolder) {
        case .success(let u): return u
        case .failure(let e): throw e
        }
    }
    private func canWrite(_ u: URL) throws { if let why = writeRule(u.standardizedFileURL.resolvingSymlinksInPath().path) { throw Blocked(why: why) } }
    private func canRead(_ u: URL) throws { if let why = readRule(u.standardizedFileURL.resolvingSymlinksInPath().path) { throw Blocked(why: why) } }
    private var fm: FileManager { .default }
    private func exists(_ u: URL) -> (Bool, Bool) {
        var d: ObjCBool = false
        let e = fm.fileExists(atPath: u.path, isDirectory: &d)
        return (e, d.boolValue)
    }
    private func say(_ u: URL) -> String { places.spoken(u) }
    private func kindWord(_ u: URL) -> String { exists(u).1 ? "folder" : "file" }

    /// An existing item: the path as given, else a close name in its folder (case, punctuation and extension
    /// ignored, then a unique prefix / contains match). A bare name is also looked for in Finder's front folder and
    /// the main places (Desktop, Documents, Downloads, home), in that order.
    private func existing(_ raw: String) throws -> URL {
        if let hit = inEditor(raw) { return hit }
        let u = try url(raw)
        if exists(u).0 { return u }
        let parent = u.deletingLastPathComponent(), name = u.lastPathComponent
        let bare = !raw.contains("/") && !raw.hasPrefix("~")
        var dirs: [URL] = []
        // Bare names: the Finder window's folder, then its parent (a sibling folder), then the main places.
        let front = bare ? places.finderFolder().map { URL(fileURLWithPath: $0) } : nil
        if let front { dirs.append(front) }
        dirs.append(parent)
        if let front { dirs.append(front.deletingLastPathComponent()) }
        if bare { dirs += ["Desktop", "Documents", "Downloads", ""].map { places.base($0) } }
        var seen = Set<String>()
        for d in dirs where seen.insert(d.standardizedFileURL.path).inserted {
            if let hit = fuzzy(name, in: d) ?? fuzzy(PlaceResolver.clean(name), in: d) { return hit }
        }
        // Last: anywhere under home by exact name (Spotlight; a walk of the test root in tests), newest first.
        if bare, let hit = byName(name) { return hit }
        let missing = "I couldn't find a \((name as NSString).pathExtension.isEmpty ? "folder" : "file") called \(name) in \(say(front ?? parent))"
        throw FileOpError(missing + (bare ? " (also looked next to it, in Desktop, Documents, Downloads and the whole home folder)" : ""),
                          spoken: missing + ".")
    }

    private func byName(_ name: String) -> URL? {
        let home = places.base("")
        var hits: [URL] = []
        if places.root != nil {
            let walk = fm.enumerator(at: home, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let u = walk?.nextObject() as? URL {
                if u.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame { hits.append(u) }
                if hits.count > 20 { break }
            }
        } else {
            let q = name.replacingOccurrences(of: "\"", with: "")
            let out = FinderQuery.run("/usr/bin/mdfind", ["-onlyin", home.path, "kMDItemFSName == \"\(q)\"c"], timeout: 4) ?? ""
            hits = out.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        }
        hits = hits.filter { readRule($0.path) == nil && !$0.path.contains("/Library/") && !$0.path.contains("/.Trash/") }
        let dated = hits.map { u in (u, (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        return dated.max { $0.1 < $1.1 }?.0
    }

    /// After asking an app to open a file: wait until that app is in front with a window named after the file.
    private func confirmOpened(_ u: URL, appURL: URL?) async -> (Bool, String) {
        let appName = appURL?.deletingPathExtension().lastPathComponent ?? "its app"
        let stem = u.deletingPathExtension().lastPathComponent.lowercased()
        let end = Date().addingTimeInterval(4)
        var lastTitle = ""
        while Date() < end {
            if let front = NSWorkspace.shared.frontmostApplication {
                let ax = AXUIElementCreateApplication(front.processIdentifier)
                var w: CFTypeRef?, t: CFTypeRef?
                if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &w) == .success, let w,
                   AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t) == .success, let title = t as? String {
                    lastTitle = title
                    if title.lowercased().contains(stem) { return (true, "\(front.localizedName ?? appName) shows a window \"\(title)\"") }
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return (false, "\(appName) was asked to open it, but no window named \(u.lastPathComponent) appeared" + (lastTitle.isEmpty ? "" : " (front window: \"\(lastTitle)\")"))
    }

    static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    private func fuzzy(_ name: String, in dir: URL) -> URL? {
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        let visible = items.filter { !$0.hasPrefix(".") }
        let want = Self.norm(name), wantStem = Self.norm((name as NSString).deletingPathExtension)
        guard !want.isEmpty else { return nil }
        func stem(_ s: String) -> String { Self.norm((s as NSString).deletingPathExtension) }
        if let h = visible.first(where: { $0.lowercased() == name.lowercased() })
            ?? visible.first(where: { Self.norm($0) == want }) { return dir.appendingPathComponent(h) }
        // A name with an extension ("main.swift") is only ever a file with that extension, never a folder "NeoBank-main".
        let ext = (name as NSString).pathExtension.lowercased()
        let loose = ext.isEmpty ? visible : visible.filter { ($0 as NSString).pathExtension.lowercased() == ext }
        if let h = loose.first(where: { stem($0) == wantStem }) { return dir.appendingPathComponent(h) }
        let near = loose.filter { stem($0).hasPrefix(wantStem) || (wantStem.count >= 4 && stem($0).contains(wantStem)) }
        if near.count == 1 { return dir.appendingPathComponent(near[0]) }
        // Plural / singular ("invoice" for "Invoices").
        let sing = loose.filter { let t = stem($0); return t + "s" == wantStem || t == wantStem + "s" }
        return sing.count == 1 ? dir.appendingPathComponent(sing[0]) : nil
    }

    /// Show a folder in Finder: the front Finder window goes there (so "go into" / "go back up" walk one window), else a
    /// new window. Works whatever app is in front; Finder comes forward.
    private func showFolder(_ u: URL) async -> Bool {
        let p = u.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let r = FinderQuery.osa("""
        tell application "Finder"
            if (count of Finder windows) > 0 then
                set target of front Finder window to (POSIX file "\(p)" as alias)
            else
                open (POSIX file "\(p)" as alias)
            end if
            activate
            return POSIX path of (target of front Finder window as alias)
        end tell
        """)
        func same(_ r: String?) -> Bool {
            guard let r else { return false }
            let a = URL(fileURLWithPath: r).standardizedFileURL.resolvingSymlinksInPath().path
            return a == u.standardizedFileURL.resolvingSymlinksInPath().path
        }
        if same(r) { return true }
        // Fallback: let macOS open it, then confirm Finder's front window really shows it.
        guard await MainActor.run(body: { NSWorkspace.shared.open(u) }) else { return false }
        for _ in 0..<15 {
            if same(FinderQuery.frontFolder()) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    private func perform(_ op: String, _ a: [String: JSONValue]) async throws -> (String, String?, String?) {
        switch op {
        case "create_folder":
            let u = try url(try need(a, "path"))
            try canWrite(u)
            let (e, d) = exists(u)
            if e { return (d ? "the folder \(say(u)) already exists (\(u.path))" : "a file named \(say(u)) is already there; nothing created",
                           d ? "The folder \(u.lastPathComponent) is already there." : nil, u.path) }
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
            return ("created the folder \(say(u)) (\(u.path))",
                    "Created the folder \(u.lastPathComponent) in \(say(u.deletingLastPathComponent())).", u.path)

        case "create_file":
            var u = try url(try need(a, "path"))
            if u.pathExtension.isEmpty { u.appendPathExtension("txt") }
            try canWrite(u)
            if exists(u).0 {
                throw FileOpError("\(say(u)) already exists; use write_file with mode overwrite or append to change it")
            }
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = a["content"]?.stringValue ?? ""
            try write(content, to: u)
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
                try write(content, to: u)
                return ("replaced the text of \(say(u)) with \(content.count) characters (\(u.path))", "Replaced the text of \(u.lastPathComponent).", u.path)
            }
            let old = (try? readText(u)) ?? ""
            let sep = old.isEmpty || old.hasSuffix("\n") ? "" : "\n"
            try write(old + sep + content, to: u)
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
            try write(old.replacingOccurrences(of: target, with: repl, options: opts), to: u)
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
            let to = try url(try need(a, "to"))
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
            var out: NSURL?
            try fm.trashItem(at: src, resultingItemURL: &out)
            return ("moved \(say(src)) to the Trash (it can be put back from there)",
                    "Moved \(src.lastPathComponent) to the Trash.", (out as URL?)?.path)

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
            var editor = str(a, "app") == nil ? editorInFront() : nil
            if editor == nil, str(a, "app") == nil, !exists(u).1, let ed = frontEditor(), let p = ed.project,
               p.path != places.base("").path, u.path.hasPrefix(p.path + "/") {
                editor = ed.app       // a file of the project the editor has open opens there, not in its default app
            }
            if exists(u).1, str(a, "app") == nil, editor == nil {
                guard await showFolder(u) else { throw FileOpError("I asked Finder to open \(say(u)), but its front window does not show it") }
                return ("opened the folder \(say(u)) in Finder; its window now shows \(u.path)", "Opened \(u.lastPathComponent).", u.path)
            }
            if let appName = str(a, "app") ?? editor?.lastPathComponent {
                guard let app = editor ?? WorkspaceLauncher.findApp(named: appName) else { throw FileOpError("no app called \"\(appName)\" is installed") }
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
                _ = try await NSWorkspace.shared.open([u], withApplicationAt: app, configuration: cfg)
                let (seen, what) = await confirmOpened(u, appURL: app)
                guard seen else { throw FileOpError(what) }
                return ("opened \(say(u)); \(what)", "Opened \(u.lastPathComponent) in \(app.deletingPathExtension().lastPathComponent).", u.path)
            }
            let appURL = NSWorkspace.shared.urlForApplication(toOpen: u)
            let ok = await MainActor.run { NSWorkspace.shared.open(u) }
            guard ok else { throw FileOpError("macOS could not open \(say(u))") }
            let (seen, what) = await confirmOpened(u, appURL: appURL)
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

    // MARK: reading and writing documents

    private func write(_ text: String, to u: URL) throws {
        switch u.pathExtension.lowercased() {
        case "rtf", "docx", "doc", "odt", "html", "htm", "rtfd":
            let s = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
            let type: NSAttributedString.DocumentType
            switch u.pathExtension.lowercased() {
            case "docx": type = .officeOpenXML
            case "doc": type = .docFormat
            case "odt": type = .openDocument
            case "html", "htm": type = .html
            case "rtfd": type = .rtfd
            default: type = .rtf
            }
            let w = try s.fileWrapper(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: type])
            try w.write(to: u, options: .atomic, originalContentsURL: nil)
        default:
            try text.write(to: u, atomically: true, encoding: .utf8)
        }
    }

    func readText(_ u: URL) throws -> String {
        let ext = u.pathExtension.lowercased()
        if ext == "pdf" {
            guard let d = PDFDocument(url: u) else { throw FileOpError("cannot open the PDF \(say(u))") }
            return (d.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if ["rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive", "pages"].contains(ext) {
            if let s = try? NSAttributedString(url: u, options: [:], documentAttributes: nil) { return s.string }
            // textutil knows a few more (and is what Finder's Quick Look uses for some).
            if let t = FinderQuery.run("/usr/bin/textutil", ["-convert", "txt", "-stdout", u.path], timeout: 5) { return t }
            throw FileOpError("cannot read the text of \(say(u))")
        }
        var enc = String.Encoding.utf8
        if let s = try? String(contentsOf: u, usedEncoding: &enc) { return s }
        if let s = try? String(contentsOf: u, encoding: .isoLatin1) { return s }
        throw FileOpError("\(say(u)) is not a text file")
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

/// Default path rules (the safety module may plug in its own; these match the strict-mode brief).
public enum FileRules {
    static let secretNames = [".env", "credentials", "id_rsa", "id_ed25519", "id_ecdsa", ".pem", ".p12", ".key", ".keychain",
                              "keychain", ".netrc", ".npmrc", ".pgpass", "secret", "token"]
    static let secretDirs = ["/Library/", "/.ssh", "/.gnupg", "/.aws", "/Keychains", "/.config/gcloud", "/.kube", "/.docker"]

    /// Strict reads: under the home folder, never Library, key or cloud-credential folders or secret-looking files.
    public static func read(_ p: String) -> String? {
        let home = NSHomeDirectory()
        guard p == home || p.hasPrefix(home + "/") else { return "hard guard: reading only inside the home folder, not \(p)" }
        let rel = String(p.dropFirst(home.count))
        if secretDirs.contains(where: { rel.hasPrefix($0) || rel.contains($0 + "/") || rel.hasSuffix($0) }) || rel.hasPrefix("/Library") {
            return "hard guard: \(p) is in a private system or key folder"
        }
        let name = (p as NSString).lastPathComponent.lowercased()
        if secretNames.contains(where: name.contains) { return "hard guard: \(name) looks like it holds secrets" }
        return nil
    }

    /// Strict writes: only under app/tmp.
    public static func write(_ p: String, scratch: String) -> String? {
        guard !p.contains("/../"), p == scratch || p.hasPrefix(scratch + "/") else {
            return "hard guard: in safe mode files may only be changed inside vector/app/tmp, not \(p)"
        }
        return nil
    }

    /// Owner mode: anywhere in the home folder except ~/Library and key folders; never outside home.
    public static func ownerWrite(_ p: String) -> String? {
        let home = NSHomeDirectory()
        if p.hasPrefix("/Volumes/") { return nil }
        guard p.hasPrefix(home + "/") else { return "I only change files inside your home folder, not \(p)" }
        let rel = String(p.dropFirst(home.count))
        if rel.hasPrefix("/Library") || secretDirs.contains(where: { rel.hasPrefix($0) }) {
            return "\(p) is in a system or key folder; I won't change it"
        }
        return nil
    }
}
