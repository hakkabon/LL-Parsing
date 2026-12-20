import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

/// Deliberately uses '%' rather than a programming-language separator. Trivia
/// stays in source coordinates without participating in grammar prediction.
private struct ContinuationStream: TokenStream {
    let source: String
    private var indices: [String.Index] { source.indices.filter { !source[$0].isWhitespace } }
    var count: Int { indices.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let index = indices[position]
        return (Terminal(string: String(source[index])), index..<source.index(after: index))
    }
}
private func continuationParser() throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : Const Var Stmt '.'
        Const : 'c' 'n' Tail '%' | ε
        Var : 'v' 'n' Tail '%' | ε
        Tail : ',' 'n' Tail | ε
        Stmt : 'n' '=' 'n' | 'b' 'e'
        """, start: "Doc"))
}

struct NullableContinuationRecoveryTests {
    @Test(arguments: ["vnn=n.", "cnvn%n=n.", "cnvnn=n.", "vnbe.", "c n\r\nv n\r\nn=n."])
    func missingSeparatorsPreserveEveryAuthoredToken(_ source: String) throws {
        let parser = try continuationParser()
        let stream = ContinuationStream(source: source)
        let result = parser.parseWithRecovery(stream: stream)
        #expect(result.status == .recovered)
        #expect(!result.recoveryEdits.isEmpty)
        for edit in result.recoveryEdits {
            guard case .insert(let terminal, _) = edit else {
                Issue.record("A missing separator must not delete authored input")
                continue
            }
            #expect(terminal == Terminal(string: "%"))
        }
        #expect(result.diagnostics.count == result.recoveryEdits.count)
        #expect(result.diagnostics.allSatisfy { $0.reason == .missingToken })
        let replay = try LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)
        #expect(throws: Never.self) { try parser.parse(stream: replay) }
    }

    @Test func validInputsKeepTheirNativeTreeWithoutRecovery() throws {
        let parser = try continuationParser()
        for source in ["cn%vn%n=n.", "vn%be.", "n=n.", "vn,n%n=n."] {
            let stream = ContinuationStream(source: source)
            let result = parser.parseWithRecovery(stream: stream)
            #expect(result.status == .accepted)
            #expect(result.recoveryEdits.isEmpty)
            #expect(result.diagnostics.isEmpty)
            #expect(String(describing: result.tree) == String(describing: Optional(try parser.parse(stream: stream))))
        }
    }

    @Test func mandatoryTailsAndUnrelatedTokensAreNotMadeNullable() throws {
        let parser = try LLParser(grammar: Grammar(wsn:
            "Doc : 'v' Tail '%' 'n' '.'\nTail : 'a'", start: "Doc"))
        let result = parser.parseWithRecovery(stream: ContinuationStream(source: "vn."))
        #expect(!result.diagnostics.isEmpty)
        #expect(result.diagnostics.first?.reason == .noViableAlternative)
        // A nonnullable tail cannot be erased merely to reach a convenient token.
        let replay = try LLRecoveryReplay(stream: ContinuationStream(source: "vn."), edits: result.recoveryEdits)
        #expect(throws: (any Error).self) { try parser.parse(stream: replay) }
    }

    @Test func strayTokenDeletionKeepsItsExistingPreference() throws {
        let parser = try continuationParser()
        let result = parser.parseWithRecovery(stream: ContinuationStream(source: "vn?%n=n."))
        // The next input token already is the separator; do not invent one and
        // assume that '?' starts the statement. Ordinary panic policy applies.
        #expect(!result.recoveryEdits.isEmpty)
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == Terminal(string: "%") }
            return false
        })
    }

    @Test func deferredLexicalErrorsAreNotContinuationEOF() throws {
        struct FailingStream: TokenStream {
            struct LexicalError: Error {}
            let source = "vn?"
            var count: Int { 3 }
            func terminal(at position: Int) throws -> (terminal: Terminal, range: Range<String.Index>) {
                if position == 2 { throw LexicalError() }
                return ContinuationStream(source: source).terminal(at: position)
            }
        }
        let parser = try LLParser(grammar: Grammar(wsn:
            "Doc : 'v' Tail '%' Stmt\nTail : ',' 'n' | ε\nStmt : 'n'", start: "Doc"))
        let result = parser.parseWithRecovery(stream: FailingStream())
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == Terminal(string: "%") }
            return false
        })
    }

    @Test func missingCommaDoesNotInventADeclarationSeparator() throws {
        let result = try continuationParser().parseWithRecovery(stream: ContinuationStream(source: "vnn,n%n=n."))
        #expect(!result.recoveryEdits.isEmpty)
        #expect(!result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == Terminal(string: "%") }
            return false
        })
    }

    @Test func nullableChainsKeepTheirGrammarNodes() throws {
        let parser = try LLParser(grammar: Grammar(wsn:
            "Doc : 'v' Tail '%' 'n' '=' 'n' '.'\nTail : Child\nChild : ',' 'n' | ε", start: "Doc"))
        let stream = ContinuationStream(source: "vn=n.")
        let result = parser.parseWithRecovery(stream: stream)
        #expect(result.status == .recovered)
        #expect(result.recoveryEdits.count == 1)
        guard case .node(_, let children) = result.tree,
              case .node(let tail, let nested) = children[1],
              case .node(let child, let empty) = nested[0] else {
            Issue.record("Nullable grammar reductions must not become abandoned nodes")
            return
        }
        #expect(tail.name == "Tail" && child.name == "Child" && empty.isEmpty)
        #expect(throws: Never.self) { try parser.parse(stream: LLRecoveryReplay(stream: stream, edits: result.recoveryEdits)) }
    }

    @Test func ambiguousNullableOrContinuationProductionsDoNotAuthorizeInsertion() throws {
        for rules in [
            "Tail : A | B\nA : ε\nB : ε\nStmt : 'n' '=' 'n'",
            "Tail : ε\nStmt : 'n' '=' 'n' | 'n' 'n'",
        ] {
            let parser = try LLParser(grammar: Grammar(wsn: "Doc : 'v' Tail '%' Stmt '.'\n" + rules, start: "Doc"))
            let result = parser.parseWithRecovery(stream: ContinuationStream(source: "vn=n."))
            #expect(!result.diagnostics.isEmpty)
            #expect(!result.recoveryEdits.contains {
                if case .insert(let terminal, _) = $0 { return terminal == Terminal(string: "%") }
                return false
            })
        }
    }

    // String.Index debug flags differ after cache relocation. Compare authored
    // coordinates and grammar shape, not that implementation detail.
    private func signature(_ tree: ParseTree?, source: String) -> [String] {
        guard let tree else { return ["nil"] }
        switch tree {
        case .empty: return ["empty"]
        case .leaf(let range): return ["leaf:\(NSRange(range, in: source))"]
        case .node(let rule, let children):
            return ["\(rule.name):\(children.count)"] + children.flatMap { signature($0, source: source) }
        }
    }

    @Test func warmRecoveryMatchesFreshAndDoesNotRetainRepairCompletions() throws {
        let parser = try continuationParser()
        var session = LLParseSession()
        var previousRecovered = false
        for source in ["cn%vn%n=n.", "cnvnn=n.", "cn%vn%n=n."] {
            let stream = ContinuationStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            #expect(signature(warm.tree, source: source) == signature(fresh.tree, source: source))
            if previousRecovered { #expect(session.metrics.reusedRules == 0) }
            previousRecovered = warm.status != .accepted
        }
    }
}
