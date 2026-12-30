import AgentKit
import AppKit
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport

/// Frames of workspace drags in the sidebar: the insertion line while dragging, then the animated move once the
/// session store reports the new order; light and dark. A real dragging session follows the window server cursor, which
/// the offscreen harness must not move, so the harness hands `FakeDrag` to the drag destination methods of the list and
/// writes the pasteboard item the list writes for the dragged row.
@MainActor
enum DragShots {
    struct Scenario {
        let name: String
        let collapsed: Set<WorkspaceID>
        /// Row dragged; then rows and fractions of their height the pointer passes, dropping at the last one.
        let row: Int
        let path: [(row: Int, fraction: CGFloat)]
    }

    // Rows of the sample: headers at 0, 3, 6, 9, each followed by two tab rows; a collapsed workspace has its header only.
    // Hovering a header offers the slot after its section.
    static let scenarios = [
        Scenario(name: "drag-up", collapsed: [], row: 9, path: [(6, 0.5), (3, 0.5), (0, 0.7)]),
        Scenario(name: "drag-end", collapsed: [], row: 0, path: [(3, 0.5), (6, 0.5), (9, 0.5)]),
        Scenario(name: "drag-collapsed", collapsed: [WorkspaceID(rawValue: "w2")], row: 7, path: [(4, 0.5), (3, 0.6)]),
    ]

    static func run(directory: URL) {
        for scenario in scenarios {
            for dark in [false, true] {
                run(scenario, dark: dark, directory: directory)
            }
        }
    }

