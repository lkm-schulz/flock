import AgentKit
import Foundation
import HerdrKit
import Synchronization

// All native threads in flockd share one file. Serialize the read-modify-write across runtimes.
private let dismissalLock = Mutex(())

package extension CodexClient {
    private func launchParams(_ directory: String, model: String?, effort: String?) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["cwd": .string(directory), "threadSource": "user"]
        if let model { params["model"] = .string(model) }
        if let effort { params["config"] = ["model_reasoning_effort": .string(effort)] }
        return params
    }

    func forkThread(
        directory: String, source: String, beforePrompt: String?, dismissalsURL: URL? = nil,
        model: String? = nil, effort: String? = nil
    ) async throws -> (CodexThreadCore, hasHistory: Bool) {
        do {
            var params = launchParams(directory, model: model, effort: effort)
            params["threadId"] = .string(source)
            params["excludeTurns"] = true
            if let beforePrompt {
                guard let previous = try await previousTurn(in: source, beforePrompt: beforePrompt) else {
                    let empty = try await nativeThread(directory: directory, resume: nil, dismissalsURL: dismissalsURL,
                                                       model: model, effort: effort)
                    return (empty, false)
                }
                params["lastTurnId"] = .string(previous)
            }
            let result = try await request("thread/fork", .object(params))
            guard let id = result["thread"]?["id"]?.stringValue, !id.isEmpty, id != source else {
                throw AgentError.invalidResponse("Codex returned no new thread")
            }
            // Only the resume path hydrates the inherited history and usage.
            return (try await nativeThread(directory: directory, resume: id, dismissalsURL: dismissalsURL), true)
        } catch let error as CodexServerError {
            throw AgentError.rejected(error.message)
        }
    }

    // Codex forks through the last included turn. A steer shares the turn of the initial prompt.
    private func previousTurn(in source: String, beforePrompt prompt: String) async throws -> String? {
        var params: [String: JSONValue] = [
            "threadId": .string(source), "sortDirection": "desc", "itemsView": "full",
        ]
        var found = false
        while true {
            let page = try await request("thread/turns/list", .object(params)).decode(WirePage<WireTurn>.self)
            for turn in page.data {
                if found { return turn.id }
                let prompts = turn.items?.filter { if case .userMessage = $0.body { true } else { false } } ?? []
                if prompts.contains(where: { $0.id == prompt }) {
                    guard prompts.first?.id == prompt else {
                        throw AgentError.rejected("Couldn't fork mid-turn: choose the first prompt of the turn or its final reply")
                    }
                    found = true
                }
            }
            guard let cursor = page.nextCursor else { break }
            params["cursor"] = .string(cursor)
        }
        guard found else { throw AgentError.invalidResponse("Codex could not find the selected prompt") }
        return nil
    }

    func nativeThread(directory: String, resume: String?, dismissalsURL: URL? = nil,
                      model: String? = nil, effort: String? = nil) async throws -> CodexThreadCore {
        let store = CodexQuestionDismissals(url: dismissalsURL)
        func core(_ id: String, started: WireResumeResult? = nil) -> CodexThreadCore {
            let hidden: Set<String>
            do {
                hidden = try dismissalLock.withLock { _ in
                    Set(try store.load().first { $0.thread == id }?.questions ?? [])
                }
            } catch {
                log("codex: reading dismissed questions failed: \(error)")
                hidden = []
            }
            return CodexThreadCore(
                threadID: id, client: self, native: true, started: started, dismissedQuestions: hidden,
                dismissed: { [weak self] questions in
                    do {
                        try dismissalLock.withLock { _ in
                            try store.save(CodexQuestionDismissals.adding(questions, of: id, to: store.load()))
                        }
                    } catch {
                        self?.log("codex: saving dismissed questions failed: \(error)")
                    }
                }
            )
        }
        do {
            if let resume {
                // Confirm identity before accepting input. The core subscribes before issuing thread/resume
                // so an approval replayed during the handshake always reaches a listener.
                let result = try await request("thread/read", ["threadId": .string(resume), "includeTurns": false])
                guard result["thread"]?["id"]?.stringValue == resume else {
                    throw AgentError.invalidResponse("Codex returned a different thread")
                }
                return core(resume)
            }
            let result = try await request("thread/start", .object(launchParams(directory, model: model, effort: effort)))
            let started = try result.decode(WireResumeResult.self)
            return core(started.thread.id, started: started)
        } catch let error as CodexServerError {
            throw AgentError.rejected(error.message)
        }
    }
}
