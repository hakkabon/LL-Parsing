import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct SuffixStream: TokenStream {
    let source: String
    var count: Int { source.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let start = source.index(source.startIndex, offsetBy: position)
        return (Terminal(string: String(source[start])), start..<source.index(after: start))
    }
}

struct RequiredSuffixRecoveryTests {
    private func parser(enabled: Bool = true, condition: String = "Expr Rel Expr | 'o' Expr") throws -> LLParser {
        try LLParser(grammar: Grammar(wsn: """
            Doc : 'w' Condition '?' Stmt '!'
            Condition : \(condition)
            Expr : 'n' Tail
            Tail : '+' 'n' Tail | ε
            Rel : '<' | '>'
            Stmt : 'n' '=' Expr
            """, start: "Doc"), continuationInsertionTerminals: ["<", ">", "?", "!", "+"],
            continuationHoleNonterminals: [.init(name: "Rel")], requiredSuffixBoundaries: enabled ? ["?"] : [])
    }

    @Test(arguments: ["wn?n=n!", "wn+n?n=n!"])
    func retainsPrefixAndBodyAtAuthoredBoundary(_ source: String) throws {
        let parser = try parser()
        let stream = SuffixStream(source: source)
        let result = parser.parseWithRecoverySyntax(stream: stream)
        #expect(result.result.status == .recovered && result.result.recoveryEdits.isEmpty)
        #expect(result.result.diagnostics.count == 1)
        let syntax = try #require(result.syntax)
        let point = source.distance(from: source.startIndex, to: try #require(source.firstIndex(of: "?")))
        #expect(syntax.leafs.contains(.hole(rule: .init(name: "Rel"), atToken: point)))
        #expect(syntax.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: point)))
        #expect(syntax.leafs.compactMap { if case .source(let i) = $0 { return i }; return nil } == Array(0..<stream.count))
        #expect(throws: (any Error).self) { try parser.parse(stream: stream) }
    }

    @Test(arguments: ["w?n=n!", "wn", "wnn=n!", "wn+?n=n!"])
    func absentPrefixBoundaryOrFollowingTokenDoesNotProveSuffix(_ source: String) throws {
        let result = try parser().parseWithRecoverySyntax(stream: SuffixStream(source: source))
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Incomplete required suffix") })
    }

    @Test func requiredTerminalsAndSecondReductionsAreNotCrossed() throws {
        for condition in ["Expr Rel '=' Expr", "Inner", "Expr Rel"] {
            let parser = try LLParser(grammar: Grammar(wsn: """
                Doc : 'w' Condition '?' Stmt '!'
                Condition : \(condition)
                Inner : Expr Rel Expr
                Expr : 'n' Tail
                Tail : '+' 'n' Tail | ε
                Rel : '<' | '>'
                Stmt : 'n' '=' Expr
                """, start: "Doc"), continuationInsertionTerminals: ["<", ">", "?"],
                continuationHoleNonterminals: [.init(name: "Rel")], requiredSuffixBoundaries: ["?"])
            let result = parser.parseWithRecoverySyntax(stream: SuffixStream(source: "wn?n=n!"))
            #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Incomplete required suffix") })
        }
    }

    @Test func defaultAndBoundaryPoliciesRemainUnchanged() throws {
        let stream = SuffixStream(source: "wn?n=n!")
        let disabled = try parser(enabled: false).parseWithRecoverySyntax(stream: stream)
        #expect(!disabled.result.diagnostics.contains { $0.message.hasPrefix("Incomplete required suffix") })
        let boundary = LLRecoveryBoundary(scope: .init(name: "Doc"), opening: "w", closing: "!", synchronization: [.meta(.eof)])
        let bounded = try parser().parseWithRecoverySyntax(stream: stream, boundaries: [boundary])
        #expect(!bounded.result.diagnostics.contains { $0.message.hasPrefix("Incomplete required suffix") })
    }

    @Test func lexicalFailureDoesNotProveContinuation() throws {
        struct BadStream: TokenStream {
            struct Failure: Error {}
            let source = "wn?n=n!"
            var count: Int { source.count }
            func terminal(at position: Int) throws -> (terminal: Terminal, range: Range<String.Index>) {
                if position == 3 { throw Failure() }
                return SuffixStream(source: source).terminal(at: position)
            }
        }
        let result = try parser().parseWithRecoverySyntax(stream: BadStream())
        #expect(!result.result.diagnostics.contains { $0.message.hasPrefix("Incomplete required suffix") })
    }

    @Test func warmAndFreshRecoveryAgree() throws {
        let parser = try parser()
        var session = LLParseSession()
        for source in ["wn<n?n=n!", "wn?n=n!", "wn<n?n=n!"] {
            let stream = SuffixStream(source: source)
            let warm = session.parse(parser: parser, stream: stream)
            let fresh = parser.parseWithRecovery(stream: stream)
            #expect(warm.status == fresh.status)
            #expect(warm.recoveryEdits.map(\.description) == fresh.recoveryEdits.map(\.description))
            #expect(warm.diagnostics.map(\.description) == fresh.diagnostics.map(\.description))
            if source == "wn?n=n!" { #expect(session.metrics.recoveryFallback) }
        }
        #expect(session.metrics.reusedRules == 0)
    }
}
