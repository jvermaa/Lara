import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// type_text: where the text goes, posting or pasting it, and seeing it arrive.
extension UIActionExecutor {
    static let textRoles = ["TextArea", "TextField", "SearchField", "ComboBox", "TextView"]

    func typeText(_ action: Action, text: String, given: ScreenSnapshot?) async throws -> String {
        // Judged before anything moves: a blocked, stopped or paused type_text neither raises the app nor focuses a field.
        try gateCheck(action, fresh(given))
        let pid = try await ensureFront(given)
        let into = ActionContext.saysTypeHere ? nil : await focusTextIfNeeded(pid, given)
        // A trailing newline is the submit: sent as its own Return once the text is seen to have arrived.
        var body = Substring(text), submit = false
        while let l = body.last, l == "\n" || l == "\r" || l == "\r\n" { body = body.dropLast(); submit = true }
        let typed = String(body)
        var restoreClipboard: (() -> Void)?
        defer { restoreClipboard?() }
        var seen = true
        if !typed.isEmpty {
            (restoreClipboard, seen) = try await postAndConfirm(typed, action: action, pid: pid, given: given)
        }
        let shown = "\"\(typed)\"" + (into.map { " into \($0), focused first" } ?? "")
        guard seen else {
            // Return is held back: text that may not be there (or not yet) is never submitted.
            return "\(Self.unconfirmedTyping) \(shown) but couldn't confirm it appeared" + (submit ? ", so I didn't press Return." : ".")
        }
        if submit {
            try gateCheck(action, fresh(given))
            try frontStill(pid)
            gate?.agentWillPostInput()
            guard input.key(code: 36, flags: []) else { throw Refusal(message: "typed \(shown) but could not press Return") }
        }
        return typed.isEmpty ? "pressed Return" : "typed \(shown) (\(typed.count) characters)" + (submit ? " and pressed Return" : "") + "; it shows on screen"
    }

    /// Posts the text (pasted when longer than `pasteOver`), then watches for it to appear. `restore` puts the
    /// clipboard back; the caller calls it once it has finished with the paste.
    private func postAndConfirm(_ typed: String, action: Action, pid: pid_t?,
                                given: ScreenSnapshot?) async throws -> (restore: (() -> Void)?, seen: Bool) {
        var restore: (() -> Void)?
        let before = await typedCount(typed, pid: pid, ocr: nil)
        try gateCheck(action, fresh(given))
        try frontStill(pid)
        gate?.agentWillPostInput()
        if typed.count > pasteOver {
            guard let r = input.paste(typed) else { throw Refusal(message: "could not paste the text") }
            restore = r
        } else {
            guard input.type(typed) else { throw Refusal(message: "could not post the keystrokes") }
        }
        var seen = false
        for _ in 0..<3 where !seen {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let now = await typedCount(typed, pid: pid, ocr: before.ocr != nil)
            seen = (now.ax ?? 0) > (before.ax ?? 0) || (now.ocr ?? 0) > (before.ocr ?? 0)
        }
        return (restore, seen)
    }

    /// Typing goes to the focused element. When nothing text-like has focus (a fresh Notes note before a click,
    /// a list or sidebar in front), focus the one text area on screen (else the one text field) first.
    /// Returns what was focused, nil when focus was already on text or there was no single candidate.
    private func focusTextIfNeeded(_ pid: pid_t?, _ given: ScreenSnapshot?) async -> String? {
        guard let pid else { return nil }
        if let r = ax.focusedRole(pid: pid), Self.textRoles.contains(where: r.contains) || r == "WebArea" { return nil }
        guard let s = fresh(given) else { return nil }
        let usable = s.targets.filter { !$0.isSecure && !$0.role.contains("Secure") }
        let areas = usable.filter { $0.role.contains("TextArea") || $0.role.contains("TextView") }
        let fields = usable.filter { $0.role.contains("TextField") || $0.role.contains("SearchField") }
        guard let t = areas.count == 1 ? areas[0] : (areas.isEmpty && fields.count == 1 ? fields[0] : nil),
              let el = resolver?.resolve(ref: t.ref)?.element else { return nil }
        guard ax.focus(el) else { return nil }
        _ = await waitFor({ self.ax.isFocused(el) != false })
        return t.label.isEmpty ? "the \(t.role) [\(t.ref)]" : "\(t.role) \"\(t.label)\""
    }

    /// How often the typed text shows: in the focused element's value (a text field, Terminal's buffer) and, when `ocr`
    /// (nil: only when that value is empty or unreadable), in the front window's recognised text. Compared before and
    /// after typing, so the same text already on screen does not count. Letters and digits only, folded for text
    /// recognition's usual mix-ups; the last 40 of them, the part next to the cursor.
    private func typedCount(_ text: String, pid: pid_t?, ocr: Bool?) async -> (ax: Int?, ocr: Int?) {
        func fold(_ s: Substring) -> String {
            String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
                .replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: "i", with: "l")
        }
        let needle = String(fold(Substring(text)).suffix(40))
        func count(_ hay: String) -> Int {
            let h = fold(hay.suffix(200_000))
            guard !needle.isEmpty else { return 0 }
            var n = 0, from = h.startIndex
            while let r = h.range(of: needle, range: from..<h.endIndex) { n += 1; from = r.upperBound }
            return n
        }
        guard let pid else { return (nil, nil) }
        let value = ax.focusedValue(pid: pid)
        let useOCR = ocr ?? (value?.isEmpty ?? true)
        let read = useOCR ? await readWindowText?(pid) : nil
        return (value.map { count($0) }, read.map { count($0) })
    }

    func typeChunks(_ text: String, action: Action, given: ScreenSnapshot?, pid: pid_t?) throws {
        var rest = Substring(text)
        repeat {
            let piece = String(rest.prefix(max(1, typeChunk)))
            rest = rest.dropFirst(piece.count)
            try gateCheck(action, fresh(given))
            try frontStill(pid)
            gate?.agentWillPostInput()
            guard input.type(piece) else { throw Refusal(message: "could not post the keystrokes") }
        } while !rest.isEmpty
    }
}
