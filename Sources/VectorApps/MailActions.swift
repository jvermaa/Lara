import Foundation
import Contacts
import VectorCore

/// Hard mail rules, kept pure so offline tests assert each refusal.
public enum MailGuard {
    public static let allowedDomain = "@example.invalid"

    /// Bare address from "Name <a@b>" or "a@b".
    public static func address(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let l = t.lastIndex(of: "<"), let r = t.lastIndex(of: ">"), l < r { t = String(t[t.index(after: l)..<r]) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Same contract as VectorSafety's `HardGuard.mailRecipientsAllowed`: at least one recipient, and every
    /// recipient ends in @example.invalid. Anything else is refused.
    public static func recipientsAllowed(_ recipients: [String]) -> Bool {
        let addrs = recipients.map(address).filter { !$0.isEmpty }
        guard !addrs.isEmpty, addrs.count == recipients.count else { return false }
        return addrs.allSatisfy { a in
            a.hasSuffix(allowedDomain) && a.filter { $0 == "@" }.count == 1 && a.count > allowedDomain.count
                && !a.contains(",") && !a.contains(" ")
        }
    }
}

/// mail_open, mail_compose, mail_reply, mail_add_text, mail_attach, mail_save_draft, mail_send via AppleScript (never by
/// pressing Mail's UI). Never deletes or moves mail. Never replies to all.
/// Safe mode (tests, and whenever the hard guard is on): every recipient must pass `MailGuard` (@example.invalid) and
/// nothing is ever sent (mail_send saves a draft). Owner mode (`GuardPolicy.ownerMode`): any recipient; mail_send sends
/// the draft Vector itself wrote in this session (the safety gate already checked that the owner's words asked to send).
public final class MailActions: ActionExecutor {
    public enum Scope: Equatable, Sendable {
        case inbox                                       // every account's inbox
        case mailbox(path: String, account: String?)     // "Import/Assistant Test" (On My Mac) or a path in an account
        var args: [String] {
            switch self {
            case .inbox: return ["inbox", "", ""]
            case .mailbox(let p, let a): return ["box", p, a ?? ""]
            }
        }
    }

    public struct MessageRef: Equatable, Sendable {
        public var scopeIndex: Int, id: Int, subject: String, sender: String
    }

    public struct Hit: Equatable, Sendable {
        public var scopeIndex: Int, id: Int, subject: String, sender: String, ageSeconds: Double
        public init(scopeIndex: Int, id: Int, subject: String, sender: String, ageSeconds: Double) {
            self.scopeIndex = scopeIndex; self.id = id; self.subject = subject; self.sender = sender; self.ageSeconds = ageSeconds
        }
    }

    public var scopes: [Scope]
    /// Added to the subject of every reply that lacks it. nil = no tag.
    public var subjectTag: String?
    public var openWindow: Bool
    /// Owner mode (any recipient, sending allowed). Default: the one shared policy.
    public var ownerMode: () -> Bool = { GuardPolicy.ownerMode }
    /// Contact name -> email addresses (read-only). Default: the Contacts framework.
    public var contactLookup: (String) -> ContactLookup = MailActions.lookupContact

    public private(set) var current: MessageRef?
    public private(set) var draftID: Int?        // outgoing message id of the reply being written
    public private(set) var draftSubject: String?
    public private(set) var savedDraftID: Int?
    package var script = ScriptRunner(timeout: 30)

    public init(scopes: [Scope] = [.inbox], subjectTag: String? = "[Vector test]", openWindow: Bool = true) {
        self.scopes = scopes; self.subjectTag = subjectTag; self.openWindow = openWindow
    }

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .mailOpen, .mailCompose, .mailReply, .mailAddText, .mailAttach, .mailSaveDraft, .mailSend: return true
        default: return false
        }
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let clock = Clock()
        do {
            switch action {
            case .mailOpen(let q): return try open(action, q, clock)
            case .mailReply(let body): return try reply(action, body, clock)
            case .mailCompose(let to, let subject, let body): return try compose(action, to: to, subject: subject, body: body, clock)
            case .mailAddText(let text): return try addText(action, text, clock)
            case .mailAttach(let path): return try attach(action, path, clock)
            case .mailSaveDraft: return try saveDraft(action, clock, note: nil)
            case .mailSend: return try await send(action, clock)
            default: return clock.result(action, ok: false, "MailActions cannot run \(action.name)")
            }
        } catch {
            return clock.result(action, ok: false, "Mail: \(error)")
        }
    }

