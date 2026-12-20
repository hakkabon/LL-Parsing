import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct PrefixStream: TokenStream {
    let source: String
    private var indices: [String.Index] { source.indices.filter { !source[$0].isWhitespace } }
    var count: Int { indices.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let start = indices[position]
        return (Terminal(string: String(source[start])), start..<source.index(after: start))
    }
}

/// Different spellings from PL/0 prove that the policy is grammar-owned. Two
/// expression-tail rules and a recursive statement list obstruct a direct peek
/// at the missing separator; the virtual token must guide real LL prediction.
private func prefixParser(enabled: Bool = true) throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : 'b' Stmt MoreStmts 'e' '!'
        MoreStmts : '%' Stmt MoreStmts | ε
        Stmt : 'n' '=' Expr | 'w' Expr '?' Stmt | 'i' Expr ':' Stmt | 'c' 'n'
        Expr : Term MoreTerms
        MoreTerms : '+' Term MoreTerms | '-' Term MoreTerms | ε
        Term : 'n' MoreFactors
        MoreFactors : '*' 'n' MoreFactors | ε
        """, start: "Doc"), continuationInsertionTerminals: enabled ? ["%", "?", ":", "+", "-", "*", "e", "!"] : [])
}

struct SingleContinuationInsertionTests {
    struct Example {
        let source: String
        let missing: Terminal
    }
    static let examples: [Example] = [
        .init(source: "bn=nwn?n=ne!", missing: "%"),
        .init(source: "bn=ncne!", missing: "%"),
        .init(source: "binn=ne!", missing: ":"),
        .init(source: "bwnn=ne!", missing: "?"),
        .init(source: "b n=n\r\nw n ? n=n e!", missing: "%"),
    ]

    @Test(arguments: examples)
    func provesOneInsertionWithoutDeletingAuthoredTokens(_ example: Example) throws {
        let parser = try prefixParser()
        let stream = PrefixStream(source: example.source)
        let result = parser.parseWithRecovery(stream: stream)
        #expect(result.status == .recovered)
        #expect(result.recoveryEdits.count == 1)
        guard case .insert(let terminal, _) = try #require(result.recoveryEdits.first) else {
            Issue.record("A proven separator must not delete source")
            return
        }
        #expect(terminal == example.missing)
        #expect(result.diagnostics.count == 1)
        #expect(result.diagnostics.first?.reason == .missingToken)
        #expect(result.diagnostics.first?.expected == [example.missing])
        let replay = try LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)
        #expect(replay.count == stream.count + 1)
        #expect(throws: Never.self) { try parser.parse(stream: replay) }
    }

    @Test func ambiguousOperatorsDoNotChooseARepairBySetOrder() throws {
        let result = try prefixParser().parseWithRecovery(stream: PrefixStream(source: "bn=nne!"))
        #expect(!result.diagnostics.isEmpty)
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "+" || terminal == "-" || terminal == "*" }
            return false
        })
    }

    @Test func missingOperandsAreNotInvented() throws {
        let parser = try prefixParser()
        let stream = PrefixStream(source: "bn=e!")
        let result = parser.parseWithRecovery(stream: stream)
        let replay = try LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)
        #expect(throws: (any Error).self) { try parser.parse(stream: replay) }
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "n" }
            return false
        })
    }

    @Test func deferredLexicalErrorDoesNotBecomeEvidenceForInsertion() throws {
        struct InvalidNext: TokenStream {
            struct Failure: Error {}
            let source = "bn=ncne!"
            var count: Int { source.count }
            func terminal(at position: Int) throws -> (terminal: Terminal, range: Range<String.Index>) {
                if position == 5 { throw Failure() }
                return PrefixStream(source: source).terminal(at: position)
            }
        }
        let result = try prefixParser().parseWithRecovery(stream: InvalidNext())
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "%" }
            return false
        })
    }

    @Test func explicitBoundaryPolicyRetainsItsPriority() throws {
        let parser = try prefixParser()
        let stream = PrefixStream(source: "bn=ncne!")
        let boundary = LLRecoveryBoundary(scope: .init(name: "Doc"), opening: "b", closing: "!",
                                          synchronization: [.meta(.eof)])
        let result = parser.parseWithRecovery(stream: stream, boundaries: [boundary])
        // This conservative opt-in does not compete with boundary unwinding.
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "%" }
            return false
        })
    }

    @Test func defaultPolicyAndStrictParserRemainUnchanged() throws {
        let stream = PrefixStream(source: "bn=ncne!")
        let baseline = try prefixParser(enabled: false).parseWithRecovery(stream: stream)
        #expect(!baseline.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "%" }
            return false
        })
        #expect(throws: (any Error).self) { try prefixParser().parse(stream: stream) }
        let valid = PrefixStream(source: "bn=n%cne!")
        #expect(try prefixParser().parseWithRecovery(stream: valid).status == .accepted)
    }

    @Test func patternVocabularyDoesNotAuthorizeAnInsertion() throws {
        let grammar = try prefixParser(enabled: false).grammar
        let parser = try LLParser(grammar: grammar,
            continuationInsertionTerminals: [Terminal(expression: ".*")])
        let result = parser.parseWithRecovery(stream: PrefixStream(source: "bn=ncne!"))
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "%" }
            return false
        })
    }

    @Test func fixedVocabularyCannotFillAPatternSlotFromAnotherContext() throws {
        let raw = try Grammar(wsn: """
            Doc : 'b' Expr Tail 'e' '!'
            Expr : 'n' More
            More : '+' 'n' More | ε
            Tail : '%' 'c' 'n' | ε
            Other : Expr '%' 'c' 'n'
            """, start: "Doc")
        let pattern = try Terminal(expression: "[%:]")
        let productions = raw.productions.map { production in
            Production(goal: production.goal, rule: production.rule.map { symbol in
                production.goal.name == "Tail" && symbol == .terminal("%") ? .terminal(pattern) : symbol
            })
        }
        // FOLLOW is global: Other contributes a literal '%' even though this
        // concrete continuation requires a pattern. A virtual spelling must
        // reach an exact fixed terminal, not a compatible class in this context.
        let parser = LLParser(grammar: Grammar(productions: productions, start: raw.start, lexicalTokens: [:]),
                              continuationInsertionTerminals: ["%"])
        let result = parser.parseWithRecovery(stream: PrefixStream(source: "bncne!"))
        #expect(!result.diagnostics.contains { $0.reason == .internalError })
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "%" }
            return false
        })
    }

    @Test func cacheRecoveryUsesOriginalSourceCoordinates() throws {
        let parser = try prefixParser()
        var session = LLParseSession()
        var afterRecovery = false
        for source in ["bn=n%cne!", "bn=ncne!", "bn=n%cne!"] {
            let stream = PrefixStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            #expect(signature(warm.tree, source) == signature(fresh.tree, source))
            if warm.status == .recovered { #expect(session.metrics.recoveryFallback) }
            if afterRecovery { #expect(session.metrics.reusedRules == 0) }
            afterRecovery = warm.status != .accepted
        }
    }

    private func signature(_ tree: ParseTree?, _ source: String) -> [String] {
        guard let tree else { return ["nil"] }
        switch tree {
        case .empty: return ["empty"]
        case .leaf(let range): return ["leaf:\(NSRange(range, in: source))"]
        case .node(let rule, let children):
            return ["\(rule.name):\(children.count)"] + children.flatMap { signature($0, source) }
        }
    }
}
