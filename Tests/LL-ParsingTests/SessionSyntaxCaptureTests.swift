import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct CaptureStream: TokenStream {
    let source: String
    var count: Int { source.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let index = source.index(source.startIndex, offsetBy: position)
        return (Terminal(string: String(source[index])), index..<source.index(after: index))
    }
}

struct SessionSyntaxCaptureTests {
    @Test func annotatedReuseMatchesFreshIncludingUnicodeAndRecoveryTransitions() throws {
        let parser = try LLParser(grammar: Grammar(wsn: "Doc : Items\nItems : Item Items | ε\nItem : 'x' | 'y' | '😀' | Group\nGroup : '{' Items '}'", start: "Doc"))
        var session = LLParseSession()
        var sawReuse = false
        for source in ["{x}{x}{x}", "{x}{x}{x}", "😀{x}{x}{x}", "😀{y}{x}{x}", "{x{x}", "{x}{x}{x}", "{y}{x}{x}"] {
            let stream = CaptureStream(source: source)
            let warm = session.parseWithRecoverySyntax(parser: parser, stream: stream)
            let fresh = parser.parseWithRecoverySyntax(stream: stream)
            #expect(warm.syntax == fresh.syntax)
            #expect(warm.result.status == fresh.result.status)
            #expect(warm.result.diagnostics.map(\.description) == fresh.result.diagnostics.map(\.description))
            #expect(warm.result.recoveryEdits.map(\.description) == fresh.result.recoveryEdits.map(\.description))
            if warm.result.status == .accepted {
                sawReuse = sawReuse || session.metrics.reusedRules > 0
                #expect(warm.syntax?.leafs.compactMap { if case .source(let i) = $0 { return i }; return nil } == Array(0..<stream.count))
            }

        }
        #expect(sawReuse)
        session.reset()
        _ = session.parseWithRecoverySyntax(parser: parser, stream: CaptureStream(source: "{y}{x}{x}"))
        #expect(session.metrics.reusedRules == 0)
    }

    @Test func randomizedAnnotatedEditsMatchFreshProvenance() throws {
        let parser = try LLParser(grammar: Grammar(wsn: "Doc : Items\nItems : Item Items | ε\nItem : 'x' | 'y' | '😀' | Group\nGroup : '{' Items '}'", start: "Doc"))
        var session = LLParseSession()
        var characters = Array("{x}{y}{x}")
        var seed: UInt64 = 913
        let alphabet = Array("xy{}😀!")
        for _ in 0..<80 {
            seed = seed &* 6364136223846793005 &+ 1
            let offset = Int(seed % UInt64(characters.count + 1))
            if offset < characters.count && seed % 3 == 0 { characters.remove(at: offset) }
            else { characters.insert(alphabet[Int((seed >> 8) % UInt64(alphabet.count))], at: offset) }
            let stream = CaptureStream(source: String(characters))
            let warm = session.parseWithRecoverySyntax(parser: parser, stream: stream)
            let fresh = parser.parseWithRecoverySyntax(stream: stream)
            #expect(warm.syntax == fresh.syntax)
            #expect(warm.result.status == fresh.result.status)
            #expect(warm.result.diagnostics.map(\.description) == fresh.result.diagnostics.map(\.description))
            #expect(warm.result.recoveryEdits.map(\.description) == fresh.result.recoveryEdits.map(\.description))
        }
    }

    @Test func classicAndAnnotatedSessionCallsCanShareAcceptedMemos() throws {
        let grammar = try Grammar(wsn: "Doc : Items\nItems : 'x' Items | ε", start: "Doc")
        let parser = LLParser(grammar: grammar)
        let stream = CaptureStream(source: "xxx")
        var session = LLParseSession()
        _ = session.parse(parser: parser, stream: stream)
        let captured = session.parseWithRecoverySyntax(parser: parser, stream: stream)
        #expect(captured.syntax == parser.parseWithRecoverySyntax(stream: stream).syntax)
        #expect(session.metrics.reusedRules > 0 && session.metrics.reusedTokens > 0)
        _ = session.parseWithRecoverySyntax(parser: LLParser(grammar: grammar), stream: stream)
        #expect(session.metrics.reusedRules == 0)
    }

    @Test func acceptedMemoCaptureRejectsEmptyRecoveryLeavesWithoutMutatingStack() throws {
        let capture = LLRecoverySyntaxCapture()
        #expect(!capture.reused(.node(.init(name: "X"), children: [.empty]), from: 0, to: 1))
        #expect(capture.root == nil)
        #expect(!capture.reused(.node(.init(name: "X"), children: []), from: 0, to: 1))
        #expect(capture.root == nil)
    }
}
