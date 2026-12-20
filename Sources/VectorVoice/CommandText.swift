import Foundation

/// Normalises spoken/typed command text so that "Move my 3 PM meeting to 4." and
/// "move my three pm meeting to four" compare equal. Lowercase, no punctuation,
/// number words become digits, times become "<h> <mm> <am|pm>".
public enum CommandText {
    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let ordinals: [String: String] = [
        "first": "1st", "second": "2nd", "third": "3rd", "fourth": "4th", "fifth": "5th", "sixth": "6th",
        "seventh": "7th", "eighth": "8th", "ninth": "9th", "tenth": "10th", "eleventh": "11th", "twelfth": "12th",
    ]
    private static let replacements: [(String, String)] = [
        ("p.m.", " pm "), ("a.m.", " am "), ("%", " percent "), ("&", " and "), ("+", " plus "),
        ("o'clock", " "), ("o’clock", " "), ("’", "'"),
    ]

    public static func isNumberWord(_ w: String) -> Bool {
        units[w] != nil || tens[w] != nil || w == "hundred" || w == "thousand"
    }

    /// The normalised form, tokens separated by single spaces.
    public static func normalize(_ text: String) -> String {
        tokens(text).joined(separator: " ")
    }

    public static func tokens(_ text: String) -> [String] {
        var s = text.lowercased()
        for (a, b) in replacements { s = s.replacingOccurrences(of: a, with: b) }
        // "3:30" -> "3 30", "3pm" -> "3 pm", "10am" -> "10 am"
        s = s.replacingOccurrences(of: #"(\d):(\d)"#, with: "$1 $2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(\d)(am|pm)\b"#, with: "$1 $2", options: .regularExpression)
        // "1,000" -> "1000"
        s = s.replacingOccurrences(of: #"(\d),(\d{3})"#, with: "$1$2", options: .regularExpression)
        // Hyphens: "twenty-five" -> "twenty five", "wi-fi" -> "wifi"
        s = s.replacingOccurrences(of: #"([a-z]+)-([a-z]+)"#, with: "$1\u{1}$2", options: .regularExpression)
        var raw: [String] = []
        for piece in s.split(whereSeparator: { $0.isWhitespace }) {
            let parts = piece.split(separator: "\u{1}").map(String.init)
            if parts.count > 1 && parts.allSatisfy({ isNumberWord(clean($0)) }) {
                raw.append(contentsOf: parts)
            } else {
                raw.append(parts.joined())
            }
        }
        let words = raw.map(clean).filter { !$0.isEmpty }
        var out: [String] = []
        for w in combineNumbers(words) {
            switch w {
            case "noon": out += ["12", "pm"]          // read as times
            case "midnight": out += ["12", "am"]
            case "m" where (out.last == "a" || out.last == "p") && out.count >= 2
                && out[out.count - 2].allSatisfy(\.isNumber):
                out[out.count - 1] += "m"             // "3 p m" (spelled out) -> "3 pm"
            default: out.append(ordinals[w] ?? w)
            }
        }
        return out
    }

    /// Keep letters, digits and decimal points between digits; drop everything else (apostrophes too).
    private static func clean(_ w: String) -> String {
        var out = ""
        let chars = Array(w)
        for (i, c) in chars.enumerated() {
            if c.isLetter || c.isNumber { out.append(c) }
            else if c == ".", i > 0, i + 1 < chars.count, chars[i - 1].isNumber, chars[i + 1].isNumber { out.append(c) }
        }
        return out
    }

    /// "twenty five" -> "25", "one hundred twenty" -> "120", "four thirty" -> "4 30".
    private static func combineNumbers(_ words: [String]) -> [String] {
        var out: [String] = []
        var total = 0, current = 0
        var inNumber = false
        var lastWasUnit = false, lastWasTens = false
        func flush() {
            if inNumber { out.append(String(total + current)) }
            total = 0; current = 0; inNumber = false; lastWasUnit = false; lastWasTens = false
        }
        for w in words {
            if let u = units[w] {
                // "twenty five" continues; "three four" or "twenty twelve" starts a new number
                if inNumber && (lastWasUnit || (lastWasTens && (u >= 10 || u == 0))) { flush() }
                current += u; inNumber = true; lastWasUnit = true; lastWasTens = false
            } else if let t = tens[w] {
                // "four thirty" -> "4 30" (a time), "one hundred twenty" continues
                if inNumber && (lastWasUnit || lastWasTens) { flush() }
                current += t; inNumber = true; lastWasTens = true; lastWasUnit = false
            } else if w == "hundred" && inNumber {
                current = max(current, 1) * 100; lastWasUnit = false; lastWasTens = false
            } else if w == "thousand" && inNumber {
                total += max(current, 1) * 1000; current = 0; lastWasUnit = false; lastWasTens = false
            } else if w == "and" && inNumber && current >= 100 {
                continue                                  // "one hundred and five"
            } else {
                flush(); out.append(w)
            }
        }
        flush()
        return out
    }

    /// Word error rate of `hypothesis` against `reference`, both normalised first.
    public static func wordErrorRate(reference: String, hypothesis: String) -> Double {
        let r = tokens(reference), h = tokens(hypothesis)
        if r.isEmpty { return h.isEmpty ? 0 : 1 }
        var prev = Array(0...h.count)
        for i in 1...r.count {
            var cur = [i] + Array(repeating: 0, count: h.count)
            for j in stride(from: 1, through: h.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r[i - 1] == h[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return Double(prev[h.count]) / Double(r.count)
    }

    /// 1 - WER, floored at 0.
    public static func wordAccuracy(reference: String, hypothesis: String) -> Double {
        max(0, 1 - wordErrorRate(reference: reference, hypothesis: hypothesis))
    }

    /// True when the two texts are the same command after normalisation.
    public static func matches(_ a: String, _ b: String) -> Bool { normalize(a) == normalize(b) }
}
