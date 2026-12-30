import Foundation
import Observation

@MainActor @Observable
package final class AttachmentStorage {
    package struct Chat {
        let images: Set<String>
        let lastActivity: Date?

        /// A missing date protects a busy chat or one whose age cannot be established.
        package init(images: Set<String>, lastActivity: Date?) {
            self.images = images
            self.lastActivity = lastActivity
        }
    }

    private let earlierDirectory: URL?
    private let defaults: UserDefaults
    private let chats: () async throws -> [Chat]
    private let drafts: PromptDrafts
    let files: AttachmentFiles
    private var preview: Set<AttachmentFiles.Image> = []
    private(set) var busy = false
    private(set) var error: String?
    private(set) var totalBytes: Int64 = 0
    private(set) var reclaimableBytes: Int64 = 0
    var reclaimableCount: Int { preview.count }

    enum Retention: String, CaseIterable {
        case thirtyDays = "30 days", ninetyDays = "90 days", sixMonths = "6 months", year = "1 year"

        func expired(_ activity: Date, now: Date, calendar: Calendar = .current) -> Bool {
            let duration: DateComponents = switch self {
            case .thirtyDays: .init(day: 30)
            case .ninetyDays: .init(day: 90)
            case .sixMonths: .init(month: 6)
            case .year: .init(year: 1)
            }
            return calendar.date(byAdding: duration, to: activity).map { $0 <= now } ?? false
        }
    }

    var retention: Retention {
        didSet {
            defaults.set(retention.rawValue, forKey: "attachmentRetention")
            preview = []
            reclaimableBytes = 0
        }
    }
    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "automaticAttachmentCleanup") }
    }

    init(
        directory: URL, earlierDirectory: URL? = nil, drafts: PromptDrafts, defaults: UserDefaults,
        chats: @escaping () async throws -> [Chat]
    ) {
        self.earlierDirectory = earlierDirectory
        files = AttachmentFiles(directory: directory)
        self.drafts = drafts
        self.defaults = defaults
        self.chats = chats
        retention = defaults.string(forKey: "attachmentRetention").flatMap(Retention.init) ?? .ninetyDays
        automatic = defaults.bool(forKey: "automaticAttachmentCleanup")
        drafts.attachmentsChanged = { [weak self, files] old, new in
            do {
                try files.mark(new.subtracting(old), as: .draft)
                try files.mark(old.subtracting(new), as: .discarded)
            } catch {
                self?.error = "Couldn’t update draft attachments: \(error.localizedDescription)"
            }
        }
    }

    func refresh() async { await update(.preview) }
    func clean() async { await update(.confirmed(preview)) }

    func run() async {
        while !Task.isCancelled {
            await update(.scheduled)
            do { try await Task.sleep(for: error == nil && !busy ? .seconds(86_400) : .seconds(3600)) }
            catch { return }
        }
    }

    enum Action {
        case preview, confirmed(Set<AttachmentFiles.Image>), scheduled
    }

    func update(_ action: Action, now: Date = Date()) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let images = try await files.images()
            let earlier = try await files.earlierBytes(in: earlierDirectory)
            let sessions = try await chats()
            try Task.checkCancellation()
            var protected = try drafts.protectedAttachments()
            var sent: Set<String> = []
            for chat in sessions {
                protected.formUnion(sent.intersection(chat.images))
                sent.formUnion(chat.images)
                if chat.lastActivity.map({ retention.expired($0, now: now) }) != true { protected.formUnion(chat.images) }
            }
            var candidates: Set<AttachmentFiles.Image> = []
            var bytes: Int64 = 0
            for image in images {
                let inactive = !image.marker.inDraft && sent.contains(image.name) && !protected.contains(image.name)
                let remove: Bool
                switch action {
                case .preview: remove = false
                case .confirmed(let confirmed): remove = inactive && confirmed.contains(image)
                case .scheduled:
                    let abandoned = !sent.contains(image.name) && !protected.contains(image.name)
                        && image.marker.abandonedAt.map { now.timeIntervalSince($0) >= 86_400 } == true
                    remove = abandoned || (automatic && inactive)
                }
                if remove {
                    try files.remove(image)
                } else {
                    bytes += image.bytes
                    if inactive { candidates.insert(image) }
                }
            }
            preview = candidates
            totalBytes = bytes + earlier
            reclaimableBytes = candidates.reduce(0) { $0 + $1.bytes }
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = "Couldn’t update storage usage: \(error.localizedDescription)"
            preview = []
            reclaimableBytes = 0
        }
    }
}

extension AppServices {
    package func configureAttachmentStorage(
        directory: URL, includeEarlier: Bool, chats: @escaping () async throws -> [AttachmentStorage.Chat]
    ) {
        attachmentStorage = AttachmentStorage(
            directory: directory, earlierDirectory: includeEarlier ? PastedImages.directory : nil,
            drafts: drafts, defaults: .standard, chats: chats
        )
    }
}
