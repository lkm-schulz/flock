import Foundation
import Synchronization

/// Typed Herdr API over any `HerdrTransport`: queries, typed event stream, and the `HerdrCommands` mutations.
/// Safe to copy and share. The only state is the set of optional methods the server lacks, shared by all copies:
/// a method the server rejected as unknown is not tried again until the next `ping`, which `HerdrSessionStore` sends on
/// every (re)connect, so a server restarted with another Herdr build is probed afresh.
public struct HerdrClient: HerdrCommands {
    /// Herdr API protocol this client speaks (`ping` field `protocol`).
    public static let protocolVersion = 22

    public let transport: any HerdrTransport
    private let missingMethods = MissingMethods()

    public init(transport: any HerdrTransport) {
        self.transport = transport
    }

    public func ping() async throws -> ServerInfo {
        missingMethods.reset()
        return try await transport.request(method: "ping", params: [:]).decode(ServerInfo.self)
    }

    public func snapshot() async throws -> SessionSnapshot {
        let result = try await transport.request(method: "session.snapshot", params: [:])
        guard let snapshot = result["snapshot"] else { throw HerdrError.decoding("session.snapshot without snapshot") }
        do { return try snapshot.decode(SessionSnapshot.self) } catch {
            throw HerdrError.decoding("session.snapshot: \(error)")
        }
    }

