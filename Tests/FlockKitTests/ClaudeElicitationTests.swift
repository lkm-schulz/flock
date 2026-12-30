import AgentKit
@testable import FlockKit
import Foundation
import Testing

struct ClaudeElicitationTests {
    @Test func elicitationRoundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def ask(id, **params):
            send(type="control_request", request_id=id,
                 request=dict(subtype="elicitation", mcp_server_name="inventory", message="Choose", **params))
        def expect(id, **result):
            assert json.loads(input()) == dict(type="control_response",
                response=dict(subtype="success", request_id=id, response=result))
        assert json.loads(input())["request"]["subtype"] == "initialize"
        send(type="control_response", response=dict(subtype="success", request_id="init", response={}))
        assert json.loads(input())["type"] == "user"
        schema = dict(type="object", properties={"count":dict(type="integer",minimum=1), "publish":dict(type="boolean")},
                      required=["count"])
        ask("one", mode="form", requested_schema=schema, property_order=["publish","count"])
        expect("one", action="accept", content=dict(count=2,publish=True))
        ask("two", mode="url", url="https://example.org/signin", elicitation_id="browser")
        expect("two", action="accept")
        ask("three", mode="form", requested_schema=dict(type="object",properties={}))
        expect("three", action="decline")
        ask("four", mode="form", requested_schema=schema)
        expect("four", action="cancel")
        ask("five", mode="form", requested_schema=schema)
        send(type="control_cancel_request", request_id="five")
        ask("six", mode="url", url="http://example.org", elicitation_id="insecure")
        expect("six", action="decline")
        ask("seven", mode="form", requested_schema=dict(type="object", properties={"x":dict(type="object")}))
        expect("seven", action="decline")
        send(type="result",result="Done")
        for line in __import__("sys").stdin: pass
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        var seen: [String] = []
        var resolved: [String] = []
        var done = false
        do {
            try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
            try await agent.send("Check inventory")
            for await event in events {
                if case .status(.done) = event { done = true; break }
                if case .failure(let message) = event { Issue.record(Comment(rawValue: message)); break }
                if case .resolved(let id) = event { resolved.append(id) }
                guard case .cards(let cards) = event, let card = cards.first else { continue }
                seen.append(card.id)
                let response: RequestResponse
                switch seen.count {
                case 1:
                    guard case let .questions(fields) = card.kind else { throw AgentError.invalidResponse("Expected form") }
                    #expect(fields.map(\.id) == ["publish", "count"])
                    #expect(fields.allSatisfy { $0.header.contains("inventory") })
                    #expect(card.formCancellationID == "cancel")
                    await #expect(throws: AgentError.self) {
                        try await agent.perform(.respond(card.id, .answer(["count": ["0"]])))
                    }
                    response = .answer(["count": ["2"], "publish": ["Yes"]])
                case 2:
                    guard case let .approval(approval) = card.kind else { throw AgentError.invalidResponse("Expected URL") }
                    #expect(approval.destination?.absoluteString == "https://example.org/signin")
                    #expect(card.requiresExplicitAnswer)
                    await #expect(throws: AgentError.self) { try await agent.perform(.respond(card.id, .choose(optionID: "always"))) }
                    response = .choose(optionID: "accept")
                case 3: response = .choose(optionID: "decline")
                case 4: response = .choose(optionID: "cancel")
                case 5: continue
                default: throw AgentError.invalidResponse("Unexpected request")
                }
                _ = try await agent.perform(.respond(card.id, response))
            }
            if let last = seen.last {
                await #expect(throws: AgentError.self) { try await agent.perform(.respond(last, .answer([:]))) }
            }
        } catch {
            await agent.stop()
            throw error
        }
        await agent.stop()
        #expect(done)
        #expect(seen.count == 5)
        #expect(resolved == seen)
    }
}
