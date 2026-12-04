import Foundation
import Testing
@testable import BookmarkerCore

struct CleanupLibraryTests {
    let a = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    let b = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    let c = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"
    let folderID = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"

    func item(_ id: String, _ index: Int, _ title: String, parent: String? = nil, url: String = "https://example.com") -> ChromeItem {
        ChromeItem(guid: id, parentGUID: parent, index: index, kind: .bookmark, title: title, url: url)
    }
    func folder(_ id: String, _ index: Int) -> ChromeItem {
        ChromeItem(guid: id, parentGUID: nil, index: index, kind: .folder, title: "Folder", url: nil)
    }
    func byID(_ items: [ChromeItem], _ id: String) throws -> ChromeItem {
        try #require(items.first { $0.guid == id })
    }

    @Test func persistedOverridesKeepSourceEditsAndDeletedItemsStayDeleted() throws {
        let original = item(a, 0, "Old", url: "https://example.com/?utm=x")
        var cleaned = original
        cleaned.url = "https://example.com/"
        var library = CleanupLibrary()
        try library.record(before: [original], after: [cleaned], name: "Clean URLs")
        let decoded = try JSONDecoder().decode(CleanupLibrary.self, from: JSONEncoder().encode(library))
        #expect(decoded == library)
        #expect(decoded.history.count == 1)
        #expect(decoded.history[0].name == "Clean URLs")
        var source = original
        source.title = "Edited in Chrome"
        let result = try #require(decoded.effective([source]).first)
        #expect(result.title == source.title)
        #expect(result.url == cleaned.url)
        source.url = "https://other.example/"
        #expect(try decoded.effective([source]) == [source])
        #expect(try decoded.effective([]).isEmpty)
    }

    @Test func removalHistoryHidesSiblingShiftsButKeepsThemForReplayAndUndo() throws {
        let original = [item(a, 0, "Remove"), item(b, 1, "Keep B"), item(c, 2, "Keep C")]
        let cleaned = [item(b, 0, "Keep B"), item(c, 1, "Keep C")]
        var library = CleanupLibrary()
        try library.record(before: original, after: cleaned, name: "Remove bookmark")
        library = try JSONDecoder().decode(CleanupLibrary.self, from: JSONEncoder().encode(library))

        let id = try #require(library.history.first?.id)
        #expect(library.historyWithCounts.first?.count == 1)
        let details = library.changes(for: id)
        #expect(details.count == 1)
        #expect(details.first?.before == original[0])
        #expect(details.first?.after == nil)
        #expect(try library.effective(original) == cleaned)

        var editedSource = original
        editedSource[0].title = "Edited in Chrome"
        let replayed = try library.effective(editedSource)
        #expect(try byID(replayed, b).index == 0)
        #expect(try byID(replayed, a).index == 1)
        try library.undo(id: id, raw: original)
        #expect(try library.effective(original) == original)
        #expect(library.history.isEmpty)
    }

    @Test func moveHistoryHidesShiftsInBothFolders() throws {
        let target = folder(folderID, 0)
        let sourceFolder = folder(a, 1)
        var movedFolder = sourceFolder
        movedFolder.parentGUID = folderID
        movedFolder.index = 0
        let original = [target, sourceFolder, item(b, 2, "Root sibling"), item(c, 0, "Child", parent: folderID)]
        let moved = [target, movedFolder, item(b, 1, "Root sibling"), item(c, 1, "Child", parent: folderID)]
        var library = CleanupLibrary()
        try library.record(before: original, after: moved, name: "Move folder")
        let id = try #require(library.history.first?.id)
        #expect(library.historyWithCounts.first?.count == 1)
        #expect(library.changes(for: id).map { $0.after?.guid } == [a])
        #expect(try library.effective(original) == moved)
        try library.undo(id: id, raw: original)
        #expect(try library.effective(original) == original)
    }