    // MARK: Search

    static let stopWords: Set<String> = ["the", "a", "an", "from", "email", "mail", "message", "about", "to", "re", "fwd",
                                         "open", "my", "latest", "last", "of", "with", "and", "for", "on", "in", "that",
                                         "this", "show", "me", "find", "new", "recent", "most", "his", "her", "their"]

    /// Search terms: the whole query, then up to three of its longest meaningful words.
    public static func keywords(_ query: String) -> [String] {
        let words = NameMatch.normalize(query).split(separator: " ").map(String.init)
        let meaningful = words.filter { $0.count >= 3 && !stopWords.contains($0) }
        var out: [String] = []
        let phrase = meaningful.joined(separator: " ")
        if !phrase.isEmpty { out.append(phrase) }
        for w in meaningful.sorted(by: { $0.count > $1.count }).prefix(3) where !out.contains(w) { out.append(w) }
        return out
    }

    /// Pure ranking: most query words found in subject+sender, then the newest.
    public static func rank(query: String, hits: [Hit]) -> Hit? {
        if case .success(let h) = choose(query: query, hits: hits) { return h }
        return nil
    }

    /// Whole-word scoring on subject + sender. At least half the query words must appear as whole words.
    /// Hits whose subjects differ only by Re:/Fwd: are one thread (newest wins); different subjects tied at
    /// the top are a failure naming them, never a guess.
    public static func choose(query: String, hits: [Hit]) -> Result<Hit, VectorError> {
        let qs = Array(Set(keywords(query).flatMap { $0.split(separator: " ").map(String.init) }))
        guard !qs.isEmpty else { return .failure(.badAction("No words to search for in \"\(query)\".")) }
        func score(_ h: Hit) -> Int {
            let hay = NameMatch.words(h.subject + " " + h.sender)
            return qs.filter { q in hay.contains { NameMatch.sameWord(q, $0) } }.count
        }
        let need = (qs.count + 1) / 2
        let scored = hits.map { ($0, score($0)) }.filter { $0.1 >= need }
        guard let top = scored.map(\.1).max() else {
            return .failure(.badAction("No message matches \"\(query)\"."))
        }
        let best = scored.filter { $0.1 == top }.map(\.0)
        var threads: [String: Hit] = [:]
        for h in best {
            let k = threadKey(h.subject)
            if let cur = threads[k], cur.ageSeconds <= h.ageSeconds { continue }
            threads[k] = h
        }
        if threads.count == 1, let h = threads.values.first { return .success(h) }
        let names = threads.values.sorted { $0.ageSeconds < $1.ageSeconds }.prefix(5).map { "\"\($0.subject)\" from \($0.sender)" }
        return .failure(.badAction("Several messages match \"\(query)\": \(names.joined(separator: "; ")). Say more of the subject or the sender."))
    }

    static func threadKey(_ subject: String) -> String {
        var w = NameMatch.words(subject)
        while let f = w.first, ["re", "fwd", "fw", "aw", "sv"].contains(f) { w.removeFirst() }
        return w.joined(separator: " ")
    }

    static let scopeHandler = """
    on scopeBox(k, p, acct)
        tell application "Mail"
            if k is "inbox" then return inbox
            if acct is "" then return mailbox p
            return mailbox p of account acct
        end tell
    end scopeBox
    on msgRef(k, p, acct, mid)
        tell application "Mail" to return first message of my scopeBox(k, p, acct) whose id is (mid as integer)
    end msgRef
    """

