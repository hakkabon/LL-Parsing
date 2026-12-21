import Foundation
import Grammar
import Lexer
import Parser

/// Work actually avoided by the predictive parser, separate from lexer reuse.
public struct LLParserReuseMetrics {
    public init() {}
    public internal(set) var reusedRules = 0
    public internal(set) var rebuiltRules = 0
    public internal(set) var reusedTokens = 0
    public internal(set) var recoveryFallback = false
}

/// An opt-in session for one parser instance and recovery policy. Completed
/// rules from accepted parses can replace prediction/reduction work on the next
/// revision. Recovery is deliberately reparsed, never replayed speculatively.
///
/// Source relocation and boundary indexing remain linear work; these metrics
/// do not claim constant-time updates or persistent CST node identity. Sessions
/// retain at most nine revisions of source buffers backing cached trees; call
/// reset() when closing a file. Nested entries expire after eight carries.
public struct LLParseSession {
    private var previous: LLNativeMemo?
    public private(set) var metrics = LLParserReuseMetrics()
    public init() {}
    public mutating func reset() { previous = nil; metrics = .init() }

    public mutating func parse<S: TokenStream>(parser: LLParser, stream: S,
                                               boundaries: [LLRecoveryBoundary] = []) -> LLParseResult {
        run(parser: parser, stream: stream, boundaries: boundaries, capture: nil)
    }

    /// Native completed-rule reuse with original-token provenance. Cached rules
    /// come only from accepted source; holes and insertions are always captured
    /// by this revision's real recovery run, never replayed from a memo.
    public mutating func parseWithRecoverySyntax<S: TokenStream>(parser: LLParser, stream: S,
        boundaries: [LLRecoveryBoundary] = []) -> LLRecoverySyntaxResult {
        let capture = LLRecoverySyntaxCapture()
        let result = run(parser: parser, stream: stream, boundaries: boundaries, capture: capture)
        return LLRecoverySyntaxResult(result: result, syntax: result.status == .rejected ? nil : capture.root)
    }

    private mutating func run<S: TokenStream>(parser: LLParser, stream: S,
        boundaries: [LLRecoveryBoundary], capture: LLRecoverySyntaxCapture?) -> LLParseResult {
        let current = LLNativeMemo(parser: parser, stream: stream, boundaries: boundaries)
        let old = previous.flatMap { $0.parser === parser && $0.boundaries == boundaries ? $0 : nil }
        let work = LLNativeReuse(old: old, current: current)
        let result = parser.parseWithRecovery(stream: stream, boundaries: boundaries, reuse: work, capture: capture)
        metrics = work.metrics
        // No recovery-dependent completion is admitted to future snapshots.
        previous = result.status == .accepted && current.valid ? current : nil
        return result
    }
}

internal final class LLNativeMemo {
    struct Token: Equatable {
        let terminal: Terminal
        let text: String
        let gap: String
        let range: NSRange
        static func == (a: Self, b: Self) -> Bool {
            a.terminal == b.terminal && a.text.utf8.elementsEqual(b.text.utf8)
                && a.gap.utf8.elementsEqual(b.gap.utf8)
        }
    }
    struct Key: Hashable { let rule: NonTerminal; let start: Int }
    struct Entry {
        let end: Int
        let tree: ParseTree
        let source: String
        let displacement: Int
        let age: Int
    }
    let parser: LLParser
    let boundaries: [LLRecoveryBoundary]
    let source: String
    var tokens: [Token] = []
    var valid = true
    var entries: [Key: Entry] = [:]

    init<S: TokenStream>(parser: LLParser, stream: S, boundaries: [LLRecoveryBoundary]) {
        self.parser = parser; self.boundaries = boundaries; source = stream.source
        var end = source.startIndex
        for position in 0..<stream.count {
            guard let (terminal, range) = try? stream.terminal(at: position), range.lowerBound >= end else {
                valid = false; break
            }
            tokens.append(.init(terminal: terminal, text: String(source[range]),
                gap: String(source[end..<range.lowerBound]), range: NSRange(range, in: source)))
            end = range.upperBound
            if terminal == .meta(.eof) { break }
        }
        // Canonical EOF makes streams with and without an explicit EOF equal.
        if tokens.last?.terminal != .meta(.eof) {
            tokens.append(.init(terminal: .meta(.eof), text: "", gap: String(source[end...]),
                                range: NSRange(location: source.utf16.count, length: 0)))
        }
    }
}

