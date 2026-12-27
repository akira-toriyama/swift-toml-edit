import Testing
import Foundation
@testable import Toml

// Behavioral contract of the LOSSY read projection (`parse` / `Value` / `Row`
// + `SourceSpan` / accessors): what the five consumers depend on. Independent
// of the lossless `Annotated` round-trip (RoundTripTests).

// MARK: - Value model

@Test func valueEquatable() {
    #expect(Toml.Value.int(1) == .int(1))
    #expect(Toml.Value.int(1) != .double(1))
    #expect(Toml.Value.array([.string("a"), .int(2)]) == .array([.string("a"), .int(2)]))
    #expect(Toml.Value.arrayOfTables([Toml.Row(fields: ["k": .bool(true)])])
            == .arrayOfTables([Toml.Row(fields: ["k": .bool(true)])]))
}

@Test func accessors() {
    #expect(Toml.Value.string("x").asString == "x")
    #expect(Toml.Value.int(7).asInt == 7)
    #expect(Toml.Value.int(7).asInt64 == Int64(7))
    #expect(Toml.Value.double(1.5).asInt == nil)        // non-coercing
    #expect(Toml.Value.int(3).asDouble == 3.0)          // widening
    #expect(Toml.Value.double(1.5).asDouble == 1.5)
    #expect(Toml.Value.bool(false).asBool == false)
    #expect(Toml.Value.array([.string("a"), .int(2), .string("b")]).asStringArray == ["a", "b"])
}

// MARK: - Nested parse

@Test func nestedDottedKeysAndHeaders() throws {
    let root = try Toml.parse("""
    top = 1
    [a]
    x = "hi"
    [a.b]
    y = true
    c.d.e = 2
    """)
    #expect(root["top"]?.asInt == 1)
    #expect(root["a"]?.asTable?["x"]?.asString == "hi")
    #expect(root["a"]?.asTable?["b"]?.asTable?["y"]?.asBool == true)
    #expect(root["a"]?.asTable?["b"]?.asTable?["c"]?.asTable?["d"]?.asTable?["e"]?.asInt == 2)
}