    public func search(_ query: String) throws -> [Hit] {
        let kw = Self.keywords(query)
        guard !kw.isEmpty else { return [] }
        let scopeArg = scopes.map { $0.args.joined(separator: ScriptRunner.fieldSep) }.joined(separator: ScriptRunner.recordSep)
        let out = try script.run(Self.scopeHandler + """

        on run argv
            set US to ASCII character 31
            set RS to ASCII character 30
            set AppleScript's text item delimiters to US
            set ws to text items of (item 1 of argv)
            set AppleScript's text item delimiters to RS
            set boxes to text items of (item 2 of argv)
            set AppleScript's text item delimiters to ""
            set out to ""
            set seen to {}
            tell application "Mail"
                set now to current date
                repeat with bi from 1 to count of boxes
                    set AppleScript's text item delimiters to US
                    set b to text items of (item bi of boxes)
                    set AppleScript's text item delimiters to ""
                    set mb to my scopeBox(item 1 of b, item 2 of b, item 3 of b)
                    repeat with w in ws
                        set hits to (messages of mb whose subject contains (w as text) or sender contains (w as text))
                        set n to count of hits
                        if n > 25 then set n to 25
                        repeat with i from 1 to n
                            set m to item i of hits
                            set mid to id of m
                            if seen does not contain mid then
                                set end of seen to mid
                                set out to out & bi & US & mid & US & (subject of m) & US & (sender of m) & US & ((now - (date received of m)) as text) & RS
                            end if
                        end repeat
                        if n > 0 and w is (item 1 of ws) then exit repeat
                    end repeat
                end repeat
            end tell
            return out
        end run
        """, args: [kw.joined(separator: ScriptRunner.fieldSep), scopeArg])
        return ScriptRunner.table(out).compactMap { f in
            guard f.count >= 5, let si = Int(f[0]), let id = Int(f[1]) else { return nil }
            return Hit(scopeIndex: si - 1, id: id, subject: f[2], sender: f[3], ageSeconds: Double(f[4]) ?? 0)
        }
    }

    func refArgs(_ r: MessageRef) -> [String] { scopes[r.scopeIndex].args + [String(r.id)] }

    // MARK: Actions

    func open(_ a: Action, _ query: String, _ clock: Clock) throws -> ActionResult {
        let hits = try search(query)
        let best: Hit
        switch Self.choose(query: query, hits: hits) {
        case .success(let h): best = h
        case .failure(let e):
            if case .badAction(let m) = e { return clock.result(a, ok: false, m) }
            return clock.result(a, ok: false, "\(e)")
        }
        let ref = MessageRef(scopeIndex: best.scopeIndex, id: best.id, subject: best.subject, sender: best.sender)
        let snippet = try script.run(Self.scopeHandler + """

        on run argv
            tell application "Mail"
                set m to my msgRef(item 1 of argv, item 2 of argv, item 3 of argv, item 4 of argv)
                if (item 5 of argv) is "1" then
                    open m
                    activate
                end if
                set c to content of m
                if (length of c) > 400 then set c to text 1 thru 400 of c
                return c
            end tell
        end run
        """, args: refArgs(ref) + [openWindow ? "1" : "0"])
        current = ref
        draftID = nil; draftSubject = nil; savedDraftID = nil
        let from = MailGuard.address(best.sender)
        let name = best.sender.components(separatedBy: "<").first?.trimmingCharacters(in: .whitespaces) ?? from
        return clock.result(a, ok: true, "Opened \"\(best.subject)\" from \(best.sender) (\(hits.count) matches). Begins: "
                            + snippet.replacingOccurrences(of: "\n", with: " ").prefix(300),
                            spoken: "Opened \(best.subject) from \(name.isEmpty ? from : name).", artifact: "mail-message:\(best.id)")
    }

    /// Recipients (to, cc, bcc) of the open reply, read back from Mail.
    public func draftRecipients() throws -> [String] {
        guard let d = draftID else { return [] }
        let out = try script.run("""
        on run argv
            tell application "Mail"
                set r to outgoing message id (item 1 of argv as integer)
                set out to ""
                repeat with x in (to recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                repeat with x in (cc recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                repeat with x in (bcc recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                return out
            end tell
        end run
        """, args: [String(d)])
        return out.components(separatedBy: ScriptRunner.recordSep).filter { !$0.isEmpty }
    }

    /// Close the unsaved reply without saving (only used right after creating it, when it fails the recipient check).
    func discardUnsavedReply(_ id: Int) {
        _ = try? script.run("on run argv\ntell application \"Mail\" to close (outgoing message id (item 1 of argv as integer)) saving no\nend run",
                            args: [String(id)])
    }

    /// Recipients this mode allows: safe mode only @example.invalid; owner mode any address (at least one).
    func recipientsOK(_ r: [String]) -> Bool {
        ownerMode() ? (!r.isEmpty && r.allSatisfy { MailGuard.address($0).contains("@") }) : MailGuard.recipientsAllowed(r)
    }

