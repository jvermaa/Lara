import Foundation
import VectorActions
import VectorCore

/// The answer the owner sees in the HUD and hears: the assistant's reply, with safety and error wording turned into
/// plain language ("I can't type into web pages", not "hard guard: typing into a non-local page is not allowed").
public enum PlainReply {
    /// What to show and say once a command is over. Never empty.
    public static func text(for o: CommandOutcome) -> String {
        if let s = o.spoken?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            if s.hasPrefix("I stopped ") { return s }      // the assistant's own summary of a command that ran out of steps or time
            // Quotes the typed text, whose words must not be read as a refusal.
            if s.hasPrefix(UIActionExecutor.unconfirmedTyping + " \"") { return s }
            return plain(s, failure: !o.completed)
        }
        if !o.completed {
            if let n = o.timeline.note, !n.isEmpty { return plain(n, failure: true) }
            if let m = o.results.last(where: { !$0.ok })?.message, !m.isEmpty { return plain(m, failure: true) }
            return "That didn't work."
        }
        if let m = o.results.last?.message.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty, m.count < 200 {
            return plain(m)
        }
        return "Done."
    }

    /// Turn one refusal or error into plain words; ordinary answers pass through unchanged (an answer that merely
    /// mentions a password is not a refusal).
    public static func plain(_ raw: String, failure: Bool = true) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var refused = false
        for p in ["I can't do that:", "blocked:", "refused:"] where s.lowercased().hasPrefix(p.lowercased()) {
            s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces); refused = true
        }
        var safe = false, intent = false
        if s.lowercased().hasPrefix("hard guard:") {
            s = String(s.dropFirst("hard guard:".count)).trimmingCharacters(in: .whitespaces); refused = true; safe = true
        }
        if s.lowercased().hasPrefix("intent check:") {
            s = String(s.dropFirst("intent check:".count)).trimmingCharacters(in: .whitespaces); refused = true; intent = true
        }
        if !refused && !failure && !s.lowercased().hasPrefix("paused:") && !s.lowercased().hasPrefix("stopped") { return s }
        let l = s.lowercased()
        func has(_ x: String) -> Bool { l.contains(x) }
        func app(after marker: String) -> String? {
            guard let r = s.range(of: marker, options: .caseInsensitive) else { return nil }
            let rest = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
            let name = rest.split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "(" }).first.map(String.init)
            return name.flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,")) }
        }

        // Full access: the owner's own words did not ask for it (or it is never done).
        if intent {
            if has("imitates an instruction") { return "That button carries text pretending to be an instruction, so I left it alone." }
            if has("are never opened") { return "I never open that kind of address." }
            for (kind, verb) in [("send or submit", "send anything"), ("buy or pay", "buy anything"),
                                 ("delete or remove", "delete anything"), ("sign out", "sign out")] where has(kind) {
                return "You didn't ask me to \(verb), so I didn't. Text on the screen never counts as your instruction."
            }
        }

        // The user's own Stop / Pause.
        if has("paused: you are using the keyboard or mouse") || has("paused: you are using") {
            return "I paused because you used the keyboard or mouse. Choose Resume in the Lara menu to go on."
        }
        if has("esc was pressed twice") { return "Stopped: you pressed Esc twice. Choose Resume in the Lara menu to go on." }
        if has("stopped by the user") { return "Lara is stopped. Choose Resume in the Lara menu first." }
        if has("paused: the user") { return "Lara is paused. Choose Resume in the Lara menu first." }
        if has("the user did not confirm") { return "OK, I didn't do it." }

        // Sending, mail, submitting.
        if has("sending mail is disabled") || has("sends mail") || has("sending is disabled") {
            return "I can't send mail in safe mode. I can write a draft for you to send yourself."
        }
        if has("no form submission") || has("sends or submits") { return "I can't submit forms on websites in safe mode." }

        // Web pages.
        if has("typing into a non-local page") { return "I can't type into web pages in safe mode." }
        if has("on a non-local page only reading") { return "In safe mode I can only read websites, scroll and follow plain links." }
        if has("return/enter is not allowed on a non-local web page") { return "I can't press Return on web pages in safe mode." }
        if has("password") || has("payment") || has("secure field") { return "I never touch password or payment fields." }
        if refused && has("spotify") { return "In safe mode I can only play, pause, skip and shuffle on Spotify." }
        if has("only http and https") || has("url looks like an action") || has("sign-in or sign-out page") || has("user name or password") {
            return "I won't open that address in safe mode."
        }
        if has("invite people") { return "I can't invite people in safe mode (it emails them)." }
        if has("calendar events are only written") { return "In safe mode I only change the Assistant Test calendar." }
        if has("files may only be changed") { return "In safe mode I only change files inside Lara's test folder." }
        if has("private or key folder") || has("outside the home folder") { return "I don't open files in private or key folders in safe mode." }
        if has("runs or installs something") { return "I don't open programs or installers in safe mode." }
        if has("menus") && has("are used") { return "In safe mode I only use the View, Window, Go and Help menus." }
        if has("page is read-only") { return "That page is read-only for me." }

        // Apps.
        if has("raw ui input is not allowed in") {
            if let a = app(after: "not allowed in") { return "I can't click or type in \(a) in safe mode." }
            return "I can't click or type in that app in safe mode."
        }
        if has("only navigation controls may be pressed") {
            if let a = app(after: "in ") { return "In safe mode I can only look around in \(a), not change anything." }
            return "In safe mode I can only look around in that app, not change anything."
        }
        if has("system settings is navigation only") { return "In safe mode I can only look around System Settings, not change settings." }
        if has("textedit is not editable here") { return "I can only edit new, unsaved TextEdit documents." }
        if has("saving is only allowed") { return "I can't save that document." }
        if has("renaming is only allowed") { return "I can't rename files there." }
        if has("formatting is only allowed") { return "I can't change formatting in that document." }
        if has("delete keys are not allowed") || has("deletes or trashes") { return "I can't delete things." }
        if has("return/enter is not allowed") || has("typing a newline") { return "I can't press Return there." }
        if has("key combo") || has("several key presses") { return "I can't press that key combination there." }
        if has("cannot identify control") || has("has no readable label") { return "I couldn't find that on the screen." }
        if has(" looks like ") && has("control") { return "That button looks risky, so I didn't press it." }
        if has("has focus: not typing") { return "I didn't type because the wrong field was selected." }
        if has("the safety hard guard is on") { return "I'm not allowed to do that." }

        // Errors from the pipeline.
        if has("heard nothing") { return "I didn't hear anything. Hold the key while you speak." }
        if l.hasPrefix("transcribe:") || has("no speech recognizer") { return "I couldn't understand the recording." }
        if l.hasPrefix("model:") || has("no session:") || has("could not connect") || has("connection refused") {
            return "The language model isn't answering. Try again in a moment."
        }
        if has("timed out") || has("timeout") { return "That took too long, so I stopped." }
        if has("could not start") { return "Lara could not start." }
        if has("no_match") || has("no match") { return "I couldn't find that." }

        if refused {
            // Unknown refusal: keep the reason but drop the jargon.
            let first = s.prefix(1).uppercased() + s.dropFirst()
            return "I can't do that\(safe ? " in safe mode" : ""). \(first)\(first.hasSuffix(".") ? "" : ".")"
        }
        return s
    }

    /// A done action is silent (the HUD card shows it). The reply is spoken when the command failed or stopped short,
    /// when it is an answer (say, or something read out), or when the command was a question.
    public static func worthSaying(_ o: CommandOutcome) -> Bool {
        if !o.completed || (o.timeline.note ?? "").contains("stopping") { return true }
        let answers: Set<String> = ["say", "read_file", "list_folder", "find_files", "web_read", "calendar_show_day", "calendar_read_event"]
        if let n = o.timeline.actions.compactMap({ try? Action.parse(json: $0) }).last?.name, answers.contains(n) { return true }
        if o.results.contains(where: { answers.contains($0.action.name) }) { return true }
        // A polite request ("can you close this?", "please open a new terminal") is an action, even with a "?":
        // only a real question is. Lead-ins, "please" and "can/could/would/will you" are skipped first.
        let c = o.timeline.command.lowercased().replacingOccurrences(of: "’", with: "'")
        if c.contains("tell me") || c.contains("read me") { return true }
        var w = c.split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let lead: Set<String> = ["okay", "ok", "so", "hey", "hi", "lara", "please", "um", "uh", "thanks", "thank", "well",
                                 "alright", "right", "now", "and", "just", "also"]
        while let f = w.first {
            if lead.contains(f) || (f == "you" && w.count > 1) { w.removeFirst() }
            else if ["can", "could", "would", "will"].contains(f), w.count > 1, w[1] == "you" { w.removeFirst(2) }
            else { break }
        }
        let first = w.first ?? ""
        return ["what", "what's", "whats", "why", "how", "how's", "where", "where's", "when", "who", "who's", "whose", "which",
                "is", "are", "am", "can", "could", "does", "do", "did", "will", "would", "should", "was", "were", "has", "have"].contains(first)
    }

    // MARK: Replies the assistant composes itself

    /// "I stopped after 8 steps without finishing. Done so far: …. Where it got stuck: …"
    static func stuckReply(_ when: String, results: [ActionResult]) -> String {
        func say(_ r: ActionResult) -> String {
            let s = (r.spoken ?? r.message).trimmingCharacters(in: CharacterSet(charactersIn: " .\n"))
            return s.count > 120 ? String(s.prefix(117)) + "..." : s
        }
        var out = "I stopped \(when) without finishing."
        let done = results.filter(\.ok)
        if done.isEmpty { out += " Nothing was done yet." }
        else { out += " Done so far: " + done.suffix(3).map(say).joined(separator: "; ") + "." }
        if let f = results.last(where: { !$0.ok }) { out += " Where it got stuck: " + say(f) + "." }
        return out
    }

    /// "pressed shift+cmd+b" -> "Pressed ⇧⌘B."; "pressed Preview Documentation (accessibility press)" -> "Pressed
    /// Preview Documentation.". Nil for anything that is not a plain key or press.
    static func pressedReply(_ r: ActionResult) -> String? {
        guard r.ok else { return nil }
        switch r.action {
        case .keyCombo:
            guard r.message.hasPrefix("pressed ") else { return nil }
            let sym = ["fn": "fn ", "ctrl": "⌃", "alt": "⌥", "shift": "⇧", "cmd": "⌘"]
            let combos = r.message.dropFirst(8).components(separatedBy: ", ").map { c -> String in
                let p = c.components(separatedBy: "+")
                guard p.count > 1, let key = p.last, !key.isEmpty else { return c.count == 1 ? c.uppercased() : c }
                return p.dropLast().map { sym[$0] ?? $0 }.joined() + (key.count == 1 ? key.uppercased() : key)
            }
            return "Pressed " + combos.joined(separator: ", ") + "."
        case .press:
            guard r.message.hasPrefix("pressed ") || r.message.hasPrefix("selected ") else { return nil }
            // "pressed Button "Pause (k)" [167] (accessibility press)" -> "Pressed "Pause"." : no role, no ref.
            let plain = r.message.replacingOccurrences(of: #"^(\w+) \w+ (?=")"#, with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: #"\s*\[\d+\]"#, with: "", options: .regularExpression)
            return sentence(plain)
        default:
            return nil
        }
    }

    /// An executor's Result as a short sentence: "Opened YouTube (https://www.youtube.com/) in Google Chrome" ->
    /// "Opened YouTube in Google Chrome."
    static func sentence(_ message: String) -> String {
        var s = message.replacingOccurrences(of: #"\s*\([^()]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let f = s.first { s = f.uppercased() + s.dropFirst() }
        if let l = s.last, !".!?".contains(l) { s += "." }
        return s
    }
}
