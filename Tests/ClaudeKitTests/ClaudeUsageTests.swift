import AgentKit
import ClaudeKit
import Foundation
import Testing

struct ClaudeUsageTests {
    @Test func usageCountsEachResponseOnceWithOrWithoutTurnDuration() throws {
        let lines = [
            #"{"type":"assistant","uuid":"a","message":{"id":"m1","model":"sonnet","usage":{"input_tokens":2,"cache_read_input_tokens":10,"cache_creation_input_tokens":5,"output_tokens":8,"output_tokens_details":{"thinking_tokens":3}},"content":[{"type":"thinking"}]}}"#,
            #"{"type":"assistant","uuid":"b","parentUuid":"a","message":{"id":"m1","model":"sonnet","usage":{"input_tokens":2,"cache_read_input_tokens":10,"cache_creation_input_tokens":5,"output_tokens":8,"output_tokens_details":{"thinking_tokens":3}},"content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}}"#,
            #"{"type":"assistant","uuid":"c","parentUuid":"b","message":{"id":"m2","model":"sonnet","usage":{"input_tokens":3,"cache_read_input_tokens":20,"cache_creation_input_tokens":7,"output_tokens":6,"output_tokens_details":{"thinking_tokens":0}},"content":[{"type":"text","text":"Done"}]}}"#,
            #"{"type":"system","uuid":"d","parentUuid":"c","subtype":"turn_duration","durationMs":100}"#,
            #"{"type":"user","uuid":"e","parentUuid":"d","message":{"content":"Next"}}"#,
            #"{"type":"assistant","uuid":"f","parentUuid":"e","message":{"id":"m3","model":"sonnet","usage":{"input_tokens":5,"cache_read_input_tokens":4,"cache_creation_input_tokens":0,"output_tokens":3},"content":[{"type":"text","text":"Next reply"}]}}"#,
            #"{"type":"user","uuid":"g","parentUuid":"f","message":{"content":"Another"}}"#,
            #"{"type":"assistant","uuid":"h","parentUuid":"g","message":{"id":"m4","model":"sonnet","content":[{"type":"text","text":"No usage"}]}}"#,
        ].map { TranscriptParser.line(Data($0.utf8)) }
        let items = ClaudeConversation.items(Transcript(lines: lines).entries)
        let end = try #require(items.first { $0.id == "d" })
        guard case let .turnEnded(turn) = end.content else { Issue.record("Missing turn end"); return }
        #expect(turn.usage == TurnUsage(requests: 2, input: 47, cachedInput: 30, cacheWrite: 12, output: 14, reasoning: 3))
        #expect(items.compactMap(\.usage) == [TurnUsage(requests: 1, input: 9, cachedInput: 4, cacheWrite: 0, output: 3)])
    }
}
