//
//  LLParser.swift
//  LL-Parsing
//
//  Created by Ulf Akerstedt-Inoue on 2025/10/26.
//  Copyright © 2025 hakkabon software. All rights reserved.
//

import Foundation
import Grammar
import Lexer
import Parser

/// An unrecovered failure from ``LLParser/parse(_:)`` or
/// ``LLParser/syntaxTree(for:)``.
///
/// Use ``LLParser/parseWithRecovery(_:)`` when syntax diagnostics should be
/// collected instead of stopping at the first error.
public enum ParseError: Error, Equatable {
    case runtimeError(String)
    case tokenError(String)
    case noTokenError(String)
}

extension ParseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .runtimeError(let message), .tokenError(let message), .noTokenError(let message):
            return message
        }
    }
}

public class LLParser: DeterministicParser {
    // Internal stack items: Either a symbol to match/expand, or a marker to build a tree node
     private enum StackItem {
         case symbol(Symbol)
         case reduce(parent: NonTerminal, childCount: Int)
     }
    
    let grammar: Grammar
    /// Explicit finite spellings (or normalized names for finite lexical rules),
    /// never token classes such as identifiers/numbers. Empty preserves legacy
    /// recovery. Parser identity also keeps this immutable policy cache-local.
    private let eofCompletionTerminals: Set<Terminal>
    /// Finite grammar spellings for bounded continuation proof: single-token
    /// insertions or an authored marker after one required leading hole.
    /// Separate from the EOF-only policy.
    private let continuationInsertionTerminals: Set<Terminal>
    private let continuationHoleNonterminals: Set<NonTerminal>
    private let requiredSuffixBoundaries: Set<Terminal>
    var (first, follow): ([Symbol : Set<Symbol>], [NonTerminal : Set<Symbol>])
    var groupedProductions: [NonTerminal: [Production]]
    let eps: Symbol // epsilon symbol
    let eof: Symbol // eof terminal
    let symbols = ["|", "\\", "^", ":", ",", "$", ".", "\"", "¶", ">", "#", "+", "-", "{","[", "<", "(",
                   "'", "}", "]", ":]", ")", ";", "/", "*", "?", "??", ":="]
    let keywords: [String] = []

    /// Opt in to nullable EOF completion with the language's finite-token
    /// vocabulary. Once enabled, EOF insertions outside it are rejected.
    /// Only exact, nonempty `.string` entries authorize insertion, never patterns.
    /// `continuationInsertionTerminals` separately opts into one fixed-token
    /// insertion across nullable tails, or one missing leading nonterminal,
    /// proved against two actual input tokens. Required holes invent no token.
    /// `continuationHoleNonterminals` opts into omitting one required finite-token
    /// role after unique nullable tails. Two real continuation tokens must match;
    /// no alternative spelling is selected and no source token is consumed.
    /// `requiredSuffixBoundaries` separately permits an unfinished required suffix
    /// beginning at an authorized hole role to stop at an authored enclosing
    /// delimiter. Only direct required nonterminal siblings may be abandoned.
    /// Strict parsing is unaffected; callers must still validate repair replay.
    public init(grammar: Grammar, eofCompletionTerminals: Set<Terminal> = [],
                continuationInsertionTerminals: Set<Terminal> = [],
                continuationHoleNonterminals: Set<NonTerminal> = [],
                requiredSuffixBoundaries: Set<Terminal> = []) {
        self.requiredSuffixBoundaries = requiredSuffixBoundaries
        self.continuationHoleNonterminals = continuationHoleNonterminals
        self.continuationInsertionTerminals = continuationInsertionTerminals
        self.eofCompletionTerminals = eofCompletionTerminals
        self.grammar = grammar
        (first,follow) = grammar.firstAndFollow()
        groupedProductions = Dictionary(grouping: grammar.productions, by: \.goal)
        eps = .terminal(.meta(grammar.epsilon))
        eof = .terminal(.meta(grammar.endofile))
    }
    
    public func syntaxTree(for string: String) throws -> ParseTree {
        return try parse(string)
    }

    /// Interprets a source character stream by using the LL(1) parsing algorithm.
    ///
    /// Tokenizes `source` with GrammarTokenizer's general-purpose `Tokenizer`
    /// (configured with this parser's fixed `symbols` list), then delegates
    /// to `parse(stream:)`.
    public func parse(_ source: String) throws -> ParseTree {
        try parse(stream: TokenizerStream(source: source, symbols: Set(symbols), keywords: Set(keywords)))
    }

