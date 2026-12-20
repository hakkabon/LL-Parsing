import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct EOFStream: TokenStream {
    let source: String
    private var indices: [String.Index] { source.indices.filter { !source[$0].isWhitespace } }
    var count: Int { indices.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let index = indices[position]
        return (Terminal(string: String(source[index])), index..<source.index(after: index))
    }
}
private func eofParser(enabled: Bool = true) throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : 'v' 'n' Names '%' Expr '!'
        Names : ',' 'n' Names | ε
        Expr : 'n' More
        More : '+' 'n' More | ε
        """, start: "Doc"), eofCompletionTerminals: enabled ? [Terminal(string: "%"), Terminal(string: "!")] : [])
}
private func eofSignature(_ tree: ParseTree?, source: String) -> [String] {
    guard let tree else { return ["nil"] }
    switch tree {
    case .empty: return ["empty"]
    case .leaf(let range): return ["leaf:\(NSRange(range, in: source))"]
    case .node(let rule, let children):
        return ["\(rule.name):\(children.count)"] + children.flatMap { eofSignature($0, source: source) }
    }
}

struct EOFCompletionRecoveryTests {
    @Test(arguments: ["vn%n", "v n%n+n\r\n"])
    func nullableTailsExposeOnlyPermittedFinalPunctuation(_ source: String) throws {
        let parser = try eofParser()
        let stream = EOFStream(source: source)
        let result = parser.parseWithRecovery(stream: stream)
        #expect(result.status == .recovered)
        #expect(result.recoveryEdits.count == 1)
        guard case .insert(let terminal, let position) = try #require(result.recoveryEdits.first) else {
            Issue.record("Expected final punctuation insertion")
            return
        }
        #expect(terminal == Terminal(string: "!"))
        #expect(position == stream.count)
        #expect(result.diagnostics.count == 1)
        #expect(result.diagnostics.first?.reason == .missingToken)
        #expect(result.diagnostics.first?.source == source)
        let replay = try LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)
        #expect(replay.terminal(at: replay.count - 1).range == source.endIndex..<source.endIndex)
        #expect(throws: Never.self) { try parser.parse(stream: replay) }
    }

    @Test func pendingRequiredExpressionsPreventNullableEOFCompletion() throws {
        let result = try eofParser().parseWithRecovery(stream: EOFStream(source: "vn"))
        #expect(result.status == .rejected)
        #expect(result.recoveryEdits.isEmpty)
    }

    @Test(arguments: ["v", "vn%", "vn%n+", "vn,"])
    func missingSemanticTokensAreNeverSynthesized(_ source: String) throws {
        let result = try eofParser().parseWithRecovery(stream: EOFStream(source: source))
        #expect(result.status == .rejected)
        #expect(result.recoveryEdits.isEmpty)
    }

    @Test func severalEOFInsertionsRetainOrderAndNullableGrammarNodes() throws {
        let parser = try LLParser(grammar: Grammar(wsn:
            "Doc : '😀' Tail ')' '!'\nTail : Nested\nNested : 'n' | ε", start: "Doc"),
            eofCompletionTerminals: [Terminal(string: ")"), Terminal(string: "!")])
        let stream = EOFStream(source: "😀\r\n")
        let result = parser.parseWithRecovery(stream: stream)
        #expect(result.status == .recovered)
        #expect(result.recoveryEdits.map(\.description) == ["insert \")\" at token 1", "insert \"!\" at token 1"])
        guard case .node(_, let children) = result.tree,
              case .node(let tail, let nested) = children[1],
              case .node(let child, let empty) = nested[0] else {
            Issue.record("EOF completion must retain real nullable reductions")
            return
        }
        #expect(tail.name == "Tail" && child.name == "Nested" && empty.isEmpty)
        let replay = try LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)
        #expect(throws: Never.self) { try parser.parse(stream: replay) }
        #expect(replay.terminal(at: 1).range.isEmpty && replay.terminal(at: 2).range.isEmpty)
    }

    @Test func ambiguousNullableProductionsAndNonFiniteSuffixesAbstain() throws {
        for rules in ["Tail : A | B\nA : ε\nB : ε", "Tail : Nested\nNested : A | B\nA : ε\nB : ε", "Tail : ε"] {
            let suffix = rules.contains("A | B") ? "'!'" : "'n' '!'"
            let parser = try LLParser(grammar: Grammar(wsn: "Doc : 'v' Tail " + suffix + "\n" + rules, start: "Doc"),
                eofCompletionTerminals: [Terminal(string: "!")])
            let result = parser.parseWithRecovery(stream: EOFStream(source: "v"))
            #expect(result.status == .rejected)
            #expect(result.recoveryEdits.isEmpty)
        }
    }

    @Test func patternVocabularyCannotAuthorizeInventedInsertionSpellings() throws {
        let parser = try LLParser(grammar: Grammar(wsn:
            "Doc : 'v' Tail '!'\nTail : 'n' | ε", start: "Doc"),
            eofCompletionTerminals: [try Terminal(expression: ".*")])
        let result = parser.parseWithRecovery(stream: EOFStream(source: "v"))
        #expect(result.status == .rejected)
        #expect(result.recoveryEdits.isEmpty)
    }

    @Test func policyIsOptInAndStrictParsingIsUnchanged() throws {
        let source = "vn%n"
        #expect(try eofParser(enabled: false).parseWithRecovery(stream: EOFStream(source: source)).status == .rejected)
        #expect(throws: (any Error).self) { try eofParser().parse(stream: EOFStream(source: source)) }
        let valid = EOFStream(source: "vn%n!")
        let old = try eofParser(enabled: false).parseWithRecovery(stream: valid)
        let new = try eofParser().parseWithRecovery(stream: valid)
        #expect(new.status == .accepted && new.recoveryEdits.isEmpty)
        #expect(eofSignature(new.tree, source: valid.source) == eofSignature(old.tree, source: valid.source))
    }

    @Test func warmAndFreshEOFRepairsAgreeWithoutRetainingRecoveryMemos() throws {
        let parser = try eofParser()
        var session = LLParseSession()
        for source in ["vn%n!", "vn%n", "vn%n!"] {
            let stream = EOFStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            #expect(eofSignature(warm.tree, source: source) == eofSignature(fresh.tree, source: source))
        }
        #expect(session.metrics.reusedRules == 0)
    }
}
