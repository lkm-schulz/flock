import SwiftUI

struct StorageSettings: View {
    @Bindable var storage: AttachmentStorage
    @State private var folderError: String?
    @State private var confirmsCleanup = false
    @State private var proposedRetention: AttachmentStorage.Retention?

    var body: some View {
        Form {
            Section {
                LabeledContent("Space used") {
                    HStack {
                        if storage.busy {
                            ProgressView().controlSize(.small).accessibilityLabel("Updating storage")
                        } else {
                            Text(storage.totalBytes.formatted(.byteCount(style: .file)))
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await storage.refresh() }
                        }
                        .labelStyle(.iconOnly)
                        .help("Refresh storage usage")
                        .disabled(storage.busy)
                        Button("Show in Finder") {
                            Task {
                                do {
                                    let folder = try storage.files.ensureDirectory()
                                    _ = try await NSWorkspace.shared.open(folder, configuration: .init())
                                    folderError = nil
                                } catch {
                                    folderError = "Couldn’t open the attachments folder: \(error.localizedDescription)"
                                }
                            }
                        }
                    }
                }
                if let error = folderError ?? storage.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Picker("Chats inactive for", selection: duration) {
                    ForEach(AttachmentStorage.Retention.allCases, id: \.self) { Text($0.rawValue) }
                }
                LabeledContent("Reclaimable space") {
                    HStack {
                        Text(storage.reclaimableBytes.formatted(.byteCount(style: .file)))
                        Button("Reclaim…") { confirmsCleanup = true }
                            .disabled(storage.reclaimableCount == 0 || storage.error != nil)
                            .confirmationDialog("Delete pasted images?", isPresented: $confirmsCleanup) {
                                Button("Delete", role: .destructive) {
                                    Task { await storage.clean() }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("Deleting \(imageCount) from inactive chats will free up to \(storage.reclaimableBytes.formatted(.byteCount(style: .file))). This can’t be undone.")
                            }
                    }
                }
                Toggle("Reclaim automatically", isOn: automatic)
            } header: {
                Text("Attachments")
            } footer: {
                Text("Reclaiming space deletes pasted images from inactive chats. Messages, drafts, shared images, and original files are kept.")
            }
            .disabled(storage.busy)
            .confirmationDialog(
                "Reclaim space automatically?",
                isPresented: Binding(get: { proposedRetention != nil }, set: { if !$0 { proposedRetention = nil } }),
                presenting: proposedRetention
            ) { interval in
                Button(storage.automatic ? "Change Period" : "Turn On", role: .destructive) {
                    if storage.retention != interval { storage.retention = interval }
                    storage.automatic = true
                }
                Button("Cancel", role: .cancel) {}
            } message: { interval in
                Text("Flock will delete pasted images from chats with no activity for \(interval.rawValue) or more. This can’t be undone.")
            }
        }
        .formStyle(.grouped)
        .task(id: storage.retention) { await storage.refresh() }
    }

    private var imageCount: String {
        storage.reclaimableCount == 1 ? "1 image" : "\(storage.reclaimableCount) images"
    }

    private var duration: Binding<AttachmentStorage.Retention> {
        Binding(get: { storage.retention }, set: { interval in
            if storage.automatic && interval != storage.retention { proposedRetention = interval }
            else { storage.retention = interval }
        })
    }

    private var automatic: Binding<Bool> {
        Binding(get: { storage.automatic }, set: { enabled in
            if enabled { proposedRetention = storage.retention }
            else { storage.automatic = false }
        })
    }
}
