import Testing
import Foundation
import Darwin
import CoreGraphics
import BookmarkerCore
@testable import Bookmarker

struct BookmarkerAppTests {
    let folder = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    let chromeID = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    let safariID = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"

    func pending() throws -> PendingTransaction {
        let chrome = ChromeItem(guid: chromeID, parentGUID: nil, index: 0, kind: .bookmark, title: "Example", url: "https://example.com")
        let snapshot = SafariSnapshot(revision: "before", folderUUID: folder, items: [])
        let id = safariID
        let plan = try SyncPlanner.plan(chrome: [chrome], safari: snapshot, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 10, makeUUID: { id })
        return PendingTransaction(beforeRevision: snapshot.revision, previous: SyncState(), proposed: plan.proposedState, request: try #require(plan.applyRequest))
    }

    @Test func recoveryRejectsIncompleteAndChangedState() throws {
        let transaction = try pending()
        #expect(recoveryMatch(transaction, snapshot: SafariSnapshot(revision: "before", folderUUID: folder, items: [])) == .unchanged)
        let item = SafariItem(uuid: safariID, parentUUID: folder, index: 0, kind: .bookmark, title: "Example", url: "https://example.com")
        #expect(recoveryMatch(transaction, snapshot: SafariSnapshot(revision: "after", folderUUID: folder, items: [item])) == .matchesProposed)
        #expect(recoveryMatch(transaction, snapshot: SafariSnapshot(revision: "after", folderUUID: folder, items: [])) == .unchanged)
        var edited = item
        edited.title = "Edited"
        #expect(recoveryMatch(transaction, snapshot: SafariSnapshot(revision: "after", folderUUID: folder, items: [edited])) == .ambiguous)
    }

    @Test func recoveryRecognizesCompletedLegacyWriteInsideFavorites() throws {
        let transaction = try pending(), bar = UUID().uuidString
        let wrapper = SafariItem(uuid: folder, parentUUID: bar, index: 0, kind: .folder, title: "Renamed destination", url: nil)
        let child = SafariItem(uuid: safariID, parentUUID: folder, index: 0, kind: .bookmark, title: "Example", url: "https://example.com")
        let snapshot = SafariSnapshot(revision: "after", folderUUID: bar, items: [wrapper, child])
        #expect(recoveryMatch(transaction, snapshot: snapshot) == .matchesProposed)
    }

    @Test func unrelatedEditBeforeLegacyMigrationAllowsDiscard() throws {
        let bar = UUID().uuidString, previous = try pending().proposed
        let wrapper = SafariItem(uuid: folder, parentUUID: bar, index: 0, kind: .folder, title: "Former destination", url: nil)
        let child = SafariItem(uuid: safariID, parentUUID: folder, index: 0, kind: .bookmark, title: "Example", url: "https://example.com")
        var snapshot = SafariSnapshot(revision: "before", folderUUID: bar, items: [wrapper, child])
        let plan = try SyncPlanner.plan(chrome: previous.entries.values.map(\.lastSynced), safari: snapshot, state: previous,
                                        initialSyncConfirmed: true, changeThreshold: 25)
        let pending = PendingTransaction(beforeRevision: snapshot.revision, previous: previous, proposed: plan.proposedState,
                                         request: try #require(plan.applyRequest))
        snapshot.revision = "changed"
        snapshot.items.append(SafariItem(uuid: UUID().uuidString, parentUUID: bar, index: 1, kind: .folder, title: "Independent", url: nil))
        #expect(recoveryMatch(pending, snapshot: snapshot) == .unchanged)
        snapshot.items[1].title = "Edited"
        #expect(recoveryMatch(pending, snapshot: snapshot) == .ambiguous)
    }

    @Test func adoptionOnlyFirstSyncHasAnExplicitPreview() throws {
        let chrome = ChromeItem(guid: chromeID, parentGUID: nil, index: 0, kind: .bookmark, title: "Example", url: "https://example.com")
        let existing = SafariItem(uuid: safariID, parentUUID: folder, index: 0, kind: .bookmark, title: chrome.title, url: chrome.url)
        let snapshot = SafariSnapshot(revision: "before", folderUUID: folder, items: [existing])
        let plan = try SyncPlanner.plan(chrome: [chrome], safari: snapshot, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 25)
        let rows = ChangePreviewRow.rows(plan: plan, previous: SyncState())
        #expect(rows.count == 1)
        #expect(rows.first?.group == "Link existing")
        #expect(rows.first?.proposed.first { $0.label == "Folder" }?.value == "Safari Favorites")
    }

    @Test func statePersistsPendingAndRejectsCorruption() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StateStore(file: directory.appendingPathComponent("state.json"))
        #expect(try store.load().pending == nil)
        var state = StoredState()
        state.pending = try pending()
        try store.save(state)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        if session?["CGSSessionScreenIsLocked"] as? Bool == true {
            #expect(throws: StateUnavailable.self) { try store.load() }
        } else {
            #expect(try store.load().pending?.request == state.pending?.request)
        }
        // Use a new unprotected fixture to exercise corruption even during a locked test run.
        try Data("broken".utf8).write(to: store.file, options: [.atomic, .noFileProtection])
        #expect(throws: AppError.self) { try store.load() }
    }

    @Test func writerRejectsMalformedAndFailedResponses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("writer")
        let lock = open(directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(lock) }
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        func useResponse(_ body: String) throws {
            try Data("#!/bin/sh\ncat >/dev/null\nprintf '%s' '\(body)'\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }
        let writer = Writer(executable: script, lockFD: lock)
        try useResponse("{\"version\":1,\"ok\":true,\"revision\":\"r\",\"folderUUID\":null,\"items\":[]}")
        #expect(try writer.snapshot().revision == "r")
        try useResponse("{\"version\":1,\"ok\":true,\"revision\":\"r\",\"items\":[]}")
        #expect(throws: (any Error).self) { try writer.snapshot() }
        try useResponse("{\"version\":1,\"ok\":false,\"error\":\"refused\"}")
        #expect(throws: (any Error).self) { try writer.snapshot() }
    }

    @Test func writerChildKeepsLockAfterParentClosesDescriptor() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf ready; read line"]
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try process.run()
        #expect(output.fileHandleForReading.readData(ofLength: 5) == Data("ready".utf8))
        close(fd)
        let other = open(path, O_RDWR)
        defer { close(other) }
        #expect(flock(other, LOCK_EX | LOCK_NB) == -1)
        try input.fileHandleForWriting.write(contentsOf: Data("done\n".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(flock(other, LOCK_EX | LOCK_NB) == 0)
    }
}

extension BookmarkerAppTests {
    @Test func interruptedCleanupCommitsHistoryOnlyWhenTheWriteMatches() throws {
        var transaction = try pending()
        let raw = try #require(transaction.proposed.entries[chromeID]?.lastSynced)
        var edited = raw
        edited.title = "Clean title"
        var library = CleanupLibrary()
        try library.record(before: [raw], after: [edited], name: "Title cleanup")
        transaction.proposedCleanup = library
        var stored = StoredState()
        stored.pending = transaction
        let encoded = try JSONEncoder().encode(stored)
        for applied in [false, true] {
            var recovered = try JSONDecoder().decode(StoredState.self, from: encoded)
            recovered.finish(try #require(recovered.pending), applied: applied)
            #expect(recovered.pending == nil)
            #expect(try recovered.library.effective([raw]) == [applied ? edited : raw])
        }
        let legacy = Data(#"{"committed":{"entries":{}}}"#.utf8)
        #expect(try JSONDecoder().decode(StoredState.self, from: legacy).library.history.isEmpty)
    }
}

extension BookmarkerAppTests {
    @Test func recoveryDiscardsUnstartedRenameAfterIndependentInsertion() throws {
        let before = ChromeItem(guid: chromeID, parentGUID: nil, index: 0, kind: .bookmark, title: "Before", url: "https://example.com")
        var after = before; after.title = "After"
        let previous = SyncState(folderUUID: folder, entries: [chromeID: MappingEntry(safariUUID: safariID, lastSynced: before)])
        let managed = SafariItem(uuid: safariID, parentUUID: folder, index: 0, kind: .bookmark, title: before.title, url: before.url)
        let snapshot = SafariSnapshot(revision: "before", folderUUID: folder, items: [managed])
        let plan = try SyncPlanner.plan(chrome: [after], safari: snapshot, state: previous, initialSyncConfirmed: false, changeThreshold: 0)
        let pending = PendingTransaction(beforeRevision: "before", previous: previous, proposed: plan.proposedState, request: try #require(plan.applyRequest))
        let independent = SafariItem(uuid: UUID().uuidString, parentUUID: folder, index: 1, kind: .bookmark, title: "Independent", url: "https://local.example")
        #expect(recoveryMatch(pending, snapshot: SafariSnapshot(revision: "changed", folderUUID: folder, items: [managed, independent])) == .unchanged)
        var altered = managed; altered.title = "Different"
        #expect(recoveryMatch(pending, snapshot: SafariSnapshot(revision: "changed", folderUUID: folder, items: [altered, independent])) == .ambiguous)
    }

    @Test func cleanupReviewShowsExclusionAndHistoricalPaths() throws {
        let work = ChromeItem(guid: UUID().uuidString, parentGUID: nil, index: 0, kind: .folder, title: "Work", url: nil)
        let archive = ChromeItem(guid: UUID().uuidString, parentGUID: work.guid, index: 0, kind: .folder, title: "Archive", url: nil)
        let keep = ChromeItem(guid: chromeID, parentGUID: archive.guid, index: 0, kind: .bookmark, title: "Keep", url: "https://example.com")
        let excluded = ChromeItem(guid: safariID, parentGUID: archive.guid, index: 1, kind: .bookmark, title: "Excluded", url: "https://example.com")
        var library = CleanupLibrary()
        try library.record(before: [work, archive, keep, excluded], after: [work, archive, keep], name: "Duplicates")
        let rows = ChangePreviewRow.cleanupRows(library: library, id: try #require(library.history.first?.id))
        #expect(rows.count == 1 && rows[0].cleanup && rows[0].group == "Cleanup: Exclude")
        #expect(rows[0].previous.contains { $0.label == "Folder" && $0.value == "Safari Favorites / Work / Archive" })
    }
}

extension BookmarkerAppTests {
    @Test func unreadableStatePausesInsteadOfClaimingCorruption() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("state.json")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        #expect(throws: StateUnavailable.self) { try StateStore(file: file).load() }
    }

    @Test func historyKeepsDistinctRecordedPathsForMove() throws {
        let work = ChromeItem(guid: UUID().uuidString, parentGUID: nil, index: 0, kind: .folder, title: "Work", url: nil)
        let personal = ChromeItem(guid: UUID().uuidString, parentGUID: nil, index: 1, kind: .folder, title: "Personal", url: nil)
        let workArchive = ChromeItem(guid: UUID().uuidString, parentGUID: work.guid, index: 0, kind: .folder, title: "Archive", url: nil)
        let personalArchive = ChromeItem(guid: UUID().uuidString, parentGUID: personal.guid, index: 0, kind: .folder, title: "Archive", url: nil)
        let bookmark = ChromeItem(guid: chromeID, parentGUID: workArchive.guid, index: 0, kind: .bookmark, title: "Link", url: "https://example.com")
        var moved = bookmark; moved.parentGUID = personalArchive.guid
        var library = CleanupLibrary()
        try library.record(before: [work, personal, workArchive, personalArchive, bookmark], after: [work, personal, workArchive, personalArchive, moved], name: "Move")
        let rows = ChangePreviewRow.cleanupRows(library: library, id: try #require(library.history.first?.id))
        #expect(rows.first?.group == "Cleanup: Move")
        #expect(rows.first?.previous.contains { $0.value == "Safari Favorites / Work / Archive" } == true)
        #expect(rows.first?.proposed.contains { $0.value == "Safari Favorites / Personal / Archive" } == true)
    }
}