    func reply(_ a: Action, _ body: String, _ clock: Clock) throws -> ActionResult {
        // The message opened with mail_open, else the one selected (or open) in Mail's front viewer.
        let pick: String, args: [String]
        if let ref = current {
            pick = "set m to my msgRef(item 1 of argv, item 2 of argv, item 3 of argv, item 4 of argv)"; args = refArgs(ref)
        } else {
            pick = """
            set sel to {}
            try
                set sel to selection
            end try
            if (count of sel) is 0 then
                try
                    set sel to selected messages of message viewer 1
                end try
            end if
            if (count of sel) is 0 then return "NONE"
            set m to item 1 of sel
            """; args = []
        }
        let out = try script.run(Self.scopeHandler + """

        on run argv
            tell application "Mail"
                \(pick)
                set r to reply m with opening window without reply to all
                set out to ((id of r) as text) & (ASCII character 31) & (subject of r) & (ASCII character 31)
                repeat with x in (to recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                repeat with x in (cc recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                repeat with x in (bcc recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                return out
            end tell
        end run
        """, args: args)
        if out == "NONE" {
            return clock.result(a, ok: false, "No message is open or selected in Mail.", spoken: "Which email should I reply to? Open it first.")
        }
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        guard f.count >= 3, let rid = Int(f[0]) else { throw VectorError.other("reply: unexpected \(out)") }
        let recipients = f[2].components(separatedBy: ScriptRunner.recordSep).filter { !$0.isEmpty }
        guard recipientsOK(recipients) else {
            discardUnsavedReply(rid)
            return clock.result(a, ok: false, "Refused: reply recipients \(recipients) are not all @example.invalid; closed without saving.",
                                spoken: "I can't reply to that address.")
        }
        var subject = f[1]
        if !ownerMode(), let tag = subjectTag, !subject.contains(tag) { subject = "\(tag) \(subject)" }
        try script.run("""
        on run argv
            tell application "Mail"
                set r to outgoing message id (item 1 of argv as integer)
                set subject of r to (item 2 of argv)
                set content of r to (item 3 of argv)
            end tell
        end run
        """, args: [String(rid), subject, body])
        draftID = rid; draftSubject = subject; savedDraftID = nil
        return clock.result(a, ok: true, "Reply to \(recipients.joined(separator: ", ")) written (\"\(subject)\"), not saved yet: \(body)",
                            spoken: "Reply to \(recipients.first.map(MailGuard.address) ?? "them") written. Say send it, or tell me what to add.",
                            artifact: "mail-outgoing:\(rid)")
    }

    // MARK: Compose

    public enum ContactLookup: Equatable, Sendable {
        case found(name: String, address: String, others: Int)   // others: further addresses of the same person
        case ambiguous([String])                                  // several people match equally well
        case none
        case noAccess
    }

