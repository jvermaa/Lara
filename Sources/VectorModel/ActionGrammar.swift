import Foundation
import VectorCore

/// GBNF grammar that allows exactly one action in wire form: {"name":"press","arguments":{"ref":7}}
/// (no spaces, keys in a fixed order, optional keys last).
public enum ActionGrammar {
    /// Every action, any integer ref.
    public static let full: String = build()

    /// - refs: refs on screen now. nil = any integer; empty = no control can be named, so actions
    ///   that need a ref are left out.
    /// - allowed: restrict to these action names (nil = all). `no_match` is always kept.
    public static func build(refs: [Int]? = nil, allowed: Set<String>? = nil) -> String {
        let refSet = refs.map { Array(Set($0)).sorted() }
        let noRefs = refSet?.isEmpty == true
        var specs = ActionSpec.all.filter { allowed == nil || allowed!.contains($0.name) || $0.name == "no_match" }
        if noRefs { specs.removeAll { $0.needsRef } }
        if specs.isEmpty, let nm = ActionSpec.named("no_match") { specs = [nm] }

        var lines = ["root ::= " + specs.map { ruleName($0.name) }.joined(separator: " | ")]
        var usesRef = false, usesInt = false, usesString = false
        for spec in specs {
            var parts = [literal("{\"name\":\"\(spec.name)\",\"arguments\":{")]
            var first = true
            for arg in spec.args {
                if arg.kind == .ref && noRefs { continue }       // optional ref with nothing to point at
                let value: String
                switch arg.kind {
                case .string: value = "string"; usesString = true
                case .int: value = "int"; usesInt = true
                case .ref: value = "ref"; usesRef = true
                case .oneOf(let options): value = "(" + options.map { literal("\"\($0)\"") }.joined(separator: " | ") + ")"
                }
                let pair = literal((first ? "" : ",") + "\"\(arg.key)\":") + " " + value
                parts.append(arg.optional ? "(" + pair + ")?" : pair)
                if !arg.optional { first = false }
            }
            parts.append(Action.selfChecking.contains(spec.name) ? literal("}") + " " + "(" + literal(",\"final\":true") + ")? " + literal("}")
                                                                : literal("}}"))
            lines.append(ruleName(spec.name) + " ::= " + parts.joined(separator: " "))
        }
        if usesRef {
            if let r = refSet, !r.isEmpty {
                lines.append("ref ::= " + r.map { literal(String($0)) }.joined(separator: " | "))
            } else {
                lines.append("ref ::= int"); usesInt = true
            }
        }
        if usesInt { lines.append("int ::= [0-9] [0-9]? [0-9]? [0-9]?") }
        if usesString {
            lines.append(#"string ::= "\"" char* "\"""#)
            lines.append(#"char ::= [^"\\\x7F\x00-\x1F] | "\\" (["\\/bfnrt] | "u" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F])"#)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func ruleName(_ action: String) -> String { "a-" + action.replacingOccurrences(of: "_", with: "-") }

    /// A GBNF string literal for this exact text.
    static func literal(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
