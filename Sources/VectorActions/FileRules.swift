import Foundation

/// Default path rules (the safety module may plug in its own; these match the strict-mode brief).
public enum FileRules {
    static let secretNames = [".env", "credentials", "id_rsa", "id_ed25519", "id_ecdsa", ".pem", ".p12", ".key", ".keychain",
                              "keychain", ".netrc", ".npmrc", ".pgpass", "secret", "token"]
    static let secretDirs = ["/Library/", "/.ssh", "/.gnupg", "/.aws", "/Keychains", "/.config/gcloud", "/.kube", "/.docker"]

    /// Strict reads: under the home folder, never Library, key or cloud-credential folders or secret-looking files.
    public static func read(_ p: String) -> String? {
        let home = NSHomeDirectory()
        guard p == home || p.hasPrefix(home + "/") else { return "hard guard: reading only inside the home folder, not \(p)" }
        let rel = String(p.dropFirst(home.count))
        if secretDirs.contains(where: { rel.hasPrefix($0) || rel.contains($0 + "/") || rel.hasSuffix($0) }) || rel.hasPrefix("/Library") {
            return "hard guard: \(p) is in a private system or key folder"
        }
        let name = (p as NSString).lastPathComponent.lowercased()
        if secretNames.contains(where: name.contains) { return "hard guard: \(name) looks like it holds secrets" }
        return nil
    }

    /// Strict writes: only under app/tmp.
    public static func write(_ p: String, scratch: String) -> String? {
        guard !p.contains("/../"), p == scratch || p.hasPrefix(scratch + "/") else {
            return "hard guard: in safe mode files may only be changed inside vector/app/tmp, not \(p)"
        }
        return nil
    }

    /// Owner mode: anywhere in the home folder except ~/Library and key folders; never outside home.
    public static func ownerWrite(_ p: String) -> String? {
        let home = NSHomeDirectory()
        if p.hasPrefix("/Volumes/") { return nil }
        guard p.hasPrefix(home + "/") else { return "I only change files inside your home folder, not \(p)" }
        let rel = String(p.dropFirst(home.count))
        if rel.hasPrefix("/Library") || secretDirs.contains(where: { rel.hasPrefix($0) }) {
            return "\(p) is in a system or key folder; I won't change it"
        }
        return nil
    }
}