@Test func inlineTableNested() throws {
    let root = try Toml.parse(#"m = { a = 1, "q.k" = "v", flag = false }"#)
    let t = try #require(root["m"]?.asTable)
    #expect(t["a"]?.asInt == 1)
    #expect(t["q.k"]?.asString == "v")
    #expect(t["flag"]?.asBool == false)
}

@Test func quotedDottedHeaderKeepsInteriorDots() throws {
    let root = try Toml.parse(#"""
    [behavior."com.apple.Safari"]
    roles = ["Link"]
    """#)
    let inner = try #require(root["behavior"]?.asTable?["com.apple.Safari"]?.asTable)
    #expect(inner["roles"]?.asStringArray == ["Link"])
}

@Test func lossyKeyEscapesStayLiteral() throws {
    // The lossy finisher (`unquoteKey`) strips the quote pair but does NOT
    // decode basic-string escapes: a `"a\tb"` key stays the LITERAL
    // backslash-t, never a tab. This pins the divergence from the lossless
    // DOM lookup (`lexDottedPath`, which decodes) — merging the two finishers
    // must fail here.
    let root = try Toml.parse(#"""
    ["a\tb"]
    x = 1
    """#)
    #expect(root[#"a\tb"#]?.asTable?["x"]?.asInt == 1)
    #expect(root["a\tb"] == nil)
}

@Test func nestedArrayOfTablesDrillAndSpan() throws {
    let root = try Toml.parse("""
    [[server]]
    name = "alpha"
    [[server.port]]
    num = 80
    """)
    let rows = try #require(root["server"]?.asArrayOfTables)
    #expect(rows.count == 1)
    #expect(rows[0]["name"]?.asString == "alpha")
    #expect(rows[0].span?.line == 1)
    #expect(rows[0].span?.column == 1)
    let ports = try #require(rows[0]["port"]?.asArrayOfTables)
    #expect(ports.count == 1)
    #expect(ports[0]["num"]?.asInt == 80)
    #expect(ports[0].span?.line == 3)
}

@Test func rowSpanPerElementAndColumn() throws {
    let root = try Toml.parse("""
    [[bindings]]
    input = "a"

    [[bindings]]
    input = "b"
      [[bindings.per-app]]
      bundle-id = "com.x"
    """)
    let rows = try #require(root["bindings"]?.asArrayOfTables)
    #expect(rows.count == 2)
    #expect(rows[0].span?.line == 1)
    #expect(rows[0].span?.column == 1)
    #expect(rows[1].span?.line == 4)
    // The nested `[[bindings.per-app]]` binds under the SECOND row (a[last].b).
    let perApp = try #require(rows[1]["per-app"]?.asArrayOfTables)
    #expect(perApp.count == 1)
    #expect(perApp[0].span?.line == 6)
    #expect(perApp[0].span?.column == 3)
    #expect(perApp[0]["bundle-id"]?.asString == "com.x")
    #expect(rows[0].fields.keys.sorted() == ["input"])   // no synthetic location key in the fields
}

@Test func tableAfterArrayOfTablesClosesTheRow() throws {
    let root = try Toml.parse("""
    [[exclude]]
    app = "A"
    action = "float"
    [[exclude]]
    app = "B"
    [other]
    z = 1
    """)
    let rows = try #require(root["exclude"]?.asArrayOfTables)
    #expect(rows.count == 2)
    #expect(rows[0]["app"]?.asString == "A")
    #expect(rows[0]["action"]?.asString == "float")
    #expect(rows[1].fields == ["app": .string("B")])   // `z` is not a field of the last row
    #expect(root["other"]?.asTable?["z"]?.asInt == 1)
}

@Test func handConstructedRowHasNilSpan() {
    // A synthesized desugar row has no source line; consumers rely on nil.
    let r = Toml.Row(fields: ["input": .string("a")])
    #expect(r.span == nil)
    #expect(r["input"]?.asString == "a")
}

@Test func strictThrowsOnUnrecognisedScalar() {
    // do/catch rather than the error-returning `#expect(throws:)` overload,
    // which is Swift 6.1-only; CI's Linux job runs 6.0.
    do {
        _ = try Toml.parse("color = red")
        Issue.record("expected parse to throw on an unrecognised scalar")
    } catch let e as Toml.ParseError {
        #expect(e.line == 1)
        #expect(e.message.contains("unrecognised"))
    } catch {
        Issue.record("wrong error type: \(error)")
    }
    #expect(throws: Toml.ParseError.self) { try Toml.parse("[a\nx = 1") }   // unterminated header
    #expect(throws: Toml.ParseError.self) { try Toml.parse("x 1") }          // missing '='
}

// MARK: - The value grammar

@Test func hexInt() throws {
    let root = try Toml.parse("""
    [c]
    white = 0xFFFFFF
    black = 0x000000
    """)
    #expect(root["c"]?.asTable?["white"]?.asInt == 0xFFFFFF)
    #expect(root["c"]?.asTable?["black"]?.asInt == 0)
}

@Test func intBeforeDouble() throws {
    let n = try #require(try Toml.parse("""
    [n]
    whole = 2
    frac = 1.5
    exp = 1e3
    """)["n"]?.asTable)
    #expect(n["whole"] == .int(2))
    #expect(n["frac"] == .double(1.5))
    #expect(n["exp"] == .double(1000))
}

@Test func quotesAndEscapes() throws {
    let q = try #require(try Toml.parse(#"""
    [q]
    dq = "a\tb\nc\"d"
    literal = 'raw \n stays'
    unknown = "x\qy"
    """#)["q"]?.asTable)
    #expect(q["dq"]?.asString == "a\tb\nc\"d")
    #expect(q["literal"]?.asString == #"raw \n stays"#)
    #expect(q["unknown"]?.asString == "xqy")  // \q → q
}

@Test func commentInsideQuotedStringPreserved() throws {
    let root = try Toml.parse("""
    [c]
    url = "https://x/#frag"   # trailing comment stripped
    """)
    #expect(root["c"]?.asTable?["url"]?.asString == "https://x/#frag")
}

// A `#` after an escaped `\"` must still be the comment; swallowing it as
// string interior would lose the value.
@Test func escapedQuoteBeforeTrailingComment() throws {
    let t = try #require(try Toml.parse(#"""
    [s]
    say = "echo \"hi\""   # greet
    plain = "no escapes"   # comment
    """#)["s"]?.asTable)
    #expect(t["say"]?.asString == #"echo "hi""#)
    #expect(t["plain"]?.asString == "no escapes")
}

@Test func escapedQuoteInsideArrayElement() throws {
    let root = try Toml.parse(#"""
    [s]
    xs = ["a, \"b\"", "c"]   # two elements, not three
    """#)
    #expect(root["s"]?.asTable?["xs"]?.asStringArray == [#"a, "b""#, "c"])
}

@Test func escapedQuoteInMultilineArray() throws {
    let t = try #require(try Toml.parse(#"""
    [s]
    xs = [
        "plain",
        "with \"quote\" inside",
    ]
    after = 1
    """#)["s"]?.asTable)
    #expect(t["xs"]?.asStringArray == ["plain", #"with "quote" inside"#])
    #expect(t["after"]?.asInt == 1)
}

@Test func emptyAndTrailingCommaArrays() throws {
    let t = try #require(try Toml.parse("""
    [a]
    empty = []
    trail = ["x", "y",]
    """)["a"]?.asTable)
    #expect(t["empty"] == .array([]))
    #expect(t["trail"]?.asStringArray == ["x", "y"])
}

// MARK: - Inline-table keys

// The keys of an inline table mean what the same keys mean in a table body: a
// dotted key nests, a quoted dot does not, escapes stay literal, and the last
// write wins.
@Test(arguments: [
    (["a.b = 1"], ["a": .table(["b": .int(1)])]),
    (["a.b = 1", "a.c = 2"], ["a": .table(["b": .int(1), "c": .int(2)])]),
    ([#""a.b" = 1"#], ["a.b": .int(1)]),
    ([#"a . 'b.c'."d" = 1"#], ["a": .table(["b.c": .table(["d": .int(1)])])]),
    ([#""a\tb".c = 1"#], [#"a\tb"#: .table(["c": .int(1)])]),
    ([#""" = 1"#], ["": .int(1)]),
    // Not valid TOML from here on: read all the same.
    (["a = 1", "a = 2"], ["a": .int(2)]),
    (["a.b = 1", "a = 2"], ["a": .int(2)]),
    (["a = 1", "a.b = 2"], ["a": .table(["b": .int(2)])]),
    (["a = {b = 1}", "a.c = 2"], ["a": .table(["b": .int(1), "c": .int(2)])]),
    (["a.b = 1", ""], ["a": .table(["b": .int(1)])]),     // a trailing comma
] as [([String], [String: Toml.Value])])
func inlineTableKeysReadLikeBodyKeys(_ entries: [String], _ expected: [String: Toml.Value]) throws {
    let source = "x = {\(entries.joined(separator: ", "))}\n"
    #expect(try Toml.parse(source) == ["x": .table(expected)])
    #expect(try Toml.Annotated(parsing: source).root.entry(forKey: "x")?.value == .table(expected))
    #expect(try Toml.parse(entries.joined(separator: "\n")) == expected)
}

@Test(arguments: [
    "a b", #""a" "b""#, #""a"b"#,        // more than one name between two dots
    "", ".", "a.", ".a", "a..b",         // an empty name
    "a+b", "é", "a.b/c",                 // outside the bare-key characters
    #""a\qb""#, "\"a\rb\"",             // outside the grammar of a string
])
func invalidInlineTableKeyIsNotRead(_ key: String) throws {
    let source = "before = 1\nx = {ok = 1, \(key) = 1}\n"
    let error = Toml.ParseError(line: 2, message: "unrecognised value '{ok = 1, \(key) = 1}'")
    #expect(throws: error) { try Toml.parse(source) }
    #expect(throws: error) { try Toml.parseWithSpans(source) }
    let x = try #require(try Toml.Annotated(parsing: source).root.entry(forKey: "x"))
    #expect(x.value == nil)
    #expect(throws: Toml.ParseError.self) { try Toml.parse("\(key) = 1\n") }
}

@Test func inlineTableKeysNestAtEveryDepth() throws {
    let source = "x = [\n  {a.b = [{c.d = 1}]},\n  {e = {f.g = 2}},\n]\n"
    #expect(try Toml.parse(source)["x"] == .array([
        .table(["a": .table(["b": .array([.table(["c": .table(["d": .int(1)])])])])]),
        .table(["e": .table(["f": .table(["g": .int(2)])])]),
    ]))
}

