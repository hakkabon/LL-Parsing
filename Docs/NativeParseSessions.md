# Native LL parse sessions

`LLParseSession` is an opt-in companion to the generated `LLParser`. Existing
`parseWithRecovery` calls remain stateless. Keep a session per document:

```swift
var session = LLParseSession()
let result = session.parse(parser: parser, stream: tokenStream, boundaries: policy)
let work = session.metrics
```

The session intercepts nonterminal expansion in the actual predictive loop.
An unchanged completed rule contributes its CST and advances the token cursor,
skipping its predictions and reductions. It does not parse again and diff trees.

## Proof and scope

Only accepted syntactic parses seed the cache. Tokens are compared by terminal,
source spelling and preceding trivia. A completion must fit entirely within an
unchanged prefix or suffix, including its following lookahead token. Lexer errors,
parser-instance changes and recovery-policy changes invalidate reuse. Unmatched
configured openers or discarded closers disable reuse for that update, because
boundary unwinding depends on enclosing context. Other recovery paths can still
reuse an independent clean region; no diagnostics or repairs are replayed, and
a recovered/rejected result clears the next revision's cache.

CST leaves are relocated in UTF-16 coordinates from the proved unchanged source
span. Reconstruction is iterative for deeply right-recursive grammars. Semantic
constraints are consumers' responsibility and must run again on the resulting
CST. A syntax cache must never suppress environment-name checks or other binding
rules merely because its grammar accepted the token sequence.

## Evidence and limits

- `reusedRules`: completed nonterminal states skipped, including descendants.
- `rebuiltRules`: reductions actually performed in this update.
- `reusedTokens`: nonoverlapping token spans consumed by reused completions.
- `recoveryFallback`: boundary analysis disabled reuse for the update.

Boundary indexing, token comparison and CST materialization remain linear work.
This is completed-rule memoization, not saved recursive call stacks, recovery
replay, persistent node identity or constant-time editing. Empty completions are
not cached. Nested entries are carried so a reused parent does not immediately
hide its children from a later edit; carried entries expire after eight revisions
to bound retained source buffers. `reset()` releases all cached state.

Tests compare tree shape, UTF-16 leaves, status, diagnostic context/ranges and
repair sequences against the stateless parser, including random edits, Unicode,
nested completions, parser/policy replacement and malformed boundaries.

## Annotated native sessions

`session.parseWithRecoverySyntax(parser:stream:boundaries:)` runs the same native
memoized parser with source/hole provenance. Accepted memo trees are converted
iteratively to consecutive original token ordinals, retaining genuine epsilon
nodes. Conversion rejects recovered `.empty` leaves and mismatched token counts
without partly mutating the capture stack. Native recovery captures this revision's
holes and insertions normally; recovered results still clear the next cache.
Classic and annotated session calls can share accepted source memos.

This avoids predictions/reductions, not tree materialization: UTF-16 relocation
and provenance conversion still walk reused trees. The stateless parser capture
API remains fresh. `SessionSyntaxCaptureTests` compares warm and fresh annotated
results through edits, Unicode, malformed transitions, reset, parser replacement,
classic/annotated API interoperation and deterministic randomized campaigns.
