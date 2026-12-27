// The config-oriented, LOSSY READ projection: the value-only read path the
// swift app family uses for config, where a plain tree of values is wanted,
// not a format-preserving document. Full TOML 1.0 (both directions) lives in
// the sibling files listed at the bottom.
//
//   • `parse(_:) throws -> [String: Value]`      — NESTED, STRICT: dotted keys
//     collapse, `[[a.b]]` nests, every AoT row is a `Row` carrying the
//     `SourceSpan` of its header for warning attribution (Span.swift).
//   • `parseWithSpans(_:) throws -> SpannedTree` — `parse`'s tree plus
//     per-entry / per-header line+column spans (ParseWithSpans.swift). It is
//     the ONE engine: `parse` returns its `.tree`.
//
// The engine rides the lossless tiler (conformance-grade headers / keys) and
// reads every value through ONE value reader (ValueReader.swift), the same
// one behind `Annotated.Entry.value`, so the tree and the DOM can never
// disagree about what a value means.
//
// Grammar boundary of this projection: inline tables with no line break of
// their own (an array inside one may span lines), whose keys read like the
// keys of a table body (a dotted key nests, a key outside TOML's key grammar
// throws, the escapes of a quoted key stay literal); single- AND
// multi-line arrays (inline `#` comments inside tolerated, trailing comma
// and empty `[]` accepted); basic strings with exactly the escapes
// `\" \\ \n \t` (an unknown `\x` yields `x`); literal strings verbatim;
// Int64 decimal and `0x` hex; Double; bool. Int is tried before float so a
// bare `2` stays `.int` — the int-vs-double distinction is load-bearing for
// the consumers' whole-ms vs fractional-knob reads. Keys compare as Swift
// `String`s, so two quoted keys that differ only in Unicode normalization
// (`é` as U+00E9, and as `e` + U+0301) are one key: `parse` keeps the last
// value, and the strict `typedTree()` throws on the pair as a duplicate.
//
// Deliberately NOT surfaced: multi-line strings, date/time literals, integer
// underscores / octal / binary, emit. The family's configs don't need them on
// this path; do not widen the grammar here — the full spec is already
// available in the sibling files:
//   • lossless DOM: Annotated.swift / AnnotatedParse.swift
//   • strict typed decode: DecodeStrict.swift / TypedValue.swift / TypedTree.swift
//   • encode / emit: Serialize.swift / TaggedJSON.swift
//
// Out-of-range / typed clamping is NOT done here — that policy lives in each
// app's Config layer, so a typo's blast radius stays one binding.

import Foundation

public enum Toml {

    /// A parsed TOML value. `.arrayOfTables` holds `[Row]` (fields + the
    /// `[[header]]` `SourceSpan`) rather than a bare `[[String: Value]]`, so
    /// `parse` can attribute warnings to a source line without a synthetic
    /// dict key.
    public enum Value: Sendable, Equatable {
        case string(String)
        case int(Int64)
        case double(Double)
        case bool(Bool)
        case array([Value])
        case table([String: Value])
        indirect case arrayOfTables([Row])
    }

    /// Thrown by `parse(_:)`, `parseWithSpans(_:)` and the lossless
    /// `Annotated(parsing:)`. Lines are 1-based.
    public struct ParseError: Error, CustomStringConvertible, Equatable, Sendable {
        public let line: Int
        public let message: String
        public init(line: Int, message: String) {
            self.line = line
            self.message = message
        }
        public var description: String { "line \(line): \(message)" }
    }

    // MARK: - Nested, strict

    /// Parse into a NESTED root dictionary, throwing `ParseError` on the
    /// first malformed header / missing `=` / unrecognised scalar.
    /// Dotted keys + headers fold to nested `.table`, and a `[header]` with
    /// no keys leaves an empty one; `[[a.b]]` appends to `a[last].b`; every
    /// AoT row is a `Row` carrying the `SourceSpan` of its `[[header]]` (see
    /// Span.swift).
    ///
    /// Delegates to `parseWithSpans` — ONE strict engine, so the tree and
    /// the spans can never disagree. Its strictness contract is at the head
    /// of ParseWithSpans.swift. Callers that also want source locations call
    /// `parseWithSpans` directly.
    public static func parse(_ source: String) throws -> [String: Value] {
        try parseWithSpans(source).tree
    }

