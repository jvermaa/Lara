import Foundation
import VectorCore

/// Pure decision logic: which actions need a yes, which are never allowed. No I/O, no state.
public struct SafetyPolicy: Sendable {
    /// Single words (matched on whole words, case-insensitive, camelCase split) that suggest a send/delete/submit/pay control.
    public var riskyWords: Set<String>
    /// Multi-word phrases, matched as consecutive words.
    public var riskyPhrases: [[String]]
    public var browserBundleIDs: Set<String>
    public var browserNameFragments: [String]

    public init(riskyWords: Set<String> = SafetyPolicy.defaultWords,
                riskyPhrases: [[String]] = SafetyPolicy.defaultPhrases,
                browserBundleIDs: Set<String> = SafetyPolicy.defaultBrowserBundleIDs,
                browserNameFragments: [String] = SafetyPolicy.defaultBrowserNames) {
        self.riskyWords = riskyWords; self.riskyPhrases = riskyPhrases
        self.browserBundleIDs = browserBundleIDs; self.browserNameFragments = browserNameFragments
    }

    public static let defaultWords: Set<String> = [
        "send", "delete", "remove", "submit", "pay", "buy", "post", "erase", "purchase", "checkout", "publish",
    ]
    public static let defaultPhrases: [[String]] = [
        ["empty", "trash"], ["empty", "bin"], ["move", "to", "trash"], ["place", "order"], ["check", "out"],
    ]
    public static let defaultBrowserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]
    public static let defaultBrowserNames = ["safari", "chrome", "firefox", "arc", "edge", "brave", "opera", "vivaldi"]

    public static let standard = SafetyPolicy()

    // MARK: Decision

    public func evaluate(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict {
        if action.alwaysNeedsConfirmation {
            return .confirm(prompt: "Send this email now? Say yes to send or no to keep the draft.")
        }
        switch action {
        case .press(let ref):
            guard let t = screen?.target(ref: ref) else { return .allow }
            if Self.isSecure(t) {
                return .block(reason: "Refusing to press the password field \"\(t.label)\": secure fields are never touched.")
            }
            if let hit = riskyMatch(role: t.role, label: t.label) {
                return .confirm(prompt: "Press \"\(display(t))\" (\(hit))?")
            }
            return .allow

        case .setValue(let ref, _):
            guard let t = screen?.target(ref: ref) else { return .allow }
            if Self.isSecure(t) {
                return .block(reason: "Refusing to set the value of the password field \"\(t.label)\".")
            }
            return .allow

        case .typeText(let text):
            if let s = focusedSecure(screen) {
                return .block(reason: "A password field (\"\(s.label)\") has focus: not typing.")
            }
            if text.contains("\n") || text.contains("\r"), let v = returnVerdict(screen) { return v }
            return .allow

        case .keyCombo(let keys):
            return keyComboVerdict(keys, screen: screen)

        default:
            return .allow
        }
    }

    // MARK: Key combos

    struct Combo { var mods: Set<String>; var key: String }

    static func parseCombo(_ keys: String) -> Combo {
        let aliases: [String: String] = [
            "command": "cmd", "⌘": "cmd", "control": "ctrl", "⌃": "ctrl", "option": "opt", "alt": "opt", "⌥": "opt",
            "⇧": "shift", "enter": "return", "⏎": "return", "backspace": "delete", "⌫": "delete", "del": "delete",
            "esc": "escape", "⎋": "escape", "keypadenter": "return", "kpenter": "return", "fwddelete": "forwarddelete",
        ]
        var parts = keys.lowercased().split(separator: "+", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }.map { aliases[$0] ?? $0 }
        let key = parts.popLast() ?? ""
        return Combo(mods: Set(parts), key: key)
    }

    private func keyComboVerdict(_ keys: String, screen: ScreenSnapshot?) -> SafetyVerdict {
        let c = Self.parseCombo(keys)
        let cmd = c.mods.contains("cmd"), ctrl = c.mods.contains("ctrl"), opt = c.mods.contains("opt")
        let isDelete = c.key == "delete" || c.key == "forwarddelete"
        let isReturn = c.key == "return"

        // Typing a character into a focused password field.
        if let s = focusedSecure(screen), (c.key.count == 1 || c.key == "space"), !cmd, !ctrl {
            return .block(reason: "A password field (\"\(s.label)\") has focus: not typing \"\(keys)\".")
        }
        if isDelete && cmd {
            if c.mods.contains("shift") {
                return .confirm(prompt: "Empty the Trash (\(keys))?")
            }
            return .confirm(prompt: "Delete the selected item (\(keys))?")
        }
        if isDelete && !cmd && !ctrl && !opt, let f = focusedOrSelected(screen), !Self.isTextLike(f) {
            return .confirm(prompt: "Delete \"\(display(f))\" (\(keys))?")
        }
        if isReturn && cmd {
            return .confirm(prompt: "Send or submit with \(keys)?")
        }
        if c.key == "d" && cmd && c.mods.contains("shift") && isMail(screen) {
            return .confirm(prompt: "Send this email (\(keys))?")
        }
        if isReturn && c.mods.isDisjoint(with: ["cmd", "ctrl", "opt"]) {
            return returnVerdict(screen) ?? .allow
        }
        return .allow
    }

    /// Return pressed (or typed as a newline): confirm when it would submit something.
    private func returnVerdict(_ screen: ScreenSnapshot?) -> SafetyVerdict? {
        guard let screen else { return nil }
        if let s = focusedSecure(screen) {
            return .confirm(prompt: "Press Return in the password field \"\(s.label)\" (submits a login)?")
        }
        if let f = screen.targets.first(where: { $0.isFocused }),
           let hit = riskyMatch(role: f.role, label: f.label), !Self.isTextLike(f) {
            return .confirm(prompt: "Press Return on \"\(display(f))\" (\(hit))?")
        }
        if isBrowser(screen), let b = screen.targets.first(where: { Self.isButtonLike($0) && riskyMatch(role: "", label: $0.label) != nil }) {
            return .confirm(prompt: "Press Return on this page? It may submit the form (\"\(display(b))\").")
        }
        return nil
    }

    // MARK: Matching helpers

    /// Returns the matched word/phrase, or nil.
    public func riskyMatch(role: String, label: String) -> String? {
        for text in [label, role] {
            let words = Self.tokens(text)
            if let w = words.first(where: riskyWords.contains) { return w }
            for p in riskyPhrases where Self.contains(words, sequence: p) { return p.joined(separator: " ") }
        }
        return nil
    }

    static func tokens(_ s: String) -> [String] {
        var spaced = ""
        var prevLower = false
        for ch in s {
            if ch.isUppercase && prevLower { spaced.append(" ") }
            prevLower = ch.isLowercase || ch.isNumber
            spaced.append(ch)
        }
        return spaced.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    private static func contains(_ words: [String], sequence: [String]) -> Bool {
        guard !sequence.isEmpty, words.count >= sequence.count else { return false }
        for i in 0...(words.count - sequence.count) where Array(words[i..<(i + sequence.count)]) == sequence { return true }
        return false
    }

    public static func isSecure(_ t: Target) -> Bool {
        t.isSecure || t.role.lowercased().contains("securetextfield")
    }
    static func isTextLike(_ t: Target) -> Bool {
        let r = t.role.lowercased()
        return ["textfield", "textarea", "searchfield", "combobox", "textview", "webarea"].contains { r.contains($0) }
    }
    static func isButtonLike(_ t: Target) -> Bool {
        let r = t.role.lowercased()
        return ["button", "link", "menuitem"].contains { r.contains($0) }
    }
    private func focusedSecure(_ screen: ScreenSnapshot?) -> Target? {
        screen?.targets.first { $0.isFocused && Self.isSecure($0) }
    }
    private func focusedOrSelected(_ screen: ScreenSnapshot?) -> Target? {
        guard let s = screen else { return nil }
        return s.targets.first { $0.isFocused } ?? s.targets.first { $0.isSelected }
    }
    private func isBrowser(_ screen: ScreenSnapshot) -> Bool {
        if let b = screen.bundleID, browserBundleIDs.contains(b) { return true }
        let n = screen.appName.lowercased()
        if browserNameFragments.contains(where: { n.contains($0) }) { return true }
        return screen.targets.contains { $0.origin == .browser }
    }
    private func isMail(_ screen: ScreenSnapshot?) -> Bool {
        guard let s = screen else { return false }
        return s.bundleID == "com.apple.mail" || s.appName == "Mail"
    }
    private func display(_ t: Target) -> String { t.label.isEmpty ? t.role : t.label }
}