    /// "vector test at example dot invalid" -> "vector-test@example.invalid" style repair of a spoken address. nil = not an address.
    public static func spokenAddress(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !t.contains("@") {
            guard t.range(of: #" at [a-z0-9-]+( dot [a-z0-9-]+)+$"#, options: .regularExpression) != nil else { return nil }
            t = t.replacingOccurrences(of: " at ", with: "@")
        }
        t = t.replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " underscore ", with: "_")
            .replacingOccurrences(of: " dash ", with: "-").replacingOccurrences(of: " hyphen ", with: "-")
        if let l = t.lastIndex(of: "<"), let r = t.lastIndex(of: ">"), l < r { t = String(t[t.index(after: l)..<r]) }
        t = t.replacingOccurrences(of: " ", with: "")
        guard t.range(of: #"^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$"#, options: .regularExpression) != nil else { return nil }
        return t
    }

    /// Read-only Contacts search by name (given, family, nickname, organization). Never writes Contacts.
    public static func lookupContact(_ name: String) -> ContactLookup {
        let store = CNContactStore()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: break
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var granted = false
            store.requestAccess(for: .contacts) { ok, _ in granted = ok; sem.signal() }
            _ = sem.wait(timeout: .now() + 60)
            if !granted { return .noAccess }
        default: return .noAccess
        }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                    CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var people: [(name: String, emails: [String])] = []
        let req = CNContactFetchRequest(keysToFetch: keys)
        try? store.enumerateContacts(with: req) { c, _ in
            let emails = c.emailAddresses.map { String($0.value) }.filter { $0.contains("@") }
            guard !emails.isEmpty else { return }
            let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            for n in Set([full, c.nickname, c.organizationName].filter { !$0.isEmpty }) { people.append((n, emails)) }
        }
        let q = name.replacingOccurrences(of: #"(?i)^(my |the )"#, with: "", options: .regularExpression)
        switch NameMatch.resolve(q, in: people.map(\.name)) {
        case .match(let n):
            let hits = people.filter { $0.name == n }
            let emails = Array(Set(hits.flatMap(\.emails)))
            // Prefer the address listed first on the card.
            let first = hits.first?.emails.first ?? emails[0]
            return .found(name: n, address: first, others: emails.count - 1)
        case .ambiguous(let c): return .ambiguous(Array(Set(c)).sorted())
        case .none: return .none
        }
    }

    func compose(_ a: Action, to: String, subject: String, body: String, _ clock: Clock) throws -> ActionResult {
        let who = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !who.isEmpty else { return clock.result(a, ok: false, "No recipient given.", spoken: "Who should the email go to?") }
        var address: String, name = "", picked = ""
        if let addr = Self.spokenAddress(who) {
            address = addr
        } else {
            switch contactLookup(who) {
            case .found(let n, let addr, let others):
                address = addr; name = n
                picked = " I used \(n)'s address \(addr)" + (others > 0 ? " (they have \(others) more)." : ".")
            case .ambiguous(let c):
                return clock.result(a, ok: false, "Several contacts match \"\(who)\": \(c.prefix(4).joined(separator: ", ")).",
                                    spoken: "Which one: \(Self.orList(Array(c.prefix(3))))?")
            case .none:
                return clock.result(a, ok: false, "No contact called \"\(who)\" with an email address.",
                                    spoken: "I can't find an email address for \(who) in Contacts.")
            case .noAccess:
                return clock.result(a, ok: false, "Contacts access is off, so \"\(who)\" can't be looked up.",
                                    spoken: "I can't read Contacts. Allow Lara in Privacy, Contacts, or say the address.")
            }
        }
        guard recipientsOK([address]) else {
            return clock.result(a, ok: false, "Refused: safe mode writes only to @example.invalid addresses (\(name.isEmpty ? address : name + " <" + address + ">")).",
                                spoken: "In safe mode I can only write to test addresses.\(picked.isEmpty ? "" : " I found\(picked.dropFirst(7))")")
        }
        var subj = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if subj.isEmpty { subj = "Hello" }
        if !ownerMode(), let tag = subjectTag, !subj.contains(tag) { subj = "\(tag) \(subj)" }
        let out = try script.run("""
        on run argv
            tell application "Mail"
                set r to make new outgoing message with properties {subject:(item 1 of argv), content:(item 2 of argv), visible:true}
                tell r to make new to recipient at end of to recipients with properties {address:(item 3 of argv), name:(item 4 of argv)}
                activate
                set out to ((id of r) as text) & (ASCII character 31)
                repeat with x in (to recipients of r)
                    set out to out & (address of x) & (ASCII character 30)
                end repeat
                return out
            end tell
        end run
        """, args: [subj, body, address, name])
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        guard f.count >= 2, let rid = Int(f[0]) else { throw VectorError.other("compose: unexpected \(out)") }
        let recips = f[1].components(separatedBy: ScriptRunner.recordSep).filter { !$0.isEmpty }
        guard recipientsOK(recips) else {
            discardUnsavedReply(rid)
            return clock.result(a, ok: false, "Refused: recipients \(recips) not allowed; closed without saving.")
        }
        current = nil; draftID = rid; draftSubject = subj; savedDraftID = nil
        let label = name.isEmpty ? address : name
        return clock.result(a, ok: true, "Email to \(address) written (\"\(subj)\"), open in Mail, not sent: \(body)",
                            spoken: "Wrote an email to \(label) about \(subject.isEmpty ? "that" : subject).\(picked) It's open in Mail; say send it, or tell me what to add.",
                            artifact: "mail-outgoing:\(rid)")
    }

    static func orList(_ xs: [String]) -> String {
        xs.count <= 1 ? (xs.first ?? "") : xs.dropLast().joined(separator: ", ") + " or " + xs.last!
    }

    /// Add text at the end of the email being written (compose or reply), before any quoted original.
    func addText(_ a: Action, _ text: String, _ clock: Clock) throws -> ActionResult {
        guard let d = draftID else { return clock.result(a, ok: false, "No email is being written.", spoken: "There's no email open to add to.") }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return clock.result(a, ok: false, "Nothing to add.") }
        let out = try script.run("""
        on run argv
            tell application "Mail"
                set r to outgoing message id (item 1 of argv as integer)
                set c to content of r as text
                set content of r to c & return & return & (item 2 of argv)
                return content of r as text
            end tell
        end run
        """, args: [String(d), t])
        let ok = out.contains(t.prefix(40))
        if ok { savedDraftID = nil }
        return clock.result(a, ok: ok, ok ? "Added to the email: \(t)" : "Asked Mail to add the text but the email does not show it.",
                            spoken: ok ? "Added." : nil, artifact: "mail-outgoing:\(d)")
    }

