import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit
import Synchronization

/// `AgentIntegration` for Antigravity CLI (`agy`), the same model as Claude Code: transcript file, statusline capture
/// and a blocking approval hook, with controls through Herdr pane input.
///
/// Contract:
/// - The session of a pane is the `agent_session` Herdr reports through its `antigravity-cli` integration (conversation
///   id after the first prompt); without it a pane has no session.
/// - Approval requests travel through a `FileRequestBridge` in `<bridge>/antigravity`. One bridge subscription
///   (`SharedStream`) serves `pendingRequests()` and every session.
/// - `problems()` yields the `ApprovalHealth` problem (bridge, statusline capture, hook log, failed release answer),
///   checked every `healthInterval`, first the current one, then each change.
/// - `setup()` reports the CLI, the Herdr integration, the approval hook (broken while the hook log ends with a failure)
///   and the statusline capture (broken while `herdr-view-statusline.sh` logs a failed capture). A config file it cannot
///   read or would not change safely is the setup problem, with path and reason. While Antigravity CLI is present (`agy` on the search path or
///   `antigravity-cli/` in the gemini home; Gemini CLI shares `~/.gemini`) and a component is missing, it offers an action
///   marked `runsAtLaunch` (the app runs those in release builds only): copies the scripts into `config/hooks/`, merges
///   `config/hooks.json` and the `statusLine` of the CLI settings (`AntigravitySetup`), and runs
///   `herdr integration install antigravity-cli`. The app never creates a gemini home.
/// - Request files the integration cannot map get the release answer, so their hook hands the call to the CLI at once;
///   an answer that cannot be written shows through `problems()` until the next answer succeeds.
/// - Changes reach running CLIs on their restart only; `setup()` then carries a notice.
public final class AntigravityIntegration: AgentIntegration {
    public var kind: AgentKind { .antigravity }
    public var displayName: String { "Antigravity" }
    /// The CLI quits on Ctrl+C pressed twice while idle, and on a single Ctrl+D with an empty prompt.
    public var terminalExitKeys: TerminalExitKeys? { TerminalExitKeys(interruptPresses: 2, exitPresses: 1) }
    public var chatKeySettings: (any ChatKeySettings)? { AntigravityChatKeySettings(geminiHome: home.url) }

    let home: GeminiHome
    let bridge: FileRequestBridge
    let requestHub: SharedStream<[BridgeRequest]>
    let health: ApprovalHealth
    private let healthInterval: Duration
    /// The last release answer `pendingRequests()` could not write; nil after one succeeds.
    private let releaseFailure = Locked<String?>(nil)
    private let input: any PaneInput
    private let scripts: [String: URL]
    private let herdr: @Sendable ([String]) async throws -> String
    private let agyBinary: @Sendable () -> String?
    /// Whether setup changed the config during this run.
    private let changed = Locked(false)

    /// `geminiHome` defaults to `$HERDR_VIEW_GEMINI_HOME` (a directory named `.gemini`, for test isolation), else
    /// `~/.gemini`. `bridge` is the app bridge directory; the
    /// integration uses its `antigravity` subdirectory.
    public convenience init(geminiHome: URL = AntigravityIntegration.defaultGeminiHome, bridge: URL, input: any PaneInput) {
        self.init(
            geminiHome: geminiHome, bridge: bridge, input: input, scripts: Self.bundledScripts,
            herdr: Self.herdrRunner(geminiHome: geminiHome)
        )
    }

    init(
        geminiHome: URL, bridge: URL, input: any PaneInput, scripts: [String: URL],
        herdr: @escaping @Sendable ([String]) async throws -> String,
        agyBinary: @escaping @Sendable () -> String? = { ExecutableLookup.find("agy") },
        healthInterval: Duration = .seconds(2)
    ) {
        home = GeminiHome(url: geminiHome)
        let requestBridge = FileRequestBridge(directory: bridge.appending(path: "antigravity"))
        self.bridge = requestBridge
        requestHub = SharedStream(initial: []) { requestBridge.requests() }
        health = ApprovalHealth(directory: requestBridge.directory)
        self.healthInterval = healthInterval
        self.input = input
        self.scripts = scripts
        self.herdr = herdr
        self.agyBinary = agyBinary
    }