@Test func bodyKeyReachesIntoTheTableADottedInlineKeyOpened() throws {
    let r = try Toml.parseWithSpans("x = {a.b = 1}\nx.a.c = 2\n")
    #expect(r.tree == ["x": .table(["a": .table(["b": .int(1), "c": .int(2)])])])
    #expect(r.entrySpan(.key("x"), .key("a"), .key("c"))?.key == Toml.SourceSpan(line: 2, column: 1))
}

// MARK: - One string is one quoted token

// Two strings with the comma between them missing also start and end with a
// quote. Reading them as ONE string hands the app a wrong value where it could
// have reported a config mistake.
@Test(arguments: [
    #"["a" "b"]"#,
    #""a" "b""#,
    #"'a' + 'b'"#,
    #"["a"], ["b"]"#,
    #"{a = "p" b = "q"}"#,
    "[\n  \"a\",\n  \"b\"  # no comma\n  \"c\",\n]",
    #""a\""#,             // the last quote is escaped: the string never closes
    #""""a""""#,          // out of the grammar: a multi-line string
])
func stringMustCloseAtTheEndOfItsValue(_ value: String) throws {
    let source = "before = 1\nx = \(value)\nafter = 2\n"
    #expect(throws: Toml.ParseError.self) { try Toml.parse(source) }
    #expect(throws: Toml.ParseError.self) { try Toml.parseWithSpans(source) }
    let x = try #require(try Toml.Annotated(parsing: source).root.entry(forKey: "x"))
    #expect(x.value == nil)
}

