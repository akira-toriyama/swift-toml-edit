// The value reader of the lossy projection: one value spelling in — an
// entry's `valueText`, comments already stripped — one `Toml.Value` out.
// `parseWithSpans` (so `parse`) and `Annotated.Entry.value` both read through
// it. The grammar it reads is at the head of Toml.swift.
//
// It reads the scalars as written, in two passes over the same array:
//   1. Strings. `lexScanQuoted`, the tiler's scanner, says where each one
//      ends, so the reader and the tiler cannot disagree about it. A string
//      outside the grammar refuses the whole value: a triple-quoted one, one
//      that does not close, one that holds a line break.
//   2. Structure, around those strings. An array or an inline table is split
//      at its top-level commas and each piece is read as one value. Nothing
//      is skipped: a piece that is not a value refuses the whole value.
//
// Line breaks:
//   • A value that spans lines is an array or an inline table.
//   • Inside an array a line break (LF or CRLF) is whitespace.
//   • An inline table has no line break of its own, around a key, a `=` or a
//     comma. It spans lines only through an array inside it, as in TOML.
//   • No string holds a line break. `lexScanQuoted` lets a `\` in a basic
//     string take the scalar after it, a line break included, and answers
//     that `"a\⏎b"` closes: the reader refuses a string with a "\n" in it.
//
// The keys of an inline table go through the functions that read the keys of a
// table body:
//   • `lexDottedPathStrict` holds the grammar. A key outside it refuses the
//     whole value.
//   • `splitDottedPath` names the parts. The escapes of a quoted key stay
//     literal.
//   • `write` sets the value. A dotted key nests, and the last write wins when
//     a key comes twice, or as both a value and a table.
//
// Leniency the family's configs have always had, kept as it is:
//   • Whitespace is Foundation's, wider than TOML's space and tab:
//     `.whitespacesAndNewlines` around the value, `.whitespaces` around a
//     piece of an array or an inline table and around an inline-table key.
//     Around the dots of a dotted key it is TOML's.
//   • An empty piece is skipped: `[1,,2]`, and a trailing comma in an array
//     or an inline table.
//   • A number is whatever `Int64(_:)` and `Double(_:)` take: `007`, `1.`.
//   • A lone CR in a string that is not a key is content when the value is on
//     one line, and refuses the value when it spans lines. `parse` has done
//     both since 3.0; neither is valid TOML.

import Foundation

extension Toml {

    /// A value spelling the projection does not read.
    struct UnreadableValue: Error {
        /// The value as `ParseError.message` quotes it: as written when its
        /// strings or its lines rule it out before the structure is read (a
        /// triple-quoted string; a value that spans lines and is neither an
        /// array nor an inline table, or holds a CR in a string), otherwise
        /// with each CRLF written as LF. The split is the one the 3.x messages
        /// had, except that 3.x quoted an inline table that spans lines as
        /// written.
        let spelling: String
    }

    /// Read `text`, an entry's `valueText`, as one value of the projection.
    static func readValue(_ text: String) throws(UnreadableValue) -> Value {
        try ValueReader(text).value()
    }
}

private struct ValueReader {

    private let a: [Unicode.Scalar]
    /// At the index of each opening quote, the index just past its closing
    /// quote; 0 everywhere else.
    ///
    /// Pass 2 reads it only at an opening quote: every range pass 2 walks
    /// starts and ends outside a string, and the walk steps over each string
    /// whole. A new range must keep to that. At a quote inside a string
    /// `pieces(of:)` and `firstEquals(in:)` would read the 0 and send the
    /// walk back to index 0.
    private let stringEnd: [Int]

    private static let space = CharacterSet.whitespaces
    private static let spaceAndNewlines = CharacterSet.whitespacesAndNewlines

    /// Pass 1: find the strings of `text`, or refuse it.
    init(_ text: String) throws(Toml.UnreadableValue) {
        let a = Array(text.unicodeScalars)
        var stringEnd = [Int](repeating: 0, count: a.count)
        var everyStringReads = true
        var crInString = false
        var i = 0
        while i < a.count {
            guard a[i] == "\"" || a[i] == "'" else { i += 1; continue }
            let (next, closed, multiline) = Toml.lexScanQuoted(a, i)
            guard !multiline else { throw Toml.UnreadableValue(spelling: text) }
            let string = a[i..<next]
            if string.contains("\r") { crInString = true }
            if closed && !string.contains("\n") { stringEnd[i] = next } else { everyStringReads = false }
            i = next
        }
        // `hasPrefix` on the text as given: whitespace other than space and
        // tab before the `[` or `{` of a value that spans lines refuses it too.
        if a.contains("\n") && (!(text.hasPrefix("[") || text.hasPrefix("{")) || crInString) {
            throw Toml.UnreadableValue(spelling: text)
        }
        guard everyStringReads else { throw Toml.UnreadableValue(spelling: Self.withLFLineEnds(a)) }
        self.a = a
        self.stringEnd = stringEnd
    }

    /// Pass 2: read the structure around the strings.
    func value() throws(Toml.UnreadableValue) -> Toml.Value {
        guard let value = read(trimmed(a.indices, of: Self.spaceAndNewlines)) else {
            throw Toml.UnreadableValue(spelling: Self.withLFLineEnds(a))
        }
        return value
    }

