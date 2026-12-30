import AgentKit
import AppKit
@testable import HerdrViewUI
import SwiftUI

/// Renders `count` chat messages in a lazy list per renderer and times opening at the bottom and scrolling through
/// the whole list. Variants run interleaved; the first `warmup` rounds are discarded.
@MainActor
enum Benchmark {
    struct Variant {
        let name: String
        let renderer: any MarkdownRenderer
        /// Every message in a Liquid Glass chat bubble, alternating sides as in a conversation.
        var bubbles = false
        /// The scroll view masked with `bottomBarFade`.
        var fade = false
    }

    static func run(variants: [Variant], count: Int, rounds: Int, warmup: Int, size: CGSize) {
        let messages = SampleText.messages(count: count, only: ProcessInfo.processInfo.environment["BENCH_ONLY"])
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        var open: [String: [Double]] = [:]
        var sweep: [String: [Double]] = [:]
        var frame: [String: [Double]] = [:]
        for round in 0 ..< warmup + rounds {
            // Rotate the order per round so no variant always runs first.
            let ordered = (0 ..< variants.count).map { variants[($0 + round) % variants.count] }
            for variant in ordered {
                let result = measure(variant, messages: messages, style: style, size: size)
                guard round >= warmup else { continue }
                open[variant.name, default: []].append(result.open)
                sweep[variant.name, default: []].append(result.sweep)
                frame[variant.name, default: []].append(result.frameP95)
            }
            print("round \(round + 1)/\(warmup + rounds) done")
        }
        print("\nmachine: \(machine()), \(count) messages, window \(Int(size.width))x\(Int(size.height)), n=\(rounds)")
        for (label, data) in [("open at bottom (ms)", open), ("scroll top to bottom (ms)", sweep), ("p95 scroll step (ms)", frame)] {
            print("\n\(label)")
            for variant in variants {
                let values = data[variant.name] ?? []
                print("  \(variant.name.padding(toLength: 12, withPad: " ", startingAt: 0)) median \(fmt(Stats.median(values)))  IQR \(fmt(Stats.quantile(values, 0.25)))-\(fmt(Stats.quantile(values, 0.75)))")
            }
            let base = variants[0].name
            for variant in variants.dropFirst() {
                let (u, p) = Stats.mannWhitney(data[base] ?? [], data[variant.name] ?? [])
                print("  \(base) vs \(variant.name): U=\(fmt(u)) p=\(String(format: "%.4f", p))")
            }
        }
    }

    private struct Result {
        var open: Double
        var sweep: Double
        var frameP95: Double
    }

    private static func measure(
        _ variant: Variant, messages: [String], style: MarkdownStyle, size: CGSize
    ) -> Result {
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: size), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let list = BenchList(
            messages: messages, style: style, renderer: variant.renderer, bubbles: variant.bubbles, fade: variant.fade
        )
        let start = ContinuousClock.now
        window.contentView = NSHostingView(rootView: list)
        settle(window)
        guard let scroll = window.contentView.flatMap(findScrollView) else { fatalError("no NSScrollView found") }
        scrollTo(scroll, y: .greatestFiniteMagnitude)
        settle(window)
        let open = ContinuousClock.now - start

        scrollTo(scroll, y: 0)
        settle(window)
        let sweepStart = ContinuousClock.now
        var y: CGFloat = 0
        var steps = 0
        // Content height changes while lazy rows realise; stop once the bottom stays reached.
        var steps_: [Double] = []
        while steps < 100_000 {
            y += size.height * 0.9
            let stepStart = ContinuousClock.now
            scrollTo(scroll, y: y)
            settle(window)
            steps_.append((ContinuousClock.now - stepStart).milliseconds)
            steps += 1
            let maxY = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
            if scroll.contentView.bounds.origin.y >= maxY - 1 { break }
        }
        let sweep = ContinuousClock.now - sweepStart
        window.contentView = nil
        window.close()
        return Result(open: open.milliseconds, sweep: sweep.milliseconds, frameP95: Stats.quantile(steps_, 0.95))
    }

    private static func settle(_ window: NSWindow) {
        // Two run loop turns: a renderer may parse in onChange(initial:) and apply the result in a following update.
        for _ in 0 ..< 2 {
            RunLoop.main.run(mode: .default, before: Date())
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
        }
    }

    private static func scrollTo(_ scroll: NSScrollView, y: CGFloat) {
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        let flipped = scroll.documentView?.isFlipped ?? true
        let target = min(y, maxY)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: flipped ? target : maxY - target))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for subview in view.subviews { if let found = findScrollView(subview) { return found } }
        return nil
    }

    private static func machine() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) + ", macOS " + ProcessInfo.processInfo.operatingSystemVersionString
    }

    private static func fmt(_ value: Double) -> String { String(format: value < 100 ? "%.1f" : "%.0f", value) }
}

private struct BenchList: View {
    let messages: [String]
    let style: MarkdownStyle
    let renderer: any MarkdownRenderer
    let bubbles: Bool
    let fade: Bool

    var body: some View {
        let list = ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(Array(messages.enumerated()), id: \.offset) { index, text in
                    if bubbles {
                        HStack(spacing: 0) {
                            if index.isMultiple(of: 2) { Spacer(minLength: 60) }
                            renderer.render(text, style: style).chatBubble(index.isMultiple(of: 2) ? .user : .assistant)
                            if !index.isMultiple(of: 2) { Spacer(minLength: 60) }
                        }
                    } else {
                        renderer.render(text, style: style)
                    }
                }
            }
            .padding(20)
            // As in the chat transcript: selection is enabled once for the whole list.
            .textSelection(.enabled)
        }
        if fade {
            list.bottomBarFade().safeAreaBar(edge: .bottom) { Color.clear.frame(height: 90) }
        } else {
            list
        }
    }
}

private extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}

enum Stats {
    static func median(_ values: [Double]) -> Double { quantile(values, 0.5) }

    static func quantile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let position = q * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down)), upper = Int(position.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    /// Two-sided Mann-Whitney U test, normal approximation with tie correction.
    static func mannWhitney(_ a: [Double], _ b: [Double]) -> (u: Double, p: Double) {
        let n1 = Double(a.count), n2 = Double(b.count)
        guard n1 > 0, n2 > 0 else { return (.nan, .nan) }
        let all = (a.map { ($0, 0) } + b.map { ($0, 1) }).sorted { $0.0 < $1.0 }
        var ranks = [Double](repeating: 0, count: all.count)
        var tieTerm = 0.0
        var i = 0
        while i < all.count {
            var j = i
            while j + 1 < all.count, all[j + 1].0 == all[i].0 { j += 1 }
            let rank = Double(i + j) / 2 + 1
            for k in i ... j { ranks[k] = rank }
            let t = Double(j - i + 1)
            tieTerm += t * t * t - t
            i = j + 1
        }
        let r1 = zip(all, ranks).filter { $0.0.1 == 0 }.reduce(0) { $0 + $1.1 }
        let u1 = r1 - n1 * (n1 + 1) / 2
        let u = min(u1, n1 * n2 - u1)
        let n = n1 + n2
        let sigma = sqrt(n1 * n2 / 12 * ((n + 1) - tieTerm / (n * (n - 1))))
        guard sigma > 0 else { return (u, 1) }
        let z = (abs(u1 - n1 * n2 / 2) - 0.5) / sigma
        return (u, erfc(z / 2.squareRoot()))
    }
}
