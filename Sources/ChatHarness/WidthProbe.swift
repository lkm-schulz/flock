import AgentKit
import AppKit
@testable import HerdrViewUI
import ClaudeKit
import HerdrKit
import SwiftUI

/// Measures the narrowest width at which a view lays out inside the width it is offered: the view is offered
/// decreasing widths in an offscreen window, and its laid-out width is compared with the offer. `SplitWidths.chat` rests
/// on these numbers.
@MainActor
enum WidthProbe {
    @Observable final class Offer {
        var width: CGFloat = 900
        var laidOut: CGFloat = 0
    }

    static func run() {
        let services = SampleChat.services(request: nil, theme: .system)
        services.start()
        var withMode = SampleChat.status
        withMode.permissionMode = .acceptEdits
        let modeStatus = withMode
        let probes: [(String, AnyView)] = [
            ("status bar, accept edits", AnyView(StatusBar(status: modeStatus.session, layout: services.statusline))),
            ("bottom row, accept edits", AnyView(HStack(spacing: 8) {
                StatusBar(status: modeStatus.session, layout: services.statusline).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 12).padding(.horizontal, 16))),
            ("chat", AnyView(ChatView(pane: SampleChat.pane))),
            ("chat read-only", AnyView(ChatView(pane: SampleChat.pane, readOnly: true))),
            ("status bar", AnyView(StatusBar(status: SampleChat.status.session, layout: services.statusline))),
            ("status bar read-only", AnyView(StatusBar(status: SampleChat.status.session, layout: services.statusline, readOnly: true))),
            ("read-only notice", AnyView(ChatNotice.viewOnly)),
            ("prompt bar", AnyView(PromptBar(
                draft: .constant(""), attachments: .constant([]), isWorking: true, availableHeight: 600, commands: [],
                onSend: {}, onInterrupt: {}, onError: { _ in }
            ))),
        ]
        // The permission mode label and the effort set the width of the status row, so each mode is measured at the
        // widest effort label.
        for mode in [PermissionMode.default, .plan, .acceptEdits, .auto, .dontAsk, .bypassPermissions] {
            var records = SampleChat.records
            records[0] = .permissionMode(mode)
            records[1] = .modelUsed(model: "claude-opus-5-5", effort: .xhigh)
            let services = SampleChat.services(request: nil, theme: .system, records: records)
            services.start()
            print("chat, \(mode), xhigh: \(minimumWidth(of: ChatView(pane: SampleChat.pane).environment(services)))")
        }
        for (name, view) in probes {
            print("\(name): \(minimumWidth(of: view.environment(services)))")
        }
    }

    /// Smallest offered width, in whole points, that the view lays out within.
    static func minimumWidth(of view: some View) -> CGFloat {
        let offer = Offer()
        let root = Probe(offer: offer, content: view)
        let (window, host) = Snapshot.open(root, size: CGSize(width: 1000, height: 800), dark: false)
        defer {
            window.orderOut(nil)
            window.close()
        }
        Snapshot.pump(host, for: .milliseconds(1500))
        // The laid-out width only grows as the offer shrinks, so a binary search finds the boundary.
        func overflows(_ width: CGFloat) -> Bool {
            offer.width = width
            Snapshot.pump(host, for: .milliseconds(150))
            return offer.laidOut > width + 0.5
        }
        var fits: CGFloat = 1000, overflowing: CGFloat = 100
        guard overflows(overflowing) else { return overflowing }
        while fits - overflowing > 1 {
            let middle = ((fits + overflowing) / 2).rounded()
            if overflows(middle) { overflowing = middle } else { fits = middle }
        }
        return fits
    }

    private struct Probe<Content: View>: View {
        let offer: Offer
        let content: Content

        var body: some View {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { offer.laidOut = $0 }
                .frame(width: offer.width)
        }
    }
}
