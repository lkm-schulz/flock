import AgentKit
import SwiftUI

enum QuestionKey: String {
    case up = "\u{f700}", down = "\u{f701}", tab = "\t", escape = "\u{1b}", submit = "\r", space = " "
    case confirm
}

// Subagent navigation unmounts the composer. Another client can answer part of a group under the same ID.
struct QuestionDraft {
    let id: String
    let questions: [Question]
    var state: QuestionEditing

    func editing(for id: String, questions: [Question]) -> QuestionEditing {
        guard self.id == id else { return QuestionEditing() }
        guard self.questions != questions else { return state }
        var updated = QuestionEditing()
        for question in questions where self.questions.contains(question) {
            updated.answers.copyAnswer(for: question, from: state.answers)
        }
        if let page = questions.firstIndex(of: self.questions[state.page]) {
            updated.show(page)
        }
        return updated
    }
}

struct QuestionEditing {
    fileprivate(set) var answers = QuestionAnswers()
    private(set) var page = 0
    private(set) var highlight: Int?
    private var beforeEditing: QuestionAnswers?

    func text(_ question: Question) -> String { answers.other[question.id] ?? "" }

    mutating func type(_ text: String, in question: Question) {
        if beforeEditing == nil { beforeEditing = answers }
        answers.setOther(text, in: question)
        highlight = nil
    }

    mutating func edit(_ index: Int, in question: Question) {
        if let beforeEditing { answers = beforeEditing }
        let label = question.options[index].label
        type(label, in: question)
        if question.multiSelect, answers.isSelected(label, in: question) {
            answers.toggle(label, in: question)
        }
    }

    mutating func choose(_ index: Int, in question: Question) {
        let label = question.options[index].label
        answers.toggle(label, in: question)
        if question.multiSelect {
            if let original = beforeEditing, original.isSelected(label, in: question) != answers.isSelected(label, in: question) {
                beforeEditing?.toggle(label, in: question)
            }
            if text(question) == label { answers.setOther("", in: question) }
        } else {
            beforeEditing = nil
        }
        highlight = index
    }

    mutating func show(_ index: Int) {
        page = index
        highlight = nil
        beforeEditing = nil
    }

    enum Effect { case passOn, handled, advance, dismiss }

    mutating func handle(_ key: QuestionKey, in question: Question, requiresExplicitAnswer: Bool = false) -> Effect {
        let editing = !text(question).isEmpty
        switch key {
        case .escape where !editing && beforeEditing == nil && !requiresExplicitAnswer: return .dismiss
        case .escape: cancel(in: question)
        case .confirm: return .advance
        case .submit where editing: return .advance
        case .up, .down:
            guard !editing else { return .passOn }
            move(key == .up ? -1 : 1, count: question.options.count)
        case .tab:
            guard !editing, question.allowsOther, let highlight else { return .passOn }
            edit(highlight, in: question)
        case .space:
            guard !editing, question.multiSelect, let highlight else { return .passOn }
            choose(highlight, in: question)
        case .submit:
            if let highlight {
                choose(highlight, in: question)
                if !question.multiSelect { return .advance }
            }
        }
        return .handled
    }

    private mutating func move(_ offset: Int, count: Int) {
        guard count > 0 else { return }
        let current = highlight ?? (offset > 0 ? -1 : 0)
        highlight = (current + offset + count) % count
    }

    private mutating func cancel(in question: Question) {
        if let beforeEditing {
            answers = beforeEditing
        } else if !text(question).isEmpty {
            answers.setOther("", in: question)
        }
        beforeEditing = nil
        highlight = nil
    }
}

struct QuestionEditor: View {
    let questions: [Question]
    let requiresExplicitAnswer: Bool
    let cancellationID: String?
    let queued: Int
    let renderer: any MarkdownRenderer
    let availableHeight: CGFloat
    @Binding var state: QuestionEditing
    let respond: (RequestResponse) -> Void
    @State private var hover: Int?
    @Environment(\.chatTheme) private var theme

    private var question: Question { questions[state.page] }
    private var acceptsText: Bool { question.allowsOther || question.options.isEmpty }
    private var editing: Bool { !state.text(question).isEmpty }
    private var last: Bool { state.page == questions.count - 1 }
    private var canAdvance: Bool { state.answers.answers(for: [question]) != nil }

