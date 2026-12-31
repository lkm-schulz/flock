import AgentKit
import SwiftUI
import ThemeKit

/// Message shown in a window of its own. Equal documents share one window.
struct MessageDocument: Codable, Hashable {
    let text: String
    let title: String
    /// Extension of the file Open in Text Editor writes; `md` text shows rendered, other text verbatim.
    let fileExtension: String
    /// Base of relative links; the working directory of the agent.
    let directory: URL?
}

/// Windows that show a whole message as the chat does: replies as rendered Markdown, prompts verbatim.
///
/// Contract: `openWindow(id: MessageWindow.id, value: MessageDocument)` opens the window, or brings the window that
/// already shows the document to the front. The text is a copy, so the window outlives the chat it came from. The
/// windows are not restored at the next launch.
public struct MessageWindow: Scene {
    static let id = "message"
    private let services: AppServices

    public init(services: AppServices) {
        self.services = services
    }

    public var body: some Scene {
        WindowGroup(id: Self.id, for: MessageDocument.self) { $document in
            if let document {
                MessageDocumentView(document: document)
                    .environment(services)
            }
        }
        .defaultSize(width: 800, height: 900)
        .restorationBehavior(.disabled)
        // A message window opens only from its message, so File › New does not list it.
        .commandsRemoved()
    }
}

struct MessageDocumentView: View {
    let document: MessageDocument
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @AppStorage(PreferenceKey.messageWindowWidth) private var width = ChatWidth.medium
    @State private var find = ChatFind()
    @State private var openError: String?

    private static let itemID = "message"

    var body: some View {
        let theme = ChatTheme(services.theme, scheme: colorScheme, bubbles: false)
        ScrollView {
            text(style: theme.style)
                .environment(\.findHighlight, highlight)
                .padding(.top, find.isOpen ? find.barHeight : 0)
                .padding(.horizontal, ChatView.transcriptMargin).padding(.vertical, 20)
                .frame(maxWidth: width.points.map { CGFloat($0) } ?? .infinity)
                .frame(maxWidth: .infinity)
        }
        .transcriptScrollEdges()
        .overlay(alignment: .topTrailing) {
            if find.isOpen {
                ChatFindBar(find: find, items: [searchItem(style: theme.style)], prompt: "Find in message")
            }
        }
        .foregroundStyle(theme.foreground)
        .tint(theme.accent)
        .environment(\.chatTheme, theme)
        .environment(\.markdownDirectory, document.directory)
        .background { theme.background?.ignoresSafeArea() }
        .background { findShortcuts }
        .windowTranslucency(services.theme)
        .frame(minWidth: 360, minHeight: 240)
        .navigationTitle(document.title)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Find", systemImage: "magnifyingglass") { find.open() }
                    .help("Find in message")
                Menu("Reading Width", systemImage: "arrow.left.and.right") {
                    Picker("Reading Width", selection: $width) {
                        ForEach(ChatWidth.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .help("Reading width")
                Button("Open in Text Editor", systemImage: "doc.text", action: openInTextEditor)
                    .help("Open in text editor")
            }
        }
        .alert("Couldn't open the message in the text editor", isPresented: Binding { openError != nil } set: { if !$0 { openError = nil } }) {
            Button("OK") {}
        } message: {
            Text(openError ?? "")
        }
    }

    @ViewBuilder private func text(style: MarkdownStyle) -> some View {
        if document.fileExtension == "md" {
            services.markdown.render(document.text, style: style).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            FindSourceText(text: document.text, style: style).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Find counts matches in the text as shown, so a search never swaps the rendered message for its source.
    private var highlight: FindHighlight? {
        var highlight = find.highlight(Self.itemID)
        highlight?.searchesSource = false
        return highlight
    }

    private func searchItem(style: MarkdownStyle) -> ConversationItem {
        let text = document.fileExtension == "md" ? services.markdown.searchText(document.text, style: style) : document.text
        return ConversationItem(id: Self.itemID, timestamp: nil, content: .assistantText(text))
    }

    /// The find items of the menu bar act on a chat window and are disabled here.
    private var findShortcuts: some View {
        let bindings = services.shellBindings(prefixEnabled: prefixEnabled)
        return Group {
            Button("Find") { find.open() }
                .keyboardShortcut(bindings.shortcut(for: .findInChat) ?? KeyboardShortcut("f"))
            Button("Find Next", action: find.next)
                .keyboardShortcut(bindings.shortcut(for: .findNext) ?? KeyboardShortcut("g"))
            Button("Find Previous", action: find.previous)
                .keyboardShortcut(bindings.shortcut(for: .findPrevious) ?? KeyboardShortcut("g", modifiers: [.command, .shift]))
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func openInTextEditor() {
        Task {
            do {
                try await MessageFiles.open(document.text, name: document.title, fileExtension: document.fileExtension)
            } catch {
                openError = error.localizedDescription
            }
        }
    }
}
