import Foundation
import CoreGraphics
import VectorCore

public enum ScreenError: Error, CustomStringConvertible {
    case accessibilityDenied
    case noFrontmostApp
    case dumpNotFound(String)
    case notStarted

    public var description: String {
        switch self {
        case .accessibilityDenied: return "Accessibility permission is not granted to this process"
        case .noFrontmostApp: return "No frontmost application"
        case .dumpNotFound(let p): return "No recorded screen at \(p)"
        case .notStarted: return "Watcher not started"
        }
    }
}

/// Parses the `*_full.txt` files written by tools/perceive:
/// `<indent>[i] Role(Subrole) title="…" desc="…" value="…" (x,y,w,h) disabled,focused,selected`
public enum AXDumpParser {
    private static let flagsRE = try! NSRegularExpression(pattern: " ((?:disabled|focused|selected)(?:,(?:disabled|focused|selected))*)$")
    private static let frameRE = try! NSRegularExpression(pattern: " \\((-?\\d+),(-?\\d+),(-?\\d+),(-?\\d+)\\)$")
    private static let headRE = try! NSRegularExpression(pattern: "^( *)\\[(\\d+)\\] ([A-Za-z0-9]+)(?:\\(([A-Za-z0-9]+)\\))?")

    public static func parse(_ text: String) -> [AXNode] {
        var nodes: [AXNode] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = String(raw)
            var ns = line as NSString
            guard let h = headRE.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            var n = AXNode(depth: h.range(at: 1).length, role: ns.substring(with: h.range(at: 3)))
            if h.range(at: 4).location != NSNotFound { n.subrole = ns.substring(with: h.range(at: 4)) }
            line = ns.substring(from: h.range.length); ns = line as NSString
            if let m = flagsRE.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let f = ns.substring(with: m.range(at: 1))
                n.enabled = !f.contains("disabled"); n.focused = f.contains("focused"); n.selected = f.contains("selected")
                line = ns.substring(to: m.range.location); ns = line as NSString
            }
            if let m = frameRE.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let v = (1...4).map { Double(ns.substring(with: m.range(at: $0))) ?? 0 }
                n.frame = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
                line = ns.substring(to: m.range.location)
            }
            // What is left: [ title="…"][ desc="…"][ value="…"]
            var rest = Substring(line)
            for key in ["title", "desc", "value"] {
                let open = " \(key)=\""
                guard rest.hasPrefix(open) else { continue }
                rest = rest.dropFirst(open.count)
                var end = rest.endIndex
                for nextKey in ["desc", "value"] where nextKey != key {
                    if let r = rest.range(of: "\" \(nextKey)=\""), r.lowerBound < end { end = r.lowerBound }
                }
                var content = rest[..<end]
                if end == rest.endIndex, content.hasSuffix("\"") { content = content.dropLast() }
                switch key {
                case "title": n.title = String(content)
                case "desc": n.desc = String(content)
                default: n.value = String(content)
                }
                rest = end == rest.endIndex ? Substring("") : rest[rest.index(after: end)...]
            }
            nodes.append(n)
        }
        return nodes
    }
}

/// Replays recorded screens from ax_dumps/ so tests and other modules run without the live screen.
/// A dump directory holds `before_full.txt`, `after_full.txt` and `result.json`; each is one frame.
/// Refs stay stable from frame to frame, as they do live.
public final class RecordedTargetSource: TargetSource {
    public struct Frame: Sendable {
        public var name: String
        public var nodes: [AXNode]
    }

    public let origin: TargetOrigin = .accessibility
    public let appName: String
    public let bundleID: String?
    public let actionSpec: String?
    public private(set) var frames: [Frame]
    public private(set) var index = 0
    public var limits: ScreenLimits
    private let allocator = RefAllocator()
    private let lock = NSLock()

    /// `ax_dumps/` under the repository root.
    public static func defaultRoot(config: VectorConfig = .fromEnvironment()) -> URL {
        config.repoRoot.appendingPathComponent("ax_dumps")
    }

    /// Dump names that can be loaded, e.g. "finder/run1", "extra/notes/2".
    public static func availableDumps(root: URL = defaultRoot()) -> [String] {
        var out: [String] = []
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        for case let u as URL in e where u.lastPathComponent == "before_full.txt" {
            let dir = u.deletingLastPathComponent().standardizedFileURL.path
            let base = root.standardizedFileURL.path
            if dir.hasPrefix(base) { out.append(String(dir.dropFirst(base.count).drop(while: { $0 == "/" }))) }
        }
        return out.sorted()
    }

