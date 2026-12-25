import Foundation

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
