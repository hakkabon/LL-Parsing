import Grammar
import Lexer

/// Opt-in recovery for a delimited grammar scope. The scope's production must
/// begin with `opening` and end with `closing`; other productions are unchanged.
/// If the opening has no matching closer, recovery finishes the active scope
/// before a synchronization token, leaving that token for its enclosing rule.
/// Real enclosing paired closers are protected synchronization points too.
/// Matched scopes (including valid multiline constructs) are never truncated.
public struct LLRecoveryBoundary: Hashable, Sendable {
    public let scope: NonTerminal
    public let opening: Terminal
    public let closing: Terminal
    public let synchronization: [Terminal]
    public let discardUnmatchedClosing: Bool

    public init(scope: NonTerminal, opening: Terminal, closing: Terminal,
                synchronization: [Terminal], discardUnmatchedClosing: Bool = false) {
        self.scope = scope
        self.opening = opening
        self.closing = closing
        self.synchronization = synchronization
        self.discardUnmatchedClosing = discardUnmatchedClosing
    }
}

/// Pairing is indexed once per configured scope, rather than scanning
/// the document again at every newline. The stream remains the lexical owner:
/// opaque strings/comments must not expose their delimiters as structural tokens.
struct LLRecoveryBoundaryIndex {
    let unmatchedOpenings: [Set<Int>]
    let discardedClosings: Set<Int>
    let pairedClosings: [[Int: Int]]

    init<S: TokenStream>(stream: S, boundaries: [LLRecoveryBoundary]) {
        var openings: [Set<Int>] = []
        var closings = Set<Int>()
        var pairs: [[Int: Int]] = []
        for boundary in boundaries {
            var stack: [Int] = []
            var matches: [Int: Int] = [:]
            for position in 0..<stream.count {
                guard let token = try? stream.terminal(at: position).terminal else { continue }
                if token == .meta(.eof) { break }
                if boundary.opening == boundary.closing {
                    if boundary.opening.matches(token) {
                        if stack.isEmpty { stack.append(position) } else { matches[position] = stack.removeLast() }
                    }
                } else if boundary.opening.matches(token) {
                    stack.append(position)
                } else if boundary.closing.matches(token) {
                    if !stack.isEmpty { matches[position] = stack.removeLast() }
                    else if boundary.discardUnmatchedClosing { closings.insert(position) }
                }
            }
            openings.append(Set(stack))
            pairs.append(matches)
        }
        unmatchedOpenings = openings
        discardedClosings = closings
        pairedClosings = pairs
    }
}