    @Test func historyKeepsManualReordersIncludingAlongsideRemoval() throws {
        let original = [item(a, 0, "A"), item(b, 1, "B"), item(c, 2, "C")]
        let reordered = [item(a, 0, "A"), item(b, 2, "B"), item(c, 1, "C")]
        var library = CleanupLibrary()
        try library.record(before: original, after: reordered, name: "Reorder")
        let id = try #require(library.history.first?.id)
        #expect(library.historyWithCounts.first?.count == 2)
        #expect(Set(library.changes(for: id).compactMap { $0.after?.guid }) == Set([b, c]))
        #expect(try library.effective(original) == reordered)
        try library.undo(id: id, raw: original)

        let removedAndReordered = [item(b, 1, "B"), item(c, 0, "C")]
        try library.record(before: original, after: removedAndReordered, name: "Remove and reorder")
        let mixedID = try #require(library.history.first?.id)
        #expect(library.historyWithCounts.first?.count == 2)
        #expect(Set(library.changes(for: mixedID).compactMap { $0.before?.guid }) == Set([a, c]))
        #expect(try library.effective(original) == removedAndReordered)
    }

    @Test func duplicateSuppressionDoesNotHideAnEditedSource() throws {
        let first = item(a, 0, "A")
        let duplicate = item(b, 1, "B")
        var library = CleanupLibrary()
        try library.record(before: [first, duplicate], after: [first], name: "Duplicates")
        #expect(try library.effective([first, duplicate]) == [first])
        var changed = duplicate
        changed.url = "https://new.example"
        #expect(try library.effective([first, changed]) == [first, changed])
        try library.undo(id: library.history[0].id, raw: [first, changed])
        #expect(try library.effective([first, changed]) == [first, changed])
    }

    @Test func overlappingUndoPreservesLaterEditAndManualChanges() throws {
        let initial = item(a, 0, "A")
        var middle = initial
        middle.title = "B"
        var final = middle
        final.title = "C"
        var library = CleanupLibrary()
        try library.record(before: [initial], after: [middle], name: "First")
        try library.record(before: [middle], after: [final], name: "Second")
        let first = library.history[0].id
        let second = library.history[1].id
        try library.undo(id: first, raw: [initial])
        #expect(try library.effective([initial]) == [final])
        var manual = initial
        manual.title = "Manual"
        #expect(try library.effective([manual]) == [manual])
        try library.undo(id: second, raw: [manual])
        #expect(try library.effective([manual]) == [manual])
        #expect(library.history.isEmpty)
    }

    @Test func syntheticFolderAndMovesRemainStableAndUndoSafely() throws {
        let original = [item(a, 0, "A"), item(b, 1, "B")]
        let moved = [folder(folderID, 0), item(a, 0, "A", parent: folderID), item(b, 1, "B", parent: folderID)]
        var library = CleanupLibrary()
        try library.record(before: original, after: moved, name: "Organize")
        let result = try library.effective(original)
        #expect(try byID(result, folderID).kind == .folder)
        #expect(try byID(result, a).parentGUID == folderID)
        #expect(try byID(result, b).index == 1)
        #expect(try library.effective(original) == result)
        try library.undo(id: library.history[0].id, raw: original)
        #expect(try library.effective(original) == original)
    }

    @Test func movingBeforeAnExistingChildUsesTheRequestedIndex() throws {
        let root = folder(folderID, 0)
        let original = [root, item(a, 0, "A", parent: folderID), item(b, 1, "B")]
        let organized = [root, item(b, 0, "B", parent: folderID), item(a, 1, "A", parent: folderID)]
        var library = CleanupLibrary()
        try library.record(before: original, after: organized, name: "Move")
        let result = try library.effective(original)
        #expect(try byID(result, b).index == 0)
        #expect(try byID(result, a).index == 1)
    }

    @Test func undoWithManualSourceEditKeepsLaterBatchWhenSourceReverts() throws {
        let initial = item(a, 0, "A")
        var middle = initial
        middle.title = "B"
        var final = middle
        final.title = "C"
        var library = CleanupLibrary()
        try library.record(before: [initial], after: [middle], name: "First")
        try library.record(before: [middle], after: [final], name: "Second")
        var manual = initial
        manual.title = "Manual"
        try library.undo(id: library.history[0].id, raw: [manual])
        #expect(try library.effective([manual]) == [manual])
        #expect(try library.effective([initial]) == [final])
    }

    @Test func undoWhileSourceIsDeletedKeepsLaterBatchIfItReturns() throws {
        let initial = item(a, 0, "A")
        var middle = initial
        middle.title = "B"
        var final = middle
        final.title = "C"
        var library = CleanupLibrary()
        try library.record(before: [initial], after: [middle], name: "First")
        try library.record(before: [middle], after: [final], name: "Second")
        try library.undo(id: library.history[0].id, raw: [])
        #expect(try library.effective([]).isEmpty)
        #expect(try library.effective([initial]) == [final])
    }

