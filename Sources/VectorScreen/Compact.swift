import Foundation
import CoreGraphics
import VectorCore

/// One accessibility element as read from the tree (live or recorded). Roles carry no "AX" prefix.
/// Nodes are kept in pre-order; `depth` alone encodes the tree shape.
public struct AXNode: Equatable, Sendable {
    public var depth: Int
    public var role: String
    public var subrole: String
    public var title: String
    public var desc: String
    public var value: String
    public var placeholder: String
    public var help: String
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    public var frame: CGRect?
    /// Set by the live walk on a scroll area when content was skipped for lying outside its visible rect.
    public var moreAbove = false
    public var moreBelow = false

    public init(depth: Int, role: String, subrole: String = "", title: String = "", desc: String = "",
                value: String = "", placeholder: String = "", help: String = "", enabled: Bool = true,
                focused: Bool = false, selected: Bool = false, frame: CGRect? = nil) {
        self.depth = depth; self.role = role; self.subrole = subrole; self.title = title; self.desc = desc
        self.value = value; self.placeholder = placeholder; self.help = help; self.enabled = enabled
        self.focused = focused; self.selected = selected; self.frame = frame
    }

    public var isSecure: Bool { subrole == "SecureTextField" }
    var hasSize: Bool { if let f = frame { return f.width > 1 && f.height > 1 }; return false }
}

/// Limits for the walk and the list.
public struct ScreenLimits: Sendable {
    /// Elements visited per full read (the element cap).
    public var maxElements = 3000
    /// Lines in the compact list.
    public var maxTargets = 250
    /// Time budget for one full read, seconds.
    public var timeBudget: TimeInterval = 1.5
    /// Time budget for a partial re-read, seconds.
    public var partialBudget: TimeInterval = 0.35
    public var labelLength = 60
    public var valueLength = 40
    public var includeMenuBar = true
    public init() {}
}

/// A target before it has a ref.
public struct CompactEntry: Equatable, Sendable {
    public var nodeIndex: Int
    public var role: String
    public var label: String
    public var value: String?
    public var frame: CGRect
    public var isSecure: Bool
    public var isFocused: Bool
    public var isSelected: Bool
    /// Identity used to keep refs stable when no element handle is available.
    public var signature: String { role + "|" + label }
}

/// Turns a pre-order node list into the compact list: one entry per enabled, on-screen control.
public enum CompactBuilder {
    static let interactive: Set<String> = ["Button", "TextField", "TextArea", "CheckBox", "RadioButton", "Link",
        "MenuButton", "PopUpButton", "Slider", "ComboBox", "DisclosureTriangle", "Incrementor", "MenuItem",
        "MenuBarItem", "SearchField", "Switch", "Tab", "ColorWell", "Stepper", "Toggle"]
    static let textRoles: Set<String> = ["TextField", "TextArea", "SearchField", "ComboBox"]
    static let stateRoles: Set<String> = ["CheckBox", "RadioButton", "Switch", "Slider", "PopUpButton", "Incrementor",
                                          "Stepper", "Toggle"]
    static let scrollParts: Set<String> = ["IncrementArrow", "DecrementArrow", "IncrementPage", "DecrementPage"]
    /// Roles whose frame clips their descendants.
    static let clipRoles: Set<String> = ["Window", "ScrollArea", "Sheet", "Menu", "Drawer", "Popover"]

    public static func clipText(_ s: String, _ n: Int) -> String {
        var t = s
        if t.count > n * 4 { t = String(t.prefix(n * 4)) }   // never scan a whole document
        t = t.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "'").trimmingCharacters(in: .whitespaces)
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    /// The clip rectangle a node hands to its children.
    static func childClip(_ n: AXNode, incoming: CGRect?) -> CGRect? {
        guard clipRoles.contains(n.role) else { return incoming }
        if n.role == "Menu" { return n.hasSize ? n.frame : CGRect.null }   // menus overflow their window
        guard let f = n.frame else { return incoming }
        return incoming.map { $0.intersection(f) } ?? f
    }

    static func visible(_ n: AXNode, clip: CGRect?, bounds: CGRect?) -> Bool {
        guard let f = n.frame, f.width > 1, f.height > 1 else { return false }
        if let c = clip { return !c.isNull && !c.isEmpty && f.intersects(c) }
        if let b = bounds { return f.intersects(b) }
        return true
    }