// The neighbours that ARE one string: a quote of the other kind, an escaped
// quote or an escaped backslash before the closing quote, and no content.
@Test(arguments: [
    (#""it's 'a' 'b'""#, "it's 'a' 'b'"),
    (#"'say "a" "b"'"#, #"say "a" "b""#),
    (#""a\" \"b""#, #"a" "b"#),
    (#""a\"""#, #"a""#),
    (#""a\\""#, #"a\"#),
    (#"'a\'"#, #"a\"#),
    (#""""#, ""),
    ("''", ""),
])
func quotesInsideOneStringStayContent(_ spelling: String, _ content: String) throws {
    let source = "x = \(spelling)\nxs = [\(spelling), \(spelling)]\n"
    let expected: [String: Toml.Value] = [
        "x": .string(content),
        "xs": .array([.string(content), .string(content)]),
    ]
    #expect(try Toml.parse(source) == expected)
}

// MARK: - Delimiters that join with a neighbour

// A combining mark joins the scalar BEFORE it, and a prepending mark (U+0600)
// the scalar AFTER it, into one Swift `Character`. A quote or a `\` is still a
// delimiter then: a scan for the `Character` misses it, and valid TOML throws or
// reads as a different string.
@Test(arguments: [
    ("\"x\u{0600}\"", "x\u{0600}"),              // the closing quote
    ("\"\u{0301}x\"", "\u{0301}x"),              // the opening quote
    ("\"\u{3099}x\"", "\u{3099}x"),              // the same with a lone Japanese voiced mark
    ("'\u{0301}x\u{0600}'", "\u{0301}x\u{0600}"),
    ("\"x\u{0600}\\\"y\"", "x\u{0600}\"y"),      // the `\` of an escape
    ("\"\\\"\u{0301}y\"", "\"\u{0301}y"),        // the quote it escapes
    ("\"\\t\u{0301}y\"", "\t\u{0301}y"),         // the letter it escapes
    ("\"x\u{0600}\\\\\"", "x\u{0600}\\"),        // a `\\` before the closing quote
])
func joinedDelimitersStillDelimit(_ spelling: String, _ content: String) throws {
    let source = """
    x = \(spelling)  #\u{0301} a comment, whose `#` joins too
    xs = [\(spelling), \(spelling)]
    t = {k = \(spelling)}
    after = 1
    """
    let expected: [String: Toml.Value] = [
        "x": .string(content),
        "xs": .array([.string(content), .string(content)]),
        "t": .table(["k": .string(content)]),
        "after": .int(1),
    ]
    #expect(try Toml.parse(source) == expected)
    #expect(try Toml.Annotated(parsing: "x = \(spelling)").typedTree()
            == .table([(key: "x", value: .string(content))]))
}

@Test func joinedDelimitersInKeys() throws {
    let key = "\u{0301}a.b=\u{0600}"
    let source = "[t.\"\(key)\"]\n\"\(key)\".c = {\"\(key)\" = 1}\n"
    let inner: Toml.Value = .table([key: .table(["c": .table([key: .int(1)])])])
    #expect(try Toml.parse(source) == ["t": .table([key: inner])])
}

// MARK: - CRLF line endings

// A Swift `Character` folds "\r\n" into ONE grapheme, so a Character-based
// line split sees a whole CRLF document as a single line. The contract: a
// CRLF document reads exactly like its LF twin.

@Test func parsesCRLFDocument() throws {
    let root = try Toml.parse("a = 1\r\nb = \"x\"\r\n[t]\r\nc = 3\r\n[[r]]\r\nname = \"n\"\r\n")
    #expect(root["a"]?.asInt == 1)
    #expect(root["b"]?.asString == "x")
    #expect(root["t"]?.asTable?["c"]?.asInt == 3)
    let rows = try #require(root["r"]?.asArrayOfTables)
    #expect(rows.count == 1)
    #expect(rows[0]["name"]?.asString == "n")
}

/// The CRLF twin of an LF source. The naive replacement only builds a
/// faithful twin when the source holds no CR at all — an existing "\r\n"
/// would become "\r\r\n" — so a CR-bearing input is refused rather than
/// silently weakening the caller's assertion.
private func crlfTwin(of lf: String) throws -> String {
    try #require(!lf.contains("\r"),
                 "source already holds a CR — the naive twin-builder would corrupt it")
    return lf.replacingOccurrences(of: "\n", with: "\r\n")
}

@Test func crlfDocumentEqualsLFTwin() throws {
    let lf = "a = 1\nb = \"x\"\n\n# banner\n[t]\nc = 3\nxs = [\n  \"p\",\n  \"q\",\n]\n\n[[r]]\nname = \"n\"\n[[r]]\nname = \"m\"\n"
    #expect(try Toml.parse(try crlfTwin(of: lf)) == Toml.parse(lf))
}

@Test func crlfMultilineArray() throws {
    let root = try Toml.parse("xs = [\r\n  1,\r\n  2,\r\n]\r\nafter = true\r\n")
    #expect(root["xs"]?.asArray == [.int(1), .int(2)])
    #expect(root["after"]?.asBool == true)
}

// `Entry.value` reads through the same reader, so it shares the CRLF contract.
@Test func annotatedEntryValueDecodesCRLFMultilineArray() throws {
    let dom = try Toml.Annotated(parsing: "xs = [\r\n  1,\r\n  2,\r\n]\r\n")
    #expect(dom.root.entry(forKey: "xs")?.value == .array([.int(1), .int(2)]))
}

// MARK: - Multi-line arrays

@Test func multilineArrayWithInlineComment() throws {
    let behavior = try #require(try Toml.parse("""
    [behavior]
    roles = [
        "Button",
        "MenuItem",   # inline comment inside the array
        "Link",
    ]
    min-size = 6
    """)["behavior"]?.asTable)
    #expect(behavior["roles"]?.asStringArray == ["Button", "MenuItem", "Link"])
    #expect(behavior["min-size"]?.asInt == 6)   // the entry after the array is its own
}

@Test func multilineArrayNested() throws {
    let root = try Toml.parse("""
    [opt]
    exclude = [
        "a.app",
        "b.app",
    ]
    """)
    #expect(root["opt"]?.asTable?["exclude"]?.asStringArray == ["a.app", "b.app"])
}

// MARK: - A value is read whole or not at all

// The reader takes a value as the text it is. It does not cut the value into
// lines and join them again, so a line break is whitespace between the
// elements of an array and nowhere else. `Entry.value` reads through the same
// reader: it is nil exactly where `parse` throws.
@Test(arguments: [
    "x = [ \"a\n\", 1 ]\n",           // a string that runs into the line break
    "x = [ \"a\n\", 1 ]\n???\n",      // the same, with a line left after the `]`
    "x = [ \"a\\\nb\", 1 ]\n",        // a `\` before the line break continues nothing
    "x = [ {a = 1,\n b = 2} ]\n",      // an inline table with a line break of its own
    "x = {\na = 1}\n",                // the same, not in an array: after the `{`
    "x = {a = 1\n}\n",                // before the `}`
    "x = {a\n= 1}\n",                 // around the `=`
    "x = {a =\n[1]}\n",
    "x = {a =\n1}\n",
    "x = {a = 1\0\n}\n",             // behind a NUL, where `Double(_:)` stops reading
    "x = {a = [1]\n, b = 2}\n",       // around the `,`
    "x = {a = [\n1\n],\nb = 2}\n",    // beside an array that may span lines
    "x = {a = {b = [\n1\n]\n}}\n",    // one table down
    "x = {\n}\n",
    "x = {a = [\n\"p\nq\"]}\n",       // a string that runs into the line break, in a table
    "x = 1 [\n]\n",                  // neither an array nor an inline table
    "x = \u{A0}[\n1\n]\n",            // nor is one after a space that is not TOML's
    "x = \u{A0}{a = [\n1\n]}\n",
    "x = [\n  \"a\rb\",\n]\n",        // a lone CR in a string, in a value that spans lines
    "x = [\n  1\u{0B}\n]\n",          // a vertical tab is not a line break
    "x = [\n  1\r\r\n]\n",            // nor is a CR that no LF follows
])
func valueBrokenAtALineBreakIsNotRead(_ source: String) throws {
    let twins = source.contains("\r") ? [source] : [source, try crlfTwin(of: source)]
    for source in twins {
        #expect(throws: Toml.ParseError.self) { try Toml.parse(source) }
        #expect(throws: Toml.ParseError.self) { try Toml.parseWithSpans(source) }
        let dom = try Toml.Annotated(parsing: source)
        #expect(try #require(dom.root.entry(forKey: "x")).value == nil)
        #expect(throws: Toml.ParseError.self) { try dom.typedTree() }
    }
}

@Test func unreadValueIsReportedWhole() {
    // The message quotes the whole value, lines the reader did not get to
    // included, at the line the value starts on.
    #expect(throws: Toml.ParseError(line: 2, message: "unrecognised value '[ \"a\n\", 1 ]\n???'")) {
        try Toml.parse("before = 1\nx = [ \"a\n\", 1 ]\n???\n")
    }
    // A CRLF inside the value is quoted as an LF.
    #expect(throws: Toml.ParseError(line: 1, message: "unrecognised value '{a = [\n1\n],\nb = 2}'")) {
        try Toml.parse("x = {a = [\r\n1\r\n],\r\nb = 2}\r\n")
    }
}

// The line breaks belong to the array, not to the table around it.
@Test(arguments: [
    ("{a = [\n1\n]}", .table(["a": .array([.int(1)])])),
    ("{a = [\n1\n], b = 2}", .table(["a": .array([.int(1)]), "b": .int(2)])),
    ("{a = {b = [\n1\n]}}", .table(["a": .table(["b": .array([.int(1)])])])),
    ("{a = [ # c\n1\n]}", .table(["a": .array([.int(1)])])),
    ("{a = [\n]}", .table(["a": .array([])])),
    ("{a.b = [\n  1, # one ]}\n\n  2,\n], a.c = 'x'}",
     .table(["a": .table(["b": .array([.int(1), .int(2)]), "c": .string("x")])])),
    ("[ {a = [\n  1,\n  2,\n]} ]", .array([.table(["a": .array([.int(1), .int(2)])])])),
    ("{a = [\n{b = [\n1\n]},\n{b = []}\n]}",
     .table(["a": .array([.table(["b": .array([.int(1)])]), .table(["b": .array([])])])])),
] as [(String, Toml.Value)])
func arrayInsideAnInlineTableMaySpanLines(_ value: String, _ expected: Toml.Value) throws {
    let lf = "x = \(value)  # tail\nafter = 3\n"
    for source in [lf, try crlfTwin(of: lf)] {
        let r = try Toml.parseWithSpans(source)
        #expect(r.tree == ["x": expected, "after": .int(3)])
        #expect(r.entrySpan(.key("after"))?.key.line == lf.filter { $0 == "\n" }.count)
        let dom = try Toml.Annotated(parsing: source)
        #expect(dom.root.entry(forKey: "x")?.value == expected)
        #expect(throws: Never.self) { try dom.typedTree() }
    }
}

// MARK: - Real config golden corpus

private func fixture(_ name: String) throws -> String {
    let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "toml", subdirectory: "Fixtures"),
        "missing fixture \(name).toml"
    )
    return try String(contentsOf: url, encoding: .utf8)
}

@Test(arguments: ["chord.config", "facet.config", "facet.sections",
                  "halo.config", "perch.config", "wand.config", "still"])
func realConfigsReadIdenticallyAsCRLF(_ name: String) throws {
    // The CRLF contract over the REAL corpus. It never bit a consumer only
    // because the family edits config on macOS, where editors write LF —
    // so no fixture exercises it by itself.
    let lf = try fixture(name)
    let root = try Toml.parse(lf)
    #expect(!root.isEmpty, "fixture parsed to nothing — the CRLF comparison would be vacuous")
    #expect(try Toml.parse(try crlfTwin(of: lf)) == root)
}

@Test func chordRealConfigParses() throws {
    let root = try Toml.parse(try fixture("chord.config"))
    let opts = try #require(root["options"]?.asTable)
    #expect(opts["passthrough-unmatched"]?.asBool == true)
    #expect(opts["exclude-apps"]?.asArray != nil)
}

@Test func facetRealConfigParses() throws {
    let root = try Toml.parse(try fixture("facet.config"))
    #expect(root["theme"]?.asTable?["name"]?.asString == "terminal")
    #expect(root["grid"]?.asTable?["cols"]?.asInt == 5)
    let exclude = try #require(root["exclude"]?.asArrayOfTables)
    #expect(exclude.count >= 3)
    #expect(exclude.first?["app"]?.asString == "com.apple.systempreferences")
    let desktop = try #require(root["desktop"]?.asTable)
    let sections = try #require(desktop["1"]?.asTable?["section"]?.asArrayOfTables)
    #expect(sections.count == 2)
    #expect(sections.first?["label"]?.asString == "Main")
    #expect(sections.first?["layout"]?.asString == "bsp")
    let isolate = try #require(desktop["2"]?.asTable)
    #expect(isolate["type"]?.asString == "isolate")
    #expect(isolate["match"]?.asString == "app~=Chrome or app~=Safari or app~=Firefox")
    #expect(isolate["show-non-matching"]?.asBool == true)
    // [alias] / [tags] / [[rule]] ship COMMENTED OUT in the vendored sample;
    // these two are a fixture-drift tripwire, not a parser check.
    #expect(root["alias"] == nil)
    #expect(root["tags"] == nil)
    // The leak that CAN happen: a commented block's key lines landing in the
    // live table above them. `[config]` sits directly above the commented
    // `[tags]`, so it is where that pollution would surface.
    let config = try #require(root["config"]?.asTable)
    #expect(config.count == 2)   // export-path + auto-promote
    #expect(config.keys.contains { $0.hasPrefix("#") } == false)
}

@Test func wandRealConfigParses() throws {
    let root = try Toml.parse(try fixture("wand.config"))
    let trail = try #require(root["cast"]?.asTable?["overlay"]?.asTable?["trail"]?.asTable)
    #expect(trail["color"]?.asString == "#3b82f6")
    #expect(trail["width"]?.asInt == 3)
    let rules = root["cast"]?.asTable?["cursor"]?.asTable?["rule"]?.asArrayOfTables
    let items = root["tome"]?.asTable?["cursor"]?.asTable?["item"]?.asArrayOfTables
    #expect((rules ?? items) != nil)
}

@Test func perchRealConfigParses() throws {
    let root = try Toml.parse(try fixture("perch.config"))
    #expect(root["hotkey"]?.asTable?["active"]?.asString == "shift+space")
    #expect(root["overlay"]?.asTable?["sound"]?.asTable?["volume"]?.asDouble == 0.5)
}

// perch ships a MULTI-LINE `roles` array; a single-line array reader would
// refuse it.
@Test func perchMultilineRolesParse() throws {
    let root = try Toml.parse(try fixture("perch.config"))
    let roles = try #require(
        root["behavior"]?.asTable?["roles"]?.asStringArray,
        "perch [behavior].roles multi-line array did not parse"
    )
    #expect(roles.count == 11)
    #expect(roles.first == "Button")
    #expect(roles.last == "SearchField")
}