    /// The value that fills `r` exactly, or nil. `r` has no whitespace at
    /// its ends.
    private func read(_ r: Range<Int>) -> Toml.Value? {
        guard let first = a[r].first, let last = a[r].last else { return nil }
        switch first {
        case "\"", "'":
            // Two strings whose comma was forgotten (`"a" "b"`) also start and
            // end with a quote: the string that opens `r` must close at its end.
            guard stringEnd[r.lowerBound] == r.upperBound else { return nil }
            let body = a[(r.lowerBound + 1)..<(r.upperBound - 1)]
            return .string(first == "\"" ? Self.unescaped(body) : Self.string(body))
        case "[":
            guard last == "]" else { return nil }
            var elements: [Toml.Value] = []
            for piece in pieces(of: (r.lowerBound + 1)..<(r.upperBound - 1)) {
                let element = trimmed(piece, of: Self.space, lineBreaks: true)
                if element.isEmpty { continue }
                guard let value = read(element) else { return nil }
                elements.append(value)
            }
            return .array(elements)
        case "{":
            guard last == "}" else { return nil }
            var table: [String: Toml.Value] = [:]
            for piece in pieces(of: (r.lowerBound + 1)..<(r.upperBound - 1)) {
                let entry = trimmed(piece, of: Self.space)
                if entry.isEmpty { continue }
                guard let eq = firstEquals(in: entry),
                      let path = keyPath(trimmed(entry.lowerBound..<eq, of: Self.space)),
                      let value = read(trimmed((eq + 1)..<entry.upperBound, of: Self.space))
                else { return nil }
                Toml.write(&table, path: path, value: value)
            }
            return .table(table)
        default:
            let raw = Self.string(a[r])
            if raw == "true" { return .bool(true) }
            if raw == "false" { return .bool(false) }
            if raw.hasPrefix("0x"), let i = Int64(raw.dropFirst(2), radix: 16) {
                return .int(i)
            }
            if let i = Int64(raw) { return .int(i) }
            // `Double(_:)` ignores a NUL and all that follows it, a line break
            // included.
            if !raw.utf8.contains(0), let d = Double(raw) { return .double(d) }
            return nil
        }
    }

    /// The path the inline-table key in `r` names, or nil if `r` is not a TOML
    /// key.
    private func keyPath(_ r: Range<Int>) -> [String]? {
        let key = Self.string(a[r])
        guard (try? Toml.lexDottedPathStrict(key, line: 0)) != nil else { return nil }
        return Toml.splitDottedPath(key)
    }

    /// Split `r`, the inside of an array or an inline table, at its commas:
    /// the ones outside a string and outside a nested `[…]` / `{…}`.
    private func pieces(of r: Range<Int>) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = r.lowerBound, depth = 0
        var i = r.lowerBound
        while i < r.upperBound {
            switch a[i] {
            case "\"", "'":
                i = stringEnd[i]
                continue
            case "[", "{": depth += 1
            case "]", "}": depth -= 1
            case "," where depth == 0:
                out.append(start..<i)
                start = i + 1
            default: break
            }
            i += 1
        }
        out.append(start..<r.upperBound)
        return out
    }

    /// The first `=` of `r` outside a string.
    private func firstEquals(in r: Range<Int>) -> Int? {
        var i = r.lowerBound
        while i < r.upperBound {
            switch a[i] {
            case "\"", "'": i = stringEnd[i]
            case "=": return i
            default: i += 1
            }
        }
        return nil
    }

    /// `r` without the scalars of `set` at its two ends, and without the
    /// line breaks there if `lineBreaks`: an LF, or a CR and the LF after it.
    private func trimmed(_ r: Range<Int>, of set: CharacterSet,
                         lineBreaks: Bool = false) -> Range<Int> {
        var lo = r.lowerBound, hi = r.upperBound
        while lo < hi {
            if set.contains(a[lo]) { lo += 1 }
            else if lineBreaks, a[lo] == "\n" { lo += 1 }
            else if lineBreaks, a[lo] == "\r", lo + 1 < hi, a[lo + 1] == "\n" { lo += 2 }
            else { break }
        }
        while lo < hi {
            if set.contains(a[hi - 1]) { hi -= 1 }
            else if lineBreaks, a[hi - 1] == "\n" {
                hi -= 1
                if lo < hi, a[hi - 1] == "\r" { hi -= 1 }
            } else { break }
        }
        return lo..<hi
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        String(String.UnicodeScalarView(scalars))
    }

    /// The content of a basic string: `\n` and `\t` are decoded, and any
    /// other escaped scalar stands for itself (`\"`, `\\`, and an unknown
    /// `\x` as `x`). This is the union of what the consumers' former per-app
    /// parsers accepted, so no existing config changes meaning.
    private static func unescaped(_ body: ArraySlice<Unicode.Scalar>) -> String {
        var out = String.UnicodeScalarView()
        var it = body.makeIterator()
        while let c = it.next() {
            if c == "\\", let n = it.next() {
                switch n {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default:  out.append(n)
                }
            } else {
                out.append(c)
            }
        }
        return String(out)
    }

    /// `a` as a string, each CRLF written as LF.
    private static func withLFLineEnds(_ a: [Unicode.Scalar]) -> String {
        var out = String.UnicodeScalarView()
        for (i, c) in a.enumerated()
        where !(c == "\r" && i + 1 < a.count && a[i + 1] == "\n") {
            out.append(c)
        }
        return String(out)
    }
}
