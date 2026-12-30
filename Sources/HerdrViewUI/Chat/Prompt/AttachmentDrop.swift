import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Files and images on a pasteboard, read the same way for paste and for drag and drop.
/// File URLs win over image data, since Finder drags carry both the file and its icon.
enum PasteboardAttachments {
    static func files(in board: NSPasteboard) -> [URL] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// Image data without text; text with an image rendition (rich text from a browser) stays text.
    static func image(in board: NSPasteboard) -> NSImage? {
        board.string(forType: .string) == nil ? NSImage(pasteboard: board) : nil
    }

    static func hasAttachments(_ board: NSPasteboard) -> Bool {
        !files(in: board).isEmpty || image(in: board) != nil
    }
}

extension EnvironmentValues {
    /// Reports a file or image drag over an AppKit view inside an `attachmentDrop` area, so the area highlights
    /// although the AppKit view, not SwiftUI, receives the drag.
    @Entry var attachmentDragTarget: ((Bool) -> Void)?
}

extension View {
    /// Accepts dropped files and image data as prompt attachments and highlights the view while a drag hovers.
    /// Image data without a file is saved as PNG, as paste does, since Claude Code attaches images by path.
    /// While `isEnabled` is false, the view accepts no drop.
    func attachmentDrop(
        isEnabled: Bool = true, isTargeted: Binding<Bool>, attach: @escaping ([URL]) -> Void,
        onError: @escaping (String) -> Void
    ) -> some View {
        modifier(AttachmentDrop(isEnabled: isEnabled, isTargeted: isTargeted, attach: attach, onError: onError))
    }
}

private struct AttachmentDrop: ViewModifier {
    @Environment(AppServices.self) private var services: AppServices?
    let isEnabled: Bool
    @Binding var isTargeted: Bool
    let attach: ([URL]) -> Void
    let onError: (String) -> Void
    @Environment(\.chatTheme) private var theme

    func body(content: Content) -> some View {
        content
            .environment(\.attachmentDragTarget) { isTargeted = $0 }
            .onDrop(of: isEnabled ? [.fileURL, .image] : [], isTargeted: $isTargeted) { providers in
                Task { await load(providers) }
                return true
            }
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(theme.accent, lineWidth: 2)
                        .background(theme.accent.opacity(0.06), in: .rect(cornerRadius: 12))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.12), value: isTargeted)
    }

    private func load(_ providers: [NSItemProvider]) async {
        var urls: [URL] = []
        for provider in providers {
            do {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    let data = try await provider.data(for: .fileURL)
                    if let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    let data = try await provider.data(for: .image)
                    guard let image = NSImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
                    urls.append(try PastedImages.save(image, in: services?.attachmentStorage?.files))
                }
            } catch {
                onError("Cannot attach the dropped item: \(error.localizedDescription)")
            }
        }
        if !urls.isEmpty { attach(urls) }
    }
}

private extension NSItemProvider {
    @MainActor func data(for type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadDataRepresentation(for: type) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
    }
}
