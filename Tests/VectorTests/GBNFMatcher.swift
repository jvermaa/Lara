import Foundation

/// A small matcher for the GBNF subset the action grammar uses (literals, character classes,
/// rule references, groups, `|`, and the `?` `*` `+` suffixes). Test-only: checks that a text is in the grammar.
struct GBNFMatcher {
    indirect enum Node {
        case literal([Unicode.Scalar])
        case charClass(ranges: [(UInt32, UInt32)], negated: Bool)
        case rule(String)
        case seq([Node])
        case alt([Node])
        case optional(Node)
        case star(Node)
    }
    enum ParseError: Error { case bad(String) }

    private var rules: [String: Node] = [:]

    init(_ grammar: String) throws {
        for line in grammar.split(separator: "\n") {
            guard let r = line.range(of: " ::= ") else { throw ParseError.bad(String(line)) }
            var p = Parser(Array(String(line[r.upperBound...]).unicodeScalars))
            rules[String(line[..<r.lowerBound])] = try p.alternatives()
            guard p.atEnd else { throw ParseError.bad(String(line)) }
        }
        guard rules["root"] != nil else { throw ParseError.bad("no root") }
    }

    func matches(_ text: String) -> Bool {
        let s = Array(text.unicodeScalars)
        return ends(.rule("root"), s, 0).contains(s.count)
    }

    private func ends(_ n: Node, _ s: [Unicode.Scalar], _ i: Int) -> Set<Int> {
        switch n {
        case .literal(let l):
            return i + l.count <= s.count && Array(s[i..<i + l.count]) == l ? [i + l.count] : []
        case .charClass(let ranges, let negated):
            guard i < s.count else { return [] }
            let hit = ranges.contains { $0.0 <= s[i].value && s[i].value <= $0.1 }
            return hit != negated ? [i + 1] : []
        case .rule(let name):
            return rules[name].map { ends($0, s, i) } ?? []
        case .seq(let items):
            var at: Set<Int> = [i]
            for item in items {
                at = Set(at.flatMap { ends(item, s, $0) })
                if at.isEmpty { break }
            }
            return at
        case .alt(let options):
            return Set(options.flatMap { ends($0, s, i) })
        case .optional(let inner):
            return ends(inner, s, i).union([i])
        case .star(let inner):
            var all: Set<Int> = [i], frontier: Set<Int> = [i]
            while !frontier.isEmpty {
                frontier = Set(frontier.flatMap { ends(inner, s, $0) }).subtracting(all)
                all.formUnion(frontier)
            }
            return all
        }
    }

    private struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        init(_ s: [Unicode.Scalar]) { self.s = s }
        var atEnd: Bool { mutating get { skipSpace(); return i >= s.count } }
        mutating func skipSpace() { while i < s.count, s[i] == " " { i += 1 } }

        mutating func alternatives() throws -> Node {
            var options = [try sequence()]
            while true {
                skipSpace()
                guard i < s.count, s[i] == "|" else { break }
                i += 1
                options.append(try sequence())
            }
            return options.count == 1 ? options[0] : .alt(options)
        }

        mutating func sequence() throws -> Node {
            var items: [Node] = []
            while true {
                skipSpace()
                guard i < s.count, s[i] != "|", s[i] != ")" else { break }
                var item = try atom()
                while i < s.count, "?*+".unicodeScalars.contains(s[i]) {
                    switch s[i] {
                    case "?": item = .optional(item)
                    case "*": item = .star(item)
                    default: item = .seq([item, .star(item)])
                    }
                    i += 1
                }
                items.append(item)
            }
            return items.count == 1 ? items[0] : .seq(items)
        }

        mutating func escaped() throws -> UInt32 {
            i += 1                                              // the backslash
            guard i < s.count else { throw ParseError.bad("dangling escape") }
            let c = s[i]; i += 1
            switch c {
            case "n": return 10
            case "t": return 9
            case "r": return 13
            case "x":
                guard i + 2 <= s.count, let v = UInt32(String(String.UnicodeScalarView(s[i..<i + 2])), radix: 16) else {
                    throw ParseError.bad("bad \\x")
                }
                i += 2
                return v
            default: return c.value
            }
        }

        mutating func atom() throws -> Node {
            switch s[i] {
            case "\"":
                i += 1
                var out: [Unicode.Scalar] = []
                while i < s.count, s[i] != "\"" {
                    if s[i] == "\\" { out.append(Unicode.Scalar(try escaped())!) } else { out.append(s[i]); i += 1 }
                }
                guard i < s.count else { throw ParseError.bad("open literal") }
                i += 1
                return .literal(out)
            case "[":
                i += 1
                var negated = false
                if i < s.count, s[i] == "^" { negated = true; i += 1 }
                var ranges: [(UInt32, UInt32)] = []
                while i < s.count, s[i] != "]" {
                    let lo: UInt32
                    if s[i] == "\\" { lo = try escaped() } else { lo = s[i].value; i += 1 }
                    if i + 1 < s.count, s[i] == "-", s[i + 1] != "]" {
                        i += 1
                        let hi: UInt32
                        if s[i] == "\\" { hi = try escaped() } else { hi = s[i].value; i += 1 }
                        ranges.append((lo, hi))
                    } else { ranges.append((lo, lo)) }
                }
                guard i < s.count else { throw ParseError.bad("open class") }
                i += 1
                return .charClass(ranges: ranges, negated: negated)
            case "(":
                i += 1
                let inner = try alternatives()
                skipSpace()
                guard i < s.count, s[i] == ")" else { throw ParseError.bad("open group") }
                i += 1
                return inner
            default:
                var name = ""
                while i < s.count, s[i].properties.isAlphabetic || ("0"..."9").contains(s[i]) || s[i] == "-" {
                    name.unicodeScalars.append(s[i]); i += 1
                }
                guard !name.isEmpty else { throw ParseError.bad("unexpected \(s[i])") }
                return .rule(name)
            }
        }
    }
}
