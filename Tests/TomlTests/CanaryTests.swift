import Foundation
import Testing
import XCTest
@testable import Toml

private func progress() { FileHandle.standardError.write(Data("progress...".utf8)) }

@Test func canaryBites() {
    #expect(Toml.SourceSpan(line: 0).line == 1)
    progress()
}

@Test func canaryVacuous() {
    #expect(Toml.SourceSpan(line: 3).line == 3)
    progress()
}

final class CanaryXCTests: XCTestCase {
    func testCanaryBites() {
        XCTAssertEqual(Toml.SourceSpan(line: 0).line, 1)
        progress()
    }
    func testCanaryVacuous() {
        XCTAssertEqual(Toml.SourceSpan(line: 3).line, 3)
        progress()
    }
}
