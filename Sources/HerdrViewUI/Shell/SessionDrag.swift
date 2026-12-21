import HerdrKit
import ShellKit
import SwiftUI
import UniformTypeIdentifiers

struct SessionDrag: Codable, Transferable {
    static let type = UTType(exportedAs: "dev.flock.session")
    let pane: PaneID
    let workspace: WorkspaceID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type)
            .visibility(.ownProcess)
    }
}

// SwiftUI routes drops to list rows, skipping section headers even when the section is empty.
struct WorkspaceDrop: NSViewRepresentable {
    let workspace: WorkspaceID
    let directory: String?
    let move: (PaneID) -> Void

    func makeNSView(context: Context) -> Target {
        let target = Target()
        target.registerForDraggedTypes([Target.type])
        target.wantsLayer = true
        target.layer?.cornerRadius = 4
        return target
    }

    func updateNSView(_ target: Target, context: Context) {
        target.drop = self
        if target.toolTip != directory { target.toolTip = directory }
    }

    final class Target: NSView {
        static let type = NSPasteboard.PasteboardType(SessionDrag.type.identifier)
        var drop: WorkspaceDrop?

        private func session(_ sender: NSDraggingInfo) -> PaneID? {
            guard sender.draggingSource != nil, let items = sender.draggingPasteboard.pasteboardItems,
                  items.count == 1, let data = items.first?.data(forType: Self.type),
                  let drag = try? JSONDecoder().decode(SessionDrag.self, from: data),
                  drag.workspace != drop?.workspace else { return nil }
            return drag.pane
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard session(sender) != nil else { return [] }
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.2).cgColor
            return .move
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { layer?.backgroundColor = nil }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            layer?.backgroundColor = nil
            guard let pane = session(sender), let drop else { return false }
            drop.move(pane)
            return true
        }
    }
}

@MainActor
final class SidebarList {
    weak var outline: NSOutlineView?
}

struct WorkspaceInsertion: NSViewRepresentable {
    let list: SidebarList
    let source: WorkspaceID
    let order: [WorkspaceID]
    let move: (Int) -> Void

    func makeNSView(context: Context) -> Target {
        let target = Target()
        target.registerForDraggedTypes([NSPasteboard.PasteboardType(DockDrag.type.identifier)])
        return target
    }

    func updateNSView(_ target: Target, context: Context) { target.drop = self }

    final class Target: NSView {
        var drop: WorkspaceInsertion?
        private var lastUpdate: TimeInterval?
        private var line: CGFloat? {
            didSet { if line != oldValue { needsDisplay = true } }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let line else { return }
            NSColor.controlAccentColor.setFill()
            let thickness: CGFloat = 2
            let y = min(max(line - thickness / 2, bounds.minY), bounds.maxY - thickness)
            NSRect(x: 0, y: y, width: bounds.width, height: thickness).fill()
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            lastUpdate = nil
            return draggingUpdated(sender)
        }

        override func wantsPeriodicDraggingUpdates() -> Bool { true }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard let outline = drop?.list.outline else { return [] }
            // AppKit autoscroll starts outside the clip view, where the overlay stops receiving updates.
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = min(now - (lastUpdate ?? now), 0.1)
            lastUpdate = now
            let viewport = outline.convert(bounds, from: self)
            let y = outline.convert(sender.draggingLocation, from: nil).y
            let edge = min(outline.rowHeight, viewport.height / 2)
            let distance = y - min(max(y, viewport.minY + edge), viewport.maxY - edge)
            if distance != 0, elapsed > 0 {
                let rowsPerSecond: CGFloat = 10
                var origin = outline.visibleRect.origin
                origin.y += distance * rowsPerSecond * elapsed
                outline.scroll(origin)
            }
            return destination(sender) == nil ? [] : .move
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { line = nil }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { line = nil }
            guard let index = destination(sender), let drop else { return false }
            drop.move(index)
            return true
        }

        private func destination(_ sender: NSDraggingInfo) -> Int? {
            var nextLine: CGFloat?
            defer { line = nextLine }
            guard let drop, let outline = drop.list.outline, let source = drop.order.firstIndex(of: drop.source)
            else { return nil }
            let rows = 0..<outline.numberOfRows
            var boundaries = rows.compactMap { row in
                outline.level(forRow: row) == 0 ? outline.rect(ofRow: row).minY : nil
            }
            guard boundaries.count == drop.order.count, let last = rows.last else { return nil }
            boundaries.append(outline.rect(ofRow: last).maxY)
            let y = outline.convert(sender.draggingLocation, from: nil).y
            let slot = Reorder.workspaceSlot(at: y, boundaries: boundaries)
            let index = Reorder.insertIndex(source: source, destination: slot, count: drop.order.count)
            nextLine = index.map { convert(CGPoint(x: 0, y: boundaries[$0]), from: outline).y }
            return index
        }
    }
}