    /// 1-based column of the first non-`space`/`tab` character on `line`
    /// (just past the leading indentation) — the `SourceSpan.column` of a
    /// header. A blank line yields the column past its end; headers are
    /// never blank, so that case doesn't arise.
    static func leadingColumn(_ line: String) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }.count + 1
    }

    // MARK: - Dotted keys

    /// The LOSSY dotted-path finisher: split on top-level dots, keeping quoted
    /// segments intact (`a."b.c"` → `["a", "b.c"]`), and strip each segment's
    /// quote pair WITHOUT decoding escapes. `parseWithSpans` re-lexes entry
    /// keys and headers through it, and the value reader inline-table keys, so
    /// every key of the tree keeps the projection's literal-escape identity
    /// (see `scanDottedSegments`).
    static func splitDottedPath(_ s: String) -> [String] {
        scanDottedSegments(s).map { unquoteKey($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Split a dotted key / header on the dots outside its strings into the
    /// RAW, still-quoted, whitespace-included segments. One scanner, TWO
    /// finishers: the lossy projection keeps escapes literal (`unquoteKey`),
    /// the lossless DOM lookup decodes them (`lexUnquoteKey`). Do NOT collapse
    /// the finishers into one — the divergence is a pinned consumer contract
    /// (LossyProjectionTests.lossyKeyEscapesStayLiteral /
    /// ReviewFixesTests.dottedPathLookupDecodesKeyEscapes).
    ///
    /// The strings are `lexScanQuoted`'s, as in `lexDottedPathStrict`, so a
    /// key the tiler accepted splits here exactly as it did there.
    static func scanDottedSegments(_ s: String) -> [String] {
        let a = Array(s.unicodeScalars)
        var segments: [String] = []
        var start = 0, i = 0
        while i < a.count {
            if a[i] == "\"" || a[i] == "'" {
                i = lexScanQuoted(a, i).next
                continue
            }
            if a[i] == "." {
                segments.append(String(String.UnicodeScalarView(a[start..<i])))
                start = i + 1
            }
            i += 1
        }
        segments.append(String(String.UnicodeScalarView(a[start...])))
        return segments
    }

    /// Strip a matching surrounding quote pair from a key; escapes inside
    /// stay literal (the lossy finisher — see `scanDottedSegments`).
    static func unquoteKey(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
        guard scalars.count >= 2, let q = scalars.first, q == "\"" || q == "'",
              scalars.last == q
        else { return raw }
        return String(scalars.dropFirst().dropLast())
    }

    // MARK: - Nested write / array-of-tables drill

    // Internal (not private): the WRITERS of the strict nested tree —
    // `parseWithSpans`'s DOM fold (and therefore `parse`) builds through
    // them, and the value reader builds an inline table through `write`. Do
    // not fork them: the tree semantics `parse` promises live here.

    /// Set the value at `path`.
    static func write(_ table: inout [String: Value],
                      path: [String], value: Value) {
        guard let key = path.last else { return }
        updateTable(at: path.dropLast(), in: &table) { $0[key] = value }
    }

    /// Open `[path]`: the tree `write` leaves for a key under the header, minus
    /// the key, so a header without keys is not lost.
    static func openTable(_ table: inout [String: Value], path: [String]) {
        updateTable(at: path[...], in: &table) { _ in }
    }

    /// Append an empty row to the array-of-tables at `path`, starting one if
    /// anything else is there.
    static func appendArrayOfTablesRow(_ table: inout [String: Value],
                                       path: [String], span: SourceSpan) {
        guard let key = path.last else { return }
        updateTable(at: path.dropLast(), in: &table) {
            $0[key] = .arrayOfTables(($0[key]?.asArrayOfTables ?? []) + [Row(span: span)])
        }
    }

    /// Follow `path` down from `table` and let `body` change the table it ends
    /// at. A table on the way keeps its contents, and an array-of-tables stands
    /// for its LAST row (TOML 1.0: `[aot.sub]` and `[[aot.sub]]` bind to the
    /// most recent element); overwriting the AoT node with a fresh table would
    /// drop the array and every field already written to that element. Anything
    /// else on the way becomes an empty table.
    private static func updateTable(at path: ArraySlice<String>,
                                    in table: inout [String: Value],
                                    _ body: (inout [String: Value]) -> Void) {
        guard let head = path.first else { return body(&table) }
        let rest = path.dropFirst()
        if case .arrayOfTables(var rows) = table[head], !rows.isEmpty {
            updateTable(at: rest, in: &rows[rows.count - 1].fields, body)
            table[head] = .arrayOfTables(rows)
        } else {
            var inner = table[head]?.asTable ?? [:]
            updateTable(at: rest, in: &inner, body)
            table[head] = .table(inner)
        }
    }
}

// MARK: - Convenience accessors

public extension Toml.Value {
    var asString: String? { if case .string(let s) = self { return s }; return nil }
    /// Does NOT coerce `.double`/`.bool`: int-vs-double discrimination is
    /// load-bearing for the consumers' whole-ms vs fractional-knob reads.
    var asInt: Int? { if case .int(let i) = self { return Int(truncatingIfNeeded: i) }; return nil }
    var asInt64: Int64? { if case .int(let i) = self { return i }; return nil }
    /// `.int` is widened to `Double`; the reverse never happens (see `asInt`).
    var asDouble: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i):    return Double(i)
        default:             return nil
        }
    }
    var asBool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var asArray: [Toml.Value]? { if case .array(let a) = self { return a }; return nil }
    /// Non-string elements are dropped, not an error — the lenient consumers
    /// read string lists this way and must survive a stray element.
    var asStringArray: [String]? {
        if case .array(let a) = self { return a.compactMap(\.asString) }
        return nil
    }
    var asTable: [String: Toml.Value]? { if case .table(let t) = self { return t }; return nil }
    var asArrayOfTables: [Toml.Row]? {
        if case .arrayOfTables(let r) = self { return r }; return nil
    }
}
