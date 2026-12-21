import FlockKit
import Foundation
import HerdrKit
import Observation

@MainActor @Observable
final class SessionCatalogStore: HerdrSessionStore {
    private let paneAgents = PaneAgents()
    private(set) var snapshot = SessionSnapshot.empty {
        didSet { paneAgents.update(snapshot) }
    }

    func agent(in pane: PaneID) -> Agent? { paneAgents.agent(in: pane) }

    private(set) var connection: HerdrConnectionState = .connecting
    let agentSettings = AgentPreferencesSelection()
    private(set) var manuallyUnread: Set<PaneID> = []
    private(set) var catalog = Catalog() {
        didSet {
            catalogRevision += 1
            let unread = Set(catalog.openWorkspaces.flatMap(\.openSessions).compactMap {
                $0.manuallyUnread == true ? PaneID(rawValue: $0.id) : nil
            })
            if manuallyUnread != unread { manuallyUnread = unread }
            let next = catalog.shellSnapshot
            if snapshot != next { snapshot = next }
        }
    }
    var actionError: String?
    private var syncing = false
    @ObservationIgnored private var catalogRevision = 0
    private(set) var needsApproval = false
    private(set) var connectionError: String?

    func run() async {
        await refresh()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            await sync()
        }
    }

    @discardableResult
    func execute(_ command: FlockCommand) async throws -> String? {
        let update = try await FlockClient().perform(command)
        if let result = update.catalog { catalog = result }
        return update.selected
    }

    func apply(_ command: FlockCommand) async {
        do { try await execute(command) }
        catch { actionError = error.localizedDescription }
    }

    private func sync() async {
        guard !syncing, !needsApproval else { return }
        syncing = true
        defer { syncing = false }
        if connectionError != nil {
            await refresh()
        } else {
            let revision = catalogRevision
            do {
                // URL routing awaits an explicit catalog request. Only background polls may yield to other replies.
                let update = try await FlockClient().perform(.catalog)
                if revision == catalogRevision, let result = update.catalog { catalog = result }
            } catch {
                guard !Task.isCancelled, revision == catalogRevision else { return }
                connectionError = error.localizedDescription
                connection = .failed(reason: error.localizedDescription)
            }
        }
    }

    func refresh() async {
        needsApproval = false
        let revision = catalogRevision
        do {
            let result: Catalog
            let client = FlockClient()
            do {
                result = try await client.snapshot()
            } catch CocoaError.xpcConnectionInvalid where ProcessInfo.processInfo.environment["FLOCK_SERVICE"] == nil {
                // After an app update the old GUI can still reach flockd, but macOS rejects registration from the replaced bundle.
                guard !Updates.shared.prepared else { return }
                try BackgroundService.enable()
                result = try await client.snapshot()
            }
            if revision == catalogRevision { catalog = result }
            connectionError = nil
            connection = .live
        } catch {
            guard !Task.isCancelled else { return }
            if case BackgroundService.Failure.approval = error { needsApproval = true }
            connection = .failed(reason: error.localizedDescription)
            connectionError = error.localizedDescription
            guard revision == catalogRevision else { return }
            let saved = RecoveryFile<Catalog>(url: FlockPaths.directory.appending(path: "state.json"))
            if let last = try? saved.load() { catalog = last }
        }
    }
}
