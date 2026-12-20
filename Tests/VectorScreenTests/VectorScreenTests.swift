import XCTest
import CoreGraphics
import VectorCore
@testable import VectorScreen

/// Offline tests against ax_dumps/ (recorded screens). No live screen, no lock.
final class RecordedScreenTests: XCTestCase {
    static let root: URL = {
        // app/Tests/VectorScreenTests/<file> -> repo root
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ax_dumps")
    }()
    static let numbers: URL = {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tmp/numbers")
    }()

    func load(_ dump: String, limits: ScreenLimits = ScreenLimits()) throws -> RecordedTargetSource {
        guard FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(dump).path) else {
            throw XCTSkip("ax_dumps/\(dump) not present")
        }
        return try RecordedTargetSource(dump: dump, root: Self.root, limits: limits)
    }

    // NOTES.md prompt 4 table: controls on screen, compact-list tokens.
    static let notes: [(dump: String, controls: Int, tokens: Int)] = [
        ("finder/run1", 12, 112), ("safari-search/run1", 69, 829), ("safari-article/run1", 229, 3049),
        ("safari-form/run1", 29, 304), ("notes/run1", 66, 878), ("textedit/run1", 20, 213),
        ("settings/run1", 69, 709), ("slack/run1", 3, 15), ("slack-manual-ax/run1", 99, 1388),
    ]

    func testParserReadsEveryLine() throws {
        let src = try load("finder/run1")
        let text = try String(contentsOf: Self.root.appendingPathComponent("finder/run1/before_full.txt"), encoding: .utf8)
        XCTAssertEqual(src.frames[0].nodes.count, text.split(separator: "\n").count)
        let w = src.frames[0].nodes[0]
        XCTAssertEqual(w.role, "Window"); XCTAssertEqual(w.subrole, "StandardWindow"); XCTAssertEqual(w.depth, 0)
        XCTAssertNotNil(w.frame); XCTAssertFalse(w.title.isEmpty)
    }

    func testParserFields() {
        let n = AXDumpParser.parse("  [7] TextField(SecureTextField) title=\"Pass \"word\"\" desc=\"d\" value=\"••\" (10,-20,30,40) disabled,focused")
        XCTAssertEqual(n.count, 1)
        XCTAssertEqual(n[0].depth, 2); XCTAssertEqual(n[0].role, "TextField"); XCTAssertTrue(n[0].isSecure)
        XCTAssertEqual(n[0].title, "Pass \"word\""); XCTAssertEqual(n[0].desc, "d"); XCTAssertEqual(n[0].value, "••")
        XCTAssertEqual(n[0].frame, CGRect(x: 10, y: -20, width: 30, height: 40))
        XCTAssertFalse(n[0].enabled); XCTAssertTrue(n[0].focused); XCTAssertFalse(n[0].selected)
    }

    func testCompactListSizesRoughlyMatchNotes() async throws {
        var lines = ["| Dump | Elements | Lines (NOTES controls) | Est. tokens (NOTES) | Build ms |", "|---|---|---|---|---|"]
        for (dump, controls, tokens) in Self.notes {
            let src = try load(dump)
            let t0 = CFAbsoluteTimeGetCurrent()
            let snap = try await src.snapshot()
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            let est = ScreenDiff.estimateTokens(snap.compactText)
            lines.append("| \(dump) | \(src.elementCount) | \(snap.targets.count) (\(controls)) | \(est) (\(tokens)) | \(String(format: "%.1f", ms)) |")
            // Header line + one line per target.
            XCTAssertEqual(snap.compactText.split(separator: "\n").count, snap.targets.count + 1, dump)
            // Finder gains its file icons (NOTES listed none); everything else stays close to the benchmark.
            if dump.hasPrefix("finder") {
                XCTAssertGreaterThanOrEqual(snap.targets.count, controls - 2, dump)
            } else {
                XCTAssertLessThanOrEqual(abs(snap.targets.count - controls), max(4, controls / 5), "\(dump): \(snap.targets.count) vs \(controls)")
                XCTAssertLessThan(Double(est), Double(tokens) * 1.4 + 30, dump)
                XCTAssertGreaterThan(Double(est), Double(tokens) * 0.5 - 30, dump)
            }
            XCTAssertEqual(Set(snap.targets.map(\.ref)).count, snap.targets.count, "refs unique in \(dump)")
        }
        print(lines.joined(separator: "\n"))
        try? FileManager.default.createDirectory(at: Self.numbers, withIntermediateDirectories: true)
        try? ("## Offline: compact list from ax_dumps (RecordedTargetSource)\n\n" + lines.joined(separator: "\n") + "\n")
            .write(to: Self.numbers.appendingPathComponent("screen-offline.md"), atomically: true, encoding: .utf8)
    }

    func testOnlyOnScreenEnabledControlsAreListed() async throws {
        for dump in ["safari-article/run1", "notes/run1", "settings/run1"] {
            let src = try load(dump)
            let snap = try await src.snapshot()
            let window = src.frames[0].nodes[0].frame!
            for t in snap.targets {
                XCTAssertTrue(t.frame.intersects(window), "\(dump): \(t.compactLine) is outside the window")
                XCTAssertGreaterThan(t.frame.width, 1)
            }
            XCTAssertLessThan(snap.targets.count, src.elementCount / 2, dump)
        }
    }

    func testTargetCapTruncates() async throws {
        var limits = ScreenLimits(); limits.maxTargets = 40
        let src = try load("safari-article/run1", limits: limits)
        let snap = try await src.snapshot()
        XCTAssertEqual(snap.targets.count, 40)
        XCTAssertTrue(snap.truncated)
        let full = try await load("safari-article/run1").snapshot()
        XCTAssertFalse(full.truncated)
        XCTAssertLessThanOrEqual(full.targets.count, ScreenLimits().maxTargets)
    }

    func testOffscreenNodesAreDropped() {
        let nodes = [
            AXNode(depth: 0, role: "Window", title: "W", frame: CGRect(x: 0, y: 0, width: 400, height: 300)),
            AXNode(depth: 1, role: "ScrollArea", frame: CGRect(x: 0, y: 50, width: 400, height: 200)),
            AXNode(depth: 2, role: "Button", title: "visible", frame: CGRect(x: 10, y: 60, width: 80, height: 20)),
            AXNode(depth: 2, role: "Button", title: "scrolled away", frame: CGRect(x: 10, y: 900, width: 80, height: 20)),
            AXNode(depth: 2, role: "Button", title: "under the toolbar", frame: CGRect(x: 10, y: 10, width: 80, height: 20)),
            AXNode(depth: 2, role: "Button", title: "disabled", enabled: false, frame: CGRect(x: 10, y: 90, width: 80, height: 20)),
            AXNode(depth: 2, role: "Button", title: "no size", frame: CGRect(x: 10, y: 90, width: 0, height: 0)),
            AXNode(depth: 1, role: "Button", title: "toolbar", frame: CGRect(x: 10, y: 10, width: 80, height: 20)),
            AXNode(depth: 1, role: "TextField", subrole: "SecureTextField", title: "Password", value: "hunter2",
                   frame: CGRect(x: 10, y: 260, width: 80, height: 20)),
        ]
        let e = CompactBuilder.build(nodes: nodes).entries
        XCTAssertEqual(e.map(\.label), ["visible", "toolbar", "Password"])
        XCTAssertTrue(e[2].isSecure)
        XCTAssertNil(e[2].value, "a secure field's content never reaches the list")
    }

    func testScrollMarkers() async throws {
        // System Settings: the sidebar holds more rows than fit; the marker carries a ref for `scroll`.
        let snap = try await load("settings/run1").snapshot()
        let side = try XCTUnwrap(snap.targets.first { $0.role == "ScrollArea" && $0.label == "Sidebar" }, snap.compactText)
        XCTAssertEqual(side.compactLine, "[\(side.ref)] ScrollArea \"Sidebar\" =more below")
        XCTAssertGreaterThan(side.frame.height, 100)
        // The marker comes before the rows it contains.
        let firstRow = try XCTUnwrap(snap.targets.firstIndex { $0.role == "Row" })
        XCTAssertLessThan(snap.targets.firstIndex { $0.ref == side.ref }!, firstRow)
        // The long article is a page with more below.
        let article = try await load("safari-article/run1").snapshot()
        XCTAssertTrue(article.targets.contains { $0.role == "ScrollArea" && $0.value == "more below" }, "article page marker")
        // TextEdit's scroll bars are disabled (everything fits): no marker.
        let textedit = try await load("textedit/run1").snapshot()
        XCTAssertFalse(textedit.targets.contains { $0.role == "ScrollArea" })
    }

    func testScrollMarkerStatesAndDelta() {
        func screen(_ v: String, rows: [String], enabled: Bool = true) -> [AXNode] {
            [AXNode(depth: 0, role: "Window", title: "W", frame: CGRect(x: 0, y: 0, width: 300, height: 300)),
             AXNode(depth: 1, role: "ScrollArea", frame: CGRect(x: 0, y: 0, width: 200, height: 300)),
             AXNode(depth: 2, role: "Outline", frame: CGRect(x: 0, y: 0, width: 200, height: 300))]
            + rows.enumerated().map { AXNode(depth: 3, role: "Row", title: $1, frame: CGRect(x: 0, y: $0 * 30, width: 200, height: 30)) }
            + [AXNode(depth: 2, role: "ScrollBar", value: v, enabled: enabled, frame: CGRect(x: 190, y: 0, width: 10, height: 300))]
        }
        func snap(_ nodes: [AXNode], _ a: RefAllocator) -> ScreenSnapshot {
            let e = CompactBuilder.build(nodes: nodes).entries
            let refs = a.assign(e, identities: [AnyHashable?](repeating: nil, count: e.count))
            return ScreenSnapshot(appName: "A", pid: 1, windowTitle: "W", targets: zip(e, refs).map {
                Target(ref: $1, role: $0.role, label: $0.label, value: $0.value, frame: $0.frame) })
        }
        let a = RefAllocator()
        let top = snap(screen("0", rows: ["General", "Displays"]), a)
        XCTAssertEqual(top.targets.first?.compactLine, "[1] ScrollArea \"Sidebar\" =more below")
        let mid = snap(screen("0.5", rows: ["Displays", "Keyboard"]), a)
        XCTAssertEqual(mid.targets.first?.value, "more above and below")
        let d = ScreenDiff.delta(from: top, to: mid)
        XCTAssertEqual(d.changed.map(\.compactLine), ["[1] ScrollArea \"Sidebar\" =more above and below"])
        XCTAssertEqual(d.added.map(\.label), ["Keyboard"]); XCTAssertEqual(d.removed.map(\.label), ["General"])
        XCTAssertEqual(snap(screen("1", rows: ["Keyboard"]), a).targets.first?.value, "more above")
        XCTAssertFalse(snap(screen("0", rows: ["General"], enabled: false), RefAllocator()).targets.contains { $0.role == "ScrollArea" })
        // No scroll bar: the live walk's skipped-content flags decide.
        var nodes = screen("0", rows: ["General"]); nodes.removeLast(); nodes[1].moreBelow = true
        XCTAssertEqual(snap(nodes, RefAllocator()).targets.first?.value, "more below")
    }

    func testDeltaAfterRecordedAction() async throws {
        // Finder: cmd+shift+A jumped to Applications. Same window: refs of the toolbar must survive.
        let src = try load("finder/run1")
        let before = try await src.snapshot()
        src.advance()
        let after = try await src.snapshot()
        let d = ScreenDiff.delta(from: before, to: after)
        XCTAssertEqual(d.windowTitle, after.windowTitle)
        XCTAssertFalse(d.windowTitle.isEmpty)
        XCTAssertFalse(d.isEmpty)
        for label in ["list view", "column view", "search"] {
            let b = before.targets.first { $0.label == label }, a = after.targets.first { $0.label == label }
            XCTAssertNotNil(b, label); XCTAssertEqual(b?.ref, a?.ref, "ref of \(label) stable")
        }
        // Applying the delta to `before` gives exactly `after`.
        XCTAssertEqual(Self.apply(d, to: before), Self.unframed(after.targets))
        XCTAssertTrue(d.added.contains { $0.label == "back" } || d.changed.contains { $0.label == "back" })
    }

    func testMenuDeltaCarriesMenuTitle() async throws {
        // extra/finder/0: the File menu was opened.
        let src = try load("extra/finder/0")
        let watcher = RecordedScreenWatcher(source: src)
        var seen: [ScreenDelta] = []
        try watcher.start { seen.append($0) }
        let before = watcher.current!
        XCTAssertNil(before.menuTitle)
        let d = await watcher.waitForChange(timeout: 1)
        let delta = try XCTUnwrap(d)
        XCTAssertEqual(delta.menuTitle, "File")
        XCTAssertEqual(delta.windowTitle, before.windowTitle)
        XCTAssertFalse(delta.isNewScreen)
        XCTAssertTrue(delta.removed.isEmpty, "opening a menu removes nothing")
        XCTAssertTrue(delta.changed.isEmpty)
        XCTAssertFalse(delta.added.isEmpty)
        // Everything added is inside the menu (the File menu also holds one "Tags…" button).
        XCTAssertGreaterThan(delta.added.filter { $0.role == "MenuItem" }.count, 5)
        XCTAssertLessThanOrEqual(delta.added.filter { $0.role != "MenuItem" }.count, 1)
        XCTAssertTrue(delta.compactText.hasPrefix("App: Finder | Window: \(before.windowTitle) | Menu open: File"))
        XCTAssertEqual(seen.count, 1)
        // New refs do not collide with the ones already on screen.
        XCTAssertTrue(Set(delta.added.map(\.ref)).isDisjoint(with: Set(before.targets.map(\.ref))))
        let none = await watcher.waitForChange(timeout: 0.1)
        XCTAssertNil(none)
    }

    func testEveryRecordedDeltaRoundTrips() async throws {
        let dumps = RecordedTargetSource.availableDumps(root: Self.root)
        if dumps.isEmpty { throw XCTSkip("no ax_dumps") }
        var totalDelta = 0, totalFull = 0, n = 0
        for dump in dumps {
            let src = try RecordedTargetSource(dump: dump, root: Self.root)
            guard src.frames.count == 2 else { continue }
            let before = try await src.snapshot()
            src.advance()
            let after = try await src.snapshot()
            let d = ScreenDiff.delta(from: before, to: after, newScreen: false)
            XCTAssertEqual(Self.apply(d, to: before), Self.unframed(after.targets), dump)
            XCTAssertEqual(d.windowTitle, after.windowTitle, dump)
            XCTAssertEqual(d.menuTitle, after.menuTitle, dump)
            if (src.actionSpec ?? "").hasPrefix("menu:"), src.frames[1].nodes.contains(where: { $0.depth == 0 && $0.role == "MenuBarItem" }) {
                XCTAssertEqual(after.menuTitle, String(src.actionSpec!.dropFirst(5)), dump)
            }
            totalDelta += ScreenDiff.estimateTokens(d.compactText); totalFull += ScreenDiff.estimateTokens(after.compactText); n += 1
        }
        XCTAssertGreaterThan(n, 20)
        print("recorded deltas: \(n) dumps, mean delta \(totalDelta / n) est. tokens vs mean full screen \(totalFull / n)")
        XCTAssertLessThan(totalDelta, totalFull)
    }

    func testUnchangedScreenGivesEmptyDeltaAndSameRefs() async throws {
        let src = try load("settings/run1")
        let a = try await src.snapshot(), b = try await src.snapshot()
        XCTAssertEqual(a.targets, b.targets)
        let d = ScreenDiff.delta(from: a, to: b)
        XCTAssertTrue(d.isEmpty)
        XCTAssertEqual(d.compactText.split(separator: "\n").count, 2)
        XCTAssertTrue(d.compactText.hasPrefix("App: System Settings | Window: "))
    }

    func testDeltaKinds() {
        func t(_ r: Int, _ l: String, v: String? = nil, focused: Bool = false) -> Target {
            Target(ref: r, role: "Button", label: l, value: v, isFocused: focused)
        }
        let old = ScreenSnapshot(appName: "A", pid: 1, windowTitle: "W", targets: [t(1, "one"), t(2, "two"), t(3, "three", v: "0")])
        let new = ScreenSnapshot(appName: "A", pid: 1, windowTitle: "W", menuTitle: "Edit",
                                 targets: [t(1, "one", focused: true), t(3, "three", v: "1"), t(4, "four")])
        let d = ScreenDiff.delta(from: old, to: new)
        XCTAssertEqual(d.added.map(\.ref), [4]); XCTAssertEqual(d.removed.map(\.ref), [2]); XCTAssertEqual(d.changed.map(\.ref), [1, 3])
        XCTAssertEqual(d.menuTitle, "Edit"); XCTAssertFalse(d.isNewScreen)
        // Frames moving (scrolling) is not a change the model sees.
        var moved = old; moved.targets[0].frame = CGRect(x: 5, y: 5, width: 5, height: 5)
        XCTAssertTrue(ScreenDiff.delta(from: old, to: moved).isEmpty)
        // Another app is a new screen carrying everything.
        let other = ScreenSnapshot(appName: "B", pid: 2, windowTitle: "X", targets: [t(1, "uno")])
        let n = ScreenDiff.delta(from: old, to: other)
        XCTAssertTrue(n.isNewScreen); XCTAssertEqual(n.added.count, 1); XCTAssertTrue(n.removed.isEmpty)
        XCTAssertTrue(ScreenDiff.delta(from: nil, to: old).isNewScreen)
    }

    func testRefAllocatorStability() {
        func e(_ l: String) -> CompactEntry {
            CompactEntry(nodeIndex: 0, role: "Button", label: l, value: nil, frame: .zero, isSecure: false, isFocused: false, isSelected: false)
        }
        let a = RefAllocator()
        XCTAssertEqual(a.assign([e("x"), e("y"), e("y")], identities: ["ix", "iy1", "iy2"]), [1, 2, 3])
        // Reordered, one gone, one new: identity keeps the numbers.
        XCTAssertEqual(a.assign([e("y"), e("new"), e("x")], identities: ["iy2", "in", "ix"]), [3, 4, 1])
        // Same element, new label: same ref (reported as changed, not removed+added).
        XCTAssertEqual(a.assign([e("renamed")], identities: ["ix"]), [1])
        // Element handle replaced by the app: role+label keeps the ref.
        XCTAssertEqual(a.assign([e("renamed")], identities: ["other"]), [1])
        a.reset()
        XCTAssertEqual(a.assign([e("q")], identities: [nil]), [1])
    }

    static func apply(_ d: ScreenDelta, to s: ScreenSnapshot) -> [Target] {
        var m: [Int: Target] = [:]
        if !d.isNewScreen { for t in s.targets { m[t.ref] = t } }
        for t in d.removed { m[t.ref] = nil }
        for t in d.added + d.changed { m[t.ref] = t }
        return unframed(Array(m.values))
    }
    /// Frames are not part of what the model sees, so deltas do not carry frame-only moves.
    static func unframed(_ ts: [Target]) -> [Target] {
        ts.map { var t = $0; t.frame = .zero; return t }.sorted { $0.ref < $1.ref }
    }
}