    public static var defaultGeminiHome: URL {
        if let home = ProcessInfo.processInfo.environment["HERDR_VIEW_GEMINI_HOME"], !home.isEmpty {
            return URL(filePath: home)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gemini")
    }

    /// The CLI creates its conversation with the first prompt, so a fresh CLI has no session to resume.
    public func sessionProblem(of agent: Agent) -> SessionProblem? {
        guard agent.kind == kind, sessionID(of: agent) == nil else { return nil }
        return SessionProblem("Antigravity creates its conversation with the first prompt. Send one in the terminal; the chat follows "
            + "it once Herdr reports the conversation (Herdr integration antigravity-cli, see Settings).")
    }

    public func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession {
        AntigravitySession(
            id: id, pane: pane, home: home, bridge: bridge, requestHub: requestHub, health: health, input: input
        )
    }

    public func pendingRequests() -> AsyncStream<[AgentRequest]> {
        let bridge = bridge
        let hub = requestHub
        let releaseFailure = releaseFailure
        return AsyncStream { continuation in
            let task = Task {
                for await files in hub.stream() {
                    var requests: [AgentRequest] = []
                    for file in files {
                        if let request = RequestMapper.request(file) {
                            requests.append(request)
                            continue
                        }
                        // The hook script releases such calls itself; a file from another writer must not wait the
                        // full hook timeout. A failed answer leaves the request to the hook timeout.
                        do throws(BridgeError) {
                            try bridge.respond(to: file.id, with: RequestMapper.release)
                            releaseFailure.value = nil
                        } catch let .io(path, reason) {
                            releaseFailure.value = "HerdrView cannot answer a request it cannot show: \(path): \(reason)"
                        } catch {}
                    }
                    continuation.yield(requests)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func problems() -> AsyncStream<String?> {
        let bridge = bridge
        let health = health
        let interval = healthInterval
        let releaseFailure = releaseFailure
        return AsyncStream { continuation in
            let task = Task {
                var last: String??
                while !Task.isCancelled {
                    let problem = health.problem(bridge: bridge.currentProblem, release: releaseFailure.value)
                    if last != .some(problem) {
                        continuation.yield(problem)
                        last = problem
                    }
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Setup

    static let restartNotice = "Restart running Antigravity sessions to load the HerdrView hook and statusline."

    public func setup() async -> IntegrationSetup {
        let binary = agyBinary()
        let herdrState = await herdrIntegrationState()
        var problem: String?
        var hooks = IntegrationSetup.Component.State.missing
        var statusline = IntegrationSetup.Component.State.missing
        do {
            (hooks, statusline) = try configStates()
        } catch {
            problem = error.localizedDescription
            hooks = .broken(path: nil, reason: error.localizedDescription)
            statusline = .broken(path: nil, reason: error.localizedDescription)
        }
        if case let .installed(path) = hooks, let failure = health.hookFailure() {
            hooks = .broken(path: path, reason: "Approvals go to the terminal: \(failure)")
        }
        let missing = [herdrState, hooks, statusline].contains { if case .installed = $0 { false } else { true } }
        let installable = antigravityPresent(binary: binary)
        return IntegrationSetup(
            components: [
                .init(
                    id: "agy", title: "Antigravity CLI", detail: "Runs agy in Herdr panes",
                    state: binary.map { .installed(path: $0) } ?? .missing
                ),
                .init(
                    id: "herdr", title: "Herdr integration",
                    detail: "Reports the conversation of each pane (herdr integration install antigravity-cli)", state: herdrState
                ),
                .init(id: "hook", title: "Approval hook", detail: "Shows tool approvals in the chat", state: hooks),
                .init(id: "statusline", title: "Statusline capture", detail: "Model, effort, mode, context and quota", state: statusline),
            ],
            summary: "Conversations come from the transcript files in \(home.url.path); approvals from a hook in config/hooks.json.",
            problem: problem,
            notice: changed.value ? Self.restartNotice : nil,
            // With a config problem the launch action runs anyway: its failure carries the reason to the user.
            actions: missing && installable ? [installAction] : []
        )
    }

    /// Throws when a config file cannot be read or has a form `install` would refuse.
    private func configStates() throws -> (
        hooks: IntegrationSetup.Component.State, statusline: IntegrationSetup.Component.State
    ) {
        let hooksFile = try AntigravitySetup.read(home.hooksFile)
        _ = try AntigravitySetup.hooks(hooksFile, home: home)
        let hooks: IntegrationSetup.Component.State =
            try AntigravitySetup.hooksInstalled(hooksFile, home: home) && scriptCurrent(AntigravitySetup.hookScriptName)
                ? .installed(path: home.hooksFile.path) : .missing
        let settings = try AntigravitySetup.read(home.settingsFile)
        _ = try AntigravitySetup.statusLine(settings, home: home)
        var statusline: IntegrationSetup.Component.State =
            switch AntigravitySetup.statusLineProblem(settings, home: home) {
            case nil where try scriptCurrent(AntigravitySetup.statuslineScriptName): .installed(path: home.settingsFile.path)
            case let reason? where reason.contains("disabled"): .broken(path: home.settingsFile.path, reason: reason)
            default: .missing
            }
        if case let .installed(path) = statusline, let failure = try captureFailure() {
            statusline = .broken(path: path, reason: "Capture fails: \(failure)")
        }
        return (hooks, statusline)
    }

    /// The last failure `herdr-view-statusline.sh` logged; the script removes the log on its next successful capture.
    private func captureFailure() throws -> String? {
        try ConfigFile.contents(of: bridge.directory.appending(path: "logs/statusline.log"))
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Whether Antigravity CLI is installed: `agy` on the search path, or its directory in the gemini home. The gemini
    /// home alone also belongs to Gemini CLI, whose users get no Antigravity files.
    private func antigravityPresent(binary: String?) -> Bool {
        guard FileManager.default.fileExists(atPath: home.url.path) else { return false }
        return binary != nil || FileManager.default.fileExists(atPath: home.url.appending(path: "antigravity-cli").path)
    }

    private var installAction: IntegrationSetup.Action {
        IntegrationSetup.Action(id: "antigravity-install", title: "Install Antigravity Hooks", runsAtLaunch: true) { [weak self] in
            guard let self, self.antigravityPresent(binary: self.agyBinary()) else { return nil }
            return try await self.install() ? Self.restartNotice : nil
        }
    }

    /// Installs every missing piece; returns whether anything changed. Throws with the reason; files changed before
    /// the failure still count, so `setup()` keeps the restart notice.
    func install() async throws -> Bool {
        let didChange = try AntigravitySetup.install(home: home, scripts: scripts)
        if didChange { changed.value = true }
        if case .installed = await herdrIntegrationState() { return didChange }
        _ = try await herdr(["integration", "install", "antigravity-cli"])
        changed.value = true
        return true
    }

    private func scriptCurrent(_ name: String) throws -> Bool {
        try AntigravitySetup.scriptCurrent(name, home: home, scripts: scripts)
    }

    /// From `herdr integration status`, whose lines read `antigravity-cli: current (v4) (<path>)` or
    /// `antigravity-cli: not installed (<path>)`.
    private func herdrIntegrationState() async -> IntegrationSetup.Component.State {
        let output: String
        do {
            output = try await herdr(["integration", "status"])
        } catch {
            return .broken(path: nil, reason: error.localizedDescription)
        }
        return Self.herdrState(output)
    }

    static func herdrState(_ output: String) -> IntegrationSetup.Component.State {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("antigravity-cli:") }) else {
            return .broken(path: nil, reason: "This Herdr has no Antigravity integration; update Herdr")
        }
        let state = line.dropFirst("antigravity-cli:".count).trimmingCharacters(in: .whitespaces)
        let path = state.range(of: "(", options: .backwards).map { String(state[$0.upperBound...].dropLast()) }
        if state.hasPrefix("current") { return .installed(path: path ?? "") }
        if state.hasPrefix("not installed") { return .missing }
        return .broken(path: path, reason: "Herdr integration: \(state)")
    }

    // MARK: Environment

    /// `hooks/` in the app bundle resources, else in the source checkout for development builds.
    static var bundledScripts: [String: URL] {
        var directories: [URL] = []
        if let resources = Bundle.main.resourceURL { directories.append(resources.appending(path: "hooks")) }
        // Sources/AntigravityKit/<file> → repository root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        directories.append(root.appending(path: "hooks"))
        var scripts: [String: URL] = [:]
        for name in [AntigravitySetup.hookScriptName, AntigravitySetup.statuslineScriptName] {
            scripts[name] = directories.map { $0.appending(path: name) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
        return scripts
    }

    /// Runs `herdr`; Herdr places its integration in `$HOME/.gemini`, so a gemini home other than `~/.gemini` runs it
    /// with `HOME` set to the parent of that gemini home, which must then be named `.gemini`.
    static func herdrRunner(geminiHome: URL) -> @Sendable ([String]) async throws -> String {
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gemini")
        let home = geminiHome.standardizedFileURL == defaultHome.standardizedFileURL
            ? nil : geminiHome.deletingLastPathComponent().path
        return { arguments in
            let executable = try HerdrExecutable.locate()
            return try await Task.detached {
                let process = Process()
                process.executableURL = URL(filePath: executable)
                process.arguments = arguments
                if let home {
                    var environment = ProcessInfo.processInfo.environment
                    environment["HOME"] = home
                    process.environment = environment
                }
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self)
                guard process.terminationStatus == 0 else {
                    let detail = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                    throw AgentError.rejected(
                        "herdr \(arguments.joined(separator: " ")) exited with \(process.terminationStatus): \(detail)"
                    )
                }
                return text
            }.value
        }
    }
}

private final class Locked<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}
