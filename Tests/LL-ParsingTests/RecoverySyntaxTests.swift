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
private func holeParser() throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: """
        Doc : 'b' Stmt Tail 'e' '!'
        Tail : ';' Stmt Tail | ε
        Stmt : 'n' '=' Expr
        Expr : 'n'
        """, start: "Doc"))
}
private func nativeSignature(_ tree: ParseTree?, _ source: String) -> [String] {
    guard let tree else { return ["nil"] }
    switch tree {
    case .empty: return ["empty"]
    case .leaf(let range): return ["leaf:\(NSRange(range, in: source))"]
    case .node(let rule, let children):
        return ["\(rule.name):\(children.count)"] + children.flatMap { nativeSignature($0, source) }
    }
}

struct RecoverySyntaxTests {
    @Test(arguments: ["bn=;n=ne!", "bn=e!", "bn=ne!", "bn=?;n=ne!", "bn=ne"])
    func annotationUsesTheSameRecoveryRunAndOriginalCoordinates(_ source: String) throws {
        let parser = try holeParser()
        let stream = HoleStream(source: source)
        let classic = parser.parseWithRecovery(stream: stream)
        let annotated = parser.parseWithRecoverySyntax(stream: stream)
        #expect(annotated.result.status == classic.status)
        #expect(annotated.result.recoveryEdits.map(\.description) == classic.recoveryEdits.map(\.description))
        #expect(annotated.result.diagnostics.map(\.description) == classic.diagnostics.map(\.description))
        #expect(nativeSignature(annotated.result.tree, source) == nativeSignature(classic.tree, source))
        let syntax = try #require(annotated.syntax)
        if source == "bn=;n=ne!" || source == "bn=e!" {
            #expect(syntax.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: 3)))
            #expect(annotated.result.recoveryEdits.isEmpty)
            #expect(syntax.leafs.compactMap { leaf -> Int? in
                if case .source(let index) = leaf { return index }; return nil
            } == Array(0..<stream.count))
        }
        if source == "bn=?;n=ne!" {
            #expect(syntax.leafs.contains(.hole(rule: .init(name: "Expr"), atToken: 4)))
            #expect(!syntax.leafs.contains(.source(atToken: 3)))
            #expect(syntax.leafs.contains(.source(atToken: 4)))
        }
        if source == "bn=ne" {
            #expect(syntax.leafs.contains(.inserted(terminal: "!", atToken: stream.count)))
        }
    }

    @Test func realEpsilonIsDistinctFromAnAbandonedNonterminal() throws {
        let annotated = try holeParser().parseWithRecoverySyntax(stream: HoleStream(source: "bn=e!"))
        let syntax = try #require(annotated.syntax)
        guard case .node(_, let children) = syntax,
              case .node(let tail, let empty) = children[2] else {
            Issue.record("The completed nullable Tail must retain its grammar reduction")
            return
        }
        #expect(tail.name == "Tail" && empty.isEmpty)
        #expect(syntax.leafs.filter { if case .hole = $0 { return true }; return false }.count == 1)
    }

    @Test func rejectedFragmentsAreNotCompletedStartRuleSyntax() throws {
        let result = try holeParser().parseWithRecoverySyntax(stream: HoleStream(source: "bn="))
        #expect(result.result.status == .rejected)
        #expect(result.syntax == nil)
    }

    @Test func boundaryUnwindingKeepsHoleAndInsertionProvenanceSeparate() throws {
        let parser = try LLParser(grammar: Grammar(wsn: "Doc : '{' Value '}' '!'\nValue : 'n'", start: "Doc"))
        let boundary = LLRecoveryBoundary(scope: .init(name: "Doc"), opening: "{", closing: "!",
                                          synchronization: [.meta(.eof)])
        let result = parser.parseWithRecoverySyntax(stream: HoleStream(source: "{"), boundaries: [boundary])
        let syntax = try #require(result.syntax)
        #expect(syntax.leafs.contains(.hole(rule: .init(name: "Value"), atToken: 1)))
        #expect(syntax.leafs.contains(.inserted(terminal: "}", atToken: 1)))
        #expect(syntax.leafs.contains(.inserted(terminal: "!", atToken: 1)))
    }
}
