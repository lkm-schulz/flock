import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import StatuslineKit
import SwiftUI

/// Screenshots of the status line overflow button: the status bar of the default layout plus a pull request at
/// decreasing widths, `ChatView` in a narrow window, and the overflow card of the narrowest row; light and dark.
@MainActor
enum OverflowShots {
    static let widths: [CGFloat] = [1100, 760, 560, 420, 320, 240]

    static var layout: StatuslineLayout {
        var layout = StatuslineLayout.default
        if let index = layout.items.firstIndex(where: { $0.widget == .pullRequest }) {
            var item = layout.items.remove(at: index)
            item.isEnabled = true
            item.showsIcon = true
            let usage = layout.items.firstIndex { $0.widget == .usage } ?? layout.items.endIndex
            layout.items.insert(item, at: usage)
        }
        return layout
    }

    /// Critical usage, which `layout` drops first: the overflow button takes its level.
    static var status: StatusSnapshot { status(usage: 2) }

    static func status(usage: Int) -> StatusSnapshot {
        var status = UsageShots.states[usage].status
        status.pullRequest = PullRequestInfo(number: 128, url: URL(string: "https://github.com/example/app/pull/128"))
        return status
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        writeCards(directory: directory)
        for (name, usage) in [("critical", 2), ("ahead", 1), ("under", 0)] {
            for dark in [false, true] {
                let url = directory.appending(path: "overflow-statusline-\(name)-\(dark ? "dark" : "light").png")
                Snapshot.write(strip(status(usage: usage)), size: CGSize(width: 1200, height: 420), dark: dark, to: url)
                print(url.path)
            }
        }
        for (name, size) in [("narrow", CGSize(width: 480, height: 700)), ("laptop", Shots.sizes[0].size)] {
            for dark in [false, true] {
                let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, status: status)
                services.start()
                let url = directory.appending(path: "overflow-chat-\(name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                    settle: .milliseconds(1500)
                )
                print(url.path)
            }
        }
    }

    private static func strip(_ status: StatusSnapshot) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 22) {
            ForEach(widths, id: \.self) { width in
                GridRow {
                    Text("\(Int(width)) pt").font(.caption).foregroundStyle(.tertiary)
                    StatusBar(status: status.session, layout: layout)
                        .frame(width: width, alignment: .leading)
                        .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 1) }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }

    /// `StatusOverflowCard` of the narrowest row, with a warning-level cache timer and a link among the dropped items.
    private static func writeCards(directory: URL) {
        var status = status(usage: 1)
        status.promptCache = PromptCache(isWarm: false, expiresAt: Date().addingTimeInterval(-60))
        var layout = layout
        for index in layout.items.indices where layout.items[index].widget == .cacheTimer { layout.items[index].isEnabled = true }
        let items = StatusFormat.items(status.session, layout: layout)
        guard let row = StatusFormat.rows(items).last else { return }
        print("card: \(row.dropped.map { "\($0.text) [\($0.level)]" }.joined(separator: " | "))")
        for dark in [false, true] {
            let url = directory.appending(path: "overflow-card-\(dark ? "dark" : "light").png")
            Snapshot.write(
                StatusOverflowCard(items: row.dropped, now: Date()).fixedSize().background(.background),
                size: CGSize(width: 340, height: 640), dark: dark, to: url
            )
            print(url.path)
        }
    }
}
