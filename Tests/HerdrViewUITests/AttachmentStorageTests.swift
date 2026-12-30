import Foundation
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing
import TestSupport

@MainActor
struct AttachmentStorageTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let suite = UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let day: TimeInterval = 86_400

    private func cleanup() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    @Test func inspectionBeforeFirstPasteOpensTheSameDirectoryAsLaterSaves() throws {
        defer { cleanup() }
        let files = AttachmentFiles(directory: directory.appending(path: "Attachments"))
        let folder = try files.ensureDirectory()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let image = try files.save(Data([1]))
        #expect(try files.ensureDirectory().path == image.deletingLastPathComponent().path)
        #expect(exists(image))
    }

    @Test func countsEarlierPastesWithoutRemovingThem() async throws {
        defer { cleanup() }
        let earlier = directory.appending(path: "Pasted")
        let storage = AttachmentStorage(directory: directory.appending(path: "Attachments"), earlierDirectory: earlier,
                                        drafts: PromptDrafts(), defaults: defaults) { [] }
        await storage.refresh()
        #expect(storage.error == nil && storage.totalBytes == 0)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        let paste = earlier.appending(path: "pasted-12345678.png")
        try Data([1, 2, 3]).write(to: paste)
        try Data([0]).write(to: earlier.appending(path: ".DS_Store"))
        storage.automatic = true
        await storage.update(.scheduled, now: Date().addingTimeInterval(400 * day))
        #expect(storage.totalBytes == 3)
        #expect(storage.reclaimableBytes == 0 && exists(paste))
    }

    @Test func manualCleanupRechecksOwnersAndOnlyRemovesConfirmedFiles() async throws {
        defer { cleanup() }
        var chats: [AttachmentStorage.Chat] = []
        let drafts = PromptDrafts()
        let storage = AttachmentStorage(directory: directory, drafts: drafts, defaults: defaults) { chats }
        let files = try (1...7).map { try storage.files.save(Data(repeating: 1, count: $0)) }
        let names = files.map(\.lastPathComponent)
        let old = Date().addingTimeInterval(-100 * day)
        chats = [
            .init(images: Set(names.prefix(4)), lastActivity: old),
            .init(images: [names[1]], lastActivity: old),
            .init(images: [names[4]], lastActivity: nil),
            .init(images: [names[5]], lastActivity: Date())
        ]
        await storage.refresh()
        #expect(storage.error == nil)
        #expect(storage.totalBytes == 28)
        #expect(storage.reclaimableBytes == 8)
        #expect(storage.reclaimableCount == 3)
        drafts["chat"].attachments = [files[2]]
        chats.append(.init(images: [names[3]], lastActivity: Date()))
        chats.append(.init(images: [names[6]], lastActivity: old))
        await storage.clean()
        #expect(!exists(files[0]))
        #expect(files.dropFirst().allSatisfy { exists($0) })
        #expect(storage.totalBytes == 27)
        #expect(storage.reclaimableBytes == 7)
    }

    @Test func scheduledPurgeRespectsOptInAndDraftGracePeriod() async throws {
        defer { cleanup() }
        let files = AttachmentFiles(directory: directory)
        let sent = try files.save(Data([1]))
        let abandoned = try files.save(Data([2]))
        let draft = try files.save(Data([3]))
        let store = InMemoryDraftStore(records: [DraftRecord(pane: "chat", text: "", attachments: [draft])])
        let drafts = PromptDrafts(store: store)
        let now = Date()
        let storage = AttachmentStorage(directory: directory, drafts: drafts, defaults: defaults) {
            [.init(images: [sent.lastPathComponent], lastActivity: now)]
        }
        storage.retention = .thirtyDays
        await storage.update(.scheduled, now: now.addingTimeInterval(day - 60))
        #expect(exists(abandoned))
        await storage.update(.scheduled, now: now.addingTimeInterval(day + 60))
        #expect(!exists(abandoned))
        #expect(exists(draft))
        await storage.update(.scheduled, now: now.addingTimeInterval(31 * day))
        #expect(exists(sent))
        storage.automatic = true
        await storage.update(.scheduled, now: now.addingTimeInterval(29 * day))
        #expect(exists(sent))
        await storage.update(.scheduled, now: Calendar.current.date(byAdding: .day, value: 30, to: now)!)
        #expect(!exists(sent))
        #expect(exists(draft))
    }

    @Test func unknownFilesLinksAndReplacementsAreNeverDeleted() async throws {
        defer { cleanup() }
        let storage = AttachmentStorage(directory: directory, drafts: PromptDrafts(), defaults: defaults) { [] }
        let original = try storage.files.save(Data([1]))
        let link = directory.appending(path: UUID().uuidString + ".png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let external = directory.appending(path: UUID().uuidString + ".png")
        try Data([2]).write(to: external)
        let scanned = try await storage.files.images()
        #expect(scanned.count == 1)
        try Data([3]).write(to: original, options: .atomic)
        for image in scanned { #expect(throws: Error.self) { try storage.files.remove(image) } }
        await storage.update(.scheduled, now: Date().addingTimeInterval(2 * day))
        #expect(exists(link) && exists(external) && exists(original))
        #expect(storage.totalBytes == 0)
    }

    @Test func calendarPeriodsDoNotExpireEarly() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let sent = try #require(calendar.date(from: DateComponents(year: 2023, month: 7, day: 1)))
        for (period, count) in [(AttachmentStorage.Retention.sixMonths, 184), (.year, 366)] {
            let deadline = sent.addingTimeInterval(Double(count) * day)
            #expect(!period.expired(sent, now: deadline.addingTimeInterval(-1), calendar: calendar))
            #expect(period.expired(sent, now: deadline, calendar: calendar))
        }
    }

    @Test func sentImageInDraftSurvivesOlderDraftSnapshot() async throws {
        defer { cleanup() }
        let files = AttachmentFiles(directory: directory)
        let url = try files.save(Data([1]))
        try files.mark([url], as: .submitted)
        try files.mark([url], as: .draft)
        let storage = AttachmentStorage(directory: directory, drafts: PromptDrafts(), defaults: defaults) {
            [.init(images: [url.lastPathComponent], lastActivity: .distantPast)]
        }
        storage.automatic = true
        await storage.update(.scheduled)
        #expect(exists(url))
        try files.mark([url], as: .discarded)
        await storage.update(.scheduled)
        #expect(!exists(url))
    }

    @Test func recoveryCannotTurnSentOrHeldImagesIntoAbandonedPastes() async throws {
        defer { cleanup() }
        let storage = AttachmentStorage(directory: directory, drafts: PromptDrafts(), defaults: defaults) { [] }
        let files = storage.files
        let sent = try files.save(Data([1]))
        let held = try files.save(Data([2]))
        let discarded = try files.save(Data([3]))
        try files.mark([sent, held, discarded], as: .draft)
        try files.mark([sent], as: .submitted)
        let release = Date().addingTimeInterval(10 * day)
        try files.mark([sent, discarded], as: .discarded, now: release)
        await storage.update(.scheduled, now: release.addingTimeInterval(day - 1))
        #expect(exists(discarded))
        await storage.update(.scheduled, now: release.addingTimeInterval(day + 1))
        #expect(!exists(discarded))
        #expect(exists(sent) && exists(held))
    }

    @Test func unavailableCatalogOrUnreadableDraftsBlockDeletion() async throws {
        defer { cleanup() }
        let store = InMemoryDraftStore()
        let drafts = PromptDrafts(store: store)
        let storage = AttachmentStorage(directory: directory, drafts: drafts, defaults: defaults) { [] }
        let file = try storage.files.save(Data([1]))
        store.fail(with: .unreadable(path: "drafts", reason: "invalid"))
        await storage.update(.scheduled, now: Date().addingTimeInterval(2 * day))
        #expect(storage.error != nil && exists(file))
        store.fail(with: nil)
        let offline = AttachmentStorage(directory: directory, drafts: drafts, defaults: defaults) {
            throw CocoaError(.fileReadUnknown)
        }
        await offline.update(.scheduled, now: Date().addingTimeInterval(2 * day))
        #expect(offline.error != nil && exists(file))
    }
}
