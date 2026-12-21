import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import SwiftUI

/// Main-thread time of `StatusBar` updates in an offscreen window: each step changes the width (1100 to 240 pt and back)
/// and the session cost, then runs the run loop and layout until the bar settles.
/// Prints the median step time in milliseconds.
@MainActor
enum StatusBench {
    @MainActor @Observable final class Model {
        var width: CGFloat = 1100
        var status = OverflowShots.status
    }

    private struct Bar: View {
        let model: Model

        /// Placement of the bar in `ChatView`: beside fixed-size menus in a centered `HStack`, under the prompt bar.
        var body: some View {
            VStack(spacing: 8) {
                Text("Prompt").frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    StatusBar(status: model.status.session, layout: OverflowShots.layout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("2 shells").fixedSize()
                    Text("1 agent").fixedSize()
                }
                .padding(.horizontal, 12)
            }
            .frame(width: model.width)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    static func run(steps: Int) {
        let model = Model()
        let (window, host) = Snapshot.open(Bar(model: model), size: CGSize(width: 1200, height: 80), dark: false)
        Snapshot.pump(host, for: .milliseconds(500))
        let widths = stride(from: 1100.0, through: 240, by: -43).map { CGFloat($0) }
        let cycle = widths + widths.reversed()
        var times: [Double] = []
        for step in 0..<steps {
            let start = ContinuousClock.now
            model.width = cycle[step % cycle.count]
            model.status.costUSD = 3.42 + Double(step) / 100
            // A bar that measures its items settles in a later pass; both variants get the same passes.
            for _ in 0..<3 {
                RunLoop.main.run(mode: .default, before: Date())
                host.layoutSubtreeIfNeeded()
            }
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
        }
        window.close()
        let measured = times.dropFirst(cycle.count).sorted()
        print(String(format: "%.4f", measured[measured.count / 2]))
    }
}
