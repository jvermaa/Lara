import Foundation
import AppKit
import VectorCore

public enum BrowserKind: String, Codable, Sendable, CaseIterable {
    case safari, chrome

    public var appName: String { self == .safari ? "Safari" : "Google Chrome" }
    public var bundleID: String { self == .safari ? "com.apple.Safari" : "com.google.Chrome" }

    /// Safari or Chrome if one of them is the frontmost app, else nil.
    public static func frontmost() -> BrowserKind? {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return nil }
        return allCases.first { $0.bundleID == id }
    }

    /// AppleScript handler: `runjs(js)` evaluates in the front window's active tab and returns the result as text.
    /// `winjs(id, js)` is the same for the window with that id (used by tests that own a window).
    var handlerSource: String {
        switch self {
        case .safari:
            return """
            on runjs(js, secs)
              with timeout of secs seconds
                tell application "Safari" to return (do JavaScript js in current tab of front window)
              end timeout
            end runjs
            on winjs(wid, js, secs)
              with timeout of secs seconds
                tell application "Safari" to return (do JavaScript js in current tab of window id wid)
              end timeout
            end winjs
            on bounds_(wid, secs)
              with timeout of secs seconds
                tell application "Safari"
                  if wid is 0 then
                    set b to bounds of front window
                  else
                    set b to bounds of window id wid
                  end if
                  set AppleScript's text item delimiters to ","
                  return b as text
                end tell
              end timeout
            end bounds_
            on tabinfo_(secs)
              with timeout of secs seconds
                tell application "Safari"
                  try
                    set t to current tab of front window
                  on error
                    return ""
                  end try
                  set u to URL of t
                  if u is missing value then set u to ""
                  set n to name of t
                  if n is missing value then set n to ""
                  return u & (character id 10) & n
                end tell
              end timeout
            end tabinfo_
            on tabs_(secs)
              with timeout of secs seconds
                tell application "Safari"
                  try
                    set ci to index of current tab of front window
                  on error
                    return ""
                  end try
                  set out to (ci as text) & (character id 10)
                  set i to 0
                  repeat with t in tabs of front window
                    set i to i + 1
                    set u to URL of t
                    if u is missing value then set u to ""
                    set n to name of t
                    if n is missing value then set n to ""
                    set out to out & (i as text) & (character id 9) & n & (character id 9) & u & (character id 10)
                  end repeat
                  return out
                end tell
              end timeout
            end tabs_
            on settab_(i, secs)
              with timeout of secs seconds
                tell application "Safari" to tell front window to set current tab to tab i
              end timeout
              return "ok"
            end settab_
            on closetab_(i, secs)
              with timeout of secs seconds
                tell application "Safari" to close tab i of front window
              end timeout
              return "ok"
            end closetab_
            on newtab_(u, secs)
              with timeout of secs seconds
                tell application "Safari"
                  if (count of documents) is 0 then
                    if u is "" then
                      make new document
                    else
                      make new document with properties {URL:u}
                    end if
                  else
                    tell front window
                      if u is "" then
                        set current tab to (make new tab)
                      else
                        set current tab to (make new tab with properties {URL:u})
                      end if
                    end tell
                  end if
                end tell
              end timeout
              return "ok"
            end newtab_
            on seturl_(u, secs)
              with timeout of secs seconds
                tell application "Safari"
                  if (count of documents) is 0 then
                    make new document with properties {URL:u}
                  else
                    set URL of current tab of front window to u
                  end if
                end tell
              end timeout
              return "ok"
            end seturl_
            on loading_(secs)
              return "unknown"
            end loading_
            """
        case .chrome:
            return """
            on runjs(js, secs)
              with timeout of secs seconds
                tell application "Google Chrome" to return (execute active tab of front window javascript js)
              end timeout
            end runjs
            on winjs(wid, js, secs)
              with timeout of secs seconds
                tell application "Google Chrome" to return (execute active tab of window id wid javascript js)
              end timeout
            end winjs
            on bounds_(wid, secs)
              with timeout of secs seconds
                tell application "Google Chrome"
                  if wid is 0 then
                    set b to bounds of front window
                  else
                    set b to bounds of window id wid
                  end if
                  set AppleScript's text item delimiters to ","
                  return b as text
                end tell
              end timeout
            end bounds_
            on tabinfo_(secs)
              with timeout of secs seconds
                tell application "Google Chrome"
                  try
                    set t to active tab of front window
                  on error
                    return ""
                  end try
                  set u to URL of t
                  if u is missing value then set u to ""
                  set n to title of t
                  if n is missing value then set n to ""
                  return u & (character id 10) & n
                end tell
              end timeout
            end tabinfo_
            on tabs_(secs)
              with timeout of secs seconds
                tell application "Google Chrome"
                  try
                    set ci to active tab index of front window
                  on error
                    return ""
                  end try
                  set out to (ci as text) & (character id 10)
                  set i to 0
                  repeat with t in tabs of front window
                    set i to i + 1
                    set u to URL of t
                    if u is missing value then set u to ""
                    set n to title of t
                    if n is missing value then set n to ""
                    set out to out & (i as text) & (character id 9) & n & (character id 9) & u & (character id 10)
                  end repeat
                  return out
                end tell
              end timeout
            end tabs_
            on settab_(i, secs)
              with timeout of secs seconds
                tell application "Google Chrome" to set active tab index of front window to i
              end timeout
              return "ok"
            end settab_
            on closetab_(i, secs)
              with timeout of secs seconds
                tell application "Google Chrome" to close tab i of front window
              end timeout
              return "ok"
            end closetab_
            on newtab_(u, secs)
              with timeout of secs seconds
                tell application "Google Chrome"
                  if (count of windows) is 0 then
                    make new window
                    if u is not "" then set URL of active tab of front window to u
                  else
                    tell front window
                      if u is "" then
                        make new tab
                      else
                        make new tab with properties {URL:u}
                      end if
                    end tell
                  end if
                end tell
              end timeout
              return "ok"
            end newtab_
            on seturl_(u, secs)
              with timeout of secs seconds
                tell application "Google Chrome"
                  if (count of windows) is 0 then make new window
                  set URL of active tab of front window to u
                end tell
              end timeout
              return "ok"
            end seturl_
            on loading_(secs)
              with timeout of secs seconds
                tell application "Google Chrome" to return (loading of active tab of front window) as text
              end timeout
            end loading_
            """
        }
    }
}

