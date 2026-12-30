import AgentKit
import HerdrKit
import SwiftUI

/// A pending request of the session: approval, questions or plan approval.
/// The terminal shows the same dialog; whichever side answers first wins.
struct RequestCard: View {
    let request: AgentRequest
    /// Further requests waiting behind this one.
    let queued: Int
    let renderer: any MarkdownRenderer
    let respond: (RequestResponse) -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch request.kind {
            case let .approval(approval):
                ApprovalCard(approval: approval, requiresExplicitAnswer: request.requiresExplicitAnswer, respond: respond)
            case let .questions(questions):
                QuestionCard(questions: questions, requiresExplicitAnswer: request.requiresExplicitAnswer, respond: respond)
            case let .plan(plan, options):
                PlanCard(plan: plan, options: options, renderer: renderer, respond: respond)
            }
            if queued > 0 {
                Text("\(queued) more waiting").font(.callout).foregroundStyle(.secondary)
            }
        }
        .font(theme.style.bodyFont)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 22))
    }
}

private struct CardTitle: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol).font(.headline).labelStyle(CompactLabelStyle())
    }
}

/// Options as the agent offers them: the first `allowOnce` option prominent with ⌘Y, the first `deny` option with ⌘N;
/// the feedback text, when given, denies with that text as the reason.
private struct ApprovalCard: View {
    let approval: Approval
    let requiresExplicitAnswer: Bool
    let respond: (RequestResponse) -> Void
    @State private var feedback = ""
    @State private var showsDetail = false
    @State private var openFailure: String?
    @State private var opening = false
    @Environment(\.chatTheme) private var theme
    @Environment(\.agentName) private var agentName

    var body: some View {
        let tool = Self.tool(approval.subject)
        let detail = ToolPresentation.detail(of: tool)
        CardTitle(title: "Allow \(ToolPresentation.displayName(tool.name))?", symbol: ToolPresentation.symbol(for: tool.kind))
        if case .mcp = tool.kind {
            FittingScrollView(maxHeight: 160) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: tool.summary)
                    if let destination = approval.destination {
                        Text(verbatim: destination.absoluteString).font(theme.style.codeFont)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let openFailure { Text("Couldn’t open the URL: \(openFailure)").foregroundStyle(.red) }
        } else if !tool.summary.isEmpty {
            Text(tool.summary).font(theme.style.codeFont).lineLimit(showsDetail ? nil : 3).textSelection(.enabled)
        }
        if let reason = approval.reason, !reason.isEmpty {
            Text(reason).foregroundStyle(.secondary)
        }
        if detail != .none {
            DisclosureGroup("Details", isExpanded: $showsDetail) {
                FittingScrollView(maxHeight: 260) {
                    switch detail {
                    case let .diff(_, edits):
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(edits.enumerated()), id: \.offset) { _, lines in DiffView(lines: lines) }
                        }
                    case let .command(command): OutputBlock(text: command, isError: false, prefix: "$ ")
                    case let .input(json): OutputBlock(text: json, isError: false)
                    case .none: EmptyView()
                    }
                }
            }
            .font(theme.caption)
        }
        if !requiresExplicitAnswer {
            TextField("Tell \(agentName) what to do instead (optional)", text: $feedback)
                .textFieldStyle(.roundedBorder)
                .onSubmit(deny)
        }
        ViewThatFits(in: .horizontal) {
            HStack { options }.fixedSize()
            VStack(alignment: .leading) { options }
        }
        .disabled(opening)
    }

    private var options: some View {
        ForEach(approval.options) { option in
            optionButton(option)
        }
    }

    @ViewBuilder private func optionButton(_ option: ApprovalOption) -> some View {
        if option.id == firstOption(.allowOnce)?.id {
            Button(option.label) {
                guard let destination = approval.destination else {
                    respond(.choose(optionID: option.id))
                    return
                }
                opening = true
                openFailure = nil
                Task {
                    defer { opening = false }
                    do {
                        _ = try await NSWorkspace.shared.open(destination, configuration: .init())
                        respond(.choose(optionID: option.id))
                    } catch { openFailure = error.localizedDescription }
                }
            }
            .keyboardShortcut("y", modifiers: .command).buttonStyle(.borderedProminent)
            .help("\(option.label) (⌘Y)")
        } else if option.id == firstOption(.deny)?.id {
            Button(option.label, action: deny)
                .keyboardShortcut("n", modifiers: .command).buttonStyle(.bordered).help("\(option.label) (⌘N)")
        } else {
            Button(option.label) { respond(.choose(optionID: option.id)) }.buttonStyle(.bordered)
        }
    }

    private func firstOption(_ role: ApprovalOption.Role) -> ApprovalOption? {
        approval.options.first { $0.role == role }
    }

    private func deny() {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            respond(.deny(message: text))
        } else if let option = firstOption(.deny) {
            respond(.choose(optionID: option.id))
        }
    }

    /// The subject as a tool, for symbol, title and detail.
    private static func tool(_ subject: Approval.Subject) -> ToolUse {
        switch subject {
        case let .command(run):
            ToolUse(id: "request", name: "Command", kind: .command(run), summary: run.command)
        case let .fileChange(changes):
            ToolUse(id: "request", name: "Edit", kind: .edit(changes), summary: changes.map(\.path).joined(separator: ", "))
        case let .tool(name, kind, summary, input):
            ToolUse(id: "request", name: name, kind: kind, summary: summary, input: input)
        }
    }
}