    /// Typed events; same contract as `HerdrTransport.subscribe`. A malformed known event finishes the stream with
    /// `HerdrError.decoding`, which a consumer treats like a dropped connection (resync).
    public func events(_ subscriptions: [HerdrSubscription] = HerdrSubscription.sessionState) async throws
        -> AsyncThrowingStream<HerdrEvent, Error>
    {
        let raw = try await transport.subscribe(subscriptions)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in raw { continuation.yield(try HerdrEvent(event)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: PaneInput

    public func prompt(_ text: String, to pane: PaneID) async throws {
        _ = try await transport.request(method: "agent.prompt", params: ["target": .string(pane.rawValue), "text": .string(text)])
    }

    public func sendText(_ text: String, to pane: PaneID) async throws {
        _ = try await transport.request(method: "pane.send_text", params: ["pane_id": .string(pane.rawValue), "text": .string(text)])
    }

    public func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws {
        _ = try await transport.request(
            method: "pane.send_keys",
            params: ["pane_id": .string(pane.rawValue), "keys": .array(keys.map { .string($0.rawValue) })]
        )
    }

    // MARK: HerdrCommands

    public func focus(workspace: WorkspaceID) async throws {
        _ = try await transport.request(method: "workspace.focus", params: ["workspace_id": .string(workspace.rawValue)])
    }

    public func focus(tab: TabID) async throws {
        _ = try await transport.request(method: "tab.focus", params: ["tab_id": .string(tab.rawValue)])
    }

    public func focus(pane: PaneID) async throws {
        _ = try await transport.request(method: "pane.focus", params: ["pane_id": .string(pane.rawValue)])
    }

    public func markSeen(pane: PaneID) async throws {
        let method = "pane.mark_seen"
        if !missingMethods.contains(method) {
            do {
                _ = try await transport.request(method: method, params: ["pane_id": .string(pane.rawValue)])
                return
            } catch let error as HerdrError where error.isUnknownMethod(method) {
                missingMethods.insert(method)
            }
        }
        try await focus(pane: pane)
    }

    public func createWorkspace(cwd: String?, label: String?, focus: Bool) async throws -> CreatedWorkspace {
        let result = try await transport.request(
            method: "workspace.create", params: ["cwd": cwd.json, "label": label.json, "focus": .bool(focus)]
        )
        return try CreatedWorkspace(
            workspace: result.id("workspace", "workspace_id"), tab: result.id("tab", "tab_id"),
            rootPane: result.id("root_pane", "pane_id")
        )
    }

    public func renameWorkspace(_ workspace: WorkspaceID, to label: String) async throws {
        _ = try await transport.request(
            method: "workspace.rename", params: ["workspace_id": .string(workspace.rawValue), "label": .string(label)]
        )
    }

    public func closeWorkspace(_ workspace: WorkspaceID) async throws {
        _ = try await transport.request(method: "workspace.close", params: ["workspace_id": .string(workspace.rawValue)])
    }

    public func moveWorkspace(_ workspace: WorkspaceID, to insertIndex: Int) async throws {
        _ = try await transport.request(
            method: "workspace.move", params: ["workspace_id": .string(workspace.rawValue), "insert_index": .int(insertIndex)]
        )
    }

    public func createTab(in workspace: WorkspaceID, cwd: String?, label: String?, focus: Bool) async throws -> CreatedTab {
        let result = try await transport.request(
            method: "tab.create",
            params: ["workspace_id": .string(workspace.rawValue), "cwd": cwd.json, "label": label.json, "focus": .bool(focus)]
        )
        return try CreatedTab(tab: result.id("tab", "tab_id"), rootPane: result.id("root_pane", "pane_id"))
    }

    public func renameTab(_ tab: TabID, to label: String) async throws {
        _ = try await transport.request(method: "tab.rename", params: ["tab_id": .string(tab.rawValue), "label": .string(label)])
    }

    public func closeTab(_ tab: TabID) async throws {
        _ = try await transport.request(method: "tab.close", params: ["tab_id": .string(tab.rawValue)])
    }

    public func moveTab(_ tab: TabID, to insertIndex: Int) async throws {
        _ = try await transport.request(method: "tab.move", params: ["tab_id": .string(tab.rawValue), "insert_index": .int(insertIndex)])
    }

    public func splitPane(_ pane: PaneID, direction: SplitDirection, ratio: Double?, cwd: String?, focus: Bool) async throws
        -> PaneID
    {
        let result = try await transport.request(
            method: "pane.split",
            params: [
                "target_pane_id": .string(pane.rawValue), "direction": .string(direction.rawValue),
                "ratio": ratio.map(JSONValue.double) ?? .null, "cwd": cwd.json, "focus": .bool(focus),
            ]
        )
        return try result.id("pane", "pane_id")
    }

    public func renamePane(_ pane: PaneID, to label: String?) async throws {
        _ = try await transport.request(method: "pane.rename", params: ["pane_id": .string(pane.rawValue), "label": label.json])
    }

    public func closePane(_ pane: PaneID) async throws {
        _ = try await transport.request(method: "pane.close", params: ["pane_id": .string(pane.rawValue)])
    }

    public func swapPanes(_ source: PaneID, _ target: PaneID) async throws {
        _ = try await transport.request(
            method: "pane.swap", params: ["source_pane_id": .string(source.rawValue), "target_pane_id": .string(target.rawValue)]
        )
    }

    public func showNotification(
        title: String, body: String?, position: HerdrNotificationPosition?, sound: HerdrNotificationSound?
    ) async throws {
        var params: [String: JSONValue] = ["title": .string(title)]
        if let body { params["body"] = .string(body) }
        if let position { params["position"] = .string(position.rawValue) }
        if let sound { params["sound"] = .string(sound.rawValue) }
        _ = try await transport.request(method: "notification.show", params: .object(params))
    }
}

private extension Optional<String> {
    var json: JSONValue { map(JSONValue.string) ?? .null }
}

private extension JSONValue {
    /// Reads `self[object][key]` as an identifier; throws `HerdrError.decoding` when absent.
    func id<ID: HerdrIdentifier>(_ object: String, _ key: String) throws -> ID {
        guard let raw = self[object]?[key]?.stringValue else {
            throw HerdrError.decoding("reply without \(object).\(key)")
        }
        return ID(rawValue: raw)
    }
}

extension HerdrClient: PaneScreenReader {
    public func visibleText(of pane: PaneID, lines: Int) async throws -> String {
        let result = try await transport.request(method: "pane.read", params: [
            "pane_id": .string(pane.rawValue), "source": "visible", "lines": .int(lines), "strip_ansi": true,
        ])
        return result["read"]?["text"]?.stringValue ?? ""
    }
}

/// Optional API methods the connected server rejected as unknown; shared by every copy of one `HerdrClient`.
private final class MissingMethods: Sendable {
    private let methods = Mutex<Set<String>>([])

    func contains(_ method: String) -> Bool { methods.withLock { $0.contains(method) } }
    func insert(_ method: String) { _ = methods.withLock { $0.insert(method) } }
    func reset() { methods.withLock { $0.removeAll() } }
}
