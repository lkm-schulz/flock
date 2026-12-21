import AppKit
import SwiftUI
import ThemeKit

/// Theme editor. Edits save after a short pause; the preview and every window follow each change at once.
struct AppearanceSettings: View {
    @Environment(AppServices.self) private var services
    @State private var draft: ThemeKit.Theme?
    @State private var saveError: String?
    @State private var fontPanel = FontPanelController()
    @AppStorage(PreferenceKey.chatBubbles) private var bubbles = true
    @AppStorage(PreferenceKey.chatWidth) private var width = ChatWidth.medium
    @AppStorage(PreferenceKey.messageTimes) private var messageTimes = MessageTimeStyle.every
    @AppStorage(PreferenceKey.expandRunningTurn) private var expandRunningTurn = false
    @AppStorage(PreferenceKey.promptSpellCheck) private var spellCheck = true
    @AppStorage(PreferenceKey.promptPredictions) private var predictions = false
    @AppStorage(PreferenceKey.tableCopyFormat) private var tableCopyFormat = TableCopyFormat.markdown
    @AppStorage(PreferenceKey.chatScrollLine) private var scrollLine = Double(KeyScrollSteps.standard.line)
    @AppStorage(PreferenceKey.chatScrollPage) private var scrollPage = Double(KeyScrollSteps.standard.pageFraction)

