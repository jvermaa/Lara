import Foundation
import AppKit
import ApplicationServices

/// Asking an app or Finder to show something, and checking on screen that it did.
enum FileOpening {
    /// After asking an app to open a file: wait until that app is in front with a window named after the file.
    static func confirmOpened(_ u: URL, appURL: URL?) async -> (Bool, String) {
        let appName = appURL?.deletingPathExtension().lastPathComponent ?? "its app"
        let stem = u.deletingPathExtension().lastPathComponent.lowercased()
        let end = Date().addingTimeInterval(4)
        var lastTitle = ""
        while Date() < end {
            if let front = NSWorkspace.shared.frontmostApplication {
                let ax = AXUIElementCreateApplication(front.processIdentifier)
                var w: CFTypeRef?, t: CFTypeRef?
                if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &w) == .success, let w,
                   AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t) == .success, let title = t as? String {
                    lastTitle = title
                    if title.lowercased().contains(stem) { return (true, "\(front.localizedName ?? appName) shows a window \"\(title)\"") }
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return (false, "\(appName) was asked to open it, but no window named \(u.lastPathComponent) appeared" + (lastTitle.isEmpty ? "" : " (front window: \"\(lastTitle)\")"))
    }

    /// Show a folder in Finder: the front Finder window goes there (so "go into" / "go back up" walk one window), else a
    /// new window. Works whatever app is in front; Finder comes forward.
    static func showFolder(_ u: URL) async -> Bool {
        let p = u.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let r = FinderQuery.osa("""
        tell application "Finder"
            if (count of Finder windows) > 0 then
                set target of front Finder window to (POSIX file "\(p)" as alias)
            else
                open (POSIX file "\(p)" as alias)
            end if
            activate
            return POSIX path of (target of front Finder window as alias)
        end tell
        """)
        func same(_ r: String?) -> Bool {
            guard let r else { return false }
            let a = URL(fileURLWithPath: r).standardizedFileURL.resolvingSymlinksInPath().path
            return a == u.standardizedFileURL.resolvingSymlinksInPath().path
        }
        if same(r) { return true }
        // Fallback: let macOS open it, then confirm Finder's front window really shows it.
        guard await MainActor.run(body: { NSWorkspace.shared.open(u) }) else { return false }
        for _ in 0..<15 {
            if same(FinderQuery.frontFolder()) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }
}
