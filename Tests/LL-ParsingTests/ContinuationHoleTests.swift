import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct HoleStream: TokenStream {
    let source: String
    var count: Int { source.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let start = source.index(source.startIndex, offsetBy: position)
        return (Terminal(string: String(source[start])), start..<source.index(after: start))
    }
}

struct ContinuationHoleTests {
    private func parser(enabled: Bool = true, relation: String = "'<' | '>'") throws -> LLParser {
        try LLParser(grammar: Grammar(wsn: """
            Doc : 'w' Expr Rel Expr '?' 'n' '=' Expr '!'
            Expr : 'n' Tail
            Tail : '+' 'n' Tail | ε
            Rel : \(relation)
            """, start: "Doc"), continuationInsertionTerminals: ["<", ">", "+", "?", "!"],
            continuationHoleNonterminals: enabled ? [.init(name: "Rel")] : [])
    }

    @Test(arguments: ["wnn?n=n!", "wn+nn+n?n=n!"])
    func preservesBothValuesAndBody(_ text: String) throws {
        let parser = try parser()
        let stream = HoleStream(source: text)
        let result = parser.parseWithRecoverySyntax(stream: stream)
        #expect(result.result.status == .recovered && result.result.recoveryEdits.isEmpty)
        #expect(result.result.diagnostics.count == 1)
        let syntax = try #require(result.syntax)
        #expect(syntax.leafs.filter { if case .hole = $0 { return true }; return false }.count == 1)
        #expect(syntax.leafs.contains { if case .hole(let rule, _) = $0 { return rule.name == "Rel" }; return false })
        #expect(syntax.leafs.compactMap { if case .source(let i) = $0 { return i }; return nil } == Array(0..<stream.count))
        #expect(throws: (any Error).self) { try parser.parse(stream: stream) }
    }

    @Test(arguments: ["wn?n=n!", "wn", "wn+?n=n!"])
    func absentRightValueAndEOFDoNotAuthorizeHole(_ text: String) throws {
        let result = try parser().parseWithRecoverySyntax(stream: HoleStream(source: text))
        // Existing FOLLOW recovery may create a later hole after panic skips;
        // it must not be confused with the new source-preserving decision.
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Missing Rel before") })
    }

    @Test func defaultPolicyDoesNotOptIn() throws {
        let result = try parser(enabled: false).parseWithRecoverySyntax(stream: HoleStream(source: "wnn?n=n!"))
        // Existing FOLLOW recovery may create a later hole after panic skips;
        // it must not be confused with the new source-preserving decision.
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Missing Rel before") })
    }

    @Test(arguments: ["'r'", "'<' | ε", "'<' '>'"])
    func unconfiguredNullableOrCompoundRolesAreNotOmitted(_ relation: String) throws {
        let result = try parser(relation: relation).parseWithRecoverySyntax(stream: HoleStream(source: "wnn?n=n!"))
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Missing Rel before") })
    }

    @Test func lexicalFailureCannotProveContinuation() throws {
        struct BadStream: TokenStream {
            struct Failure: Error {}
            let source = "wnn?n=n!"
            var count: Int { source.count }
            func terminal(at position: Int) throws -> (terminal: Terminal, range: Range<String.Index>) {
                if position == 3 { throw Failure() }
                return HoleStream(source: source).terminal(at: position)
            }
        }
        let result = try parser().parseWithRecoverySyntax(stream: BadStream())
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Missing Rel before") })
    }

    @Test func boundariesKeepPriorityAndWarmExecutionMatchesFresh() throws {
        let parser = try parser()
        let boundary = LLRecoveryBoundary(scope: .init(name: "Doc"), opening: "w", closing: "!", synchronization: [.meta(.eof)])
        let bounded = parser.parseWithRecoverySyntax(stream: HoleStream(source: "wnn?n=n!"), boundaries: [boundary])
        #expect(!bounded.result.diagnostics.contains { $0.message.hasPrefix("Missing Rel before") })
        var session = LLParseSession()
        for source in ["wn<n?n=n!", "wnn?n=n!", "wn<n?n=n!"] {
            let stream = HoleStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            if source == "wnn?n=n!" { #expect(session.metrics.recoveryFallback) }
        }
        #expect(session.metrics.reusedRules == 0)
    }

    @Test func authoredOperatorRetainsNormalAcceptance() throws {
        let result = try parser().parseWithRecoverySyntax(stream: HoleStream(source: "wn<n?n=n!"))
        #expect(result.result.status == .accepted && result.result.diagnostics.isEmpty)
    }
}
