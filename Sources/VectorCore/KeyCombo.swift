import Foundation
import CoreGraphics

// ONE key-combo parser, shared by the executor (which posts the strokes) and the safety guard (which judges them).
// Do not add a second parser anywhere.

/// One key press with modifiers.
public struct KeyStroke: Equatable, Sendable {
    public var code: CGKeyCode
    public var flags: CGEventFlags
    public init(code: CGKeyCode, flags: CGEventFlags) { self.code = code; self.flags = flags }
    public static func == (a: KeyStroke, b: KeyStroke) -> Bool { a.code == b.code && a.flags.rawValue == b.flags.rawValue }
}

public enum KeyCombo {
    /// US ANSI virtual key codes.
    public static let codes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "tab": 48, "space": 49, "`": 50, "delete": 51, "escape": 53, "capslock": 57,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111, "help": 114, "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119,
        "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126, "keypadenter": 76,
    ]
    static let keyAliases: [String: String] = [
        "enter": "return", "ret": "return", "esc": "escape", "backspace": "delete", "back": "delete",
        "del": "forwarddelete", "fwddelete": "forwarddelete", "forward_delete": "forwarddelete",
        "spacebar": "space", "pgup": "pageup", "page_up": "pageup", "pgdn": "pagedown", "page_down": "pagedown",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right", "uparrow": "up",
        "downarrow": "down", "leftarrow": "left", "rightarrow": "right", "minus": "-", "equals": "=", "equal": "=",
        "comma": ",", "period": ".", "dot": ".", "slash": "/", "backslash": "\\", "semicolon": ";", "quote": "'",
        "backtick": "`", "grave": "`", "leftbracket": "[", "rightbracket": "]",
    ]
    /// Characters reached with shift on a US keyboard.
    static let shifted: [Character: String] = [
        "+": "=", "_": "-", "?": "/", ">": ".", "<": ",", ":": ";", "\"": "'", "{": "[", "}": "]", "|": "\\",
        "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
    ]
    static func modifier(_ s: String) -> CGEventFlags? {
        switch s {
        case "cmd", "command", "meta", "super", "win": return .maskCommand
        case "shift": return .maskShift
        case "ctrl", "control", "ctl": return .maskControl
        case "alt", "opt", "option": return .maskAlternate
        case "fn", "function": return .maskSecondaryFn
        default: return nil
        }
    }

    /// Parse "cmd+shift+n", "Command-S", "⌘⇧4", "escape", "cmd+a, delete" (comma + space = sequence).
    /// Canonical names, one per key code (reverse of `codes`).
    public static let names: [CGKeyCode: String] = Dictionary(uniqueKeysWithValues: codes.map { ($1, $0) })

    /// Canonical text of one stroke: modifiers in the order fn, ctrl, alt, shift, cmd, then the key name ("cmd+shift+n").
    public static func canonical(_ s: KeyStroke) -> String {
        var parts: [String] = []
        if s.flags.contains(.maskSecondaryFn) { parts.append("fn") }
        if s.flags.contains(.maskControl) { parts.append("ctrl") }
        if s.flags.contains(.maskAlternate) { parts.append("alt") }
        if s.flags.contains(.maskShift) { parts.append("shift") }
        if s.flags.contains(.maskCommand) { parts.append("cmd") }
        parts.append(names[s.code] ?? "key\(s.code)")
        return parts.joined(separator: "+")
    }

    public static func parse(_ text: String) -> [KeyStroke]? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (sym, word) in [("⌘", "cmd+"), ("⇧", "shift+"), ("⌥", "alt+"), ("⌃", "ctrl+"), ("↩", "return"), ("⎋", "escape"),
                            ("⌫", "delete"), ("⇥", "tab"), ("←", "left"), ("→", "right"), ("↑", "up"), ("↓", "down")] {
            s = s.replacingOccurrences(of: sym, with: word)
        }
        // Sequences: "cmd+a, delete" or "cmd+a then delete". A bare "," stays a key ("cmd+,").
        let groups = s.replacingOccurrences(of: " then ", with: "\u{1}").replacingOccurrences(of: ", ", with: "\u{1}")
            .split(separator: "\u{1}").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !groups.isEmpty else { return nil }
        var out: [KeyStroke] = []
        for g in groups {
            guard let k = parseOne(g) else { return nil }
            out.append(k)
        }
        return out
    }

    static func parseOne(_ g: String) -> KeyStroke? {
        var parts: [String]
        if g.count == 1 { parts = [g] }
        else if g.hasSuffix("++") { parts = g.dropLast(2).split(separator: "+").map(String.init) + ["+"] }
        else if g.contains("+") { parts = g.split(separator: "+").map(String.init) }
        else if g.hasSuffix("--") { parts = g.dropLast(2).split(separator: "-").map(String.init) + ["-"] }
        else if g.contains("-"), modifier(String(g.split(separator: "-")[0]).lowercased().trimmingCharacters(in: .whitespaces)) != nil {
            parts = g.split(separator: "-").map(String.init)
        } else { parts = g.split(separator: " ").map(String.init) }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // "page down" (no "+"): retry as one word when the split reading fails.
        func fallback() -> KeyStroke? {
            g.contains(" ") && !g.contains("+") ? parseOne(g.replacingOccurrences(of: " ", with: "")) : nil
        }
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for p in parts {
            let lower = p.lowercased().replacingOccurrences(of: " ", with: "")
            if let m = modifier(lower) { flags.insert(m); continue }
            guard code == nil else { return fallback() }          // two plain keys in one chord
            var key = keyAliases[lower] ?? lower
            if key.count == 1, let ch = key.first, let base = shifted[ch] { key = base; flags.insert(.maskShift) }
            guard let c = codes[key] else { return fallback() }
            code = c
        }
        guard let code else { return fallback() }
        return KeyStroke(code: code, flags: flags)
    }
}
