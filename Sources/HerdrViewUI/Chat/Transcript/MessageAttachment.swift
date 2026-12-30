import AgentKit
import AppKit
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The embedded copy records what was sent even if the source file has changed.
extension UserPrompt.ImageAttachment {
    var original: URL? {
        switch self {
        case let .inline(_, path): path.map { URL(fileURLWithPath: $0) }
        case let .file(path): URL(fileURLWithPath: path)
        }
    }

    var filename: String {
        switch self {
        case let .file(path): return URL(fileURLWithPath: path).lastPathComponent
        case let .inline(embedded, _):
            let type = CGImageSourceCreateWithData(embedded.data as CFData, nil)
                .flatMap { CGImageSourceGetType($0) }
                .flatMap { UTType($0 as String) } ?? UTType(mimeType: embedded.mediaType)
            let stem = original?.deletingPathExtension().lastPathComponent ?? "Image"
            return stem + "." + (type?.preferredFilenameExtension ?? "dat")
        }
    }

    func data() throws -> Data {
        switch self {
        case let .inline(image, _): image.data
        case let .file(path): try Data(contentsOf: URL(fileURLWithPath: path))
        }
    }

    @MainActor func fileURL(in directory: URL = MessageFiles.directory) throws -> URL {
        switch self {
        case let .file(path):
            let url = URL(fileURLWithPath: path)
            _ = try url.checkResourceIsReachable()
            return url
        case let .inline(embedded, _):
            return try MessageFiles.write(embedded.data, filename: filename, in: directory, now: Date())
        }
    }
}

struct MessageAttachment<Content: View>: View {
    let source: UserPrompt.ImageAttachment
    var isImage = true
    @ViewBuilder let content: () -> Content
    @State private var preview: URL?
    @State private var failure: String?

    var body: some View {
        Button {
            perform { preview = try source.fileURL() }
        } label: {
            content().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Quick Look \(source.original?.lastPathComponent ?? "image")")
        .quickLookPreview($preview)
        .contextMenu {
            Button("Open With…") { chooseApplication() }
            Button("Save As…") { save() }
            if isImage {
                Button("Copy Image") { perform { try copyImage() } }
            }
            if let url = source.original, FileManager.default.fileExists(atPath: url.path) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
        .alert("Attachment Unavailable", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { failure = error.localizedDescription }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.prompt = "Open"
        panel.begin { response in
            guard response == .OK, let app = panel.url else { return }
            perform {
                NSWorkspace.shared.open([try source.fileURL()], withApplicationAt: app, configuration: .init()) {
                    _, error in
                    if let error { Task { @MainActor in failure = error.localizedDescription } }
                }
            }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.filename
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform { try source.data().write(to: url, options: .atomic) }
        }
    }

    private func copyImage() throws {
        guard let image = NSImage(data: try source.data()) else { throw CocoaError(.fileReadCorruptFile) }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([image]) else { throw CocoaError(.fileWriteUnknown) }
    }
}
