import AppKit

/// Modal dialogs. All run on the main thread; the async wrappers can be called from anywhere.
@MainActor
enum Dialogs {
    /// The safety gate's question ("Send this email?"). Default button is No, so a stray Return never says yes.
    static func confirm(_ prompt: String, timeout: TimeInterval = 60) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Lara needs your OK"
        a.informativeText = prompt
        a.alertStyle = .warning
        let no = a.addButton(withTitle: "No")
        a.addButton(withTitle: "Yes, do it")
        no.keyEquivalent = "\r"
        a.window.level = .modalPanel
        // Unanswered dialogs count as no.
        let work = DispatchWorkItem { NSApp.abortModal() }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        let r = a.runModal()
        work.cancel()
        return r == .alertSecondButtonReturn
    }

    nonisolated static func confirmAsync(_ prompt: String) async -> Bool {
        await MainActor.run { confirm(prompt) }
    }

    /// One-line text prompt (typed command). Nil if cancelled.
    static func askText(title: String, message: String, placeholder: String = "") -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: "Run")
        a.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = placeholder
        a.accessoryView = field
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let s = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func info(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

/// Appends to app/logs/app.log (git-ignored).
final class AppLog: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("app.log")
    }

    func callAsFunction(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "\(fmt.string(from: Date())) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