    func attach(_ a: Action, _ path: String, _ clock: Clock) throws -> ActionResult {
        guard let d = draftID else { return clock.result(a, ok: false, "No reply is open: reply first, then attach.") }
        let url = Self.resolve(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return clock.result(a, ok: false, "No file at \(url.path).")
        }
        let out = try script.run("""
        on run argv
            set f to (POSIX file (item 2 of argv)) as alias
            tell application "Mail"
                set r to outgoing message id (item 1 of argv as integer)
                set n0 to count of attachments of content of r
                tell r to make new attachment with properties {file name:f} at after the last paragraph of content
                repeat 30 times
                    if (count of attachments of content of r) > n0 then exit repeat
                    delay 0.1
                end repeat
                return ((count of attachments of content of r) - n0) as text
            end tell
        end run
        """, args: [String(d), url.path])
        let added = Int(out) ?? 0
        if added > 0 { savedDraftID = nil }   // edited since the last save
        return clock.result(a, ok: added > 0, added > 0 ? "Attached \(url.lastPathComponent) to the reply."
                                                       : "Asked Mail to attach \(url.lastPathComponent) but no attachment appeared.",
                            spoken: added > 0 ? "Attached \(url.lastPathComponent)." : nil, artifact: url.path)
    }

    static func resolve(_ p: String) -> URL {
        let e = (p as NSString).expandingTildeInPath
        return e.hasPrefix("/") ? URL(fileURLWithPath: e)
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(e)
    }

    /// Highest message id among drafts with this exact subject (0 if none).
    func latestDraftID(subject: String) throws -> Int {
        let out = try script.run("""
        on run argv
            tell application "Mail"
                set ids to id of (messages of drafts mailbox whose subject is (item 1 of argv))
                set mx to 0
                repeat with i in ids
                    if (i as integer) > mx then set mx to (i as integer)
                end repeat
                return mx as text
            end tell
        end run
        """, args: [subject])
        return Int(out) ?? 0
    }

    func saveDraft(_ a: Action, _ clock: Clock, note: String?) throws -> ActionResult {
        guard let d = draftID, let subject = draftSubject else {
            return clock.result(a, ok: false, "No reply is open: nothing to save.")
        }
        let recips = try draftRecipients()
        guard recipientsOK(recips) else {
            return clock.result(a, ok: false, "Refused to save: recipients \(recips) are not all @example.invalid.")
        }
        let before = try latestDraftID(subject: subject)
        try script.run("on run argv\ntell application \"Mail\" to save (outgoing message id (item 1 of argv as integer))\nend run",
                       args: [String(d)])
        var found = 0
        let end = Date().addingTimeInterval(8)
        repeat {
            found = try latestDraftID(subject: subject)
            if found > before { break }
            Thread.sleep(forTimeInterval: 0.3)
        } while Date() < end
        let ok = found > before
        if ok { savedDraftID = found }
        let prefix = note.map { "Saved as a draft instead of sending: \($0). " } ?? ""
        return clock.result(a, ok: ok, ok ? prefix + "Draft \"\(subject)\" saved (draft id \(found))."
                                          : prefix + "Asked Mail to save \"\(subject)\" but no new draft appeared in Drafts.",
                            spoken: ok ? (note == nil ? "Saved as a draft." : "I saved it as a draft; safe mode never sends.") : nil,
                            artifact: ok ? "mail-draft:\(found)" : nil)
    }

    /// Owner mode: send the draft Vector wrote in this session (the safety gate already checked that the owner's own words
    /// asked to send). Safe mode: never sends; the draft is saved instead.
    func send(_ a: Action, _ clock: Clock) async throws -> ActionResult {
        guard draftID != nil else {
            return clock.result(a, ok: false, "No email written by Lara is open: nothing to send.", spoken: "There's no email I wrote to send.")
        }
        return ownerMode() ? try performSend(a, clock) : try saveDraft(a, clock, note: "safe mode never sends")
    }