    /// - Parameter bounds: visible area for nodes with no clipping ancestor (the display).
    public static func build(nodes: [AXNode], bounds: CGRect? = nil, limits: ScreenLimits = ScreenLimits())
        -> (entries: [CompactEntry], truncated: Bool) {
        var out: [CompactEntry] = []
        var truncated = false
        var limits = limits
        limits.maxTargets = min(limits.maxTargets, RefAllocator.ceiling)
        // Ancestor stack: (node index, clip handed to children).
        var stack: [(Int, CGRect?)] = []
        for (i, n) in nodes.enumerated() {
            while let top = stack.last, nodes[top.0].depth >= n.depth { stack.removeLast() }
            let parent = stack.last?.0
            let clip = stack.last?.1
            stack.append((i, childClip(n, incoming: clip)))

            guard visible(n, clip: clip, bounds: bounds) else { continue }
            if scrollParts.contains(n.subrole) { continue }
            if n.role == "ScrollArea" {
                // One line per scrollable container with content outside its visible rect, so the model
                // knows more exists and `scroll` has a ref to aim at.
                if let m = scrollMarker(nodes, i) {
                    if out.count >= limits.maxTargets { truncated = true; break }
                    out.append(CompactEntry(nodeIndex: i, role: "ScrollArea", label: m.label, value: m.state,
                                            frame: n.frame ?? .zero, isSecure: false, isFocused: false, isSelected: false))
                }
                continue
            }
            let parentRole = parent.map { nodes[$0].role } ?? ""
            let isItem = n.role == "Row" || (parentRole == "List" && n.role != "List")
            guard interactive.contains(n.role) || n.subrole == "TabButton" || isItem else { continue }
            // List items and rows report "disabled" in Finder yet are selectable.
            guard n.enabled || isItem else { continue }

            let secure = n.isSecure
            let isText = textRoles.contains(n.role)
            var label = ""
            let own = (isText || secure || stateRoles.contains(n.role))
                ? [n.title, n.desc, n.placeholder, n.help] : [n.title, n.desc, n.value, n.placeholder, n.help]
            for s in own where !s.isEmpty { label = s; break }
            if label.isEmpty && !isText && !secure { label = descendantLabel(nodes, i) }
            // A list item that only wraps a link or button (web lists): the inner control is the line.
            if isItem, n.role != "Row" {
                var j = i + 1, wraps = false
                while j < min(nodes.count, i + 12), nodes[j].depth > n.depth {
                    if interactive.contains(nodes[j].role) { wraps = true; break }
                    j += 1
                }
                if wraps { continue }
            }
            label = clipText(label, limits.labelLength)
            if label.isEmpty && (isItem || n.role == "MenuItem" || n.role == "MenuBarItem") { continue }

            var value: String? = nil
            if !secure && !n.value.isEmpty {
                if isText { value = clipText(n.value, limits.valueLength) }
                else if stateRoles.contains(n.role) { value = clipText(n.value, 20) }
            }
            if value == label || value?.isEmpty == true { value = nil }

            // A row's own name field repeats the row's label: one line is enough.
            if isText, label.isEmpty, let last = out.last, last.role == "Row", value == last.label { continue }
            if out.count >= limits.maxTargets { truncated = true; break }
            out.append(CompactEntry(nodeIndex: i, role: isItem && n.role == "Group" ? "Item" : n.role, label: label, value: value, frame: n.frame ?? .zero,
                                    isSecure: secure, isFocused: n.focused && n.role != "Cell", isSelected: n.selected))
        }
        return (out, truncated)
    }

    /// Label and "more above/below" state for a scroll area, or nil when all of its content is visible.
    /// Uses the vertical scroll bar's position when there is an enabled one, else what the walk skipped.
    static func scrollMarker(_ nodes: [AXNode], _ i: Int) -> (label: String, state: String)? {
        let n = nodes[i]
        var above = n.moreAbove, below = n.moreBelow
        var label = [n.title, n.desc].first { !$0.isEmpty } ?? ""
        var content: AXNode?
        var j = i + 1
        while j < nodes.count, nodes[j].depth > n.depth {
            let c = nodes[j]
            if c.depth == n.depth + 1 {
                if c.role == "ScrollBar" {
                    if let f = c.frame, f.height > f.width, c.enabled, let v = Double(c.value) {
                        above = v > 0.01; below = v < 0.99
                    }
                } else if content == nil { content = c }
            }
            j += 1
        }
        guard above || below else { return nil }
        if label.isEmpty, let c = content {
            label = [c.desc, c.title].first { !$0.isEmpty && $0.count <= 30 }
                ?? ["Outline": "Sidebar", "Table": "List", "List": "List", "WebArea": "Page", "TextArea": "Text"][c.role] ?? "Content"
        }
        if label.isEmpty { label = "Content" }
        return (clipText(label, 30), above && below ? "more above and below" : above ? "more above" : "more below")
    }

    /// First label among a node's descendants (rows and list items carry their text in children).
    static func descendantLabel(_ nodes: [AXNode], _ i: Int) -> String {
        var j = i + 1
        var fallback = ""
        let limit = min(nodes.count, i + 60)
        while j < limit, nodes[j].depth > nodes[i].depth {
            let n = nodes[j]
            if !n.isSecure {
                var l = ""
                for s in [n.title, n.desc, n.value, n.placeholder] where !s.isEmpty { l = s; break }
                if !l.isEmpty {
                    if n.role == "StaticText" || n.role == "TextField" { return l }
                    if fallback.isEmpty { fallback = l }
                }
            }
            j += 1
        }
        return fallback
    }
}

