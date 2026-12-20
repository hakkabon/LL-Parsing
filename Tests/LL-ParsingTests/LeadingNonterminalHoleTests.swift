import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct LeadingStream: TokenStream {
    let source: String
    var count: Int { source.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let start = source.index(source.startIndex, offsetBy: position)
        return (Terminal(string: String(source[start])), start..<source.index(after: start))
    }
}
private func leadingParser(condition: String = "'o' Expr | Expr Rel Expr", enabled: Bool = true) throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : 'w' Condition '?' Stmt '!'
        Condition : \(condition)
        Expr : 'n' Tail
        Tail : '+' 'n' Tail | ε
        Rel : '<' | '>'
        Stmt : 'n' '=' Expr
        A : 'n'
        B : 'n'
        Maybe : 'o' | ε
        """, start: "Doc"), continuationInsertionTerminals: enabled ? ["<", ">", "?", "+", "!"] : [])
}

struct LeadingNonterminalHoleTests {
    @Test(arguments: ["<", ">"])
    func leadingValueHoleRetainsEveryAuthoredToken(_ operation: String) throws {
        let parser = try leadingParser()
        let stream = LeadingStream(source: "w\(operation)n?n=n!")
        let result = parser.parseWithRecoverySyntax(stream: stream)
        #expect(result.result.status == .recovered)
        #expect(result.result.recoveryEdits.isEmpty)
        let syntax = try #require(result.syntax)
        #expect(syntax.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: 1)))
        #expect(syntax.leafs.compactMap { leaf -> Int? in
            if case .source(let index) = leaf { return index }; return nil
        } == Array(0..<stream.count))
        #expect(result.result.diagnostics.count == 1)
        #expect(result.result.diagnostics.first?.context.last?.name == "Expr")
        #expect(result.result.diagnostics.first?.expected == [Terminal(string: "n")])
        #expect(throws: (any Error).self) { try parser.parse(stream: stream) }
    }

    @Test func ambiguousProductionsDoNotChooseAValueRoleByOrder() throws {
        let parser = try leadingParser(condition: "A Rel Expr | B Rel Expr")
        let result = parser.parseWithRecoverySyntax(stream: LeadingStream(source: "w<n?n=n!"))
        #expect(result.result.diagnostics.first?.context.last?.name == "Condition")
        #expect(!(result.syntax?.leafs.contains(.hole(rule: .init(name: "A"), atToken: 1)) ?? false))
        #expect(!(result.syntax?.leafs.contains(.hole(rule: .init(name: "B"), atToken: 1)) ?? false))
    }

    @Test(arguments: ["'n' Rel Expr", "Maybe Expr Rel Expr"])
    func terminalsAndNullablePrefixesAreNotOmitted(_ production: String) throws {
        let result = try leadingParser(condition: production).parseWithRecoverySyntax(stream: LeadingStream(source: "w<n?n=n!"))
        #expect(result.result.diagnostics.first?.context.last?.name == "Condition")
        #expect(!result.result.recoveryEdits.contains {
            if case .insert(let terminal, _) = $0 { return terminal == "n" }; return false
        })
    }

    @Test func followingValueAndValidLookaheadAreRequired() throws {
        let parser = try leadingParser()
        let missingRight = parser.parseWithRecoverySyntax(stream: LeadingStream(source: "w<?n=n!"))
        #expect(missingRight.result.diagnostics.first?.context.last?.name == "Condition")
        struct BadNext: TokenStream {
            struct Failure: Error {}
            let source = "w<n?n=n!"
            var count: Int { source.count }
            func terminal(at position: Int) throws -> (terminal: Terminal, range: Range<String.Index>) {
                if position == 2 { throw Failure() }
                return LeadingStream(source: source).terminal(at: position)
            }
        }
        let invalid = parser.parseWithRecoverySyntax(stream: BadNext())
        #expect(invalid.result.diagnostics.first?.context.last?.name == "Condition")
        #expect(!(invalid.syntax?.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: 1)) ?? false))
    }

    @Test func existingFOLLOWResumptionKeepsItsHoleAndEpsilonShape() throws {
        let parser = try leadingParser()
        let result = parser.parseWithRecoverySyntax(stream: LeadingStream(source: "wo?n=n!"))
        let syntax = try #require(result.syntax)
        #expect(syntax.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: 2)))
        #expect(result.result.diagnostics.first?.message.hasPrefix("Unexpected") == true)
        #expect(result.result.recoveryEdits.isEmpty)
        let valid = parser.parseWithRecoverySyntax(stream: LeadingStream(source: "won?n=n!"))
        #expect(valid.result.status == .accepted)
        #expect(!(valid.syntax?.leafs.contains { if case .hole = $0 { return true }; return false } ?? true))
    }

    @Test func vocabularyAndBoundaryPoliciesRemainExplicit() throws {
        let stream = LeadingStream(source: "w<n?n=n!")
        let legacy = try leadingParser(enabled: false).parseWithRecoverySyntax(stream: stream)
        #expect(legacy.result.diagnostics.first?.context.last?.name == "Condition")
        let boundary = LLRecoveryBoundary(scope: .init(name: "Doc"), opening: "w", closing: "!", synchronization: [.meta(.eof)])
        let configured = try leadingParser().parseWithRecoverySyntax(stream: stream, boundaries: [boundary])
        #expect(configured.result.diagnostics.first?.context.last?.name == "Condition")
    }

    @Test func warmAndFreshResultsAgreeAndHoleMemosAreNotRetained() throws {
        let parser = try leadingParser()
        var session = LLParseSession()
        for source in ["wn<n?n=n!", "w<n?n=n!", "wn<n?n=n!"] {
            let stream = LeadingStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            #expect(signature(warm.tree, source) == signature(fresh.tree, source))
            if source == "w<n?n=n!" { #expect(session.metrics.recoveryFallback) }
        }
        #expect(session.metrics.reusedRules == 0)
    }
    private func signature(_ tree: ParseTree?, _ source: String) -> [String] {
        guard let tree else { return ["nil"] }
        switch tree {
        case .empty: return ["empty"]
        case .leaf(let range): return ["leaf:\(NSRange(range, in: source))"]
        case .node(let rule, let children): return ["\(rule.name):\(children.count)"] + children.flatMap { signature($0, source) }
        }
    }
}
