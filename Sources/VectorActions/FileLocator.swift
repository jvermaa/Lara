import Foundation
import AppKit
import ApplicationServices
import VectorCore

/// Which file or folder a spoken name means. `find` is the search; `editorToOpen` says whether a code editor in front
/// should open what was found.
struct FileLocator {
    var places: PlaceResolver
    /// The executor's read rule (nil = allowed): a by-name search leaves out hits it refuses.
    var readRule: (String) -> String?
    private var fm: FileManager { .default }

    /// An existing item: the path as given, else a close name in its folder (case, punctuation and extension
    /// ignored, then a unique prefix / contains match). A bare name is also looked for in Finder's front folder and
    /// the main places (Desktop, Documents, Downloads, home), in that order.
    func find(_ raw: String) throws -> URL {
        if let hit = inEditor(raw) { return hit }
        let u = try places.url(raw)
        if fm.itemExists(u).exists { return u }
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
        let missing = "I couldn't find a \((name as NSString).pathExtension.isEmpty ? "folder" : "file") called \(name) in \(places.spoken(front ?? parent))"
        throw FileOpError(missing + (bare ? " (also looked next to it, in Desktop, Documents, Downloads and the whole home folder)" : ""),
                          spoken: missing + ".")
    }

    /// The editor to open `u` with when the command named no app, else nil (Finder or the default app).
    func editorToOpen(_ u: URL) -> URL? {
        var editor = editorInFront()
        if editor == nil, !fm.itemExists(u).isDirectory, let ed = frontEditor(), let p = ed.project,
           p.path != places.base("").path, u.path.hasPrefix(p.path + "/") {
            editor = ed.app       // a file of the project the editor has open opens there, not in its default app
        }
        return editor
    }

    // MARK: the code editor in front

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
                .map { home.appendingPathComponent($0).appendingPathComponent(rootName) }.first { fm.itemExists($0).isDirectory }
                ?? byName(rootName).flatMap { fm.itemExists($0).isDirectory ? $0 : nil }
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
                  f.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame, fm.itemExists(f).isDirectory else { return nil }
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
        if fm.itemExists(direct).exists { return direct }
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
            guard u.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame, !fm.itemExists(u).isDirectory else { continue }
            if best == nil || u.pathComponents.count < best!.pathComponents.count { best = u }
        }
        return best
    }

    // MARK: by name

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
}

extension FileManager {
    func itemExists(_ u: URL) -> (exists: Bool, isDirectory: Bool) {
        var d: ObjCBool = false
        let e = fileExists(atPath: u.path, isDirectory: &d)
        return (e, d.boolValue)
    }
}
