import Foundation

/// Fuzzy text matching tuned for UI labels and OCR output.
public enum FuzzyMatch {
    /// Lowercase, strip diacritics, turn punctuation into spaces, collapse whitespace.
    public static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var out = ""
        var lastSpace = true
        for u in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(u) { out.unicodeScalars.append(u); lastSpace = false }
            else if !lastSpace { out.append(" "); lastSpace = true }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Compact form for edit distance: no spaces, common OCR confusions folded (1/i/| -> l, 0 -> o).
    static func compact(_ normalized: String) -> [Character] {
        normalized.compactMap { c -> Character? in
            switch c {
            case " ": return nil
            case "1", "i", "|": return "l"
            case "0": return "o"
            default: return c
            }
        }
    }

    public static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// 0...1 similarity between what was asked for and a candidate label.
    /// 1 = equal after normalising; containment of the whole query as words scores 0.75...1 by length ratio;
    /// otherwise an OCR-tolerant edit-distance ratio (also tried against the best same-length window of the candidate).
    public static func score(query: String, candidate: String) -> Double {
        let q = normalize(query), c = normalize(candidate)
        if q.isEmpty || c.isEmpty { return 0 }
        if q == c { return 1 }
        let qc = compact(q), cc = compact(c)
        if qc == cc { return 0.98 }
        var best = 0.0
        // Whole-word containment: "Wi Fi" inside "Wi Fi settings".
        if (" " + c + " ").contains(" " + q + " ") {
            best = 0.75 + 0.25 * Double(q.count) / Double(c.count)
        }
        // Edit distance on the whole string.
        let d = levenshtein(qc, cc)
        best = max(best, 1 - Double(d) / Double(max(qc.count, cc.count)))
        // Edit distance against a same-length window (query embedded in a longer OCR line with noise).
        if cc.count > qc.count, qc.count >= 4 {
            var bestWin = Int.max
            for start in 0...(cc.count - qc.count) {
                bestWin = min(bestWin, levenshtein(qc, Array(cc[start..<start + qc.count])))
                if bestWin == 0 { break }
            }
            let r = 1 - Double(bestWin) / Double(qc.count)
            best = max(best, r * (0.7 + 0.2 * Double(qc.count) / Double(cc.count)))
        }
        return best
    }

    /// Best candidate index and score, or nil if nothing reaches `threshold`.
    public static func best<T>(_ query: String, in items: [T], threshold: Double = 0.75,
                               label: (T) -> String) -> (index: Int, score: Double)? {
        var bestIdx = -1, bestScore = 0.0
        for (i, it) in items.enumerated() {
            let s = score(query: query, candidate: label(it))
            if s > bestScore { bestScore = s; bestIdx = i }
        }
        return bestIdx >= 0 && bestScore >= threshold ? (bestIdx, bestScore) : nil
    }
}
