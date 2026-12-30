import AppKit
import KeymapKit
import SwiftUI

/// One key binding as a field that records a single chord, like the shortcut fields of System Settings › Keyboard ›
/// Shortcuts. AppKit and SwiftUI have no shortcut recorder.
///
/// Contract:
/// - Shows `sequence` in menu notation in the system font; nil shows an empty field.
/// - A click on an editable field calls `onStart`; the owner decides whether the field records (`isRecording`).
/// - While `isRecording`, the field holds keyboard focus and reports every key press, Command chords included, through
///   `onInput` (`ChatKeyRecording.input`); the owner ends recording by clearing `isRecording`. Keys without a
///   `KeyChord` (modifier keys alone, media keys) beep.
/// - Losing keyboard focus while recording reports `.cancel`.
struct KeyRecorderField: View {
    let sequence: [KeyChord]?
    let isEditable: Bool
    let isRecording: Bool
    let onStart: () -> Void
    let onInput: (ChatKeyRecording.Input) -> Void

    var body: some View {
        Button(action: onStart) {
            Text(label)
                .foregroundStyle(isRecording || sequence == nil ? .secondary : .primary)
                .lineLimit(1)
                .frame(minWidth: 96)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color(nsColor: .textBackgroundColor), in: shape)
                .overlay {
                    shape.strokeBorder(
                        isRecording ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isRecording ? 2 : 1
                    )
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!isEditable)
        .background(KeyCapture(isActive: isRecording, onInput: onInput))
        .accessibilityLabel(isRecording ? "Recording shortcut" : label)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 6, style: .continuous) }

    private var label: String {
        if isRecording { return "Type Shortcut" }
        return sequence.map { $0.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", ") } ?? ""
    }
}

/// Invisible first responder that turns key presses into `ChatKeyRecording.Input` while active.
private struct KeyCapture: NSViewRepresentable {
    let isActive: Bool
    let onInput: (ChatKeyRecording.Input) -> Void

    func makeNSView(context: Context) -> CaptureView { CaptureView() }

    func updateNSView(_ view: CaptureView, context: Context) {
        view.onInput = onInput
        view.setActive(isActive)
    }

    final class CaptureView: NSView {
        var onInput: (ChatKeyRecording.Input) -> Void = { _ in }
        private var isActive = false

        override var acceptsFirstResponder: Bool { isActive }

        func setActive(_ active: Bool) {
            isActive = active
            focus()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focus()
        }

        private func focus() {
            guard let window else { return }
            if isActive, window.firstResponder !== self {
                window.makeFirstResponder(self)
            } else if !isActive, window.firstResponder === self {
                window.makeFirstResponder(nil)
            }
        }

        override func keyDown(with event: NSEvent) {
            guard isActive else { return super.keyDown(with: event) }
            report(event)
        }

        /// Command chords reach key equivalents before `keyDown`; the recorder takes them so ⌘W does not close the window.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard isActive, event.type == .keyDown, window?.firstResponder === self else { return false }
            report(event)
            return true
        }

        override func resignFirstResponder() -> Bool {
            if isActive {
                let onInput = onInput
                DispatchQueue.main.async { onInput(.cancel) }
            }
            return true
        }

        private func report(_ event: NSEvent) {
            guard let chord = KeyChord(
                keyCode: event.keyCode, modifierFlags: UInt(event.modifierFlags.rawValue),
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) else {
                NSSound.beep()
                return
            }
            onInput(ChatKeyRecording.input(chord))
        }
    }
}

/// Warning symbol beside a shortcut that conflicts with another; `help` names the conflict.
struct ConflictMark: View {
    var help: String?

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .help(help ?? "")
            .accessibilityLabel(help ?? "Warning")
    }
}
