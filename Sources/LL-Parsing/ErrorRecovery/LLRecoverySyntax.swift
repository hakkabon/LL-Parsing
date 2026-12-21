import Grammar
import Lexer
import Parser

/// Original input coordinates, never repaired-stream ordinals. A hole consumes
/// no token and has no spelling or source identity. Insertions remain distinct
/// from holes; a real epsilon derivation is a node with no children.
public enum LLRecoverySyntaxLeaf: Hashable {
    case source(atToken: Int)
    case inserted(terminal: Terminal, atToken: Int)
    case hole(rule: NonTerminal, atToken: Int)
}

/// Reuses Parser's generic tree rather than introducing a second tree framework.
public typealias LLRecoverySyntaxTree = SyntaxTree<NonTerminal, LLRecoverySyntaxLeaf>

public struct LLRecoverySyntaxResult {
    public let result: LLParseResult
    /// Present only when recovery reaches EOF with a single start result. It
    /// may contain a hole for the start rule itself; this never proves strict
    /// acceptance of a repaired program.
    public let syntax: LLRecoverySyntaxTree?
}

public extension LLParser {
    /// One ordinary recovery run with optional source/hole provenance. This is
    /// fresh execution: no source-token memo is interpreted as annotated syntax.
    func parseWithRecoverySyntax<S: TokenStream>(stream: S,
        boundaries: [LLRecoveryBoundary] = []) -> LLRecoverySyntaxResult {
        let capture = LLRecoverySyntaxCapture()
        let result = parseWithRecovery(stream: stream, boundaries: boundaries, reuse: nil, capture: capture)
        return LLRecoverySyntaxResult(result: result,
            syntax: result.status == .rejected ? nil : capture.root)
    }
}

/// Mirrors only parser reductions and leaf emissions, not recognition. Existing
/// callers pay no tree allocation: the capture is nil unless explicitly requested.
internal final class LLRecoverySyntaxCapture {
    private var stack: [LLRecoverySyntaxTree] = []
    var root: LLRecoverySyntaxTree? { stack.count == 1 ? stack.first : nil }
    /// A memo contains accepted source syntax only. Relocated leaves map to
    /// consecutive original input ordinals; epsilon nodes stay named nodes.
    /// Build locally so a malformed memo cannot partly mutate the capture stack.
    func reused(_ tree: ParseTree, from start: Int, to end: Int) -> Bool {
        enum Task { case visit(ParseTree); case reduce(NonTerminal, Int) }
        var tasks: [Task] = [.visit(tree)]
        var results: [LLRecoverySyntaxTree] = []
        var ordinal = start
        while let task = tasks.popLast() {
            switch task {
            case .visit(.empty): return false // Recovered empties are never reusable.
            case .visit(.leaf):
                guard ordinal < end else { return false }
                results.append(.leaf(.source(atToken: ordinal)))
                ordinal += 1
            case .visit(.node(let rule, let children)):
                tasks.append(.reduce(rule, children.count))
                tasks.append(contentsOf: children.reversed().map(Task.visit))
            case .reduce(let rule, let count):
                let children = Array(results.suffix(count))
                results.removeLast(count)
                results.append(.node(rule, children: children))
            }
        }
        guard ordinal == end, results.count == 1 else { return false }
        stack.append(results[0])
        return true
    }

    func source(at position: Int) { stack.append(.leaf(.source(atToken: position))) }
    func inserted(_ terminal: Terminal, at position: Int) {
        stack.append(.leaf(.inserted(terminal: terminal, atToken: position)))
    }
    func hole(_ rule: NonTerminal, at position: Int) {
        stack.append(.leaf(.hole(rule: rule, atToken: position)))
    }
    func reduce(_ rule: NonTerminal, count: Int) {
        let children = Array(stack.suffix(count))
        stack.removeLast(count)
        stack.append(.node(rule, children: children))
    }
}
