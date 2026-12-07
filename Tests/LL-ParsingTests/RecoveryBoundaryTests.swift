import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

/// Character tokens make every synchronization offset observable without
/// relying on a particular language lexer or on whitespace tokenization.
private struct BoundaryStream: TokenStream {
    let source: String
    let ranges: [Range<String.Index>]
    init(_ source: String) {
        self.source = source
        ranges = source.indices.map { $0..<source.index(after: $0) }
    }
    var count: Int { ranges.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let range = ranges[position]
        let value = String(source[range])
        let kind = value == "\n" || value == "\r\n" ? "NL" : value == "$" ? "MATH" : value
        return (.string(string: kind), range)
    }
}

private func boundaryParser() throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : Items
        Items : Item Items | ε
        Item : 'x' | '😀' | 'T' | 'A' | 'I' | 'L' | 'NL' | Group | Inline
        Group : '{' Items '}'
        Inline : 'MATH' Content 'MATH'
        Content : 'x' Content | 'NL' Content | Group Content | ε
        """, start: "Doc"))
}
private var boundaryPolicy: [LLRecoveryBoundary] {
    [.init(scope: .init(name: "Group"), opening: .string(string: "{"), closing: .string(string: "}"),
           synchronization: [.string(string: "NL"), .meta(.eof)], discardUnmatchedClosing: true),
     .init(scope: .init(name: "Inline"), opening: .string(string: "MATH"), closing: .string(string: "MATH"),
           synchronization: [.string(string: "NL"), .meta(.eof)])]
}
private func leaves(_ tree: ParseTree?, source: String) -> String {
    var pending = tree.map { [$0] } ?? []
    var result = ""
    while let item = pending.popLast() {
        switch item {
        case .leaf(let range): result += source[range]
        case .node(_, let children): pending.append(contentsOf: children.reversed())
        case .empty: break
        }
    }
    return result
}

private func sameRepairs(_ actual: [RecoveryEdit], _ expected: [RecoveryEdit]) -> Bool {
    actual.map(\.description) == expected.map(\.description)
}

struct RecoveryBoundaryTests {
    @Test func missingGroupClosesBeforeNewlineAndPreservesTail() throws {
        let source = "{x\nTAIL"
        let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.insert(terminal: .string(string: "}"), atToken: 2)]))
        #expect(leaves(result.tree, source: source) == source)
        #expect(result.tree?.root == .init(name: "Doc"))
    }
    @Test func validMultilineConstructsAreNotTruncated() throws {
        for source in ["{x\nx}\nTAIL", "$x\nx$\nTAIL", "{{x\nx}}\nTAIL"] {
            let parser = try boundaryParser()
            let result = parser.parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
            #expect(result.status == .accepted, "\(result.diagnostics)")
            #expect(result.recoveryEdits.isEmpty)
            #expect(leaves(result.tree, source: source) == source)
        }
    }
    @Test func nestedMissingClosersAreOrderedAtTheSameBoundary() throws {
        let source = "{{x\nTAIL"
        let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.insert(terminal: .string(string: "}"), atToken: 3),
                                         .insert(terminal: .string(string: "}"), atToken: 3)]))
        #expect(leaves(result.tree, source: source) == source)
    }
    @Test func aMatchedMultilineChildShieldsItsContentFromAnUnmatchedParent() throws {
        let source = "{x{x\nx}\nTAIL"
        let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.insert(terminal: .string(string: "}"), atToken: 7)]))
        #expect(leaves(result.tree, source: source) == source)
    }
    @Test func enclosingClosersArePreservedEvenWithoutANewline() throws {
        for (source, terminal, offset) in [("{$x}\nTAIL", "MATH", 3), ("$x{x$\nTAIL", "}", 4)] {
            let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
            #expect(result.status == .recovered, "\(result.diagnostics)")
            #expect(sameRepairs(result.recoveryEdits, [.insert(terminal: .string(string: terminal), atToken: offset)]))
            #expect(leaves(result.tree, source: source) == source)
        }
    }
    @Test func inlineMathRecoversAtNewlineAndAtImplicitEOF() throws {
        for source in ["$x\nTAIL", "$x"] {
            let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
            #expect(result.status == .recovered, "\(result.diagnostics)")
            #expect(sameRepairs(result.recoveryEdits, [.insert(terminal: .string(string: "MATH"), atToken: 2)]))
            #expect(leaves(result.tree, source: source) == source)
        }
    }
    @Test func anUnexpectedCloserDeletesOnlyItself() throws {
        let source = "x}\nTAIL"
        let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.delete(terminal: .string(string: "}"), atToken: 1)]))
        #expect(leaves(result.tree, source: source) == "x\nTAIL")
    }
    @Test func unicodeCRLFBoundariesUseOriginalRanges() throws {
        let source = "😀{x\r\nTAIL"
        let result = try boundaryParser().parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        let diagnostic = try #require(result.diagnostics.first)
        #expect(diagnostic.range.map { NSRange($0, in: source) } == NSRange(location: 4, length: 0))
        #expect(leaves(result.tree, source: source) == source)
    }
    @Test func panicScanningStopsAtABoundaryOutsideFirstAndFollow() throws {
        let grammar = try Grammar(wsn: """
            Doc : Group 'NL' 'T'
            Group : '{' Body '}'
            Body : 'x' Body | ε
            """, start: "Doc")
        let source = "{?\nT"
        let result = LLParser(grammar: grammar).parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.skip(terminals: [.string(string: "?")], fromToken: 1),
                                                 .insert(terminal: .string(string: "}"), atToken: 2)]))
        #expect(leaves(result.tree, source: source) == "{\nT")
    }
    @Test func panicScanningAtEOFStillAllowsTheEnclosingCloserRepair() throws {
        let grammar = try Grammar(wsn: """
            Doc : Group
            Group : '{' Body '}'
            Body : 'x' Body | ε
            """, start: "Doc")
        let source = "{?"
        let result = LLParser(grammar: grammar).parseWithRecovery(stream: BoundaryStream(source), boundaries: boundaryPolicy)
        #expect(result.status == .recovered, "\(result.diagnostics)")
        #expect(sameRepairs(result.recoveryEdits, [.skip(terminals: [.string(string: "?")], fromToken: 1),
                                                 .insert(terminal: .string(string: "}"), atToken: 2)]))
        #expect(leaves(result.tree, source: source) == "{")
    }
    @Test func emptyPolicyPreservesExistingBehaviorAndInvalidScopesAreInert() throws {
        let source = "{x\nTAIL"
        let parser = try boundaryParser()
        let baseline = parser.parseWithRecovery(stream: BoundaryStream(source))
        let empty = parser.parseWithRecovery(stream: BoundaryStream(source), boundaries: [])
        let invalid = parser.parseWithRecovery(stream: BoundaryStream(source), boundaries: [
            .init(scope: .init(name: "NotInGrammar"), opening: .string(string: "{"), closing: .string(string: "}"),
                  synchronization: [.meta(.eof)], discardUnmatchedClosing: true)])
        #expect(sameRepairs(baseline.recoveryEdits, empty.recoveryEdits))
        #expect(sameRepairs(baseline.recoveryEdits, invalid.recoveryEdits))
        #expect(baseline.status == empty.status && baseline.status == invalid.status)
        #expect(leaves(baseline.tree, source: source) == leaves(empty.tree, source: source))
    }
}
