import XCTest
import AppKit
import ApplicationServices

/// Shared helpers for the VECTOR_LIVE tests: the screen lock, the human-idle rule, small AX readers.
class LiveCase: XCTestCase {
    static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static var lock: URL { appDir.appendingPathComponent("tmp/screen.lock") }

    /// Seconds since the human last touched the mouse or keyboard.
    static func humanIdle() -> Double {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg"); p.arguments = ["-c", "IOHIDSystem"]
        let out = Pipe(); p.standardOutput = out
        guard (try? p.run()) != nil else { return 0 }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        guard let line = text.split(separator: "\n").first(where: { $0.contains("HIDIdleTime") }),
              let n = line.split(separator: " ").last.flatMap({ Double($0) }) else { return 0 }
        return n / 1_000_000_000
    }

    /// Take app/tmp/screen.lock once it is free and the human has been idle over a minute.
    func acquireLock() throws {
        let end = Date().addingTimeInterval(300)
        while true {
            if Self.humanIdle() > 60, (try? FileManager.default.createDirectory(at: Self.lock, withIntermediateDirectories: false)) != nil {
                try "actions".write(to: Self.lock.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                return
            }
            if Date() > end { throw XCTSkip("screen lock busy or the owner active for 5 minutes") }
            Thread.sleep(forTimeInterval: 5)
        }
    }
    func releaseLock() {
        try? FileManager.default.removeItem(at: Self.lock.appendingPathComponent("owner"))
        try? FileManager.default.removeItem(at: Self.lock)
    }

    // MARK: tiny AX helpers (test-only; the real resolver comes from VectorScreen)

    func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    func role(_ e: AXUIElement) -> String { (attr(e, kAXRoleAttribute) as? String) ?? "" }
    func find(_ e: AXUIElement, depth: Int = 0, _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
        if pred(e) { return e }
        guard depth < 12 else { return nil }
        for c in children(e) { if let f = find(c, depth: depth + 1, pred) { return f } }
        return nil
    }
    func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        guard let w = attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID()
        else { return nil }
        return (w as! AXUIElement)
    }
    func title(_ e: AXUIElement) -> String { (attr(e, kAXTitleAttribute) as? String) ?? "" }
    func label(_ e: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let s = attr(e, a as String) as? String, !s.isEmpty { return s }
        }
        return ""
    }
    func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
        return cond()
    }
    @discardableResult
    func osascript(_ src: String) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", src]
        let out = Pipe(); p.standardOutput = out
        try? p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    func appendNumbers(_ heading: String, _ numbers: [String]) {
        let file = Self.appDir.appendingPathComponent("tmp/numbers/actions.md")
        let block = "\n## \(heading) (\(ISO8601DateFormatter().string(from: Date())))\n"
            + numbers.map { "- \($0)" }.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(block.data(using: .utf8)!); try? h.close() }
        else { try? ("# actions\n" + block).write(to: file, atomically: true, encoding: .utf8) }
        print(numbers.joined(separator: "\n"))
    }

}