    /// Interprets any `TokenStream` using the LL(1) parsing algorithm.
    ///
    /// The DFA-driven `LexerTokenStream` (built via a `LexerBuilder`
    /// bootstrapped from a `GrammarVocabulary`) and the hand-written
    /// `TokenizerStream` are both accepted interchangeably, as is any other
    /// conformance.
    ///
    /// - Parameter stream: A positioned sequence of tokens, each resolvable
    ///   to a `Terminal` and a source `Range<String.Index>`.
    public func parse<S: TokenStream>(stream: S) throws -> ParseTree {
        var cursor = StreamCursor(stream: stream)

        // Parse Stack (Control Flow)
        var parseStack = Stack<StackItem>()
        
        // Result Stack (Tree Construction). Completed sub-trees are pushed here.
        var resultStack = [ParseTree]()
        
        // Setup Stacks
        parseStack.push(.symbol(eof))
        parseStack.push(.symbol(.nonTerminal(grammar.start)))
        
        // Loop until the stack is empty or we explicitly break
        while let predictedItem = parseStack.pop() {

            LLParserLog.trace("Current predicted \(String(describing: predictedItem)) item")
            
            switch predictedItem {
                
            // We finished processing children for a NonTerminal, now build the node.
            case .reduce(let nonTerminal, let childCount):
                var children: [ParseTree] = []
                // Pop the specific number of children from the result stack
                // Note: They were pushed in order, so we pop from end (reverse)
                if childCount > 0 {
                    let range = (resultStack.count - childCount)..<resultStack.count
                    children = Array(resultStack[range])
                    resultStack.removeSubrange(range)
                }
                
                // Create the node and push back to result stack as a single unit
                let newNode = ParseTree.node(nonTerminal, children: children)
                resultStack.append(newNode)
                
            case .symbol(let predictedSymbol):
                
                if case .metaSymbol(let meta) = predictedSymbol {
                    throw ParseError.runtimeError("Parsed illegal meta symbol \(meta) in input source.")
                }
                
                if case .terminal(let t) = predictedSymbol, t == .meta(.eof) {
                    let (lookahead, _) = try cursor.peek()
                    guard lookahead == .meta(.eof) else {
                        throw ParseError.runtimeError("Unexpected trailing token: \(lookahead).")
                    }
                    guard resultStack.count == 1, let tree = resultStack.first else {
                        throw ParseError.runtimeError("Could not build a single complete syntax tree.")
                    }
                    return tree
                }
                
                if case .terminal(let terminal) = predictedSymbol {
                    // Need to match current token
                    let (tokenTerminal, range) = try cursor.peek()
                    // `terminal` is the grammar's expected terminal (possibly a
                    // regex/range/list terminal resolved from a `lexical { }`
                    // declaration); `tokenTerminal` is the concrete lexeme the
                    // cursor produced. matches(_:) is the asymmetric pattern-vs-
                    // lexeme check meant for this; plain == is strict structural
                    // equality and won't accept a token against a pattern terminal.
                    guard terminal.matches(tokenTerminal) else {
                        throw ParseError.runtimeError("Expected \(terminal), but found token: \(tokenTerminal).")
                    }
                    
                    LLParserLog.trace("Matched \(predictedSymbol) with current token \(tokenTerminal).")
                    
                    // Create Leaf Node
                    resultStack.append(range.map(ParseTree.leaf) ?? .empty)
                    
                    // Advance stream
                    cursor.advance()
                }
                
                if case .nonTerminal(let nt) = predictedSymbol {
                    guard let production = try predict(A: nt, cursor: cursor) else {
                        let (terminal, _) = try cursor.peek()
                        throw ParseError.runtimeError("Prediction not possible for \(nt) with current token: \(terminal).")
                    }
                    
                    // Filter out Epsilon from RHS so we don't try to match it against tokens
                    // If rule is A -> epsilon, validSymbols is empty.
                    let validSymbols = production.rule.filter { $0 != eps }
                    
                    // 1. Push the "Reduce" marker first (so it is processed LAST)
                    // This will eventually gather the children we are about to push
                    parseStack.push(.reduce(parent: nt, childCount: validSymbols.count))
                    
                    // 2. Push symbols in reverse order (so they are processed FIRST)
                    for symbol in validSymbols.reversed() {
                        parseStack.push(.symbol(symbol))
                    }
                }
            }
        }
        throw ParseError.runtimeError("Could not build syntax tree.")
    }

    // MARK: - Error Recovery

    /// Prints a recovery result's diagnostics with source context.
    public func printDiagnostics(for result: LLParseResult) {
        DiagnosticReporter().report(diagnostics: result.diagnostics)
    }

    /// Interprets a source character stream the same way `parse(_:)` does,
    /// except that a syntax error does not stop parsing: it is recorded in
    /// `diagnostics`, and panic-mode recovery attempts to continue from
    /// wherever the grammar's FIRST/FOLLOW sets suggest parsing can safely
    /// resume. This means a single call can surface more than one mistake,
    /// at the cost of the returned tree only being a best-effort
    /// approximation of what a fully well-formed input would have produced.
    ///
    /// - Returns: An immutable result containing status, best-effort tree,
    ///   diagnostics, and the concrete recovery edits that were applied.
    public func parseWithRecovery(_ source: String) -> LLParseResult {
        parseWithRecovery(source, boundaries: [])
    }

    public func parseWithRecovery(_ source: String, boundaries: [LLRecoveryBoundary]) -> LLParseResult {
        parseWithRecovery(stream: TokenizerStream(source: source, symbols: Set(symbols), keywords: Set(keywords)),
                          boundaries: boundaries)
    }

    /// Interprets any `TokenStream` the same way `parse(stream:)` does,
    /// except that it recovers from syntax errors instead of throwing on
    /// the first one. See `parseWithRecovery(_:)` for the full picture, and
    /// the README's "Error Recovery" section for the panic-mode algorithm
    /// itself, which follows the standard predictive-
    /// parser recovery scheme (Aho, Sethi & Ullman, *Compilers: Principles,
    /// Techniques, and Tools*, §4.4.3):
    ///
    /// - A **terminal** on top of the stack that doesn't match the current
    ///   token is reported, then treated as though it had been *inserted*:
    ///   parsing proceeds without consuming input, so the current token
    ///   gets a fresh chance to match whatever comes next. If the token
    ///   immediately *after* the current one would have matched instead,
    ///   the current token is treated as *extra* and deleted, which
    ///   recovers better from a single stray token than blind insertion
    ///   would.
    /// - A **non-terminal** `A` on top of the stack with no production
    ///   whose FIRST (or FOLLOW, for a nullable production) set contains
    ///   the lookahead is reported, then input tokens are *deleted* (skipped)
    ///   until one is found in FIRST(A) ∪ FOLLOW(A) — the classic
    ///   synchronizing set. Landing in FIRST(A) retries `A`'s prediction;
    ///   landing in FOLLOW(A) (including end-of-input, which is always
    ///   implicitly a member) treats `A` as having matched nothing and
    ///   resumes with whatever follows it. Never finding a synchronizing
    ///   token before end-of-input is the one case recovery gives up on.
    ///
    /// Supply `boundaries` to finish unmatched delimited scopes before
    /// language-selected synchronization tokens. This opt-in policy also allows
    /// deleting unmatched closing delimiters without abandoning the enclosing
    /// list. The default retains the existing FIRST/FOLLOW recovery behavior.
    ///
    /// Recovery-synthesized subtrees (an assumed-missing terminal, or a
    /// non-terminal that was abandoned via FOLLOW resynchronization) are
    /// represented as `.empty` in the returned tree, rather than as a
    /// `.node(_, children: [])` — that shape is reserved for a *genuine*
    /// epsilon derivation, so the two stay visually and structurally
    /// distinguishable when inspecting a recovered tree.
    public func parseWithRecovery<S: TokenStream>(stream: S) -> LLParseResult {
        parseWithRecovery(stream: stream, boundaries: [])
    }

    public func parseWithRecovery<S: TokenStream>(stream: S, boundaries: [LLRecoveryBoundary]) -> LLParseResult {
        parseWithRecovery(stream: stream, boundaries: boundaries, reuse: nil)
    }