    var body: some View {
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 12) {
                ScrollViewReader { proxy in
                    FittingScrollView(maxHeight: min(320, availableHeight * 0.45)) {
                        VStack(alignment: .leading, spacing: 8) {
                            if !question.header.isEmpty {
                                Text(question.header).font(theme.caption).foregroundStyle(.secondary)
                            }
                            if cancellationID != nil {
                                Text(verbatim: question.question).textSelection(.enabled)
                                Text("Answers go to the MCP server. Don’t include passwords or access tokens.")
                                    .font(theme.caption).foregroundStyle(.secondary)
                            } else {
                                renderer.render(Self.emphasizingQuestion(question.question), style: theme.style)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(question.options.indices, id: \.self) { index in
                                Divider()
                                row(index).id(index)
                            }
                        }
                    }
                    .id(state.page)
                    .onChange(of: state.highlight) { _, index in
                        if let index { proxy.scrollTo(index) }
                    }
                }
                footer
            }
            .font(theme.style.bodyFont)
            .padding(16)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            PromptBar(
                draft: Binding(get: { state.text(question) }, set: { state.type($0, in: question) }),
                attachments: .constant([]), isWorking: false, availableHeight: availableHeight, commands: [],
                placeholder: acceptsText ? (question.options.isEmpty ? "Your answer" : "Write a custom answer…") : "Choose an answer above",
                onSend: advance, onInterrupt: {}, onError: { _ in }, questionKey: handle, acceptsText: acceptsText
            )
        }
    }

    // The agent supplies context and question in one Markdown string. Only wrap a plain final sentence.
    static func emphasizingQuestion(_ source: String) -> String {
        guard source.last == "?" else { return source }
        let start = source.range(of: ". ", options: .backwards)?.upperBound ?? source.startIndex
        let sentence = source[start...]
        guard !sentence.contains(where: { "*_`[]()<>\\\n".contains($0) }) else { return source }
        return source[..<start] + "**" + sentence + "**"
    }

    private func row(_ index: Int) -> some View {
        let option = question.options[index]
        let selected = state.answers.isSelected(option.label, in: question)
        let active = state.highlight == index || hover == index
        return HStack(spacing: 8) {
            Button { choose(index) } label: {
                HStack(spacing: 8) {
                    if question.multiSelect {
                        Image(systemName: selected ? "checkmark.square.fill" : "square")
                            .foregroundStyle(selected ? theme.accent : .secondary)
                    } else if selected {
                        Image(systemName: "checkmark").foregroundStyle(theme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label)
                        if let detail = option.description, !detail.isEmpty {
                            Text(detail).font(theme.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if !question.multiSelect {
                        Image(systemName: last ? "arrow.up" : "arrow.right").foregroundStyle(theme.accent)
                            .opacity(active ? 1 : 0).accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 7)
                .contentShape(.rect)
            }
            if acceptsText {
                Button("Edit answer", systemImage: "pencil") { state.edit(index, in: question) }
                    .labelStyle(.iconButton).padding(2).opacity(active ? 1 : 0)
                    .accessibilityLabel("Edit answer: \(option.label)")
                    .help("Edit answer (⇥)")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .background(state.highlight == index ? theme.accent.opacity(0.12) : hover == index ? Color.secondary.opacity(0.12) : Color.clear, in: .rect(cornerRadius: 10))
        .onHover { inside in hover = inside ? index : nil }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if questions.count > 1 {
                Button("Back") { state.show(state.page - 1) }.disabled(state.page == 0)
                Text("\(state.page + 1) of \(questions.count)")
            }
            if question.formRequired == false { Text("Optional") }
            if queued > 0 { Text("\(queued) more waiting") }
            Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !requiresExplicitAnswer {
                Button(question.formRequired == nil ? "Dismiss" : "Decline", action: dismiss)
            }
            if question.multiSelect || questions.count > 1 || question.formRequired != nil {
                Button(last ? "Submit" : "Next", action: advance).disabled(!canAdvance)
            }
        }
        .font(theme.caption)
        .buttonStyle(.plain)
    }

    private var hint: String {
        let action = last ? "send" : "next"
        if editing { return "↵ \(action)    ⇧↵ new line    Esc cancel" }
        if question.options.isEmpty { return "↵ \(action)" }
        let select = question.multiSelect ? "Space toggle    ⌘↵ \(action)" : "↵ \(action)"
        if state.highlight == nil { return "↑↓ navigate" }
        return "↑↓ navigate    " + select + (acceptsText ? "    Tab edit" : "")
    }

    private func choose(_ index: Int) {
        state.choose(index, in: question)
        if !question.multiSelect && canAdvance { advance() }
    }

    private func advance() {
        guard canAdvance else { return }
        if !last {
            state.show(state.page + 1)
            hover = nil
        } else if let result = state.answers.answers(for: questions) {
            respond(.answer(result))
        }
    }

    private func dismiss() {
        respond(.deny(message: "The user dismissed the question."))
    }

    private func handle(_ key: QuestionKey) -> Bool {
        switch state.handle(key, in: question, requiresExplicitAnswer: requiresExplicitAnswer) {
        case .passOn: return false
        case .advance: advance()
        case .dismiss:
            if let cancellationID { respond(.choose(optionID: cancellationID)) }
            else { dismiss() }
        case .handled: break
        }
        return true
    }
}