/// Runs one JavaScript string in the browser through Apple Events. The script is passed as a handler parameter
/// (never spliced into AppleScript source), so page-derived or model-derived text cannot break out of the string.
public protocol BrowserScriptRunner: AnyObject {
    var kind: BrowserKind { get }
    /// Evaluate `js` in the active tab of the front window. Returns the script's string result.
    func run(js: String, timeout: TimeInterval) async throws -> String
    /// Front window bounds as (left, top, right, bottom) in global top-left coordinates.
    func windowBounds() async throws -> CGRect
}

public final class AppleEventScriptRunner: BrowserScriptRunner, @unchecked Sendable {
    public let kind: BrowserKind
    /// If set, scripts run in the window with this id instead of the front window.
    public var windowID: Int?
    /// Answers instead of the browser when set (tests): handler name and its arguments as text.
    package var stub: ((_ handler: String, _ args: [String]) throws -> String)?
    /// No Apple event is ever waited on longer than this, whatever the caller asks for (seconds).
    public static let maxHardStop: TimeInterval = 5
    /// After this many abandoned (never returned) calls are still stuck, new calls fail at once instead of piling up threads.
    public static let maxStuck = 2
    private let lock = NSLock()
    private var stuck = 0

    public init(kind: BrowserKind, windowID: Int? = nil) {
        self.kind = kind
        self.windowID = windowID
    }

    /// Number of abandoned calls whose threads are still waiting on the browser.
    public var stuckCalls: Int { lock.lock(); defer { lock.unlock() }; return stuck }

    public func run(js: String, timeout: TimeInterval = 2) async throws -> String {
        let t = Self.clamp(timeout)
        if let wid = windowID {
            return try await send("winjs", [.init(int32: Int32(wid)), .init(string: js), .init(int32: Int32(t.rounded(.up)))], hardStop: t)
        }
        return try await send("runjs", [.init(string: js), .init(int32: Int32(t.rounded(.up)))], hardStop: t)
    }