    internal func parseWithRecovery<S: TokenStream>(stream: S, boundaries: [LLRecoveryBoundary],
                                                   reuse: LLNativeReuse?, capture: LLRecoverySyntaxCapture? = nil) -> LLParseResult {
        var completionStarts: [Int] = []
        var diagnostics: [ParseDiagnostic] = []
        var recoveryEdits: [RecoveryEdit] = []
        var cursor = StreamCursor(stream: stream)
        var plannedInsertion: (terminal: Terminal, position: Int)?
        var plannedHole: (rule: NonTerminal, position: Int)?
        var parseStack = Stack<StackItem>()
        var resultStack = [ParseTree]()

        // The chain of non-terminals currently being expanded, outermost
        // first, used only to annotate diagnostics with useful context
        // (e.g. "while parsing Term, inside Expr"). Pushed when a
        // non-terminal starts being expanded; popped either by its own
        // `.reduce` marker firing normally, or, on the FOLLOW-resync path
        // below, immediately, since no `.reduce` will ever fire for it.
        var contextStack: [NonTerminal] = []

        // Ignore configuration that does not describe an actual enclosing
        // production. No language-specific terminals enter the shared parser.
        let boundaries = boundaries.filter { boundary in
            boundary.opening != .meta(.eof) && boundary.closing != .meta(.eof)
                && (groupedProductions[boundary.scope] ?? []).contains { production in
                    let symbols = production.rule.filter { $0 != eps }
                    guard symbols.count >= 2, case .terminal(let first) = symbols.first,
                          case .terminal(let last) = symbols.last else { return false }
                    return first.matches(boundary.opening) && last.matches(boundary.closing)
                }
        }
        let boundaryIndex = LLRecoveryBoundaryIndex(stream: stream, boundaries: boundaries)
        // Boundary recovery depends on enclosing scopes. Do not skip a rule
        // when unmatched delimiters could force it to finish differently.
        if boundaryIndex.unmatchedOpenings.contains(where: { !$0.isEmpty }) || !boundaryIndex.discardedClosings.isEmpty {
            reuse?.enabled = false
            reuse?.metrics.recoveryFallback = true
        }
        var boundaryFrames: [(depth: Int, rule: Int, opening: Int, unmatched: Bool)] = []
        var forcedBoundaryDepth: Int?

        func synchronizedDepth(at terminal: Terminal, position: Int) -> Int? {
            guard let frame = boundaryFrames.last, frame.unmatched, position > frame.opening else { return nil }
            let isBoundary = boundaries[frame.rule].synchronization.contains { $0.matches(terminal) }
            let closesAncestor = boundaryFrames.dropLast().contains {
                boundaryIndex.pairedClosings[$0.rule][position] == $0.opening
            }
            return isBoundary || closesAncestor ? frame.depth : nil
        }

        func leaveContext() {
            contextStack.removeLast()
            while let frame = boundaryFrames.last, frame.depth >= contextStack.count { boundaryFrames.removeLast() }
            if let depth = forcedBoundaryDepth, depth >= contextStack.count { forcedBoundaryDepth = nil }
        }

        parseStack.push(.symbol(eof))
        parseStack.push(.symbol(.nonTerminal(grammar.start)))

        var finalTree: ParseTree?
        var rejected = false

        // A retry (re-pushing the same symbol after a recovery step) is
        // always paired with either consuming a token or narrowing the
        // remaining input, so this loop terminates in the ordinary case.
        // This bound is a defensive backstop against an ill-formed or
        // pathologically self-referential grammar causing it not to —
        // generous enough never to be hit by legitimate recovery, since
        // each real token is visited at most a handful of times.
        let maxIterations = max(10_000, stream.count * 16)
        var iterations = 0

        parseLoop: while let predictedItem = parseStack.pop() {
            iterations += 1
            if iterations > maxIterations {
                diagnostics.append(SyntaxError(
                    reason: .prematureEndOfInput,
                    message: "Error recovery aborted after \(maxIterations) steps without finishing; the grammar or input may not be recoverable.",
                    range: nil,
                    context: contextStack,
                    source: stream.source))
                rejected = true
                break parseLoop
            }
            // A proven insertion is virtual lookahead until its terminal is
            // reached. No authored token may be consumed on the way there.
            if let planned = plannedInsertion, case .symbol(.terminal(let terminal)) = predictedItem,
               terminal != planned.terminal || cursor.position != planned.position {
                diagnostics.append(SyntaxError(reason: .internalError,
                    message: "Recovery continuation did not reach its proven insertion point.",
                    range: nil, context: contextStack, expected: [planned.terminal], source: stream.source))
                rejected = true
                break parseLoop
            }
            if plannedHole != nil, case .symbol(.terminal) = predictedItem {
                rejected = true // A proven hole path cannot consume a terminal before its slot.
                break parseLoop
            }
            // Apply the EOF vocabulary before either ordinary terminal recovery
            // or boundary unwinding can manufacture a missing semantic token.
            if !eofCompletionTerminals.isEmpty, cursor.position >= stream.count,
               case .symbol(.terminal(let terminal)) = predictedItem,
               terminal != .meta(.eof), !canCompleteAtEOF(terminal) {
                diagnostics.append(SyntaxError(reason: .prematureEndOfInput,
                    message: "Unexpected end of input; required \(terminal) cannot be synthesized by EOF completion.",
                    range: nil, context: contextStack, expected: [terminal],
                    found: .meta(.eof), source: stream.source))
                rejected = true
                break parseLoop
            }
            if !boundaries.isEmpty, case .symbol = predictedItem, let lookahead = try? cursor.peek() {
                if boundaryIndex.discardedClosings.contains(cursor.position) {
                    diagnostics.append(SyntaxError(reason: .extraToken,
                        message: "Unexpected unmatched closing \(lookahead.terminal). Skipping it.",
                        range: lookahead.range, context: contextStack, found: lookahead.terminal, source: stream.source))
                    recoveryEdits.append(.delete(terminal: lookahead.terminal, atToken: cursor.position))
                    cursor.advance()
                    parseStack.push(predictedItem)
                    continue
                }
                if forcedBoundaryDepth == nil {
                    forcedBoundaryDepth = synchronizedDepth(at: lookahead.terminal, position: cursor.position)
                }
                if forcedBoundaryDepth != nil, case .symbol(let symbol) = predictedItem {
                    // Finish already-started reductions normally, but abandon
                    // unexpanded child predictions as explicit empty nodes.
                    // Required remaining terminals become concrete insertions.
                    // In particular, never delete/consume the boundary token.
                    if case .metaSymbol = symbol {
                        // Let the ordinary invariant check reject illegal
                        // meta symbols; policy must not hide grammar defects.
                    } else {
                        if case .terminal(let terminal) = symbol {
                            let point = lookahead.range.map { $0.lowerBound..<$0.lowerBound }
                            diagnostics.append(SyntaxError(reason: .missingToken,
                                message: "Missing \(terminal) before synchronization boundary \(lookahead.terminal).",
                                range: point, context: contextStack, expected: [terminal],
                                found: lookahead.terminal, source: stream.source))
                            recoveryEdits.append(.insert(terminal: terminal, atToken: cursor.position))
                        }
                        if case .terminal(let terminal) = symbol {
                            capture?.inserted(terminal, at: cursor.position)
                        } else if case .nonTerminal(let rule) = symbol {
                            capture?.hole(rule, at: cursor.position)
                        }
                        resultStack.append(.empty)
                        continue
                    }
                }
            }
            switch predictedItem {

            case .reduce(let nonTerminal, let childCount):
                var children: [ParseTree] = []
                if childCount > 0 {
                    let range = (resultStack.count - childCount)..<resultStack.count
                    children = Array(resultStack[range])
                    resultStack.removeSubrange(range)
                }
                capture?.reduce(nonTerminal, count: childCount)
                let completed = ParseTree.node(nonTerminal, children: children)
                resultStack.append(completed)
                if reuse != nil, let start = completionStarts.popLast() {
                    reuse?.record(nonTerminal, start: start, end: cursor.position, tree: completed)
                }
                if contextStack.last == nonTerminal {
                    leaveContext()
                }

            case .symbol(let predictedSymbol):

                if case .metaSymbol(let meta) = predictedSymbol {
                    // Not a syntax error in the input — an invariant the
                    // grammar's own rewriting is supposed to guarantee.
                    // There's no sensible way to resynchronize from this,
                    // so report it and stop.
                    diagnostics.append(SyntaxError(
                        reason: .unmatchedPattern,
                        message: "Internal error: illegal meta symbol \(meta) reached during parsing.",
                        range: nil,
                        context: contextStack,
                        source: stream.source))
                    rejected = true
                    break parseLoop
                }

                if case .terminal(let t) = predictedSymbol, t == .meta(.eof) {
                    // The EOF marker is part of the parse stack, not a token
                    // that may blindly succeed. Discard and diagnose every
                    // remaining input token before completing the parse.
                    while true {
                        let peeked: (terminal: Terminal, range: Range<String.Index>?)
                        do {
                            peeked = try cursor.peek()
                        } catch {
                            diagnostics.append(SyntaxError(
                                reason: .invalidToken,
                                message: "Invalid trailing token in input: \(error)",
                                range: nil,
                                context: contextStack,
                                expected: [.meta(.eof)],
                                source: stream.source))
                            cursor.advance()
                            continue
                        }

                        guard peeked.terminal != .meta(.eof) else { break }
                        diagnostics.append(SyntaxError(
                            reason: .extraToken,
                            message: "Unexpected trailing \(peeked.terminal). Skipping it.",
                            range: peeked.range,
                            context: contextStack,
                            expected: [.meta(.eof)],
                            found: peeked.terminal,
                            source: stream.source))
                        recoveryEdits.append(.delete(terminal: peeked.terminal, atToken: cursor.position))
                        cursor.advance()
                    }

                    finalTree = resultStack.count == 1 ? resultStack.first : nil
                    break parseLoop
                }

                if case .terminal(let terminal) = predictedSymbol {
                    let peeked: (terminal: Terminal, range: Range<String.Index>?)
                    do {
                        peeked = try cursor.peek()
                    } catch {
                        // Lexical error right where we need a token: report
                        // it, skip the offending token, and retry matching
                        // the same terminal against whatever comes next.
                        diagnostics.append(SyntaxError(
                            reason: .invalidToken,
                            message: "Invalid token in input: \(error)",
                            range: nil,
                            context: contextStack,
                            source: stream.source))
                        cursor.advance()
                        parseStack.push(.symbol(predictedSymbol))
                        continue
                    }

                    if let planned = plannedInsertion {
                        // Commit the one edit only after the grammar reaches its
                        // predicted slot. Its position remains the original LL
                        // cursor coordinate; source and token identity stay intact.
                        diagnostics.append(SyntaxError(reason: .missingToken,
                            message: "Expected \(terminal), but found \(peeked.terminal). Assuming \(terminal) was missing.",
                            range: peeked.range, context: contextStack, expected: [terminal],
                            found: peeked.terminal, source: stream.source))
                        recoveryEdits.append(.insert(terminal: terminal, atToken: planned.position))
                        capture?.inserted(terminal, at: cursor.position)
                        resultStack.append(.empty)
                        plannedInsertion = nil
                    } else if terminal.matches(peeked.terminal) {
                        capture?.source(at: cursor.position)
                        resultStack.append(peeked.range.map(ParseTree.leaf) ?? .empty)
                        cursor.advance()
                    } else if terminal.matches(cursor.peek(ahead: 1).terminal) {
                        // The token right after this one is the one we
                        // wanted: the current token looks like a stray
                        // extra one. Delete it and retry.
                        diagnostics.append(SyntaxError(
                            reason: .extraToken,
                            message: "Unexpected \(peeked.terminal) found. Skipping it.",
                            range: peeked.range,
                            context: contextStack,
                            expected: [terminal],
                            found: peeked.terminal,
                            source: stream.source))
                        recoveryEdits.append(.delete(terminal: peeked.terminal, atToken: cursor.position))
                        cursor.advance()
                        parseStack.push(.symbol(predictedSymbol))
                    } else {
                        // Otherwise assume the expected token was simply
                        // missing: proceed as though it had been inserted,
                        // without consuming input.
                        diagnostics.append(SyntaxError(
                            reason: .missingToken,
                            message: "Expected \(terminal), but found \(peeked.terminal). Assuming \(terminal) was missing.",
                            range: peeked.range,
                            context: contextStack,
                            expected: [terminal],
                            found: peeked.terminal,
                            source: stream.source))
                        recoveryEdits.append(.insert(terminal: terminal, atToken: cursor.position))
                        capture?.inserted(terminal, at: cursor.position)
                        resultStack.append(.empty)
                    }
                }

                if case .nonTerminal(let nt) = predictedSymbol {
                    if let planned = plannedHole, planned.rule == nt {
                        guard cursor.position == planned.position, let point = try? cursor.peek() else {
                            rejected = true
                            break parseLoop
                        }
                        diagnostics.append(SyntaxError(reason: .noViableAlternative,
                            message: "Missing \(nt.name) before \(point.terminal).",
                            range: point.range, context: contextStack + [nt],
                            expected: expected(nt).compactMap(\.terminal).filter { !$0.isEmpty },
                            found: point.terminal, source: stream.source))
                        capture?.hole(nt, at: cursor.position)
                        resultStack.append(.empty)
                        plannedHole = nil
                        continue
                    }
                    if let (tree, end) = reuse?.reuse(nt, at: cursor.position) {
                        if let capture, !capture.reused(tree, from: cursor.position, to: end) {
                            diagnostics.append(SyntaxError(reason: .internalError,
                                message: "Accepted memo does not match its source-token span.",
                                range: nil, context: contextStack, source: stream.source))
                            rejected = true
                            break parseLoop
                        }
                        resultStack.append(tree)
                        cursor.advance(to: end)
                        continue
                    }
                    contextStack.append(nt)

                    var production: Production?
                    var leadingHole: (rule: NonTerminal, point: (terminal: Terminal, range: Range<String.Index>?))?
                    do {
                        if plannedHole != nil {
                            production = uniqueNullableProduction(for: nt)
                        } else if let planned = plannedInsertion {
                            production = predict(A: nt, lookahead: planned.terminal, requireUnique: true)
                        } else {
                            production = try predict(A: nt, cursor: cursor)
                        }
                    } catch {
                        diagnostics.append(SyntaxError(
                            reason: .invalidToken,
                            message: "Invalid token in input: \(error)",
                            range: nil,
                            context: contextStack,
                            source: stream.source))
                        cursor.advance()
                        parseStack.push(.symbol(predictedSymbol))
                        leaveContext()
                        continue
                    }

                    if (plannedInsertion != nil || plannedHole != nil), production == nil {
                        diagnostics.append(SyntaxError(reason: .internalError,
                            message: "Recovery continuation could not predict its proven nullable path.",
                            range: nil, context: contextStack, source: stream.source))
                        rejected = true
                        break parseLoop
                    }
                    if production == nil, cursor.position >= stream.count {
                        production = nullableEOFProduction(for: nt, pending: parseStack)
                    }
                    if production == nil, let lookahead = try? cursor.peek() {
                        // Evidence must distinguish true EOF from a deferred
                        // lexical error; the ordinary forgiving peek cannot.
                        let next: Terminal? = cursor.position + 1 < stream.count
                            ? try? stream.terminal(at: cursor.position + 1).terminal : .meta(.eof)
                        if let next {
                            if boundaries.isEmpty,
                               let suffix = unfinishedRequiredSuffix(for: nt, pending: parseStack,
                                   lookahead: lookahead.terminal, next: next) {
                                // The proof stops at this production's reduction.
                                // Emit every missing child in grammar order, then
                                // let that normal reduction retain the parsed prefix.
                                diagnostics.append(SyntaxError(reason: .noViableAlternative,
                                    message: "Incomplete required suffix before \(lookahead.terminal) while parsing \(nt.name).",
                                    range: lookahead.range, context: contextStack,
                                    expected: expected(nt).compactMap(\.terminal).filter { !$0.isEmpty },
                                    found: lookahead.terminal, source: stream.source))
                                for (index, missing) in ([nt] + suffix).enumerated() {
                                    if index > 0 { _ = parseStack.pop() }
                                    capture?.hole(missing, at: cursor.position)
                                    resultStack.append(.empty)
                                }
                                reuse?.enabled = false
                                reuse?.metrics.recoveryFallback = true
                                leaveContext()
                                continue parseLoop
                            }
                            production = nullableContinuationProduction(for: nt, pending: parseStack,
                                lookahead: lookahead.terminal, next: next)
                            if production == nil, boundaries.isEmpty,
                               let insertion = continuationInsertion(for: nt, pending: parseStack,
                                   lookahead: lookahead.terminal, next: next) {
                                production = insertion.production
                                plannedInsertion = (insertion.terminal, cursor.position)
                                // Source-token memos do not encode virtual input.
                                // Recovery revisions are already excluded from
                                // future session caches; disable further hits now.
                                reuse?.enabled = false
                                reuse?.metrics.recoveryFallback = true
                            }
                            if production == nil, boundaries.isEmpty,
                               let missing = continuationHole(for: nt, pending: parseStack,
                                   lookahead: lookahead.terminal, next: next) {
                                production = missing.production
                                plannedHole = (missing.rule, cursor.position)
                                reuse?.enabled = false
                                reuse?.metrics.recoveryFallback = true
                            }
                            if production == nil, boundaries.isEmpty,
                               let missing = leadingNonterminalHole(for: nt, pending: parseStack,
                                   lookahead: lookahead.terminal, next: next) {
                                production = missing.production
                                leadingHole = (missing.rule, lookahead)
                                // Hole-dependent derivations are not accepted
                                // source-token completions and must not hit memos.
                                reuse?.enabled = false
                                reuse?.metrics.recoveryFallback = true
                            }
                        }
                    }

                    if let production {
                        let validSymbols = production.rule.filter { $0 != eps }
                        for (index, boundary) in boundaries.enumerated() where boundary.scope == nt {
                            if case .terminal(let opening) = validSymbols.first,
                               case .terminal(let closing) = validSymbols.last,
                               opening.matches(boundary.opening), closing.matches(boundary.closing) {
                                // Matched child frames shield valid multiline content
                                // from recovery in an unmatched enclosing scope.
                                boundaryFrames.append((contextStack.count - 1, index, cursor.position,
                                    boundaryIndex.unmatchedOpenings[index].contains(cursor.position)))
                                break
                            }
                        }
                        if reuse != nil { completionStarts.append(cursor.position) }
                        parseStack.push(.reduce(parent: nt, childCount: validSymbols.count))
                        if let hole = leadingHole {
                            let missing = hole.rule
                            let point = hole.point
                            diagnostics.append(SyntaxError(reason: .noViableAlternative,
                                message: "Missing \(missing.name) before \(point.terminal) while parsing \(nt.name).",
                                range: point.range, context: contextStack + [missing],
                                expected: expected(missing).compactMap(\.terminal).filter { !$0.isEmpty },
                                found: point.terminal, source: stream.source))
                            // The first required child occupies a real grammar
                            // slot, but consumes no source and invents no token.
                            capture?.hole(missing, at: cursor.position)
                            resultStack.append(.empty)
                        }
                        for symbol in validSymbols.dropFirst(leadingHole == nil ? 0 : 1).reversed() {
                            parseStack.push(.symbol(symbol))
                        }
                        // `contextStack`'s entry for `nt` is popped by the
                        // matching `.reduce` above once it fires.
                    } else {
                        // No production's FIRST/FOLLOW covers the
                        // lookahead: panic-mode resynchronization. Skip
                        // input tokens until one is found that lets us
                        // either retry `nt`'s prediction, or treat `nt` as
                        // having matched nothing.
                        let expectedTerminals = Set(expected(nt).compactMap { $0.terminal }.filter { !$0.isEmpty })
                        var lookahead = (try? cursor.peek()) ?? (.meta(.eof), nil)

                        diagnostics.append(SyntaxError(
                            reason: .noViableAlternative,
                            message: "Unexpected \(lookahead.terminal) while parsing \(nt.name). Expected one of: \(expectedTerminals.map(\.description).sorted().joined(separator: ", ")).",
                            range: lookahead.range,
                            context: contextStack,
                            expected: Array(expectedTerminals),
                            found: lookahead.terminal,
                            source: stream.source))

                        var resynced = false
                        let resyncStart = cursor.position
                        var skipped: [Terminal] = []
                        while lookahead.terminal != .meta(.eof) {
                            // A panic scan must not step over a language-owned
                            // boundary merely because FIRST/FOLLOW omit it.
                            if synchronizedDepth(at: lookahead.terminal, position: cursor.position) != nil
                                || boundaryIndex.discardedClosings.contains(cursor.position) {
                                resynced = true
                                break
                            }
                            if lookaheadMatchesFirst(of: nt, lookahead: lookahead.terminal) {
                                resynced = true
                                break
                            }
                            if lookaheadMatchesFollow(of: nt, lookahead: lookahead.terminal) {
                                break
                            }
                            skipped.append(lookahead.terminal)
                            cursor.advance()
                            lookahead = (try? cursor.peek()) ?? (.meta(.eof), nil)
                        }
                        if synchronizedDepth(at: lookahead.terminal, position: cursor.position) != nil {
                            resynced = true
                        }
                        if !skipped.isEmpty {
                            recoveryEdits.append(.skip(terminals: skipped, fromToken: resyncStart))
                        }

                        if resynced {
                            // FIRST or a protected boundary: retry. Boundary
                            // unwinding runs before the next prediction.
                            parseStack.push(.symbol(predictedSymbol))
                            leaveContext()
                            continue
                        } else if lookaheadMatchesFollow(of: nt, lookahead: lookahead.terminal) {
                            // Lookahead is in FOLLOW(nt) (possibly because
                            // it's end-of-input, which always implicitly
                            // qualifies): treat `nt` as having matched
                            // nothing and resume with its parent's
                            // remaining symbols.
                            capture?.hole(nt, at: cursor.position)
                            resultStack.append(.empty)
                            leaveContext()
                        } else {
                            // Ran out of input without ever finding a
                            // synchronizing token: unrecoverable.
                            diagnostics.append(SyntaxError(
                                reason: .prematureEndOfInput,
                                message: "Unexpected end of input while parsing \(nt.name).",
                                range: nil,
                                context: contextStack,
                                source: stream.source))
                            rejected = true
                            break parseLoop
                        }
                    }
                }
            }
        }

        let tree = finalTree ?? resultStack.last
        let status: ParseStatus = rejected || finalTree == nil
            ? .rejected
            : (diagnostics.isEmpty ? .accepted : .recovered)
        if status == .accepted { reuse?.finish() }
        return LLParseResult(
            status: status,
            tree: tree,
            diagnostics: diagnostics,
            recoveryEdits: recoveryEdits
        )
    }

