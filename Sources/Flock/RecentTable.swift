import AppKit
import FlockKit
import HerdrViewUI
import SwiftUI

/// Table of the session browser, grouped into open and archived sessions, with the preview popover.
struct RecentTable: View {
    let sessions: [RecentSession]
    @Binding var selection: String?
    @Binding var order: [RecentOrder]
    @Binding var previewed: String?
    let source: RecentSource
    /// Receives facts the preview loaded.
    let update: (SessionFactsReport) -> Void
    let open: (RecentSession) -> Void
    @State private var tableView = TableReference()
    private static let hideableColumns = ["agent", "model", "started", "lastActive", "archived", "messages", "context", "size"]
    @AppStorage("recentColumns") private var columns = TableColumnCustomization<RecentSession>()

    var body: some View {
        let groups = RecentGroup.groups(sessions)
        let rows = RecentGroup.rows(groups)
        Table(of: RecentSession.self, selection: $selection, sortOrder: $order, columnCustomization: $columns) {
            TableColumn("Name", sortUsing: RecentOrder(.name, order: .forward)) { session in name(session, rows: rows) }
                .width(min: 180, ideal: 280)
                .customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("Agent", sortUsing: RecentOrder(.agent, order: .forward)) { session in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(session.provider.tint).frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                    Text(session.provider.name).lineLimit(1)
                }
            }
            .width(min: 80, ideal: 110).customizationID("agent")
            TableColumn("Model", sortUsing: RecentOrder(.model, order: .forward)) { session in value(session.facts.model) }
                .width(min: 70, ideal: 110).customizationID("model")
            TableColumn("Started", sortUsing: RecentOrder(.started)) { session in value(session.facts.started.map(RecentFormat.date)) }
                .width(min: 90, ideal: 120).customizationID("started")
            TableColumn("Last Active", sortUsing: RecentOrder(.lastActive)) { session in
                value(session.facts.lastActive.map(RecentFormat.date))
            }
            .width(min: 90, ideal: 120).customizationID("lastActive")
            TableColumn("Archived", sortUsing: RecentOrder(.archived)) { session in value(session.archivedAt.map(RecentFormat.date)) }
                .width(min: 90, ideal: 120).customizationID("archived").defaultVisibility(.hidden)
            TableColumn("Messages", sortUsing: RecentOrder(.messages)) { session in value(session.facts.messages?.formatted()) }
                .width(min: 60, ideal: 75).alignment(.numeric).customizationID("messages")
            TableColumn("Context", sortUsing: RecentOrder(.context)) { session in context(session) }
                .width(min: 60, ideal: 75).alignment(.numeric).customizationID("context")
            TableColumn("Size", sortUsing: RecentOrder(.size)) { session in value(session.facts.bytes.map(RecentFormat.size)) }
                .width(min: 60, ideal: 75).alignment(.numeric).customizationID("size").defaultVisibility(.hidden)
        } rows: {
            ForEach(groups) { group in
                Section {
                    ForEach(group.sessions) { TableRow($0) }
                } header: {
                    HStack {
                        Text(group.isOpen ? "Open" : "Archived")
                        Text(group.sessions.count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
        }
        // Stripes start on a different row in each section.
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            if let session = session(ids) {
                Button(session.actionTitle) { open(session) }
                Button("Preview") { preview(session.id) }
            }
        } primaryAction: { ids in
            if let session = session(ids) { open(session) }
        }
        .onChange(of: previewed) {
            // The popover belongs to a cell, which exists only while the row is visible.
            if let row = rows.firstIndex(where: { $0 != nil && $0?.id == previewed }) { tableView.view?.scrollRowToVisible(row) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in tableView.fitColumns() }
        // Not on every change of `columns`, which includes the width while the user drags a divider.
        .onChange(of: Self.hideableColumns.map { columns[visibility: $0] }) { tableView.fitColumns() }
        .onKeyPress(.space) {
            guard let selection, session([selection]) != nil else { return .ignored }
            preview(selection)
            return .handled
        }
    }

    private func session(_ ids: Set<String>) -> RecentSession? {
        ids.count == 1 ? sessions.first { $0.id == ids.first } : nil
    }

    private func preview(_ id: String) {
        selection = id
        previewed = id
    }

    private func name(_ session: RecentSession, rows: [RecentSession?]) -> some View {
        HStack {
            ActivityIcon(activity: session.activity)
            VStack(alignment: .leading) {
                Text(session.name).lineLimit(1).help(session.name)
                Text(session.workspace).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .background(ForceClickHandler(table: tableView) { row in
            if rows.indices.contains(row), let session = rows[row] { preview(session.id) }
        })
        .popover(isPresented: Binding { previewed == session.id } set: { if !$0, previewed == session.id { previewed = nil } },
                 arrowEdge: .bottom) {
            RecentPreview(session: session, source: source, update: update) { open(session) }
        }
    }

    private func context(_ session: RecentSession) -> some View {
        VStack(alignment: .trailing) {
            value(session.facts.contextTokens.map(RecentFormat.tokens))
            if let percentage = session.contextPercentage {
                Text("\(Int(percentage.rounded()))% full").font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }

    private func value(_ text: String?) -> some View {
        Text(text ?? RecentFormat.unknown).monospacedDigit().lineLimit(1)
            .accessibilityLabel(text ?? "Unknown")
    }
}

/// The AppKit table behind `RecentTable`. `ScrollViewReader` doesn't scroll a SwiftUI `Table` on macOS 26.
@MainActor private final class TableReference {
    weak var view: NSTableView? {
        didSet { if view !== oldValue { fitColumns() } }
    }

    /// Shrinks the columns to the visible width. SwiftUI restores the saved widths also in a narrower window, which
    /// pushes the last columns out of view.
    func fitColumns() {
        // The table is still in layout when a cell or a geometry change reports it.
        Task {
            guard let view, let scrollView = view.enclosingScrollView, view.frame.width > scrollView.contentSize.width else { return }
            view.sizeToFit()
        }
    }
}

/// Calls `action` with the table row under a force click or a three-finger tap. SwiftUI has no such gesture, and AppKit
/// sends `quickLook(with:)` to the clicked cell, which SwiftUI owns, so a responder behind the table takes the event.
private struct ForceClickHandler: NSViewRepresentable {
    let table: TableReference
    let action: (Int) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.reference = table
        view.action = action
        view.connect()
    }

    /// Sits in a cell to find the table around it.
    final class Probe: NSView {
        weak var reference: TableReference?
        var action: (Int) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            var ancestor = superview
            while let view = ancestor, !(view is NSTableView) { ancestor = view.superview }
            guard let table = ancestor as? NSTableView else { return }
            reference?.view = table
            Responder.attached(to: table).action = action
        }
    }

    final class Responder: NSResponder {
        var action: (Int) -> Void = { _ in }
        private weak var table: NSTableView?
        private static var key: UInt8 = 0

        static func attached(to table: NSTableView) -> Responder {
            let responder = objc_getAssociatedObject(table, &key) as? Responder ?? Responder()
            if table.nextResponder !== responder {
                responder.table = table
                responder.nextResponder = table.nextResponder
                table.nextResponder = responder
                // `nextResponder` keeps no reference.
                objc_setAssociatedObject(table, &key, responder, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            return responder
        }

        override func quickLook(with event: NSEvent) {
            guard let table else { return super.quickLook(with: event) }
            let row = table.row(at: table.convert(event.locationInWindow, from: nil))
            if row < 0 { super.quickLook(with: event) } else { action(row) }
        }
    }
}
