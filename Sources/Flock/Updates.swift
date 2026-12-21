import AppKit
import FlockKit
import Sparkle

@MainActor
final class Updates: NSObject, SPUUpdaterDelegate {
    static let shared = Updates()
    private let driver = UpdateDriver(hostBundle: .main, delegate: nil)
    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
    private(set) var prepared = false
    private var target: String?
    private var decision: Task<Void, Never>?
    private var completion: ((SPUUserUpdateChoice) -> Void)?
    private var extracting = false
    private var cancelling = false
    private var quitRequested = false

    static var available: Bool {
        Bundle.main.bundleIdentifier == "dev.flock.Flock"
            && Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
            && ProcessInfo.processInfo.environment["FLOCK_SERVICE"] == nil
            && ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"] == nil
    }

    func start() {
        guard Self.available else { return }
        do { try updater.start() }
        catch { NSAlert(error: error).runModal() }
    }

    func check() {
        if completion != nil {
            decision?.cancel()
            decide()
        } else {
            updater.checkForUpdates()
        }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard let build = item.propertiesDictionary["flockBackendBuild"] as? String,
              build.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw Failure("The update is missing a valid background service identifier.")
        }
        target = build
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
        extracting = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        reset()
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        reset()
    }

    private func reset() {
        decision?.cancel()
        decision = nil
        completion = nil
        target = nil
        extracting = false
        cancelling = false
        if quitRequested {
            quitRequested = false
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        if prepared {
            do { try ServiceUpgrade.abort() }
            catch { NSAlert(error: error).runModal() }
            prepared = false
        }
    }

    // Dismissing a staged Sparkle installation can still install it on quit.
    // Cancel it explicitly and wait for Sparkle to finish before allowing termination.
    func mayQuit() -> Bool {
        guard extracting || completion != nil || cancelling else { return true }
        quitRequested = true
        decision?.cancel()
        finish(.skip)
        return false
    }

    func ready(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        extracting = false
        completion = reply
        guard !quitRequested else { finish(.skip); return }
        decide()
    }

    private func finish(_ choice: SPUUserUpdateChoice) {
        guard let reply = completion else { return }
        completion = nil
        cancelling = choice == .skip
        reply(choice)
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private func decide() {
        decision = Task {
            do {
                guard let target, let current = Bundle.main.object(forInfoDictionaryKey: "FlockBackendBuild") as? String else {
                    throw Failure("Flock couldn’t verify the service version. Check for updates again.")
                }
                let client = FlockClient()
                var status = try await client.updateStatus()
                try Task.checkCancellation()
                guard status.build == current else {
                    throw Failure("The running service differs from the installed version. Reopen Flock before updating.")
                }
                if target == current {
                    finish(.install)
                    return
                }
                var confirmed: [String]?
                if !status.blockers.isEmpty {
                    switch choose(status.blockers) {
                    case .alertFirstButtonReturn: break
                    case .alertSecondButtonReturn:
                        guard confirm(status.blockers) else { finish(.skip); return }
                        confirmed = status.blockers
                    default: finish(.skip); return
                    }
                }
                while !Task.isCancelled {
                    status = try await client.reserveUpdate(force: confirmed != nil)
                    if let token = status.reservation {
                        do {
                            try Task.checkCancellation()
                            guard status.build == current, confirmed == nil || confirmed == status.blockers else {
                                throw Failure("Session activity changed. Check for updates again before restarting.")
                            }
                            prepared = true
                            try ServiceUpgrade.prepare(targetBuild: target)
                        } catch {
                            prepared = false
                            try? await client.cancelUpdate(token)
                            throw error
                        }
                        finish(.install)
                        return
                    }
                    if confirmed != nil {
                        throw Failure(status.blockers.joined(separator: "\n"))
                    }
                    try await Task.sleep(for: .seconds(5))
                }
            } catch {
                guard !Task.isCancelled else { return }
                finish(.skip)
                NSAlert(error: error).runModal()
            }
        }
    }

    private func choose(_ blockers: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "This update needs to restart the background service"
        alert.informativeText = "Restarting now may interrupt tasks and lose unsaved progress. Keep Flock open to install when idle.\n\n" + blockers.joined(separator: "\n")
        alert.addButton(withTitle: "Install When Idle")
        alert.addButton(withTitle: "Restart Now…")
        alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
        return alert.runModal()
    }

    private func confirm(_ blockers: [String]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Interrupt these sessions and restart Flock?"
        alert.informativeText = "Running tasks may stop and unsaved progress may be lost.\n\n" + blockers.joined(separator: "\n")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Restart Now").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private final class UpdateDriver: SPUStandardUserDriver {
    @objc(showReadyToInstallAndRelaunch:) func presentInstallation(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        dismissUpdateInstallation()
        Updates.shared.ready(reply)
    }
}