    private func canCompleteAtEOF(_ terminal: Terminal) -> Bool {
        // A regex, range or alternative list is a class, not an insertion
        // spelling. Match exact vocabulary entries rather than token patterns.
        guard case .string(let spelling) = terminal, !spelling.isEmpty else { return false }
        return eofCompletionTerminals.contains(terminal)
    }

    private func uniqueNullableProduction(for rule: NonTerminal) -> Production? {
        let candidates = (groupedProductions[rule] ?? []).filter {
            grammar.first(of: $0.rule, using: first).contains(eps)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// At true EOF, prove the entire pending suffix before selecting an epsilon
    /// derivation whose FOLLOW token is missing. Only unique nullable rules and
    /// explicitly permitted finite terminals may remain. A required expression,
    /// ambiguous nullable rule or exhausted budget makes us abstain; we never
    /// search for a production that invents a semantic value to finish the file.
    private func nullableEOFProduction(for rule: NonTerminal,
        pending: Stack<StackItem>) -> Production? {
        guard !eofCompletionTerminals.isEmpty,
              let production = uniqueNullableProduction(for: rule) else { return nil }
        var pending = pending
        // Also prove the selected nullable derivation itself: a single parent
        // production can still hide ambiguous or cyclic nullable children.
        for symbol in production.rule.reversed() where symbol != eps {
            pending.push(.symbol(symbol))
        }
        var needsInsertion = false
        for _ in 0..<max(32, grammar.productions.count * 2) {
            guard let item = pending.pop() else { return nil }
            guard case .symbol(let symbol) = item else { continue }
            switch symbol {
            case .terminal(let terminal):
                if terminal == .meta(.eof) {
                    return pending.isEmpty && needsInsertion ? production : nil
                }
                guard canCompleteAtEOF(terminal) else { return nil }
                needsInsertion = true
            case .nonTerminal(let child):
                guard let nullable = uniqueNullableProduction(for: child) else { return nil }
                for symbol in nullable.rule.reversed() where symbol != eps {
                    pending.push(.symbol(symbol))
                }
            case .metaSymbol: return nil
            }
        }
        return nil
    }

    /// A missing separator can hide the FOLLOW token needed to predict an
    /// optional list tail. Before panic-skipping authored input, test the actual
    /// pending derivation: a single missing terminal must unlock both a unique
    /// nullable production here and a continuation starting at today's token.
    /// No terminal spelling or language-specific list rule enters this policy.
    private func nullableContinuationProduction(for nonTerminal: NonTerminal,
        pending: Stack<StackItem>, lookahead: Terminal, next: Terminal) -> Production? {
        guard lookahead != .meta(.eof) else { return nil }
        guard let nullable = uniqueNullableProduction(for: nonTerminal) else { return nil }
        // Inspect a copy only on prediction failure. Reductions finish already
        // parsed children; they do not consume input or obscure the continuation.
        var pending = pending
        var separator: Terminal?
        while let item = pending.pop() {
            guard case .symbol(let symbol) = item else { continue }
            guard case .terminal(let terminal) = symbol, terminal != .meta(.eof),
                  terminal != .meta(grammar.epsilon),
                  lookaheadMatchesFollow(of: nonTerminal, lookahead: terminal),
                  !terminal.matches(lookahead), !terminal.matches(next) else { return nil }
            separator = terminal
            break
        }
        guard separator != nil else { return nil }
        return predictsPrefix([lookahead, next], pending: pending) ? nullable : nil
    }

    /// Consider only one finite FOLLOW token, never an identifier/number or an
    /// arbitrary edit search. Simulate that token and two real input tokens over
    /// the actual stack, including nullable expression tails and list rules.
    /// More than one successful spelling is ambiguous: do not choose by order.
    private func continuationInsertion(for rule: NonTerminal, pending: Stack<StackItem>,
        lookahead: Terminal, next: Terminal) -> (terminal: Terminal, production: Production)? {
        guard !continuationInsertionTerminals.isEmpty, lookahead != .meta(.eof),
              let nullable = uniqueNullableProduction(for: rule) else { return nil }
        var proof = pending
        for child in nullable.rule.reversed() where child != eps { proof.push(.symbol(child)) }
        var result: (terminal: Terminal, production: Production)?
        for candidate in follow[rule] ?? [] {
            guard case .terminal(let terminal) = candidate, case .string(let spelling) = terminal,
                  !spelling.isEmpty, continuationInsertionTerminals.contains(terminal),
                  !terminal.matches(lookahead), !terminal.matches(next),
                  let selected = predict(A: rule, lookahead: terminal, requireUnique: true),
                  grammar.first(of: selected.rule, using: first).contains(eps),
                  predictsPrefix([terminal, lookahead, next], pending: proof, exactFirst: true) else { continue }
            guard result == nil else { return nil }
            result = (terminal, nullable)
        }
        return result
    }

    /// Preserve a recognized prefix when an authored enclosing delimiter is
    /// already present. Never cross a required terminal or a second reduction:
    /// that would invent structural punctuation or guess an ancestor boundary.
    /// The configured hole role identifies the starting slot; all remaining
    /// direct siblings must be required nonterminals. A normal prefix proof of
    /// delimiter plus next token ensures that parsing can resume without edits.
    private func unfinishedRequiredSuffix(for rule: NonTerminal, pending: Stack<StackItem>,
        lookahead: Terminal, next: Terminal) -> [NonTerminal]? {
        guard continuationHoleNonterminals.contains(rule),
              requiredSuffixBoundaries.contains(lookahead),
              continuationInsertionTerminals.contains(lookahead),
              case .string(let spelling) = lookahead, !spelling.isEmpty,
              let starts = first[.nonTerminal(rule)], !starts.isEmpty, !starts.contains(eps),
              !lookaheadMatchesFirst(of: rule, lookahead: lookahead) else { return nil }
        var proof = pending
        var missing: [NonTerminal] = []
        for _ in 0..<max(32, grammar.productions.count * 2) {
            guard let item = proof.pop() else { return nil }
            switch item {
            case .symbol(.nonTerminal(let child)):
                guard let starts = first[.nonTerminal(child)], !starts.isEmpty,
                      !starts.contains(eps), !lookaheadMatchesFirst(of: child, lookahead: lookahead) else { return nil }
                missing.append(child)
            case .reduce:
                guard !missing.isEmpty, let boundary = proof.pop(),
                      case .symbol(.terminal(let terminal)) = boundary,
                      terminal == lookahead else { return nil }
                proof.push(boundary)
                return predictsPrefix([lookahead, next], pending: proof, exactFirst: true) ? missing : nil
            default: return nil
            }
        }
        return nil
    }

    /// Omit one explicitly authorized required role, never a guessed spelling.
    /// Only unique epsilon derivations may precede it on the actual stack. The
    /// skipped role must consist of finite configured tokens; this excludes
    /// names/values and nullable roles. The remaining stack must recognize two
    /// real tokens without any other recovery. Bounds also reject cyclic tails.
    private func continuationHole(for rule: NonTerminal, pending: Stack<StackItem>,
        lookahead: Terminal, next: Terminal) -> (production: Production, rule: NonTerminal)? {
        guard !continuationHoleNonterminals.isEmpty, lookahead != .meta(.eof),
              let nullable = uniqueNullableProduction(for: rule) else { return nil }
        var proof = pending
        for child in nullable.rule.reversed() where child != eps { proof.push(.symbol(child)) }
        for _ in 0..<max(32, grammar.productions.count * 2) {
            guard let item = proof.pop() else { return nil }
            guard case .symbol(let symbol) = item else { continue }
            guard case .nonTerminal(let candidate) = symbol else { return nil }
            if continuationHoleNonterminals.contains(candidate) {
                guard let productions = groupedProductions[candidate], !productions.isEmpty,
                      productions.allSatisfy({ production in
                          production.rule.count == 1 && production.rule.allSatisfy { symbol in
                              guard case .terminal(let terminal) = symbol,
                                    case .string(let spelling) = terminal, !spelling.isEmpty else { return false }
                              return continuationInsertionTerminals.contains(terminal)
                          }
                      }), !lookaheadMatchesFirst(of: candidate, lookahead: lookahead),
                      predictsPrefix([lookahead, next], pending: proof) else { return nil }
                return (nullable, candidate)
            }
            guard let empty = uniqueNullableProduction(for: candidate) else { return nil }
            for child in empty.rule.reversed() where child != eps { proof.push(.symbol(child)) }
        }
        return nil
    }

    /// A fixed authored marker can identify a production even when its first
    /// required nonterminal is missing. Prove the remaining grammar against two
    /// real tokens, omitting exactly that one child. A second candidate means
    /// ambiguity. Existing FOLLOW holes win; terminals and nullable prefixes are
    /// never omitted by this policy. It uses the existing finite vocabulary.
    private func leadingNonterminalHole(for rule: NonTerminal, pending: Stack<StackItem>,
        lookahead: Terminal, next: Terminal) -> (production: Production, rule: NonTerminal)? {
        guard continuationInsertionTerminals.contains(lookahead),
              case .string(let spelling) = lookahead, !spelling.isEmpty,
              !lookaheadMatchesFollow(of: rule, lookahead: lookahead) else { return nil }
        var result: (production: Production, rule: NonTerminal)?
        for production in groupedProductions[rule] ?? [] {
            let symbols = production.rule.filter { $0 != eps }
            guard symbols.count > 1, case .nonTerminal(let missing) = symbols[0], missing != rule,
                  let starts = first[.nonTerminal(missing)], !starts.isEmpty, !starts.contains(eps),
                  !lookaheadMatchesFirst(of: missing, lookahead: lookahead) else { continue }
            var proof = pending
            for child in symbols.dropFirst().reversed() { proof.push(.symbol(child)) }
            guard predictsPrefix([lookahead, next], pending: proof, exactFirst: true) else { continue }
            guard result == nil else { return nil }
            result = (production, missing)
        }
        return result
    }

    /// Bounded predictive execution only; never repairs, mutates the live parser
    /// or hides a lexical error as EOF. The caller supplies validated lookahead.
    private func predictsPrefix(_ input: [Terminal], pending: Stack<StackItem>, exactFirst: Bool = false) -> Bool {
        var pending = pending
        var consumed = 0
        for _ in 0..<max(32, grammar.productions.count * 2) {
            guard let item = pending.pop() else { return false }
            guard case .symbol(let symbol) = item else { continue }
            switch symbol {
            case .terminal(let terminal):
                guard terminal.matches(input[consumed]) else { return false }
                // A virtual insertion must reach that exact grammar slot, not
                // merely a regex/class that happens to accept its spelling.
                guard !exactFirst || consumed > 0 || terminal == input[consumed] else { return false }
                consumed += 1
                if consumed == input.count { return true }
            case .nonTerminal(let rule):
                guard let production = predict(A: rule, lookahead: input[consumed], requireUnique: true) else { return false }
                for child in production.rule.reversed() where child != eps { pending.push(.symbol(child)) }
            case .metaSymbol: return false
            }
        }
        return false
    }

    /// Returns `true` if `lookahead` matches some non-epsilon terminal in
    /// FIRST(`nonTerminal`).
    private func lookaheadMatchesFirst(of nonTerminal: NonTerminal, lookahead: Terminal) -> Bool {
        guard let firstSet = first[.nonTerminal(nonTerminal)] else { return false }
        return firstSet.contains { symbol in
            guard symbol != eps, case .terminal(let pattern) = symbol else { return false }
            return pattern.matches(lookahead)
        }
    }

    /// Returns `true` if `lookahead` matches some terminal in
    /// FOLLOW(`nonTerminal`).
    private func lookaheadMatchesFollow(of nonTerminal: NonTerminal, lookahead: Terminal) -> Bool {
        guard let followSet = follow[nonTerminal] else { return false }
        return followSet.contains { symbol in
            guard case .terminal(let pattern) = symbol else { return false }
            return pattern.matches(lookahead)
        }
    }

    private func predict<S: TokenStream>(A: NonTerminal, cursor: StreamCursor<S>) throws -> Production? {
        try predict(A: A, lookahead: cursor.peek().terminal)
    }

    private func predict(A: NonTerminal, lookahead terminal: Terminal, requireUnique: Bool = false) -> Production? {
        guard let productions = groupedProductions[A] else { return nil }
        var prediction: Production?

        for production in productions {
            let firstSet = grammar.first(of: production.rule, using: self.first)
            
            guard let followA = follow[A] else { continue }

            LLParserLog.trace("Prediction for \(A) with current token: \(terminal).")

            // Check if current token is in First(Rule).
            //
            // firstSet holds grammar terminals (possibly regex/range/list
            // terminals resolved from a `lexical { }` declaration); `terminal`
            // is the concrete lexeme the cursor produced. Set.contains(_:) is
            // hash-based and would look up the wrong bucket for e.g. a
            // .regularExpression grammar terminal against a .string token (they
            // legitimately hash differently now that == is strict structural
            // equality - see Terminal.matches(_:) in the Grammar package), so
            // this has to scan and ask matches(_:) explicitly rather than call
            // Set.contains(.terminal(terminal)) directly.
            let matchFirst = firstSet.contains { symbol in
                guard case .terminal(let pattern) = symbol else { return false }
                return pattern.matches(terminal)
            }

            // Check if Rule is Nullable AND current token is in Follow(A)
            let matchFollow = firstSet.contains(eps) && followA.contains { symbol in
                guard case .terminal(let pattern) = symbol else { return false }
                return pattern.matches(terminal)
            }
            
            if matchFirst || matchFollow {
                if prediction != nil {
                    LLParserLog.warning("LL(1) conflict \(prediction!) vs \(production)")
                    if requireUnique { return nil }
                }
                if prediction == nil {
                    prediction = production
                }
            }
        }
        if let prediction {
            LLParserLog.trace("Production \(prediction) predicted from nonterminal: \(A) and look-ahead \(terminal).")
        }
        return prediction
    }
    
    
    /// Computes the terminals matching a nonterminal.
    private func expected(_ A: NonTerminal) -> Set<Symbol> {
        guard var expected = first[.nonTerminal(A)] else { return [] }
        if expected.contains(eps) {
            expected.formUnion(follow[A] ?? [])
        }
        return expected
    }
}

/// A one-token-lookahead cursor over a `TokenStream`, used by the LL(1)
/// algorithm above in place of GrammarTokenizer's `ParserInput`.
///
/// LL(1) only ever reads the input strictly left-to-right, one token of
/// lookahead at a time, so a `TokenStream`'s random-access `terminal(at:)`
/// is used here purely as an indexed pull — `peek()`/`advance()` never
/// revisit a past position.
///
/// Once the stream is exhausted (`position >= stream.count`), or a
/// `Terminal.meta(.eof)` is encountered before that point (some
/// `TokenStream` front ends include an explicit end-of-input entry, others
/// don't — see `Lexer`'s `TokenizerStream`), `peek()` keeps returning
/// `Terminal.meta(.eof)` with a `nil` range indefinitely.
private struct StreamCursor<S: TokenStream> {
    let stream: S
    private(set) var position = 0

    init(stream: S) { self.stream = stream }

    func peek() throws -> (terminal: Terminal, range: Range<String.Index>?) {
        guard position < stream.count else { return (.meta(.eof), nil) }
        let (terminal, range) = try stream.terminal(at: position)
        if case .meta(.eof) = terminal { return (.meta(.eof), nil) }
        return (terminal, range)
    }

    /// Looks `ahead` positions past the current one without advancing, and
    /// without throwing: a lexical error at the look-ahead position (or
    /// running past the end of the stream) is reported as the ordinary EOF
    /// sentinel rather than propagated. This is only ever used to make a
    /// recovery heuristic's decision (see `LLParser.parseWithRecovery`),
    /// never to actually consume that token, so silently treating a
    /// problem two tokens away as "nothing useful here" is the right
    /// trade-off — the main loop's own `peek()` will surface the real
    /// error properly once the cursor actually reaches that position.
    func peek(ahead: Int) -> (terminal: Terminal, range: Range<String.Index>?) {
        let targetPosition = position + ahead
        guard targetPosition < stream.count, let result = try? stream.terminal(at: targetPosition) else {
            return (.meta(.eof), nil)
        }
        if case .meta(.eof) = result.terminal { return (.meta(.eof), nil) }
        return result
    }

    mutating func advance(to target: Int) {
        position = min(target, stream.count)
    }

    mutating func advance() {
        if position < stream.count { position += 1 }
    }
}
