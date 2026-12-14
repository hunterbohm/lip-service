import Foundation

/// Pairs the words two transcripts share, in order, so the words between pairs can be read as replacements.
///
/// Short inputs get one longest common subsequence, exactly as before. Long recordings never build the full
/// table: shared opening and closing words are paired first, then words that occur once on each side and keep
/// their order, and only the small gaps between those get the exact table. A large gap with no such word is
/// paired near its diagonal. A gap that still does not fit, or work past a budget linear in the word counts, is
/// left unpaired, which every caller reads as "keep what was heard".
enum WordAlignment {
    /// Largest table, in cells, built in one piece. Two 2000-word texts fit, the old limit of the correction policy.
    static let exactCells = 2001 * 2001
    /// Largest table built for one gap of a long text.
    static let gapCells = 250_000

    /// Index pairs of shared words, ascending on both sides. Words match when their keys are equal; an empty key
    /// matches another empty key only when `emptyMatches`.
    static func commonWords(_ a: [String], _ b: [String], emptyMatches: Bool) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var ids: [String: Int] = [:]
        func id(_ key: String, empty: Int) -> Int {
            if key.isEmpty, !emptyMatches { return empty }
            if let known = ids[key] { return known }
            ids[key] = ids.count
            return ids.count - 1
        }
        // Empty keys get -1 on one side and -2 on the other, so they never pair when they must not.
        let x = a.map { id($0, empty: -1) }, y = b.map { id($0, empty: -2) }
        if (x.count + 1) * (y.count + 1) <= exactCells {
            return longestCommon(x, 0..<x.count, y, 0..<y.count)
        }
        return anchored(x, y)
    }

    /// One longest common subsequence of two ranges, with absolute indices. Ties prefer skipping a word of `x`.
    static func longestCommon(_ x: [Int], _ ra: Range<Int>, _ y: [Int], _ rb: Range<Int>) -> [(Int, Int)] {
        let (n, m) = (ra.count, rb.count)
        guard n > 0, m > 0 else { return [] }
        let (a0, b0, width) = (ra.lowerBound, rb.lowerBound, m + 1)
        var lengths = [Int32](repeating: 0, count: (n + 1) * width)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lengths[i * width + j] = x[a0 + i] == y[b0 + j]
                    ? lengths[(i + 1) * width + j + 1] + 1
                    : max(lengths[(i + 1) * width + j], lengths[i * width + j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var (i, j) = (0, 0)
        while i < n, j < m {
            if x[a0 + i] == y[b0 + j] {
                pairs.append((a0 + i, b0 + j))
                (i, j) = (i + 1, j + 1)
            } else if lengths[(i + 1) * width + j] >= lengths[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    /// Alignment for texts too long for one table. Work is bounded by a budget linear in the word counts.
    static func anchored(_ x: [Int], _ y: [Int]) -> [(Int, Int)] {
        var pairs: [(Int, Int)] = []
        var budget = 64 * (x.count + y.count) + 4 * gapCells
        var gaps = [(0..<x.count, 0..<y.count)]
        while let gap = gaps.popLast() {
            var (aLow, aHigh, bLow, bHigh) = (gap.0.lowerBound, gap.0.upperBound, gap.1.lowerBound, gap.1.upperBound)
            while aLow < aHigh, bLow < bHigh, x[aLow] == y[bLow] {
                pairs.append((aLow, bLow))
                (aLow, bLow) = (aLow + 1, bLow + 1)
            }
            while aLow < aHigh, bLow < bHigh, x[aHigh - 1] == y[bHigh - 1] {
                (aHigh, bHigh) = (aHigh - 1, bHigh - 1)
                pairs.append((aHigh, bHigh))
            }
            let (ra, rb) = (aLow..<aHigh, bLow..<bHigh)
            guard !ra.isEmpty, !rb.isEmpty else { continue }
            let cells = ra.count * rb.count
            if cells <= gapCells {
                guard budget >= cells else { continue }
                budget -= cells
                pairs += longestCommon(x, ra, y, rb)
                continue
            }
            guard budget >= ra.count + rb.count else { continue }
            budget -= ra.count + rb.count
            let anchors = uniqueAnchors(x, ra, y, rb)
            if anchors.isEmpty {
                // No word is rare enough to anchor on, as in a long stretch of repeated words: pair it near its
                // diagonal, if that fits.
                let bandCells = ra.count * (abs(ra.count - rb.count) + 2 * bandSlack + 2)
                guard bandCells <= exactCells, budget >= bandCells else { continue }
                budget -= bandCells
                pairs += banded(x, ra, y, rb)
                continue
            }
            var previous = (ra.lowerBound, rb.lowerBound)
            for anchor in anchors {
                gaps.append((previous.0..<anchor.0, previous.1..<anchor.1))
                previous = (anchor.0 + 1, anchor.1 + 1)
            }
            gaps.append((previous.0..<ra.upperBound, previous.1..<rb.upperBound))
            pairs += anchors
        }
        return pairs.sorted { $0.0 < $1.0 }
    }

    /// How far, in words, a banded pairing may stray from the diagonal beyond the ranges' difference in length.
    static let bandSlack = 64

    /// A longest common subsequence among pairings that stay within `bandSlack` of the diagonal, with absolute
    /// indices. Row `i` covers columns `i + low - bandSlack` through `i + high + bandSlack`, plus the end column.
    static func banded(_ x: [Int], _ ra: Range<Int>, _ y: [Int], _ rb: Range<Int>) -> [(Int, Int)] {
        let (n, m) = (ra.count, rb.count)
        guard n > 0, m > 0 else { return [] }
        let (a0, b0) = (ra.lowerBound, rb.lowerBound)
        let shift = min(0, m - n) - bandSlack
        let width = abs(m - n) + 2 * bandSlack + 2
        var lengths = [Int32](repeating: 0, count: n * width)
        // Ends of the table count 0. A cell outside the band counts -1, so no path leaves it.
        func value(_ i: Int, _ j: Int) -> Int32 {
            if i == n || j == m { return 0 }
            let column = j - (i + shift)
            return column >= 0 && column < width ? lengths[i * width + column] : -1
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: min(m - 1, i + shift + width - 1), through: max(0, i + shift), by: -1) {
                lengths[i * width + j - (i + shift)] = x[a0 + i] == y[b0 + j]
                    ? value(i + 1, j + 1) + 1
                    : max(value(i + 1, j), value(i, j + 1))
            }
        }
        var pairs: [(Int, Int)] = []
        var (i, j) = (0, 0)
        while i < n, j < m {
            if x[a0 + i] == y[b0 + j] {
                pairs.append((a0 + i, b0 + j))
                (i, j) = (i + 1, j + 1)
            } else if value(i + 1, j) >= value(i, j + 1) {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    /// Words that occur exactly once in each range, the longest run of them whose order agrees on both sides.
    static func uniqueAnchors(_ x: [Int], _ ra: Range<Int>, _ y: [Int], _ rb: Range<Int>) -> [(Int, Int)] {
        var inA: [Int: (count: Int, index: Int)] = [:], inB: [Int: (count: Int, index: Int)] = [:]
        for i in ra { inA[x[i], default: (0, i)].count += 1 }
        for j in rb { inB[y[j], default: (0, j)].count += 1 }
        var candidates: [(Int, Int)] = []
        for i in ra where inA[x[i]]?.count == 1 {
            if let match = inB[x[i]], match.count == 1 { candidates.append((i, match.index)) }
        }
        // Longest increasing run of the `y` indices (patience sorting).
        var tails: [Int] = [], previous = [Int](repeating: -1, count: candidates.count)
        for (k, candidate) in candidates.enumerated() {
            var (low, high) = (0, tails.count)
            while low < high {
                let middle = (low + high) / 2
                if candidates[tails[middle]].1 < candidate.1 { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[k] = tails[low - 1] }
            if low == tails.count { tails.append(k) } else { tails[low] = k }
        }
        var run: [(Int, Int)] = []
        var k = tails.last ?? -1
        while k >= 0 {
            run.append(candidates[k])
            k = previous[k]
        }
        return run.reversed()
    }
}