private struct QuestionCard: View {
    let questions: [Question]
    let requiresExplicitAnswer: Bool
    let respond: (RequestResponse) -> Void
    @State private var answers = QuestionAnswers()
    @Environment(\.chatTheme) private var theme

    var body: some View {
        ForEach(questions) { question in
            VStack(alignment: .leading, spacing: 8) {
                if !question.header.isEmpty {
                    Text(question.header.uppercased() + (question.formRequired == false ? " (OPTIONAL)" : "")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(question.question).fontWeight(.semibold)
                ForEach(question.options, id: \.label) { option in
                    OptionRow(
                        option: option, multiSelect: question.multiSelect,
                        selected: answers.isSelected(option.label, in: question)
                    ) {
                        answers.toggle(option.label, in: question)
                        // One single-select question answers on click, as in the terminal dialog.
                        if questions.count == 1, !question.multiSelect, let result = answers.answers(for: questions) {
                            respond(.answer(result))
                        }
                    }
                }
                if question.allowsOther || (!requiresExplicitAnswer && question.formRequired == nil) {
                    TextField(question.options.isEmpty && (requiresExplicitAnswer || question.formRequired != nil) ? "Answer" : "Other", text: Binding {
                        answers.other[question.id] ?? ""
                    } set: { answers.setOther($0, in: question) })
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                }
            }
        }
        if !requiresExplicitAnswer || questions.count != 1 || questions.contains(where: { $0.multiSelect || $0.allowsOther }) {
            HStack {
                Button("Submit", action: submit)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(answers.answers(for: questions) == nil)
                if !requiresExplicitAnswer {
                    Button(questions.first?.formRequired == nil ? "Dismiss" : "Decline") { respond(.deny(message: "The user dismissed the question.")) }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    private func submit() {
        if let result = answers.answers(for: questions) { respond(.answer(result)) }
    }
}

private struct OptionRow: View {
    let option: Question.Option
    let multiSelect: Bool
    let selected: Bool
    let action: () -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).foregroundStyle(selected ? theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                    if let description = option.description, !description.isEmpty {
                        Text(description).font(theme.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(selected ? theme.accent.opacity(0.12) : Color.clear, in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var symbol: String {
        switch (multiSelect, selected) {
        case (true, true): "checkmark.square.fill"
        case (true, false): "square"
        case (false, true): "largecircle.fill.circle"
        case (false, false): "circle"
        }
    }
}

/// Options up to the first `deny` option show as buttons, the first prominent; later options go into a More menu.
/// The `deny` option keeps planning, with the feedback text as the reason when given.
private struct PlanCard: View {
    let plan: String
    let options: [ApprovalOption]
    let renderer: any MarkdownRenderer
    let respond: (RequestResponse) -> Void
    @State private var feedback = ""
    @Environment(\.chatTheme) private var theme

    var body: some View {
        let split = (options.firstIndex { $0.role == .deny }).map { $0 + 1 } ?? options.count
        CardTitle(title: "Plan ready", symbol: "list.bullet.clipboard")
        FittingScrollView(maxHeight: 320) {
            renderer.render(plan, style: theme.style).frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
        }
        .textSelection(.enabled)
        TextField("Feedback to keep planning (optional)", text: $feedback)
            .textFieldStyle(.roundedBorder)
            .onSubmit(keepPlanning)
        HStack {
            ForEach(Array(options.prefix(split).enumerated()), id: \.element.id) { index, option in
                if index == 0 {
                    Button(option.label) { choose(option) }.buttonStyle(.borderedProminent)
                } else {
                    Button(option.label) { choose(option) }.buttonStyle(.bordered)
                }
            }
            if split < options.count {
                Menu("More") {
                    ForEach(options.dropFirst(split)) { option in
                        Button(option.label) { choose(option) }
                    }
                }
                .menuStyle(.button).buttonStyle(.bordered).fixedSize()
            }
        }
    }

    private func choose(_ option: ApprovalOption) {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        if option.role == .deny, !text.isEmpty {
            respond(.deny(message: text))
        } else {
            respond(.choose(optionID: option.id))
        }
    }

    private func keepPlanning() {
        guard let option = options.first(where: { $0.role == .deny }) else { return }
        choose(option)
    }
}

/// A vertical scroll view as tall as its content, up to `maxHeight`.
/// `frame(maxHeight:)` alone makes a scroll view take the full `maxHeight` even for short content.
package struct FittingScrollView<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    package init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.content = content()
    }

    package var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
        }
        .frame(height: min(contentHeight, maxHeight))
    }
}
