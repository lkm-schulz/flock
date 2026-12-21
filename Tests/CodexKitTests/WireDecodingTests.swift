import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct WireDecodingTests {
    @Test(arguments: Fixture.names)
    func everyItemNotificationDecodes(_ name: String) throws {
        for (method, params) in try Fixture(name).notifications {
            switch method {
            case "item/started", "item/completed":
                let event = try params.decode(WireItemEvent.self)
                if case let .unknown(type, _) = event.item.body { Issue.record("\(name): unknown item type \(type)") }
            case "item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/commandExecution/outputDelta":
                _ = try params.decode(WireDelta.self)
            case "turn/started", "turn/completed":
                _ = try params.decode(WireTurnEvent.self)
            case "thread/started":
                _ = try params.decode(WireThreadEvent.self)
            case "thread/status/changed":
                _ = try params.decode(WireThreadStatusEvent.self)
            case "thread/tokenUsage/updated":
                _ = try params.decode(WireTokenUsageEvent.self)
            case "thread/settings/updated":
                _ = try params.decode(WireThreadSettingsEvent.self)
            case "serverRequest/resolved":
                _ = try params.decode(WireServerRequestResolved.self)
            case "warning":
                _ = try params.decode(WireMessage.self)
            default:
                break
            }
        }
    }

    @Test(arguments: Fixture.names)
    func everyServerRequestMaps(_ name: String) throws {
        let session = AgentSessionID(kind: .codex, value: "thread")
        for request in try Fixture(name).serverRequests {
            let pending = RequestMapper.request(
                id: request.id, method: request.method, params: request.params, session: session, item: { _ in nil }, now: .now
            )
            #expect(pending != nil, "\(name): \(request.method)")
        }
    }

    @Test func turnsListPagesDecode() throws {
        let paged = try #require(Fixture("resume-paged").result(of: "thread/turns/list"))
        let page = try paged.decode(WirePage<WireTurn>.self)
        #expect(!page.data.isEmpty)
        #expect(page.data.allSatisfy { $0.items != nil })
        let full = try #require(Fixture("resume-full").result(of: "thread/turns/list"))
        _ = try full.decode(WirePage<WireTurn>.self)
        let items = try #require(Fixture("resume-paged").result(of: "thread/items/list"))
        _ = try items.decode(WirePage<WireThreadItemEntry>.self)
    }

    @Test func resumeDecodesThreadAndSettings() throws {
        let result = try #require(Fixture("resume-paged").result(of: "thread/resume"))
        let resume = try result.decode(WireResumeResult.self)
        #expect(resume.thread.id == "01a2407e-49e2-7072-9c2b-3f832d1b4a26")
        #expect(resume.thread.isUserThread)
        #expect(resume.settings.model == "mock-model")
    }

    /// `Thread.source` is a string or an object (`{"subAgent": ...}`, `{"custom": ...}`) in the 0.167.0 and 0.174.0
    /// schemas; a thread of either shape must decode.
    @Test func threadWithObjectSourceDecodes() throws {
        let json = #"{"id":"t1","threadSource":"subagent","source":{"subAgent":{"thread_spawn":{"parent_thread_id":"t0"}}}}"#
        let thread = try JSONValue.parse(Data(json.utf8)).decode(WireThread.self)
        #expect(thread.id == "t1")
        #expect(!thread.isUserThread)
    }

    @Test func resumeBeforeFirstTurnIsMissingRollout() throws {
        let error = try #require(Fixture("resume-before-first-turn").result(of: "thread/resume"))
        let serverError = CodexServerError(code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue ?? "")
        #expect(serverError.isMissingRollout)
    }

    @Test func modelListAndLoadedListDecode() throws {
        let models = try #require(Fixture("settings-model-skills").result(of: "model/list"))
        let page = try models.decode(WirePage<WireModel>.self)
        #expect(page.data.contains { $0.supportedReasoningEfforts?.isEmpty == false })
        let loaded = try #require(Fixture("handshake").result(of: "thread/loaded/list"))
        #expect(try loaded.decode(WirePage<String>.self).data == ["01a2407e-49e2-7072-9c2b-3f832d1b4a26"])
    }

    @Test func unknownItemTypeDecodesAsUnknown() throws {
        let item = try JSONValue.parse(Data(#"{"type":"hologram","id":"h1","status":"inProgress"}"#.utf8)).decode(WireItem.self)
        guard case let .unknown(type, _) = item.body else { Issue.record("expected unknown"); return }
        #expect(type == "hologram")
        let mapped = ItemMapper.map(item)
        guard case let .tool(tool) = mapped.content else { Issue.record("expected tool"); return }
        #expect(tool.name == "hologram")
        #expect(tool.status == .running)
    }

    /// The app-server sends the content of an added or deleted file in `diff` (`item_builders.rs`), a unified diff only
    /// for an update.
    @Test func fileChangeKeepsAddedAndDeletedContent() throws {
        let json = #"""
            {"type":"fileChange","id":"f1","status":"completed","changes":[
              {"path":"/w/new.txt","kind":{"type":"add"},"diff":"hello\n"},
              {"path":"/w/old.txt","kind":{"type":"delete"},"diff":"bye\n"},
              {"path":"/w/x.txt","kind":{"type":"update","move_path":null},"diff":"@@ -1 +1 @@\n-a\n+b\n"}
            ]}
            """#
        let item = try JSONValue.parse(Data(json.utf8)).decode(WireItem.self)
        guard case let .tool(tool) = ItemMapper.map(item).content, case let .edit(changes) = tool.kind else {
            Issue.record("expected file change")
            return
        }
        #expect(changes == [
            FileChange(path: "/w/new.txt", operation: .add, patch: .write("hello\n")),
            FileChange(path: "/w/old.txt", operation: .delete, patch: .write("bye\n")),
            FileChange(path: "/w/x.txt", patch: .unifiedDiff("@@ -1 +1 @@\n-a\n+b\n")),
        ])
    }
}
