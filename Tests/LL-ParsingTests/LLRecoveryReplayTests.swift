import Foundation
import Testing
import Grammar
import Lexer
import Parser
@testable import LL_Parsing

private struct ReplayStream: TokenStream {
    let source = "a😀b"
    var count: Int { 3 }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let start = source.index(source.startIndex, offsetBy: position)
        let range = start..<source.index(after: start)
        return (Terminal(string: String(source[range])), range)
    }
}

struct LLRecoveryReplayTests {
    @Test func originalCursorCoordinatesTranslateToEvolvingCoordinates() throws {
        let stream = ReplayStream()
        let replay = try LLRecoveryReplay(stream: stream, edits: [
            .insert(terminal: Terminal(string: "x"), atToken: 0),
            .insert(terminal: Terminal(string: "y"), atToken: 0),
            .delete(terminal: Terminal(string: "a"), atToken: 0),
            .skip(terminals: [Terminal(string: "😀")], fromToken: 1),
            .insert(terminal: Terminal(string: "z"), atToken: 3)])
        #expect(replay.count == 4)
        let positions = replay.edits.map { edit -> Int in
            switch edit { case .insert(_, let p), .delete(_, let p), .skip(_, let p): return p }
        }
        #expect(positions == [0, 1, 2, 2, 3])
        #expect(replay.terminal(at: 0).range.isEmpty)
        #expect(replay.terminal(at: 3).range.lowerBound == stream.source.endIndex)
        #expect(String(stream.source[replay.terminal(at: 2).range]) == "b")
    }
    @Test func consumedOriginalTokensCannotBeDeletedTwice() {
        #expect(throws: (any Error).self) { try LLRecoveryReplay(stream: ReplayStream(), edits:
            [.delete(terminal: Terminal(string: "a"), atToken: 0),
             .delete(terminal: Terminal(string: "😀"), atToken: 0)]) }
        #expect(throws: (any Error).self) { try LLRecoveryReplay(stream: ReplayStream(), edits:
            [.skip(terminals: [Terminal(string: "a"), Terminal(string: "😀")], fromToken: 0),
             .insert(terminal: Terminal(string: "x"), atToken: 1)]) }
    }
    @Test func invalidCoordinatesAndWrongDeletedTerminalFailClosed() {
        #expect(throws: (any Error).self) { try LLRecoveryReplay(stream: ReplayStream(), edits:
            [.delete(terminal: Terminal(string: "wrong"), atToken: 0)]) }
        #expect(throws: (any Error).self) { try LLRecoveryReplay(stream: ReplayStream(), edits:
            [.insert(terminal: Terminal(string: "x"), atToken: 4)]) }
        #expect(throws: (any Error).self) { try LLRecoveryReplay(stream: ReplayStream(), edits:
            [.insert(terminal: Terminal(string: "x"), atToken: 2),
             .insert(terminal: Terminal(string: "x"), atToken: 1)]) }
    }
}
