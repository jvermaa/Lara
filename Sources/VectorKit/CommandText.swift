import Foundation
import VectorCore

/// What the words of a command ask for. Pure text rules; `Assistant` and `StepRules` decide what to do about them.
enum CommandText {
    static let yesWords: Set<String> = ["yes", "yes please", "confirm", "confirmed", "do it", "go ahead", "yes send it", "yep", "yeah"]
    static let noWords: Set<String> = ["no", "cancel", "stop", "don't", "do not", "never mind", "nope"]

    /// "Lara, open YouTube" / "hey Lara open YouTube" -> "open YouTube": the name addresses the assistant, it is not
    /// part of the task. Left alone when nothing follows the name.
    static func withoutName(_ command: String) -> String {
        let rest = command.replacingOccurrences(of: #"^\s*(?:(?:hey|hi|ok|okay)[\s,]+)?lara\b[\s,.:!]*"#, with: "",
                                                options: [.regularExpression, .caseInsensitive])
        return rest.isEmpty ? command : rest
    }

    /// The command plainly asks for more than one step: "and then", "then", "after that", or "and" / a comma before
    /// another verb ("open Safari and search for cats").
    static func asksForMore(_ command: String) -> Bool {
        let l = " " + command.lowercased().replacingOccurrences(of: ",", with: " , ") + " "
        if [" then ", " after that ", " afterwards ", " also "].contains(where: l.contains) { return true }
        let verbs: Set<String> = ["open", "play", "close", "quit", "type", "search", "go", "click", "press", "send", "write",
                                  "make", "create", "move", "rename", "copy", "delete", "trash", "save", "add", "show", "find",
                                  "read", "reply", "attach", "put", "start", "pause", "stop", "scroll", "select", "run", "tell",
                                  "set", "change", "turn", "like", "subscribe", "email", "mail", "text", "call", "look", "check",
                                  "switch", "edit", "replace", "paste", "enter", "submit", "watch", "listen", "schedule", "book"]
        let w = l.split(separator: " ").map(String.init)
        return zip(w, w.dropFirst()).contains { ($0 == "and" || $0 == ",") && verbs.contains($1) }
    }

    /// The command asks to turn something off or take it back ("unlike", "remove my like", "turn off", "uncheck").
    static func asksOff(_ command: String) -> Bool {
        command.lowercased().range(of: #"\b(un(like|check|tick|follow|star|pin|select)\w*|remove|undo|take back|turn off|switch off|disable)\b"#,
                                   options: .regularExpression) != nil
    }

    /// The label of what a press or web_click acts on.
    static func clickLabel(_ action: Action, _ screen: ScreenSnapshot?) -> String? {
        switch action {
        case .press(let r): return screen?.target(ref: r)?.label
        case .web(let op, let a) where op == "web_click": return a["text"]?.stringValue
        default: return nil
        }
    }

    /// The command names this label: a word (not a filler) in both, or one the start of the other ("subscribe" and
    /// "Subscribe to X", "pause" and "Pause (k)").
    static func names(_ command: String, _ label: String) -> Bool {
        let skip: Set<String> = ["the", "this", "that", "and", "then", "click", "press", "tap", "hit", "button", "open", "please",
                                 "can", "you", "lara", "one", "for", "with", "into", "from", "screen",
                                 "to", "it", "me", "my", "of", "in", "on", "an", "at", "is", "or", "be"]
        func words(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 && !skip.contains($0) }
        }
        let l = words(label)
        return words(command).contains { c in l.contains { $0 == c || ($0.count >= 4 && c.count >= 4 && ($0.hasPrefix(c) || c.hasPrefix($0))) } }
    }

    /// The command asks for more than one of something ("open two new tabs", "new terminal twice").
    static func asksForSeveral(_ command: String) -> Bool {
        let many: Set<String> = ["two", "three", "four", "five", "six", "2", "3", "4", "5", "6", "both", "twice", "times", "several", "more"]
        return !many.isDisjoint(with: command.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    /// "open the terminal and then type ls" -> "open the terminal": a step the command puts before its typing.
    static func stepBeforeTyping(_ command: String) -> String? {
        let p = #"^(?:(?:okay|ok|so|hey|please|now|um|uh|can you|could you|would you|will you)[\s,]+)*"#
            + #"((?:open|go to|switch to|show|focus|click|select|bring up|launch|start)\b.*?)[\s,]+(?:and then|then|and)\s+type\b"#
        let l = command.lowercased()
        guard let m = try? NSRegularExpression(pattern: p).firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
              let r = Range(m.range(at: 1), in: l) else { return nil }
        return String(l[r])
    }

    /// "Open Helix and VS Code" without "Helix" -> "vs code": what the command names besides the thing it opens.
    static func otherWords(_ command: String, without name: String) -> String {
        let skip: Set<String> = ["open", "launch", "start", "the", "a", "my", "project", "folder", "and", "in", "with", "inside",
                                 "using", "on", "please", "can", "could", "would", "you", "lara", "then", "up", "app", "now",
                                 "um", "uh", "okay", "ok", "hey", "it", "for", "me"]
        func words(_ s: String) -> [String] { s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }
        let own = Set(words(name))
        return words(command).filter { !own.contains($0) && !skip.contains($0) }.joined(separator: " ")
    }
}
