import Foundation

/// Asks the user a yes/no question. The app shell plugs in a dialog or voice confirmer; the CLI uses `Confirmers.cli`.
public typealias Confirmer = @Sendable (_ prompt: String) async -> Bool

public enum Confirmers {
    public static let alwaysDeny: Confirmer = { _ in false }
    public static let alwaysAllow: Confirmer = { _ in true }

    /// Test mode: `VECTOR_CONFIRM=deny|allow` (also yes/no/1/0). Returns nil when unset or unrecognised.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Confirmer? {
        switch env["VECTOR_CONFIRM"]?.lowercased() {
        case "deny", "no", "0", "false": return alwaysDeny
        case "allow", "yes", "1", "true": return alwaysAllow
        default: return nil
        }
    }

    /// "y", "yes", "yeah", "yep", "ok", "sure" (any case) is yes; everything else, including empty, is no.
    public static func isYes(_ answer: String?) -> Bool {
        guard let a = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["y", "yes", "yeah", "yep", "ok", "okay", "sure"].contains(a)
    }

    /// Prints `prompt [y/N]` to `output`, waits up to `timeout` seconds for a line on `inputFD`. Timeout, EOF or
    /// anything but yes denies.
    public static func cli(timeout: TimeInterval = 30, inputFD: Int32 = STDIN_FILENO,
                           output: FileHandle = .standardError) -> Confirmer {
        return { prompt in
            output.write(Data("\(prompt) [y/N] ".utf8))
            return await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let line = readLine(fd: inputFD, timeout: timeout)
                    if line == nil { output.write(Data("(no answer: denied)\n".utf8)) }
                    cont.resume(returning: isYes(line))
                }
            }
        }
    }

    /// Read one line from a file descriptor, giving up after `timeout` seconds. nil on timeout/EOF/error.
    static func readLine(fd: Int32, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8]()
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, Int32(min(remaining * 1000, Double(Int32.max))))
            if r == 0 { return nil }
            if r < 0 { if errno == EINTR { continue }; return nil }
            var byte: UInt8 = 0
            let n = read(fd, &byte, 1)
            if n <= 0 { return buffer.isEmpty ? nil : String(decoding: buffer, as: UTF8.self) }
            if byte == UInt8(ascii: "\n") { return String(decoding: buffer, as: UTF8.self) }
            buffer.append(byte)
            if buffer.count > 4096 { return String(decoding: buffer, as: UTF8.self) }
        }
    }
}