    @Test func deletingFolderWithNewSourceChildrenFailsSafely() throws {
        let root = folder(folderID, 0)
        var library = CleanupLibrary()
        try library.record(before: [root], after: [], name: "Remove folder")
        let source = [root, item(a, 0, "New", parent: folderID)]
        #expect(throws: CleanupLibrary.Error.self) { try library.effective(source) }
        try library.undo(id: library.history[0].id, raw: source)
        #expect(try library.effective(source) == source)
    }

    @Test func unsafeDependentUndoAndInvalidTreesLeaveLibraryUnchanged() throws {
        let original = [item(a, 0, "A")]
        let organized = [folder(folderID, 0), item(a, 0, "A", parent: folderID)]
        var library = CleanupLibrary()
        try library.record(before: original, after: organized, name: "Organize")
        var renamed = organized
        renamed[0].title = "Renamed"
        try library.record(before: organized, after: renamed, name: "Rename")
        let previous = library
        #expect(throws: CleanupLibrary.Error.self) { try library.undo(id: library.history[0].id, raw: original) }
        #expect(library == previous)
        #expect(throws: CleanupLibrary.Error.self) { try library.effective([item(a, 0, "A", parent: c)]) }
        #expect(throws: CleanupLibrary.Error.self) { try library.undo(id: UUID(), raw: original) }
    }
}

extension CleanupLibraryTests {
    @Test func missingDestinationAndLaterChromeMovePreserveSourcePlacement() throws {
        let target = folder(folderID, 0), other = folder(c, 2)
        let source = [target, item(a, 1, "Moved"), other, item(b, 0, "Other", parent: c)]
        var moved = source
        moved[1].parentGUID = folderID; moved[1].index = 0; moved[2].index = 1
        var library = CleanupLibrary()
        try library.record(before: source, after: moved, name: "Folder rule")
        var manuallyMoved = source
        manuallyMoved[1].parentGUID = c; manuallyMoved[1].index = 1; manuallyMoved[2].index = 1
        #expect(try library.effective(manuallyMoved) == manuallyMoved)
        let withoutTarget = [item(b, 0, "Other"), item(a, 1, "Moved")]
        #expect(try library.effective(withoutTarget) == withoutTarget)
        try library.undo(id: library.history[0].id, raw: withoutTarget)
        #expect(library.history.isEmpty)
    }
}

extension CleanupLibraryTests {
    @Test func duplicateRetainsSurvivorWhenChosenCopyDisappearsAndOldRecordsAreConservative() throws {
        let first = item(a, 0, "Keep"), second = item(b, 1, "Suppress")
        var library = CleanupLibrary()
        try library.record(before: [first, second], after: [first], name: "Duplicates")
        var remaining = second; remaining.index = 0
        #expect(try library.effective([remaining]) == [remaining])
        var changedFirst = first; changedFirst.url = "https://other.example"
        #expect(try library.effective([changedFirst, second]).count == 2)
        let encoded = try JSONEncoder().encode(library)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var batches = try #require(object["batches"] as? [[String: Any]])
        var changes = try #require(batches[0]["changes"] as? [[String: Any]])
        for index in changes.indices { changes[index].removeValue(forKey: "duplicateSurvivors") }
        batches[0]["changes"] = changes; object["batches"] = batches
        let old = try JSONDecoder().decode(CleanupLibrary.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(try old.effective([remaining]) == [remaining])
        #expect(try old.effective([first, second]) == [first])
        var tracked = first
        tracked.url = (first.url ?? "") + "?utm_source=campaign"
        #expect(try old.effective([tracked, second]) == [tracked])
    }
}

extension CleanupLibraryTests {
    @Test func duplicateWithAddressCleanupStillSuppressesWhenRetainedCopySortsFirst() throws {
        let first = item(a, 0, "Keep", url: "https://example.com/?utm_source=x")
        let second = item(b, 1, "Suppress", url: "https://example.com/")
        var cleaned = first; cleaned.url = "https://example.com/"
        var library = CleanupLibrary()
        try library.record(before: [first, second], after: [cleaned], name: "Cleanup")
        #expect(try library.effective([first, second]) == [cleaned])
        var retagged = first
        retagged.url = "https://example.com/?utm_source=y"
        #expect(try library.effective([retagged, second]).map(\.guid) == [first.guid])
    }
}