    /// The one place Mail's `send` appears. Re-checks owner mode and the recipients itself.
    private func performSend(_ a: Action, _ clock: Clock) throws -> ActionResult {
        guard ownerMode(), let d = draftID else { return try saveDraft(a, clock, note: "safe mode never sends") }
        let recips = try draftRecipients()
        guard recipientsOK(recips) else {
            return clock.result(a, ok: false, "Refused to send: no valid recipient (\(recips)).")
        }
        try script.run("on run argv\ntell application \"Mail\" to send (outgoing message id (item 1 of argv as integer))\nend run",
                       args: [String(d)])
        draftID = nil
        return clock.result(a, ok: true, "Sent \"\(draftSubject ?? "")\" to \(recips.joined(separator: ", ")).",
                            spoken: "Sent to \(recips.first.map(MailGuard.address) ?? "them").")
    }

    // MARK: Test support

    public static let seedSubject = "[Vector test] Quarterly numbers"
    public static let seedSender = "vector-test@example.invalid"

    /// Make sure the seeded test message exists in a local "On My Mac" mailbox named "Assistant Test"
    /// (imported from an mbox written under `tmpDir`). Returns the scope that holds it.
    public static func seedTestMessage(tmpDir: URL) throws -> Scope {
        let s = ScriptRunner(timeout: 30)
        let find = """
        on run argv
            tell application "Mail"
                repeat with p in {"Import/Assistant Test", "Assistant Test"}
                    try
                        if (count of (messages of mailbox p whose subject is (item 1 of argv))) > 0 then return p as text
                    end try
                end repeat
                repeat with mb in (every mailbox)
                    if name of mb is "Assistant Test" then
                        set p to "Assistant Test"
                        try
                            set p to (name of container of mb) & "/Assistant Test"
                            get name of mailbox p
                        on error
                            set p to "Assistant Test"
                        end try
                        if (count of (messages of mailbox p whose subject is (item 1 of argv))) > 0 then return p
                    end if
                end repeat
                return ""
            end tell
        end run
        """
        if case let p = try s.run(find, args: [seedSubject]), !p.isEmpty { return .mailbox(path: p, account: nil) }
        let box = tmpDir.appendingPathComponent("mail-seed/Assistant Test.mbox")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let mbox = """
        From \(seedSender) Sat Dec 19 10:00:00 2026
        From: Vector Test Sender <\(seedSender)>
        To: Owner <owner@example.invalid>
        Subject: \(seedSubject)
        Date: Sat, 19 Dec 2026 10:00:00 -0800
        Message-ID: <vector-seed-1@example.invalid>
        MIME-Version: 1.0
        Content-Type: text/plain; charset=utf-8

        Hi,

        Could you send me the quarterly numbers before Friday?

        Thanks,
        Vector Test Sender


        """
        try mbox.write(to: box.appendingPathComponent("mbox"), atomically: true, encoding: .utf8)
        try s.run("on run argv\ntell application \"Mail\" to import Mail mailbox at (POSIX file (item 1 of argv))\nend run",
                  args: [box.path])
        for _ in 0..<20 {
            if case let p = try s.run(find, args: [seedSubject]), !p.isEmpty { return .mailbox(path: p, account: nil) }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw VectorError.other("seed message did not appear after import")
    }

    /// Close the reply window and the opened message window. Never deletes. Unsaved edits are saved only when
    /// the recipients still pass the @example.invalid check; an already saved draft is not saved twice.
    public func closeWindows() {
        if let d = draftID {
            let saveIt = savedDraftID == nil && ((try? draftRecipients()).map(MailGuard.recipientsAllowed) ?? false)
            _ = try? script.run("on run argv\ntell application \"Mail\" to close (outgoing message id (item 1 of argv as integer)) saving \(saveIt ? "yes" : "no")\nend run",
                                args: [String(d)])
        }
        if let c = current {
            _ = try? script.run("""
            on run argv
                tell application "Mail"
                    repeat with w in (every window whose name starts with (item 1 of argv))
                        close w
                    end repeat
                end tell
            end run
            """, args: [c.subject])
        }
        draftID = nil
    }
}
