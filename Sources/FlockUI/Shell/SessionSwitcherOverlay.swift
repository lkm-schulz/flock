import HerdrKit
import ShellKit
import SwiftUI

struct SessionSwitcherOverlay: View {
    let model: WindowModel
    let switcher: SessionSwitcher
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var pointer = NSEvent.mouseLocation
    @State private var hoverSelection: PaneID?

    private enum Layout {
        static let maxRows = 9
        static let width: CGFloat = 420
        static let row: CGFloat = 48
        static let margin: CGFloat = 16
        static let inset: CGFloat = 8
        static let header: CGFloat = 32
        static let radius: CGFloat = 16
    }

    var body: some View {
        GeometryReader { geometry in
            if visible || switcher.query != nil {
                VStack(spacing: 0) {
                    HStack {
                        if let query = switcher.query {
                            Image(systemName: "magnifyingglass")
                            Text(query.isEmpty ? "Filter sessions" : query)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer()
                            if !switcher.matches.isEmpty {
                                Text("↩ Open").fixedSize()
                            }
                        } else {
                            Label("Recent Sessions", systemImage: "clock.arrow.circlepath")
                                .fontWeight(.medium)
                            Spacer()
                        }
                        if !switcher.matches.isEmpty {
                            Text("\(switcher.index + 1) of \(switcher.matches.count)")
                                .monospacedDigit().fixedSize()
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Layout.inset)
                    .frame(height: Layout.header)
                    if switcher.matches.isEmpty {
                        Text("No matching sessions")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: Layout.row)
                    } else {
                        sessions(height: geometry.size.height)
                    }
                }
                .padding(Layout.inset)
                .frame(maxWidth: Layout.width)
                .foregroundStyle(.primary)
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.65), in: .rect(cornerRadius: Layout.radius))
                .glassEffect(.regular, in: .rect(cornerRadius: Layout.radius))
                .shadow(color: .black.opacity(0.2), radius: Layout.radius, y: Layout.inset)
                .padding(Layout.margin)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.08).ignoresSafeArea())
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            // A quick tap swaps the last two sessions without flashing the panel.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.1)) { visible = true }
        }
    }

    private func sessions(height: CGFloat) -> some View {
        let available = height - 2 * (Layout.margin + Layout.inset) - Layout.header
        let rowLimit = max(1, min(Layout.maxRows, Int(available / Layout.row)))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(switcher.matches, id: \.self) { id in
                        row(id, selected: id == switcher.selection)
                            .contentShape(.rect)
                            .onContinuousHover { phase in
                                // Opening or scrolling the list under a stationary pointer preserves keyboard selection.
                                guard case .active = phase, pointer != NSEvent.mouseLocation else { return }
                                pointer = NSEvent.mouseLocation
                                guard id != switcher.selection else { return }
                                hoverSelection = id
                                model.selectSwitcherSession(id)
                            }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(rowLimit, switcher.matches.count)) * Layout.row)
            .onChange(of: switcher.selection, initial: true) { _, selection in
                defer { hoverSelection = nil }
                guard let selection, selection != hoverSelection else { return }
                proxy.scrollTo(selection)
            }
        }
    }

    @ViewBuilder private func row(_ id: PaneID, selected: Bool) -> some View {
        let snapshot = model.services.session.snapshot
        if let pane = snapshot.pane(id) {
            let activity = model.activity(of: pane)
            HStack(spacing: Layout.inset) {
                ActivityIcon(activity: activity, showsHelp: false)
                PaneRowText(pane: pane, agent: snapshot.agent(in: id),
                            subtitle: snapshot.workspace(pane.workspaceID)?.label, activity: activity)
                Spacer(minLength: 0)
                if let digit = switcher.digit(for: id) { ShortcutNumber(digit: digit) }
            }
            .padding(.horizontal, Layout.inset)
            .frame(height: Layout.row)
            .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: Layout.inset))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}