    private static func run(_ scenario: Scenario, dark: Bool, directory: URL) {
        autoreleasepool {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            let store = services.session as! FakeHerdrSessionStore
            store.snapshot = sampleSnapshot()
            services.start()
            let model = WindowModel(services: services)
            model.isRestored = true
            model.collapsedWorkspaces = scenario.collapsed
            let view = NavigationSplitView {
                Sidebar(model: model).navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 420)
            } detail: { Color.clear }
            let (window, host) = Snapshot.open(view.environment(services), size: CGSize(width: 700, height: 640), dark: dark)
            defer { window.orderOut(nil); window.close() }
            Snapshot.pump(host, for: .milliseconds(800))
            guard let outline = find(NSOutlineView.self, in: host) else { return print("no outline view") }
            let base = "\(scenario.name)-\(dark ? "dark" : "light")"
            let points = scenario.path.map { row, fraction in
                let rect = outline.rect(ofRow: row)
                return outline.convert(CGPoint(x: rect.midX, y: rect.minY + rect.height * fraction), to: nil)
            }
            drag(row: scenario.row, in: outline, through: points, host: host, directory: directory, base: base)
            // The move reaches the commands from a task.
            Snapshot.pump(host, for: .milliseconds(100))
            let commands = services.commands as! FakeHerdrCommands
            print(base, commands.calls)
            // Herdr answers a move with the new order; the list animates it.
            for case let .moveWorkspace(id, index) in commands.calls { store.snapshot = moved(id, to: index, in: store.snapshot) }
            var captures: [Process] = []
            for index in 0 ..< 8 {
                captures.append(Snapshot.capture(window, to: directory.appending(path: "\(base)-drop-\(index).png")))
                Snapshot.pump(host, for: .milliseconds(60))
            }
            captures.forEach { $0.waitUntilExit() }
        }
    }

    /// Drags row `row` of `outline` through window points `points`, capturing a frame at each, and drops at the last.
    private static func drag(
        row: Int, in outline: NSOutlineView, through points: [CGPoint], host: NSView, directory: URL, base: String
    ) {
        guard let window = host.window, let source = outline.dataSource else { return }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatHarness.drag"))
        pasteboard.clearContents()
        let item = outline.item(atRow: row) as Any
        if let writer = source.outlineView?(outline, pasteboardWriterForItem: item) { pasteboard.writeObjects([writer]) }
        // The list keeps the dragged rows from this call; AppKit makes the session, which has no public initializer.
        let session = (NSDraggingSession.self as NSObject.Type).init() as! NSDraggingSession
        source.outlineView?(outline, draggingSession: session, willBeginAt: outline.convert(points[0], from: nil), forItems: [item])
        let info = FakeDrag(window: window, pasteboard: pasteboard, source: outline, location: points[0])
        let types = pasteboard.types ?? []
        var current: NSView?
        for (index, point) in points.enumerated() {
            info.draggingLocation = point
            let destination = destination(at: point, in: host, types: types)
            if destination !== current {
                current?.draggingExited(info)
                current = destination
                _ = destination?.draggingEntered(info)
            }
            _ = current?.draggingUpdated(info)
            Snapshot.pump(host, for: .milliseconds(300))
            // The pointer rests, so the capture may take its time; it must finish before the drop changes the list.
            Snapshot.capture(window, to: directory.appending(path: "\(base)-\(index).png")).waitUntilExit()
        }
        if let current, current.prepareForDragOperation(info) {
            _ = current.performDragOperation(info)
            current.concludeDragOperation(info)
        }
        source.outlineView?(outline, draggingSession: session, endedAt: .zero, operation: .move)
    }

    /// The view the window hands the drag to: the innermost view under `point` registered for a pasteboard type.
    private static func destination(at point: CGPoint, in host: NSView, types: [NSPasteboard.PasteboardType]) -> NSView? {
        var match: NSView?
        func visit(_ view: NSView) {
            guard !view.isHidden, view.convert(view.bounds, to: nil).contains(point) else { return }
            if !Set(view.registeredDraggedTypes).isDisjoint(with: types) { match = view }
            view.subviews.forEach(visit)
        }
        visit(host)
        return match
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Four copies of the fixture workspace: demo, api, docs, infra.
    static func sampleSnapshot() -> SessionSnapshot {
        var merged = Fixtures.snapshot
        merged.workspaces = []; merged.tabs = []; merged.panes = []; merged.layouts = []; merged.agents = []
        for (index, name) in ["demo", "api", "docs", "infra"].enumerated() {
            let id = "w\(index + 1)"
            let json = Fixtures.snapshotJSON.replacingOccurrences(of: "\"w1", with: "\"\(id)")
                .replacingOccurrences(of: "\"number\":1,\"label\":\"demo\"", with: "\"number\":\(index + 1),\"label\":\"\(name)\"")
                .replacingOccurrences(of: "term_", with: "term\(id)_")
            let part = try! JSONValue.parse(Data(json.utf8))["snapshot"]!.decode(SessionSnapshot.self)
            merged.workspaces += part.workspaces; merged.tabs += part.tabs; merged.panes += part.panes
            merged.layouts += part.layouts; merged.agents += part.agents
        }
        return merged
    }

    /// `snapshot` after Herdr moved `workspace` to the insert index `index`.
    private static func moved(_ workspace: WorkspaceID, to index: Int, in snapshot: SessionSnapshot) -> SessionSnapshot {
        var order = snapshot.orderedWorkspaces.map(\.id)
        guard let source = order.firstIndex(of: workspace) else { return snapshot }
        order.remove(at: source)
        order.insert(workspace, at: index > source ? index - 1 : index)
        var result = snapshot
        for position in result.workspaces.indices {
            result.workspaces[position].number = (order.firstIndex(of: result.workspaces[position].id) ?? 0) + 1
        }
        return result
    }
}

/// Drag state handed to destination views directly.
@MainActor final class FakeDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingPasteboard: NSPasteboard
    let draggingSource: Any?
    var draggingLocation: NSPoint
    var draggingSourceOperationMask: NSDragOperation = [.move, .copy, .generic, .private]
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    let draggingSequenceNumber = 4242
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(window: NSWindow, pasteboard: NSPasteboard, source: Any?, location: NSPoint) {
        draggingDestinationWindow = window
        draggingPasteboard = pasteboard
        draggingSource = source
        draggingLocation = location
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}
