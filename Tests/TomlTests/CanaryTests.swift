import Testing
@testable import Toml

@Test func canaryBites() {
    #expect(Toml.SourceSpan(line: 0).line == 1)
}

@Test func canaryVacuous() {
    #expect(Toml.SourceSpan(line: 3).line == 3)
}
