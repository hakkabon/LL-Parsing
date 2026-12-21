import Testing
@testable import LL_Parsing

struct ParserLoggerTests {
    @Test func disabledMessagesAreNeverRenderedOrDelivered() {
        var rendered = 0
        var delivered: [String] = []
        LLParserLog.writeIfEnabled(false, message: {
            rendered += 1
            return "expensive grammar description"
        }, write: { delivered.append($0) })
        #expect(rendered == 0 && delivered.isEmpty)
    }

    @Test func enabledMessagesAreRenderedExactlyOnceAndDeliveredUnchanged() {
        var rendered = 0
        var delivered: [String] = []
        LLParserLog.writeIfEnabled(true, message: {
            rendered += 1
            return "rule → token 😀"
        }, write: { delivered.append($0) })
        #expect(rendered == 1 && delivered == ["rule → token 😀"])
    }
}
