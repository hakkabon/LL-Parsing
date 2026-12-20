import Grammar
import Lexer
import Parser

/// Replays LL repairs without changing authored text. LL's cursor always counts
/// original input tokens; Parser's recovery source map counts the evolving stream.
/// This adapter translates that contract once, independently of any language kit.
/// A successful replay is not proof of a complete derivation: parse it strictly.
public struct LLRecoveryReplay: TokenStream {
    public enum ReplayError: Error { case invalidPosition(Int), terminalMismatch(Int) }
    public let source: String
    public let edits: [RecoveryEdit]
    private let elements: [(terminal: Terminal, range: Range<String.Index>)]
    public var count: Int { elements.count }
    public func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) { elements[position] }

    public init<S: TokenStream>(stream: S, edits originalEdits: [RecoveryEdit]) throws {
        source = stream.source
        let original = try stream.terminals()
        var elements = original
        var edits: [RecoveryEdit] = []
        var delta = 0
        var lastPosition = 0
        for edit in originalEdits {
            let position: Int
            switch edit {
            case .insert(_, let p), .delete(_, let p), .skip(_, let p): position = p
            }
            guard position >= lastPosition, position <= original.count else { throw ReplayError.invalidPosition(position) }
            lastPosition = position
            let index = position + delta
            guard index >= 0, index <= elements.count else { throw ReplayError.invalidPosition(position) }
            switch edit {
            case .insert(let terminal, _):
                let anchor = position < original.count ? original[position].range.lowerBound : source.endIndex
                elements.insert((terminal, anchor..<anchor), at: index)
                edits.append(.insert(terminal: terminal, atToken: index))
                delta += 1
            case .delete(let terminal, _):
                guard index < elements.count, terminal.matches(elements[index].terminal) else { throw ReplayError.terminalMismatch(position) }
                elements.remove(at: index)
                edits.append(.delete(terminal: terminal, atToken: index))
                delta -= 1
                lastPosition = position + 1
            case .skip(let terminals, _):
                guard terminals.count <= elements.count - index else { throw ReplayError.invalidPosition(position) }
                for (offset, terminal) in terminals.enumerated() {
                    guard terminal.matches(elements[index + offset].terminal) else { throw ReplayError.terminalMismatch(position + offset) }
                }
                elements.removeSubrange(index..<(index + terminals.count))
                edits.append(.skip(terminals: terminals, fromToken: index))
                delta -= terminals.count
                lastPosition = position + terminals.count
            }
        }
        self.elements = elements
        self.edits = edits
    }
}