    public convenience init(dump: String, root: URL = defaultRoot(), limits: ScreenLimits = ScreenLimits()) throws {
        try self.init(directory: root.appendingPathComponent(dump), limits: limits)
    }

    public init(directory: URL, limits: ScreenLimits = ScreenLimits()) throws {
        var fs: [Frame] = []
        for name in ["before", "after"] {
            let u = directory.appendingPathComponent(name + "_full.txt")
            if let text = try? String(contentsOf: u, encoding: .utf8) { fs.append(Frame(name: name, nodes: AXDumpParser.parse(text))) }
        }
        guard !fs.isEmpty else { throw ScreenError.dumpNotFound(directory.path) }
        var app = directory.deletingLastPathComponent().lastPathComponent
        var bundle: String? = nil
        var spec: String? = nil
        if let data = try? Data(contentsOf: directory.appendingPathComponent("result.json")),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let a = j["app_name"] as? String, !a.isEmpty { app = a }
            bundle = j["bundle"] as? String
            spec = (j["action"] as? [String: Any])?["spec"] as? String
        }
        self.frames = fs; self.appName = app; self.bundleID = bundle; self.actionSpec = spec; self.limits = limits
    }

    /// Frames given directly (tests).
    public init(appName: String, frames: [Frame], limits: ScreenLimits = ScreenLimits()) {
        self.appName = appName; self.bundleID = nil; self.actionSpec = nil; self.frames = frames; self.limits = limits
    }

    public var frameName: String { frames[index].name }
    public var elementCount: Int { frames[index].nodes.count }

    /// Move to the next frame (stays on the last). Returns false at the end.
    @discardableResult public func advance() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard index + 1 < frames.count else { return false }
        index += 1; return true
    }
    public func select(frame name: String) {
        lock.lock(); defer { lock.unlock() }
        if let i = frames.firstIndex(where: { $0.name == name }) { index = i }
    }

    public func snapshot() async throws -> ScreenSnapshot { snapshotNow() }

    public func snapshotNow() -> ScreenSnapshot {
        lock.lock(); defer { lock.unlock() }
        let nodes = frames[index].nodes
        let roots = nodes.filter { $0.depth == 0 }
        let window = roots.first { $0.role == "Window" } ?? roots.first
        let title = window?.title ?? ""
        // An opened menu is recorded as a second root: the menu bar item holding the menu.
        let menu = roots.first { $0.role == "MenuBarItem" || $0.role == "Menu" }
        let hasMenu = menu != nil && nodes.contains { $0.role == "MenuItem" && $0.hasSize }
        let built = CompactBuilder.build(nodes: nodes, bounds: nil, limits: limits)
        // The menu bar item root itself is not a line in the list (its title is in the header).
        let entries = built.entries.filter { !(nodes[$0.nodeIndex].depth == 0 && $0.role == "MenuBarItem") }
        let refs = allocator.assign(entries, identities: [AnyHashable?](repeating: nil, count: entries.count))
        let targets = zip(entries, refs).map { e, r in
            Target(ref: r, role: e.role, label: e.label, value: e.value, frame: e.frame, origin: .accessibility,
                   isSecure: e.isSecure, isFocused: e.isFocused, isSelected: e.isSelected)
        }
        return ScreenSnapshot(appName: appName, bundleID: bundleID, pid: nil, windowTitle: title,
                              menuTitle: hasMenu ? (menu?.title.isEmpty == false ? menu!.title : "menu") : nil,
                              targets: targets, truncated: built.truncated)
    }
}

/// A `ScreenWatcher` over recorded frames: `refresh()` / `waitForChange` step to the next frame.
public final class RecordedScreenWatcher: ScreenWatcher {
    public let source: RecordedTargetSource
    public private(set) var current: ScreenSnapshot?
    private var onChange: ((ScreenDelta) -> Void)?

    public init(source: RecordedTargetSource) { self.source = source }

    public func start(onChange: @escaping (ScreenDelta) -> Void) throws {
        self.onChange = onChange
        current = source.snapshotNow()
    }
    public func stop() { onChange = nil }

    public func refresh() async throws -> ScreenDelta {
        let new = source.snapshotNow()
        let d = ScreenDiff.delta(from: current, to: new, newScreen: current == nil ? true : false)
        current = new
        return d
    }

    /// Steps to the next recorded frame (as if the pending action had taken effect) and reports the delta.
    public func waitForChange(timeout: TimeInterval) async -> ScreenDelta? {
        guard source.advance() else { return nil }
        guard let d = try? await refresh(), !d.isEmpty || d.menuTitle != nil else { return nil }
        onChange?(d)
        return d
    }
}