/// Hands out refs and keeps them stable: the same element (or, failing that, the same role+label in the same
/// order) keeps its number from one snapshot to the next. Numbers restart at 1 on a new screen.
public final class RefAllocator {
    private var next = 1
    private var byIdentity: [AnyHashable: Int] = [:]
    private var bySignature: [String: [Int]] = [:]

    /// Accessibility refs never exceed this. Other sources own the ranges above (browser bridge 10000+,
    /// text recognition 20000+), and short numbers cost fewer tokens.
    public static let ceiling = 2000
    /// True when the last `assign` had to renumber everything from 1 (the counter passed the ceiling):
    /// every earlier ref is void and the screen must be resent in full.
    public private(set) var didRenumber = false

    public init() {}

    public func reset() { next = 1; byIdentity = [:]; bySignature = [:] }

    /// - Parameter identities: one per entry; nil when no element handle exists (recorded screens).
    public func assign(_ entries: [CompactEntry], identities: [AnyHashable?]) -> [Int] {
        didRenumber = false
        var refs = assignOnce(entries, identities: identities)
        if (refs.max() ?? 0) > Self.ceiling {
            reset()
            refs = assignOnce(entries, identities: identities)
            didRenumber = true
        }
        precondition((refs.max() ?? 0) <= Self.ceiling, "accessibility ref out of range")
        return refs
    }

    private func assignOnce(_ entries: [CompactEntry], identities: [AnyHashable?]) -> [Int] {
        var refs = [Int](repeating: 0, count: entries.count)
        var used = Set<Int>()
        for (i, id) in identities.enumerated() {
            if let id, let r = byIdentity[id], !used.contains(r) { refs[i] = r; used.insert(r) }
        }
        // Same role+label: the first earlier ref of that signature not taken yet, in screen order. (Not "the k-th
        // one": Chrome keeps two copies of the Spotify sidebar and rebuilds one per read; the survivor kept its
        // ref by identity but moved from 2nd to 1st place, and the rebuilt copy then got fresh refs on every read.)
        for (i, e) in entries.enumerated() where refs[i] == 0 {
            if let r = bySignature[e.signature]?.first(where: { !used.contains($0) }) { refs[i] = r; used.insert(r) }
        }
        for i in refs.indices where refs[i] == 0 { refs[i] = next; used.insert(next); next += 1 }
        byIdentity = [:]; bySignature = [:]
        for (i, e) in entries.enumerated() {
            if i < identities.count, let id = identities[i] { byIdentity[id] = refs[i] }
            bySignature[e.signature, default: []].append(refs[i])
        }
        return refs
    }
}

/// Diffs two snapshots.
public enum ScreenDiff {
    static func same(_ a: Target, _ b: Target) -> Bool {
        a.role == b.role && a.label == b.label && a.value == b.value && a.isSelected == b.isSelected
            && a.isFocused == b.isFocused && a.isSecure == b.isSecure
    }

    /// - Parameter newScreen: pass true/false when the caller knows (window identity); nil decides from content:
    ///   a different app, or a different window title with fewer than half the shared refs still matching.
    public static func delta(from old: ScreenSnapshot?, to new: ScreenSnapshot, newScreen: Bool? = nil) -> ScreenDelta {
        var d = ScreenDelta(appName: new.appName, windowTitle: new.windowTitle, menuTitle: new.menuTitle)
        guard let old else { d.isNewScreen = true; d.added = new.targets; return d }
        var oldByRef: [Int: Target] = [:]
        for t in old.targets { oldByRef[t.ref] = t }
        var isNew = newScreen ?? false
        if newScreen == nil {
            if old.appName != new.appName || (old.pid != nil && new.pid != nil && old.pid != new.pid) { isNew = true }
            else if old.windowTitle != new.windowTitle {
                var shared = 0, matching = 0
                for t in new.targets { if let o = oldByRef[t.ref] { shared += 1; if o.role == t.role && o.label == t.label { matching += 1 } } }
                isNew = shared == 0 ? !(old.targets.isEmpty && new.targets.isEmpty) : matching * 2 < shared
            }
        }
        if isNew { d.isNewScreen = true; d.added = new.targets; return d }
        var seen = Set<Int>()
        for t in new.targets {
            seen.insert(t.ref)
            if let o = oldByRef[t.ref] { if !same(o, t) { d.changed.append(t) } } else { d.added.append(t) }
        }
        d.removed = old.targets.filter { !seen.contains($0.ref) }
        return d
    }

    /// True when only titles changed (no target differs): callers may still want to tell the model.
    public static func titlesChanged(from old: ScreenSnapshot?, to new: ScreenSnapshot) -> Bool {
        guard let old else { return true }
        return old.windowTitle != new.windowTitle || old.menuTitle != new.menuTitle || old.appName != new.appName
    }

    /// Rough token count for a compact text (Qwen tokenizer: about 3.3 characters per token on these lists).
    public static func estimateTokens(_ text: String) -> Int { Int((Double(text.utf8.count) / 3.3).rounded()) }
}