    var body: some View {
        let theme = draft ?? services.storedTheme
        // One full-width Form: a second column beside a Form leaves the toolbar scroll edge over the Form column only.
        Form {
            Section("Theme") {
                Picker("Preset", selection: preset) {
                    ForEach(ThemeKit.Theme.presets, id: \.name) { Text($0.name).tag($0.name) }
                    if !ThemeKit.Theme.presets.contains(where: { $0.name == theme.name }) { Text(theme.name).tag(theme.name) }
                }
                Picker("Appearance", selection: binding(\.appearance)) {
                    Text("System").tag(ThemeKit.Theme.Appearance.system)
                    Text("Light").tag(ThemeKit.Theme.Appearance.light)
                    Text("Dark").tag(ThemeKit.Theme.Appearance.dark)
                }
            }
            .settingsGroup(.theme)
            Section("Preview") {
                ThemePreview(theme: theme)
            }
            .settingsGroup(.theme)
            Section {
                LabeledContent("Background opacity") {
                    HStack {
                        Slider(value: binding(\.backgroundOpacity), in: ThemeKit.Theme.backgroundOpacityRange, step: 0.01)
                        Text(theme.backgroundOpacity, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(minWidth: 40, alignment: .trailing)
                    }
                }
                Toggle("Blur background", isOn: binding(\.backgroundBlur))
                    .disabled(!theme.isTranslucent)
            } header: {
                Text("Window")
            } footer: {
                Text("Below 100%, chat and terminal panes let the desktop show through; text and controls stay opaque.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.background)
            Section {
                Toggle("Use system colors", isOn: binding(\.usesSystemColors))
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("")
                        Text("Light").foregroundStyle(.secondary)
                        Text("Dark").foregroundStyle(.secondary)
                    }
                    colorRow("Background", \.background, disabled: theme.usesSystemColors)
                    colorRow("Text", \.foreground, disabled: theme.usesSystemColors)
                    colorRow("Accent", \.accent, disabled: theme.usesSystemColors)
                    inlineCodeRow
                }
                Toggle("Color inline code", isOn: binding(\.colorInlineCode))
            } header: {
                Text("Colors")
            } footer: {
                Text("""
                    Colors apply to chat and terminal panes; the sidebar keeps system colors. \
                    The inline code color also applies with system colors; off, inline code takes the text color.
                    """)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.colors)
            Section("Fonts") {
                fontRow("Body", \.bodyFont, monospaced: false)
                fontRow("Code", \.codeFont, monospaced: true)
                LabeledContent("Line spacing") {
                    Stepper(value: binding(\.lineSpacing), in: 0...12, step: 1) {
                        Text("\(Int(theme.lineSpacing)) pt").monospacedDigit()
                    }
                }
            }
            .settingsGroup(.fonts)
            Section {
                Toggle("Bubbles", isOn: $bubbles)
                Picker("Show timestamps", selection: $messageTimes) {
                    ForEach(MessageTimeStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Show steps while the agent works", isOn: $expandRunningTurn)
                Picker("Reading width", selection: $width) {
                    ForEach(ChatWidth.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Copy tables as", selection: $tableCopyFormat) {
                    ForEach(TableCopyFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Check spelling while typing", isOn: $spellCheck)
                Toggle("Show predictions while typing", isOn: $predictions)
            } header: {
                Text("Chat")
            } footer: {
                Text("""
                    Steps fold away once the reply arrives. \
                    Predictions also require System Settings > Keyboard > Text Input > Show inline predictive text.
                    """)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.chat)
            Section {
                LabeledContent("Line step") {
                    Stepper(value: $scrollLine, in: KeyScrollSteps.lineRange.doubles, step: 10) {
                        Text("\(Int(scrollLine)) pt").monospacedDigit()
                    }
                }
                LabeledContent("Page step") {
                    HStack {
                        Slider(value: $scrollPage, in: KeyScrollSteps.pageFractionRange.doubles, step: 0.05)
                        Text(scrollPage, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(minWidth: 40, alignment: .trailing)
                    }
                }
            } header: {
                Text("Keyboard Scrolling")
            } footer: {
                Text("""
                    Steps of the Claude Code scroll keys in chat. A page is a share of the visible chat height; a half \
                    page is half of it. Holding a key repeats at the rate set in System Settings > Keyboard.
                    """)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.scrolling)
            if services.makeSessionWindow == nil { AppIconPicker() }
            if let saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .onChange(of: services.storedTheme) { _, theme in if draft == nil || draft == theme { draft = nil } }
        .onChange(of: draft) { _, draft in services.themePreview = draft }
        .task(id: draft) {
            guard draft != nil else { return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await save(draft)
        }
        // Closing Settings within the pause cancels the task above; the edit still saves.
        .onDisappear {
            let pending = draft
            Task {
                await save(pending)
                services.themePreview = nil
            }
        }
    }

    private func save(_ theme: ThemeKit.Theme?) async {
        guard let theme, theme != services.storedTheme else { return }
        do {
            try await services.themes.save(theme)
            saveError = nil
        } catch {
            saveError = "Cannot save theme: \(error.localizedDescription)"
        }
    }

    /// Applies an edit; a preset that no longer matches its definition becomes "Custom". Preferences (window settings,
    /// inline code coloring) are no part of a preset, so changing them keeps the preset name.
    private func edit(_ change: (inout ThemeKit.Theme) -> Void) {
        var theme = draft ?? services.storedTheme
        change(&theme)
        if let preset = ThemeKit.Theme.presets.first(where: { $0.name == theme.name }) {
            if theme.withPreferences(of: preset) != preset { theme.name = "Custom" }
        }
        draft = theme
    }

    private func binding<Value>(_ path: WritableKeyPath<ThemeKit.Theme, Value>) -> Binding<Value> {
        Binding { (draft ?? services.storedTheme)[keyPath: path] } set: { value in edit { $0[keyPath: path] = value } }
    }

    private var preset: Binding<String> {
        Binding { (draft ?? services.storedTheme).name } set: { name in
            guard let preset = ThemeKit.Theme.presets.first(where: { $0.name == name }) else { return }
            draft = preset.withPreferences(of: draft ?? services.storedTheme)
        }
    }

    private func colorRow(_ title: String, _ path: WritableKeyPath<ThemePalette, RGBAColor>, disabled: Bool) -> some View {
        GridRow {
            Text(title)
            ColorPicker(title, selection: colorBinding(\.light, path), supportsOpacity: false).labelsHidden()
            ColorPicker(title, selection: colorBinding(\.dark, path), supportsOpacity: false).labelsHidden()
        }
        .disabled(disabled)
    }

    /// Stays enabled with system colors: the System preset defines an inline code color too.
    private var inlineCodeRow: some View {
        GridRow {
            Text("Inline code")
            ColorPicker("Inline code", selection: inlineCodeBinding(\.light), supportsOpacity: false).labelsHidden()
            ColorPicker("Inline code", selection: inlineCodeBinding(\.dark), supportsOpacity: false).labelsHidden()
        }
    }

    private func inlineCodeBinding(_ path: WritableKeyPath<AdaptiveColor, RGBAColor>) -> Binding<Color> {
        Binding { Color((draft ?? services.storedTheme).inlineCode[keyPath: path]) } set: { color in
            edit { $0.inlineCode[keyPath: path] = RGBAColor(color) }
        }
    }

    private func colorBinding(
        _ palette: WritableKeyPath<ThemeKit.Theme, ThemePalette>, _ path: WritableKeyPath<ThemePalette, RGBAColor>
    ) -> Binding<Color> {
        Binding { Color((draft ?? services.storedTheme)[keyPath: palette][keyPath: path]) } set: { color in
            edit { $0[keyPath: palette][keyPath: path] = RGBAColor(color) }
        }
    }

    private func fontRow(_ title: String, _ path: WritableKeyPath<ThemeKit.Theme, FontSpec>, monospaced: Bool) -> some View {
        let spec = (draft ?? services.storedTheme)[keyPath: path]
        return LabeledContent(title) {
            HStack {
                Text(spec.family ?? (monospaced ? "System Monospaced" : "System"))
                    .lineLimit(1).foregroundStyle(.secondary)
                Button("Choose…") {
                    fontPanel.show(spec, monospaced: monospaced) { family, size in
                        edit { $0[keyPath: path] = FontSpec(family: family, size: size) }
                    }
                }
                if spec.family != nil {
                    Button("Reset", systemImage: "arrow.uturn.backward") {
                        edit { $0[keyPath: path].family = nil }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Use the system font")
                }
                Stepper(value: binding(path.appending(path: \.size)), in: 9...32, step: 1) {
                    Text("\(Int(spec.size)) pt").monospacedDigit()
                }
                .fixedSize()
            }
        }
    }
}

private struct ThemePreview: View {
    let theme: ThemeKit.Theme
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme

    private static let sample = """
    Claude edited **Package.swift** and ran the tests. The [build](https://swift.org) passed:

    ```swift
    let layout = SplitLayout()
    print(layout.splits.count)
    ```

    - Inline `code` and $e^{i\\pi} + 1 = 0$
    """

    var body: some View {
        let palette = theme.palette(dark: colorScheme == .dark)
        let system = theme.usesSystemColors
        services.markdown.render(Self.sample, style: MarkdownStyle(theme: theme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        .foregroundStyle(system ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(palette.foreground)))
        .tint(system ? nil : Color(palette.accent))
        // Rendered Markdown in AppKit text takes its colors from the chat theme, here the edited one.
        .environment(\.chatTheme, ChatTheme(theme, scheme: colorScheme))
        .background(system ? AnyShapeStyle(.background) : AnyShapeStyle(Color(palette.background)), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}

extension RGBAColor {
    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(red: ns.redComponent, green: ns.greenComponent, blue: ns.blueComponent, alpha: ns.alphaComponent)
    }
}

/// Bridges the shared AppKit font panel: shows it for one font and reports each change.
@MainActor
final class FontPanelController: NSObject, NSFontChanging {
    private var current = NSFont.systemFont(ofSize: 13)
    private var onChange: ((String?, Double) -> Void)?

    func show(_ spec: FontSpec, monospaced: Bool, onChange: @escaping (String?, Double) -> Void) {
        let size = CGFloat(spec.size)
        current = spec.family.flatMap { NSFont(name: $0, size: size) }
            ?? (monospaced ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size))
        self.onChange = onChange
        let manager = NSFontManager.shared
        manager.target = self
        manager.setSelectedFont(current, isMultiple: false)
        manager.orderFrontFontPanel(self)
    }

    func changeFont(_ sender: NSFontManager?) {
        guard let sender else { return }
        current = sender.convert(current)
        onChange?(current.familyName, Double(current.pointSize))
    }

    nonisolated func validModesForFontPanel(_ fontPanel: NSFontPanel) -> NSFontPanel.ModeMask {
        [.collection, .face, .size]
    }
}

private extension ClosedRange<CGFloat> {
    var doubles: ClosedRange<Double> { Double(lowerBound)...Double(upperBound) }
}
