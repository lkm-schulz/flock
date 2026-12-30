import AgentKit
import Foundation
import HerdrKit
import Synchronization

// All native threads in flockd share one file. Serialize the read-modify-write across runtimes.
private let dismissalLock = Mutex(())

extension CodexClient {
    func requestThread(_ method: String, _ params: [String: JSONValue], roots: [String]) async throws -> JSONValue {
        guard !roots.isEmpty else { return try await request(method, .object(params)) }
        var params = params
        params["runtimeWorkspaceRoots"] = .array(roots.map(JSONValue.string))
        let result = try await request(method, .object(params))
        // A running thread can ignore new roots on resume. Older daemons can ignore the field entirely.
        let applied = result["runtimeWorkspaceRoots"]?.arrayValue?.compactMap(\.stringValue) ?? []
        func canonical(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().path }
        guard Set(applied.map(canonical)) == Set(roots.map(canonical)) else {
            throw AgentError.rejected("Couldn't open session: Codex didn't confirm the selected folders.")
        }
        return result
    }
}

package extension CodexClient {
    private func launchParams(_ directory: String, model: String?, effort: String?) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["cwd": .string(directory), "threadSource": "user"]
        if let model { params["model"] = .string(model) }
        if let effort { params["config"] = ["model_reasoning_effort": .string(effort)] }
        return params
    }

    func forkThread(
        directory: String, source: String, beforePrompt: String?, dismissalsURL: URL? = nil,
        workspaceRoots: [String] = [], model: String? = nil, effort: String? = nil, configured: @escaping @Sendable () -> Void = {}
    ) async throws -> (CodexThreadCore, hasHistory: Bool) {
        do {
            var params = launchParams(directory, model: model, effort: effort)
            params["threadId"] = .string(source)
            params["excludeTurns"] = true
            if let beforePrompt {
                guard let previous = try await previousTurn(in: source, beforePrompt: beforePrompt) else {
                    let empty = try await nativeThread(directory: directory, resume: nil, dismissalsURL: dismissalsURL,
                                                       workspaceRoots: workspaceRoots, model: model, effort: effort, configured: configured)
                    return (empty, false)
                }
                params["lastTurnId"] = .string(previous)
            }
            let result = try await requestThread("thread/fork", params, roots: workspaceRoots)
            guard let id = result["thread"]?["id"]?.stringValue, !id.isEmpty, id != source else {
                throw AgentError.invalidResponse("Codex returned no new thread")
            }
            // The fork is loaded already, so its attach doesn't report this.
            configured()
            // Only the resume path hydrates the inherited history and usage.
            return (try await nativeThread(directory: directory, resume: id, dismissalsURL: dismissalsURL,
                                           workspaceRoots: workspaceRoots, configured: configured), true)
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
                      workspaceRoots: [String] = [], model: String? = nil, effort: String? = nil,
                      configured: @escaping @Sendable () -> Void = {}) async throws -> CodexThreadCore {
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
                threadID: id, client: self, started: started, workspaceRoots: workspaceRoots, dismissedQuestions: hidden,
                dismissed: { [weak self] questions in
                    do {
                        try dismissalLock.withLock { _ in
                            try store.save(CodexQuestionDismissals.adding(questions, of: id, to: store.load()))
                        }
                    } catch {
                        self?.log("codex: saving dismissed questions failed: \(error)")
                    }
                },
                configured: configured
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
            let params = launchParams(directory, model: model, effort: effort)
            let result = try await requestThread("thread/start", params, roots: workspaceRoots)
            let started = try result.decode(WireResumeResult.self)
            return core(started.thread.id, started: started)
        } catch let error as CodexServerError {
            throw AgentError.rejected(error.message)
        }
    }
}
