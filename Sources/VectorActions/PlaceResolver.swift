import Foundation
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

extension PlaceResolver {
    /// `resolve`, throwing the reason.
    func url(_ raw: String, defaultFolder: String = "Desktop") throws -> URL {
        try resolve(raw, defaultFolder: defaultFolder).get()
    }
}
