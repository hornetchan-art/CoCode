import XCTest
@testable import CoCode

/// The chat's stored history, the rows built from it, and bots.
final class ChatModelTests: XCTestCase {
    private func user(_ text: String) -> JSONValue {
        ["role": "user", "content": [["type": "text", "text": .string(text)]]]
    }

    private func assistantToolUse(_ id: String, name: String = "browser_read") -> JSONValue {
        ["role": "assistant", "content": [["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]]]]
    }

    private func toolResult(_ id: String, _ text: String) -> JSONValue {
        ["role": "user", "content": [["type": "tool_result", "tool_use_id": .string(id), "content": .string(text)]]]
    }

    func testMissingToolResultsGetStandIns() {
        let messages = [user("hi"), assistantToolUse("t1")]
        let paired = Conversation.pairingToolResults(messages)
        XCTAssertEqual(paired.count, 3)
        let block = paired[2]["content"]?.arrayValue?.first
        XCTAssertEqual(block?["type"]?.stringValue, "tool_result")
        XCTAssertEqual(block?["tool_use_id"]?.stringValue, "t1")
        XCTAssertEqual(block?["is_error"], .bool(true))
    }

    func testAnsweredToolUseIsLeftAlone() {
        let messages = [user("hi"), assistantToolUse("t1"), toolResult("t1", "page text")]
        XCTAssertEqual(Conversation.pairingToolResults(messages), messages)
    }

    func testSummaryIsMergedIntoTheFirstKeptMessage() {
        var conversation = Conversation()
        conversation.messages = [user("one"), ["role": "assistant", "content": "a"], user("two")]
        conversation.summary = "earlier"
        conversation.summaryUpTo = 2
        let sent = conversation.apiMessages()
        XCTAssertEqual(sent.count, 1)
        let first = sent[0]["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertTrue(first.contains("earlier"))
    }

    func testLastUserTurnSkipsToolResults() {
        var conversation = Conversation()
        conversation.messages = [user("first"), assistantToolUse("t1"), toolResult("t1", "x"),
                                 ["role": "assistant", "content": [["type": "text", "text": "done"]]]]
        XCTAssertEqual(conversation.lastUserTurn, 0)
        conversation.messages.append(user("second"))
        XCTAssertEqual(conversation.lastUserTurn, 4)
    }

    func testSearchMatchesTitleAndText() {
        var conversation = Conversation()
        conversation.title = "Trip plan"
        conversation.messages = [user("Book a hotel in Kyoto")]
        XCTAssertTrue(conversation.matches("trip"))
        XCTAssertTrue(conversation.matches("KYOTO"))
        XCTAssertFalse(conversation.matches("paris"))
    }

    func testOldChatsDecodeWithoutTheNewFields() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","title":"old","messages":[],"summaryUpTo":0}"#
        let conversation = try JSONDecoder().decode(Conversation.self, from: Data(json.utf8))
        XCTAssertEqual(conversation.title, "old")
        XCTAssertNil(conversation.bot)
        XCTAssertNil(conversation.modelOverride)
        XCTAssertEqual(conversation.inputTokens, 0)
    }

    func testABrokenBotDoesNotLoseTheChat() throws {
        let json = #"{"title":"kept","bot":"not an object"}"#
        let conversation = try JSONDecoder().decode(Conversation.self, from: Data(json.utf8))
        XCTAssertEqual(conversation.title, "kept")
        XCTAssertNil(conversation.bot)
    }

    func testRowsPairToolCallsWithResults() {
        let messages = [user("read it"), assistantToolUse("t1"), toolResult("t1", "page text")]
        let rows = ChatRow.rows(for: messages)
        XCTAssertEqual(rows.count, 2)
        guard case let .tool(_, name, _, result, isError, _) = rows[1] else { return XCTFail("expected a tool row") }
        XCTAssertEqual(name, "browser_read")
        XCTAssertEqual(result, "page text")
        XCTAssertFalse(isError)
    }

    func testAttachedTextFilesShowByName() {
        let message: JSONValue = ["role": "user", "content": [
            ["type": "text", "text": .string(ChatRow.fileTagPrefix + "notes.md\">\nhello\n</file>")],
            ["type": "text", "text": "summarize"],
        ]]
        guard case let .user(_, text, _, files) = ChatRow.rows(for: [message]).first else { return XCTFail("expected a user row") }
        XCTAssertEqual(text, "summarize")
        XCTAssertEqual(files, ["notes.md"])
    }

    func testTokenCountsAreShort() {
        XCTAssertEqual(Conversation.short(950), "950")
        XCTAssertEqual(Conversation.short(12_400), "12K")
        XCTAssertEqual(Conversation.short(1_260_000), "1.3M")
    }

    func testBotsDecodeWithDefaults() throws {
        let bot = try JSONDecoder().decode(Bot.self, from: Data(#"{"name":"Tutor","tools":{"vps":false}}"#.utf8))
        XCTAssertEqual(bot.name, "Tutor")
        XCTAssertEqual(bot.emoji, "🤖")
        XCTAssertNil(bot.model)
        XCTAssertNil(bot.temperature)
        XCTAssertEqual(bot.tools, BotTools(browser: true, shortcuts: true, vps: false, github: true))
    }

    func testPresetIdsAreFixedAndUnique() {
        let ids = Bot.presets.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(ids.first, Bot.defaultID)
        XCTAssertEqual(Bot.presets.map(\.id), ids, "ids must not change between calls")
    }
}

/// What goes to the model: the system prompt and the streamed replies.
final class RequestTests: XCTestCase {
    func testBotInstructionsComeAfterTheSafetyRules() {
        let prompt = ToolDefinitions.systemPrompt(hasVPS: false, model: "m", botPrompt: "Answer like a pirate.")
        let rules = prompt.range(of: "Tool results")
        let bot = prompt.range(of: "Answer like a pirate.")
        XCTAssertNotNil(rules)
        XCTAssertNotNil(bot)
        if let rules, let bot { XCTAssertLessThan(rules.lowerBound, bot.lowerBound) }
    }

    func testToolsTurnedOffLeaveTheirSectionsOut() {
        let prompt = ToolDefinitions.systemPrompt(hasVPS: false, model: "m", hasBrowser: false, hasShortcuts: false)
        XCTAssertFalse(prompt.contains("browser_* tools"))
        XCTAssertFalse(prompt.contains("run_shortcut"))
        XCTAssertTrue(prompt.contains("Never type passwords"))
        let full = ToolDefinitions.systemPrompt(hasVPS: false, model: "m")
        XCTAssertTrue(full.contains("browser_* tools"))
        XCTAssertTrue(full.contains("run_shortcut"))
    }

    func testMessageStreamCountsCachedInput() {
        var stream = MessageStream()
        stream.handle(#"{"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":5}}}"#)
        stream.handle(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
        stream.handle(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}"#)
        stream.handle(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}"#)
        XCTAssertEqual(stream.inputTokens, 215)
        XCTAssertEqual(stream.outputTokens, 7)
        XCTAssertEqual(stream.content.first?["text"]?.stringValue, "Hi")
        XCTAssertEqual(stream.stopReason, "end_turn")
    }

    func testChatCompletionStreamAssemblesToolCallsAndUsage() {
        var stream = ChatCompletionStream()
        stream.handle(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"browser_open","arguments":"{\"url\":"}}]}}]}"#)
        stream.handle(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"https://example.com\"}"}}]},"finish_reason":"tool_calls"}]}"#)
        stream.handle(#"{"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":30}}"#)
        let turn = stream.turn
        XCTAssertEqual(turn.stopReason, "tool_use")
        XCTAssertEqual(turn.content.first?["input"]?["url"]?.stringValue, "https://example.com")
        XCTAssertEqual(turn.inputTokens, 120)
        XCTAssertEqual(turn.outputTokens, 30)
    }
}

/// The task screen's transcript.
final class TaskTranscriptTests: XCTestCase {
    func testRowIdsStayWhenEarlierRowsArrive() {
        var transcript = TaskTranscript()
        transcript.ingest(#"{"type":"assistant","message":{"content":[{"type":"text","text":"later"}]}}"#)
        let id = transcript.identifiedRows.first?.id
        var rebuilt = TaskTranscript()
        rebuilt.ingest(#"{"type":"assistant","message":{"content":[{"type":"text","text":"earlier"}]}}"# + "\n"
                       + #"{"type":"assistant","message":{"content":[{"type":"text","text":"later"}]}}"#)
        let added = rebuilt.rows.count - transcript.rows.count
        rebuilt.idBase = transcript.idBase - added
        XCTAssertEqual(rebuilt.identifiedRows.last?.id, id)
        XCTAssertEqual(rebuilt.identifiedRows.last?.row, transcript.rows.first)
    }

    func testBadLinesAreSkipped() {
        var transcript = TaskTranscript()
        transcript.ingest("not json\n" + #"{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}"#)
        XCTAssertEqual(transcript.rows, [.text("ok")])
    }
}
