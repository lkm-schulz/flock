import SwiftUI
import WebKit

/// Renders a Mermaid diagram with the bundled mermaid.js in a transparent web view sized to the diagram.
/// A diagram that fails to render (a syntax error, or an incomplete diagram while a message streams) shows `fallback`
/// with the error as a caption; the web view stays loaded, so a later source that renders replaces the fallback.
struct MermaidView<Fallback: View>: View {
    let source: String
    @ViewBuilder let fallback: Fallback
    @Environment(\.colorScheme) private var colorScheme
    @State private var outcome = MermaidOutcome.pending

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if case let .failed(message) = outcome {
                fallback
                Label("Diagram not rendered", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(message)
            }
            MermaidWebView(source: source, dark: colorScheme == .dark, outcome: $outcome)
                .frame(height: outcome.height)
                .frame(maxWidth: .infinity)
        }
    }
}

enum MermaidOutcome: Equatable {
    case pending
    case rendered(height: CGFloat)
    case failed(message: String)

    /// Height of the web view; collapsed while the fallback shows.
    var height: CGFloat {
        switch self {
        case .pending: 60
        case let .rendered(height): height
        case .failed: 0
        }
    }
}

private struct Request: Equatable {
    let source: String
    let dark: Bool
}

private struct MermaidWebView: NSViewRepresentable {
    let source: String
    let dark: Bool
    @Binding var outcome: MermaidOutcome

    func makeCoordinator() -> Coordinator { Coordinator(outcome: $outcome) }

    func makeNSView(context: Context) -> PassthroughWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "size")
        config.userContentController.add(context.coordinator, name: "failure")
        let view = PassthroughWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        if let page = Bundle.module.url(forResource: "mermaid", withExtension: "html") {
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        context.coordinator.request = Request(source: source, dark: dark)
        return view
    }

    func updateNSView(_ view: PassthroughWebView, context: Context) {
        context.coordinator.outcome = $outcome
        let request = Request(source: source, dark: dark)
        if context.coordinator.request != request {
            context.coordinator.request = request
            context.coordinator.render(in: view)
        }
    }

    static func dismantleNSView(_ view: PassthroughWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "size")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "failure")
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var outcome: Binding<MermaidOutcome>
        var request: Request?
        private var loaded = false

        init(outcome: Binding<MermaidOutcome>) { self.outcome = outcome }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            render(in: webView)
        }

        func render(in webView: WKWebView) {
            guard loaded, let request,
                  let json = try? JSONSerialization.data(withJSONObject: [request.source], options: .fragmentsAllowed) else { return }
            let argument = String(decoding: json, as: UTF8.self)
            webView.evaluateJavaScript("renderDiagram(\(argument)[0], \(request.dark))")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "size":
                if let value = message.body as? Double, value > 0 { outcome.wrappedValue = .rendered(height: CGFloat(value)) }
            case "failure":
                outcome.wrappedValue = .failed(message: message.body as? String ?? "")
            default:
                break
            }
        }
    }
}

/// Forwards scroll-wheel events so the transcript keeps scrolling while the pointer is over a diagram.
final class PassthroughWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}