    public func windowBounds() async throws -> CGRect {
        let text = try await send("bounds_", [.init(int32: Int32(windowID ?? 0)), .init(int32: 2)], hardStop: 1.5)
        let n = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard n.count == 4 else { throw VectorError.other("bad bounds: \(text)") }
        return CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1])
    }

    /// Call one of the tab handlers (tabinfo_, tabs_, settab_, closetab_, newtab_, seturl_, loading_) with the same
    /// hard stop and watchdog as `run`. Arguments are Strings or Ints, passed as Apple-event parameters (never spliced
    /// into the source); the trailing seconds parameter is added here.
    public func handler(_ name: String, _ args: [Any] = [], timeout: TimeInterval = 2) async throws -> String {
        let t = Self.clamp(timeout)
        var params: [NSAppleEventDescriptor] = args.map {
            if let i = $0 as? Int { return NSAppleEventDescriptor(int32: Int32(clamping: i)) }
            return NSAppleEventDescriptor(string: "\($0)")
        }
        params.append(NSAppleEventDescriptor(int32: Int32(t.rounded(.up))))
        return try await send(name, params, hardStop: t)
    }

    private func bump(_ d: Int) { lock.lock(); stuck += d; lock.unlock() }

    private static func clamp(_ t: TimeInterval) -> TimeInterval { min(max(t, 1), maxHardStop) }

    /// One Apple event with a hard stop. Each call gets its own thread and its own NSAppleScript instance, so a call
    /// that never returns blocks nobody: the caller is released by a watchdog after `hardStop` seconds, and the
    /// abandoned thread is only counted (later calls fail fast once `maxStuck` of them are stuck).
    private func send(_ handler: String, _ params: [NSAppleEventDescriptor], hardStop: TimeInterval) async throws -> String {
        if let stub { return try stub(handler, params.map { $0.stringValue ?? "" }) }
        if stuckCalls >= Self.maxStuck { throw VectorError.timeout("\(kind.appName) is not answering (\(stuckCalls) Apple events stuck)") }
        let kind = self.kind
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            let once = Once()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let r: Result<String, Error>
                do { r = .success(try Self.call(kind, handler, params, secs: hardStop)) } catch { r = .failure(error) }
                if once.fire() { cont.resume(with: r) }
                else { bump(-1) }   // came back after being abandoned
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + hardStop + 0.5) { [self] in
                if once.fire() {
                    bump(1)
                    cont.resume(throwing: VectorError.timeout("\(kind.appName) did not answer in \(String(format: "%.1f", hardStop + 0.5)) s"))
                }
            }
        }
    }

    private static func call(_ kind: BrowserKind, _ handler: String, _ params: [NSAppleEventDescriptor], secs: TimeInterval) throws -> String {
        guard let script = NSAppleScript(source: kind.handlerSource) else { throw VectorError.other("AppleScript source rejected") }
        var err: NSDictionary?
        guard script.compileAndReturnError(&err) else {
            throw VectorError.other("AppleScript compile failed: \(err?[NSAppleScript.errorMessage] ?? "?")")
        }
        let list = NSAppleEventDescriptor.list()
        for (i, p) in params.enumerated() { list.insert(p, at: i + 1) }
        let ev = NSAppleEventDescriptor(eventClass: fourCC("ascr"), eventID: fourCC("psbr"),
                                        targetDescriptor: NSAppleEventDescriptor.currentProcess(),
                                        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        ev.setParam(NSAppleEventDescriptor(string: handler), forKeyword: fourCC("snam"))
        ev.setParam(list, forKeyword: AEKeyword(keyDirectObject))
        // Apple event timeout attribute (ticks of 1/60 s) as well as AppleScript's own `with timeout`.
        ev.setAttribute(NSAppleEventDescriptor(int32: Int32(max(1, secs.rounded(.up)) * 60)), forKeyword: fourCC("timo"))
        let out = script.executeAppleEvent(ev, error: &err)
        if let err {
            let num = (err[NSAppleScript.errorNumber] as? Int) ?? 0
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "unknown error"
            if num == -1743 || num == -1744 { throw VectorError.permission("Automation for \(kind.appName) is not allowed: \(msg)") }
            if num == -1712 { throw VectorError.timeout("\(kind.appName): Apple Event timed out") }
            if num == -600 { throw VectorError.other("\(kind.appName) is not running") }
            throw VectorError.other("\(kind.appName) script error \(num): \(msg)")
        }
        return out.stringValue ?? ""
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func fire() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

private func fourCC(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
