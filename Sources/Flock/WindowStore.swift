import AppKit
import FlockKit
import Observation

private extension NSWindow {
    var flockPlacement: FlockWindowPlacement? {
        guard let screen else { return nil }
        return FlockWindowPlacement(display: screen.flockDisplayID, frame: frame, visible: screen.visibleFrame)
    }
}

private extension NSScreen {
    var flockDisplayID: String? {
        guard let id = cgDirectDisplayID, let uuid = CGDisplayCreateUUIDFromDisplayID(id) else { return nil }
        return CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
    }
}

@MainActor @Observable
final class WindowStore {
    private let file = RecoveryFile<[FlockWindow]>(url: FlockPaths.directory.appending(path: "windows.json"), version: 2)
    private var windows: [FlockWindow] = []
    private var visible = Set<UUID>()
    private var restorePending = true
    private static let saveErrorKey = "FlockWindowSaveError"
    private var quitting = false
    private let hosts = NSMapTable<NSUUID, NSWindow>.strongToWeakObjects()
    private var readable = false
    private(set) var recoveryError: String?

    private let reportError: (String) -> Void

    init(reportError: @escaping (String) -> Void) {
        self.reportError = reportError
        do {
            windows = try file.load() ?? []
            for index in windows.indices {
                let external = windows[index].views.flatMap(\.splits).compactMap(\.sessionID).filter {
                    $0.hasPrefix("Herdr/") || $0.hasPrefix("Core/")
                }
                windows[index].removeSessions(Set(external))
            }
            readable = true
        } catch { recoveryError = error.localizedDescription }
        if let error = UserDefaults.standard.string(forKey: Self.saveErrorKey) {
            reportError(error)
            UserDefaults.standard.removeObject(forKey: Self.saveErrorKey)
        }
    }

    func unclaimedWindows() -> [UUID] {
        guard restorePending else { return [] }
        restorePending = false
        return windows.filter { $0.closed != true && !visible.contains($0.id) }.map(\.id)
    }

    func claim(_ preferred: String, token: UUID?) -> FlockWindow {
        let free = windows.filter { !visible.contains($0.id) }
        var window = free.first { $0.id == token } ?? free.first { $0.id.uuidString == preferred }
            ?? (token == nil ? free.first { $0.closed != true } ?? free.first : nil) ?? FlockWindow()
        window.closed = nil
        visible.insert(window.id)
        save(window)
        return window
    }

    func attach(_ host: NSWindow, to id: UUID) {
        guard hosts.object(forKey: id as NSUUID) !== host else { return }
        hosts.setObject(host, forKey: id as NSUUID)
        guard let placement = windows.first(where: { $0.id == id })?.placement else { return }
        // Let SwiftUI finish positioning the scene before applying the saved frame.
        DispatchQueue.main.async { [weak host] in
            guard let host, !host.styleMask.contains(.fullScreen) else { return }
            guard let fallback = host.screen ?? NSScreen.main else { return }
            let screens = NSScreen.screens.map { ($0.flockDisplayID, $0.visibleFrame) }
            host.setFrame(placement.frame(on: screens, fallback: fallback.visibleFrame), display: true)
        }
    }

    func prepareToQuit() {
        quitting = true
        for index in windows.indices { capturePlacement(at: index) }
        persist()
        // No window remains to present the error until the next launch.
        if let recoveryError, readable {
            UserDefaults.standard.set("Couldn’t save window positions: \(recoveryError)", forKey: Self.saveErrorKey)
        }
    }

    func placement(for id: UUID, enteringFullScreen host: NSWindow) -> FlockWindowPlacement? {
        guard hosts.object(forKey: id as NSUUID) === host else { return nil }
        return host.flockPlacement
    }

    private func capturePlacement(at index: Int) {
        guard let host = hosts.object(forKey: windows[index].id as NSUUID),
              !host.styleMask.contains(.fullScreen), let placement = host.flockPlacement else { return }
        windows[index].placement = placement
    }

    func release(_ id: UUID) {
        guard !quitting, visible.remove(id) != nil,
              let index = windows.firstIndex(where: { $0.id == id }) else { return }
        capturePlacement(at: index)
        hosts.removeObject(forKey: id as NSUUID)
        if visible.isEmpty {
            persist()
            if let recoveryError, readable { reportError("Couldn’t save window positions: \(recoveryError)") }
            return
        }
        if windows[index].views.allSatisfy({ $0.name == nil }) {
            windows.remove(at: index)
        } else {
            windows[index].closed = true
        }
        persist()
    }

    func save(_ window: FlockWindow) {
        guard visible.contains(window.id) else { return }
        if let index = windows.firstIndex(where: { $0.id == window.id }) {
            windows[index] = window
        } else {
            windows.append(window)
        }
        persist()
    }

    private func persist() {
        guard readable else { return }
        do {
            try file.save(windows)
            recoveryError = nil
        } catch {
            recoveryError = error.localizedDescription
        }
    }
}
