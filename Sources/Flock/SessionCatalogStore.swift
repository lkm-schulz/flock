import FlockKit
import Foundation
import HerdrKit
import Observation

@MainActor @Observable
final class SessionCatalogStore: HerdrSessionStore {
    let menus = SessionMenus()
    private let paneAgents = PaneAgents()
    private(set) var snapshot = SessionSnapshot.empty {
        didSet {
            paneAgents.update(snapshot)
            let order = SidebarOrder(snapshot)
            if sidebarOrder != order { sidebarOrder = order }
        }
    }
    private(set) var sidebarOrder = SidebarOrder(.empty)

    func agent(in pane: PaneID) -> Agent? { paneAgents.agent(in: pane) }

    private(set) var connection: HerdrConnectionState = .connecting
    let agentSettings = AgentPreferencesSelection()
    private(set) var manuallyUnread: Set<PaneID> = []
    private(set) var restingStatuses: [PaneID: AgentStatus] = [:]
    private(set) var pausedPanes: Set<PaneID> = []
    private(set) var outdatedSettings: Set<PaneID> = []
    /// Sessions being reloaded.
    private(set) var reloading: Set<String> = []
    private(set) var catalog = Catalog() {
        didSet {
            catalogRevision += 1
            menus.update(catalog)
            if let warnings = catalog.handoffWarnings {
                let fresh = warnings.filter { oldValue.handoffWarnings?[$0.key] != $0.value }
                if !fresh.isEmpty {
                    actionError = ([actionError].compactMap { $0 } + fresh.values.sorted()).joined(separator: "\n")
                }
            }
            let unread = Set(catalog.openWorkspaces.flatMap(\.openSessions).compactMap {
                $0.manuallyUnread == true ? PaneID(rawValue: $0.id) : nil
            })
            if manuallyUnread != unread { manuallyUnread = unread }
            let paused = Set(catalog.openWorkspaces.flatMap(\.openSessions).filter { $0.activity == .paused }.map { PaneID(rawValue: $0.id) })
            if pausedPanes != paused { pausedPanes = paused }
            let resting = Dictionary(uniqueKeysWithValues: (catalog.restingStatuses ?? [:]).map {
                (PaneID(rawValue: $0.key), AgentStatus(rawValue: $0.value) ?? .unknown)
            })
            if restingStatuses != resting { restingStatuses = resting }
            let next = catalog.shellSnapshot
            if snapshot != next { snapshot = next }
        }
    }
    let pausedDecision = CutOffDecision(cause: .sleep)
    let interruptedDecision = CutOffDecision(cause: .serviceStop)
    var actionError: String?
    /// Window that presents the paused or interrupted sessions.
    var interruptionWindow: UUID?
    private var syncing = false
    @ObservationIgnored private var catalogRevision = 0
    private(set) var needsApproval = false
    private(set) var connectionError: String?

    func run() async {
        await refresh()
        var polls = 0
        while !Task.isCancelled {
            // Configuration files also change outside the app.
            if polls.isMultiple(of: 5) { await checkSettings() }
            polls += 1
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            await sync()
        }
    }

    /// Compares the settings of every running session with the configuration files.
    func checkSettings() async {
        let outdated = Set(await LoadedSettings.outdated(in: catalog).map(PaneID.init(rawValue:)))
        if outdatedSettings != outdated { outdatedSettings = outdated }
    }

    func reload(_ id: String) async throws {
        guard reloading.insert(id).inserted else { return }
        defer { reloading.remove(id) }
        try await execute(.reload(id))
        await checkSettings()
    }

    @discardableResult
    func execute(_ command: FlockCommand) async throws -> String? {
        let update = try await FlockClient().perform(command)
        if let result = update.catalog { receive(result) }
        return update.selected
    }

    func apply(_ command: FlockCommand) async {
        do { try await execute(command) }
        catch { actionError = error.localizedDescription }
    }

    /// Takes a catalog of the service. The saved one, which shows while the service is unreachable, knows no pause and
    /// decides nothing.
    private func receive(_ latest: Catalog) {
        catalog = latest
        pausedDecision.update(latest)
        interruptedDecision.update(latest)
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
                if revision == catalogRevision, let result = update.catalog { receive(result) }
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
            if revision == catalogRevision { receive(result) }
            connectionError = nil
            connection = .live
        } catch {
            guard !Task.isCancelled else { return }
            if case BackgroundService.Failure.approval = error { needsApproval = true }
            connection = .failed(reason: error.localizedDescription)
            connectionError = error.localizedDescription
            guard revision == catalogRevision else { return }
            let saved = RecoveryFile<Catalog>()
            if let last = try? saved.load() { catalog = last }
        }
    }
}
