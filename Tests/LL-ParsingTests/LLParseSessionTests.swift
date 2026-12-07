import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct SessionStream: TokenStream {
    let source: String
    var count: Int { source.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let index = source.index(source.startIndex, offsetBy: position)
        return (.string(string: String(source[index])), index..<source.index(after: index))
    }
}
private func sessionParser() throws -> LLParser {
    try LLParser(grammar: Grammar(wsn: "Doc : Items\nItems : Item Items | ε\nItem : 'x' | 'y' | '😀' | Group\nGroup : '{' Items '}'", start: "Doc"))
}
private let sessionPolicy: [LLRecoveryBoundary] = [
    .init(scope: .init(name: "Group"), opening: .string(string: "{"), closing: .string(string: "}"),
          synchronization: [.meta(.eof)], discardUnmatchedClosing: true)]
private func sessionSignature(_ result: LLParseResult, _ source: String) -> [String] {
    var parts = [result.status.rawValue]
    parts += result.diagnostics.map { "\($0.message)|\($0.range.map { NSRange($0, in: source).description } ?? "nil")|\($0.context)|\($0.expected)" }
    parts += result.recoveryEdits.map(\.description)
    var pending = result.tree.map { [$0] } ?? []
    while let node = pending.popLast() {
        switch node {
        case .leaf(let range): parts.append("leaf:\(NSRange(range, in: source))")
        case .empty: parts.append("empty")
        case .node(let rule, let children):
            parts.append("\(rule.name):\(children.count)")
            pending.append(contentsOf: children.reversed())
        }
    }
    return parts
}
struct LLParseSessionTests {
    @Test func cleanEditsReuseCompletionsAndRelocateUnicodeSuffixes() throws {
        let parser = try sessionParser()
        var session = LLParseSession()
        for source in ["{x}{x}{x}", "{x}{x}{x}", "😀{x}{x}{x}", "😀{y}{x}{x}"] {
            let stream = SessionStream(source: source)
            let actual = session.parse(parser: parser, stream: stream, boundaries: sessionPolicy)
            #expect(sessionSignature(actual, source) == sessionSignature(parser.parseWithRecovery(stream: stream, boundaries: sessionPolicy), source))
        }
        #expect(session.metrics.reusedRules > 0)
        #expect(session.metrics.reusedTokens > 0)
        #expect(session.metrics.rebuiltRules > 0)
    }
    @Test func identicalRevisionsRetainNestedEntriesForTheNextEdit() throws {
        let parser = try sessionParser()
        var session = LLParseSession()
        for source in ["{x}{x}{x}", "{x}{x}{x}", "{y}{x}{x}"] {
            _ = session.parse(parser: parser, stream: SessionStream(source: source))
        }
        #expect(session.metrics.reusedRules > 0)
        session.reset()
        _ = session.parse(parser: parser, stream: SessionStream(source: "{y}{x}{x}"))
        #expect(session.metrics.reusedRules == 0)
    }
    @Test func recoveryAndPolicyChangesNeverReplayStaleCompletions() throws {
        let parser = try sessionParser()
        var session = LLParseSession()
        for source in ["{x}{x}", "{x{x}", "{x}{x}", "{x}}{x}", "{x}{x}", "{y}{x}"] {
            let stream = SessionStream(source: source)
            let result = session.parse(parser: parser, stream: stream, boundaries: sessionPolicy)
            #expect(sessionSignature(result, source) == sessionSignature(parser.parseWithRecovery(stream: stream, boundaries: sessionPolicy), source))
            if result.status != .accepted {
                #expect(session.metrics.reusedRules == 0)
                #expect(session.metrics.recoveryFallback)
            }
        }
        _ = session.parse(parser: parser, stream: SessionStream(source: "{y}{x}"), boundaries: [])
        #expect(session.metrics.reusedRules == 0)
        _ = session.parse(parser: try sessionParser(), stream: SessionStream(source: "{y}{x}"))
        #expect(session.metrics.reusedRules == 0)
    }
    @Test func randomEditsRemainEquivalentToFreshRecovery() throws {
        let parser = try sessionParser()
        var session = LLParseSession()
        var characters = Array("{x}{x}{x}")
        var seed: UInt64 = 42
        let alphabet = Array("xy{}😀!")
        for _ in 0..<120 {
            seed = seed &* 6364136223846793005 &+ 1
            let offset = Int(seed % UInt64(characters.count + 1))
            if offset < characters.count && seed % 3 == 0 { characters.remove(at: offset) }
            else { characters.insert(alphabet[Int((seed >> 8) % UInt64(alphabet.count))], at: offset) }
            let source = String(characters)
            let stream = SessionStream(source: source)
            let result = session.parse(parser: parser, stream: stream, boundaries: sessionPolicy)
            #expect(sessionSignature(result, source) == sessionSignature(parser.parseWithRecovery(stream: stream, boundaries: sessionPolicy), source))
        }
    }
}

private struct PayloadStream: TokenStream {
    let source: String
    var count: Int { 1 }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        (.string(string: "x"), source.startIndex..<source.endIndex)
    }
}
extension LLParseSessionTests {
    @Test func canonicalUnicodeEqualityIsNotSourceIdentity() throws {
        let parser = try sessionParser()
        var session = LLParseSession()
        _ = session.parse(parser: parser, stream: PayloadStream(source: "é"))
        let source = "e\u{301}"
        let stream = PayloadStream(source: source)
        let result = session.parse(parser: parser, stream: stream)
        #expect(session.metrics.reusedRules == 0)
        #expect(sessionSignature(result, source) == sessionSignature(parser.parseWithRecovery(stream: stream), source))
    }
}