internal final class LLNativeReuse {
    let old: LLNativeMemo?
    let current: LLNativeMemo
    var metrics = LLParserReuseMetrics()
    var enabled = true
    private var prefix = 0
    private var suffix = 0

    init(old: LLNativeMemo?, current: LLNativeMemo) {
        self.old = old; self.current = current
        guard let old, old.valid, current.valid else { return }
        while prefix < min(old.tokens.count, current.tokens.count), old.tokens[prefix] == current.tokens[prefix] { prefix += 1 }
        while suffix < min(old.tokens.count, current.tokens.count) - prefix,
              old.tokens[old.tokens.count - suffix - 1] == current.tokens[current.tokens.count - suffix - 1] { suffix += 1 }
    }

    private func oldStart(_ start: Int) -> Int? {
        guard let old else { return nil }
        if start < prefix { return start }
        if start >= current.tokens.count - suffix { return start + old.tokens.count - current.tokens.count }
        return nil
    }

    func reuse(_ rule: NonTerminal, at start: Int) -> (ParseTree, Int)? {
        guard enabled, let old, let before = oldStart(start),
              let entry = old.entries[.init(rule: rule, start: before)], entry.end > before else { return nil }
        let end = start + entry.end - before
        // Include one lookahead token: epsilon decisions at the end of the
        // completion depend on it. No memo may cross the changed middle.
        guard end < current.tokens.count, entry.end < old.tokens.count,
              (entry.end < prefix || before >= old.tokens.count - suffix),
              current.tokens[end] == old.tokens[entry.end] else { return nil }
        let shift = current.tokens[start].range.location - old.tokens[before].range.location
        let tree = relocate(entry.tree, from: entry.source, by: entry.displacement + shift)
        current.entries[.init(rule: rule, start: start)] = .init(end: end, tree: tree, source: current.source, displacement: 0, age: 0)
        metrics.reusedTokens += end - start
        return (tree, end)
    }

    func record(_ rule: NonTerminal, start: Int, end: Int, tree: ParseTree) {
        metrics.rebuiltRules += 1
        guard enabled, current.valid, start < end else { return }
        current.entries[.init(rule: rule, start: start)] = .init(end: end, tree: tree, source: current.source, displacement: 0, age: 0)
    }

    /// Preserve nested completions when a parent was reused, so an identical
    /// revision does not erase opportunities for a later edit inside that parent.
    func finish() {
        guard enabled, let old else { return }
        for (key, entry) in old.entries {
            // Bound source-buffer retention during long editing sessions.
            guard entry.age < 8 else { continue }
            let start: Int
            let shift: Int
            if entry.end < prefix { start = key.start; shift = 0 }
            else if key.start >= old.tokens.count - suffix {
                start = key.start + current.tokens.count - old.tokens.count
                shift = current.tokens[start].range.location - old.tokens[key.start].range.location
            } else { continue }
            let target = LLNativeMemo.Key(rule: key.rule, start: start)
            if current.entries[target] == nil {
                current.entries[target] = .init(end: start + entry.end - key.start, tree: entry.tree,
                    source: entry.source, displacement: entry.displacement + shift, age: entry.age + 1)
            }
        }
    }

    private func relocate(_ tree: ParseTree, from source: String, by delta: Int) -> ParseTree {
        // Iterative reconstruction avoids recursion on right-recursive lists.
        enum Task { case visit(ParseTree); case reduce(NonTerminal, Int) }
        var tasks: [Task] = [.visit(tree)]
        var results: [ParseTree] = []
        while let task = tasks.popLast() {
            switch task {
            case .visit(.empty): results.append(.empty)
            case .visit(.leaf(let range)):
                let old = NSRange(range, in: source)
                let lower = String.Index(utf16Offset: old.location + delta, in: current.source)
                let upper = String.Index(utf16Offset: old.location + old.length + delta, in: current.source)
                results.append(.leaf(lower..<upper))
            case .visit(.node(let rule, let children)):
                metrics.reusedRules += 1
                tasks.append(.reduce(rule, children.count))
                tasks.append(contentsOf: children.reversed().map(Task.visit))
            case .reduce(let rule, let count):
                let children = Array(results.suffix(count))
                results.removeLast(count)
                results.append(.node(rule, children: children))
            }
        }
        return results[0]
    }
}
