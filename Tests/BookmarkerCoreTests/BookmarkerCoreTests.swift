import Foundation
import Testing
@testable import BookmarkerCore

struct BookmarkerCoreTests {
    private let a = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    private let b = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"
    private let c = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"
    private let d = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"
    private let e = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
    private let f = "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF"
    private let g = "11111111-1111-4111-8111-111111111111"
    private let h = "22222222-2222-4222-8222-222222222222"

    private func bookmark(_ id: String, parent: String? = nil, index: Int, title: String, url: String = "https://example.com") -> ChromeItem {
        ChromeItem(guid: id, parentGUID: parent, index: index, kind: .bookmark, title: title, url: url)
    }
    private func folder(_ id: String, parent: String? = nil, index: Int, title: String) -> ChromeItem {
        ChromeItem(guid: id, parentGUID: parent, index: index, kind: .folder, title: title, url: nil)
    }
    private func snapshot(_ items: [SafariItem] = []) -> SafariSnapshot {
        SafariSnapshot(revision: "revision-1", folderUUID: a, items: items)
    }
    private func safari(_ id: String, parent: String, index: Int, kind: BookmarkKind = .bookmark, title: String, url: String? = "https://example.com") -> SafariItem {
        SafariItem(uuid: id, parentUUID: parent, index: index, kind: kind, title: title, url: url)
    }

    @Test func testParsesBookmarkBarAndRejectsDuplicateGuids() throws {
        let json = """
        {"roots":{"bookmark_bar":{"type":"folder","children":[
          {"type":"folder","guid":"\(b)","name":"Folder","children":[
            {"type":"url","guid":"\(c)","name":"A","url":"https://example.com"}]}
        ]},"other":{"type":"folder","children":[]}}}
        """
        let parsed = try ChromeBookmarks.parse(Data(json.utf8))
        #expect(parsed == [folder(b, index: 0, title: "Folder"), bookmark(c, parent: b, index: 0, title: "A")])
        let duplicate = json.replacingOccurrences(of: c, with: b)
        #expect(throws: (any Error).self) { try ChromeBookmarks.parse(Data(duplicate.utf8)) }
        #expect(throws: (any Error).self) { try ChromeBookmarks.parse(Data("{}".utf8)) }
    }

    @Test func keepBothRetainsSafariEditAndTracksFreshChromeCopy() throws {
        let source = bookmark(b, index: 0, title: "Chrome title")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: c, lastSynced: source)])
        let local = safari(c, parent: a, index: 0, title: "iPhone title")
        let current = snapshot([local])
        let conflict = try SyncPlanner.plan(chrome: [source], safari: current, state: state, initialSyncConfirmed: true, changeThreshold: 0)
        let resolved = try SyncPlanner.keepingSafariCopies(chrome: [source], safari: current, state: state, conflicts: conflict.conflicts, changeThreshold: 0)
        let changes = try #require(resolved.applyRequest)
        #expect(changes.operations.map(\.type) == [.create])
        #expect(!changes.ownedUUIDs.contains(c))
        #expect(resolved.requiresReview)
        let newID = try #require(resolved.proposedState.entries[b]?.safariUUID)
        let next = snapshot([local, safari(newID, parent: a, index: 1, title: "Chrome title")])
        let repeatPlan = try SyncPlanner.plan(chrome: [source], safari: next, state: resolved.proposedState, initialSyncConfirmed: true, changeThreshold: 0)
        #expect(repeatPlan.conflicts.isEmpty)
        #expect(repeatPlan.applyRequest == nil)
    }

    @Test func testInitialSyncUsesFavoritesAndRequiresConfirmation() throws {
        #expect(throws: (any Error).self) { try SyncPlanner.plan(chrome: [], safari: snapshot(), state: SyncState(), initialSyncConfirmed: false, changeThreshold: 1) }
        let initial = try SyncPlanner.plan(chrome: [], safari: snapshot(), state: SyncState(), initialSyncConfirmed: true, changeThreshold: 1)
        #expect(initial.conflicts.isEmpty)
        #expect(initial.applyRequest == nil)
        #expect(initial.proposedState.folderUUID == a)
    }

    @Test func testPlanAddsEditsMovesAndDeletesWithoutTouchingUnmanagedItems() throws {
        let oldFolder = folder(b, index: 0, title: "Folder")
        let oldBook = bookmark(c, parent: b, index: 0, title: "Old")
        let deleted = bookmark(d, index: 1, title: "Delete")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: e, lastSynced: oldFolder), c: MappingEntry(safariUUID: f, lastSynced: oldBook), d: MappingEntry(safariUUID: g, lastSynced: deleted)])
        let snap = snapshot([safari(e, parent: a, index: 0, kind: .folder, title: "Folder", url: nil), safari(g, parent: a, index: 1, title: "Delete"), safari(h, parent: a, index: 2, title: "Local"), safari(f, parent: e, index: 0, title: "Old")])
        let newBook = bookmark(c, index: 0, title: "Edited", url: "https://new.example")
        let newFolder = folder(b, index: 1, title: "Folder")
        let newItemID = "33333333-3333-4333-8333-333333333333"
        let newSafariID = "44444444-4444-4444-8444-444444444444"
        let added = bookmark(newItemID, parent: b, index: 0, title: "Added")
        let plan = try SyncPlanner.plan(chrome: [newBook, newFolder, added], safari: snap, state: state, initialSyncConfirmed: false, changeThreshold: 2, makeUUID: { newSafariID })
        let request = try #require(plan.applyRequest)
        #expect(request.expectedRevision == "revision-1")
        #expect(plan.changeCount == 3)
        #expect(plan.requiresReview)
        #expect(Set(request.operations.map(\.type)) == Set([.move, .update, .create, .delete]))
        #expect(!(request.operations.contains { $0.uuid == h }))
        #expect(plan.proposedState.entries[c]?.safariUUID == f)
        #expect(plan.proposedState.entries[d] == nil)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
        #expect(encoded["action"] as? String == "apply")
    }

    @Test func testMappedSafariChangesAndUnmanagedFolderContentsBlockWrites() throws {
        let old = folder(b, index: 0, title: "Folder")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: c, lastSynced: old)])
        let changed = snapshot([safari(c, parent: a, index: 0, kind: .folder, title: "Edited in Safari", url: nil)])
        let conflict = try SyncPlanner.plan(chrome: [old], safari: changed, state: state, initialSyncConfirmed: false, changeThreshold: 10)
        #expect(conflict.applyRequest == nil)
        #expect(conflict.requiresReview)
        let unmanaged = snapshot([safari(c, parent: a, index: 0, kind: .folder, title: "Folder", url: nil), safari(d, parent: c, index: 0, title: "Local")])
        let deletion = try SyncPlanner.plan(chrome: [], safari: unmanaged, state: state, initialSyncConfirmed: false, changeThreshold: 10)
        #expect(deletion.applyRequest == nil)
        #expect(deletion.conflicts.contains { $0.reason.contains("unmanaged") })
    }

    @Test func testUnmanagedInsertionsDoNotCauseConflictButOwnedReorderDoes() throws {
        let first = bookmark(b, index: 0, title: "A")
        let second = bookmark(c, index: 1, title: "B")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: d, lastSynced: first), c: MappingEntry(safariUUID: e, lastSynced: second)])
        let inserted = snapshot([safari(f, parent: a, index: 0, title: "Local"), safari(d, parent: a, index: 1, title: "A"), safari(e, parent: a, index: 2, title: "B")])
        let noChange = try SyncPlanner.plan(chrome: [first, second], safari: inserted, state: state, initialSyncConfirmed: false, changeThreshold: 0)
        #expect(noChange.conflicts.isEmpty)
        #expect(noChange.applyRequest == nil)
        let reordered = snapshot([safari(e, parent: a, index: 0, title: "B"), safari(d, parent: a, index: 1, title: "A")])
        let conflict = try SyncPlanner.plan(chrome: [first, second], safari: reordered, state: state, initialSyncConfirmed: false, changeThreshold: 0)
        #expect(!(conflict.conflicts.isEmpty))
        #expect(conflict.applyRequest == nil)
    }

    @Test func testRejectsMalformedSnapshotsAndDuplicateGeneratedUUIDs() throws {
        let bad = snapshot([safari(b, parent: c, index: 0, title: "A")])
        #expect(throws: (any Error).self) { try SyncPlanner.plan(chrome: [], safari: bad, state: SyncState(folderUUID: a), initialSyncConfirmed: false, changeThreshold: 1) }
        #expect(throws: (any Error).self) { try SyncPlanner.plan(chrome: [bookmark(b, index: 0, title: "A")], safari: snapshot(), state: SyncState(), initialSyncConfirmed: true, changeThreshold: 1, makeUUID: { self.a }) }
        let missing = SafariSnapshot(revision: "r", folderUUID: nil, items: [])
        #expect(throws: (any Error).self) { try SyncPlanner.plan(chrome: [], safari: missing, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 1) }
    }
    @Test func initialAdoptionMatchesWithinParentAndKeepsDuplicatesAndExtras() throws {
        let sourceFolder = folder(b, index: 0, title: "Folder")
        let first = bookmark(c, parent: b, index: 0, title: "Same")
        let second = bookmark(d, parent: b, index: 1, title: "Same")
        let snap = snapshot([
            safari(e, parent: a, index: 0, kind: .folder, title: "Folder", url: nil),
            safari(f, parent: e, index: 0, title: "Same"),
            safari(g, parent: e, index: 1, title: "Local"),
            safari(h, parent: a, index: 1, title: "Same")
        ])
        let newID = "33333333-3333-4333-8333-333333333333"
        let plan = try SyncPlanner.plan(chrome: [second, first, sourceFolder], safari: snap, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 100, makeUUID: { newID })
        let request = try #require(plan.applyRequest)
        #expect(plan.requiresReview)
        #expect(Set(plan.adoptedGUIDs) == Set([b, c]))
        #expect(plan.proposedState.entries[b]?.safariUUID == e)
        #expect(plan.proposedState.entries[c]?.safariUUID == f)
        #expect(plan.proposedState.entries[d]?.safariUUID == newID)
        #expect(request.folderUUID == a && !request.createFolder)
        #expect(request.operations == [WriterOperation(type: .create, uuid: newID, parentUUID: e, index: 2, kind: .bookmark, title: "Same", url: "https://example.com")])
    }

    @Test func matchSameNamedFolderByExistingContents() throws {
        let source = [folder(b, index: 0, title: "Docs"), bookmark(c, parent: b, index: 0, title: "Manual")]
        let snap = snapshot([safari(d, parent: a, index: 0, kind: .folder, title: "Docs", url: nil),
                             safari(e, parent: d, index: 0, title: "Personal"),
                             safari(f, parent: a, index: 1, kind: .folder, title: "Docs", url: nil),
                             safari(g, parent: f, index: 0, title: "Manual")])
        let plan = try SyncPlanner.plan(chrome: source, safari: snap, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 25)
        #expect(plan.applyRequest == nil && plan.proposedState.entries[b]?.safariUUID == f)
        #expect(plan.proposedState.entries[c]?.safariUUID == g)
    }

    @Test func adoptionRequiresExactKindAndURLAndCanBeNoOp() throws {
        let item = bookmark(b, index: 0, title: "Same")
        let snap = snapshot([
            safari(c, parent: a, index: 0, kind: .folder, title: "Same", url: nil),
            safari(d, parent: a, index: 1, title: "Same", url: "https://other.example"),
            safari(e, parent: a, index: 2, title: "Same")
        ])
        let plan = try SyncPlanner.plan(chrome: [item], safari: snap, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 99)
        #expect(plan.adoptedGUIDs == [b])
        #expect(plan.proposedState.entries[b]?.safariUUID == e)
        #expect(plan.applyRequest == nil && plan.requiresReview)
    }

    @Test func initialAdoptionReordersFolderWithSafariOnlyChildInPlace() throws {
        let source = [folder(b, index: 0, title: "Research"), bookmark(c, index: 1, title: "Guide")]
        let snap = snapshot([safari(d, parent: a, index: 0, title: "Guide"),
                             safari(e, parent: a, index: 1, kind: .folder, title: "Research", url: nil),
                             safari(f, parent: e, index: 0, title: "Safari only")])
        let plan = try SyncPlanner.plan(chrome: source, safari: snap, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 25)
        #expect(plan.conflicts.isEmpty)
        #expect(try #require(plan.applyRequest).operations == [WriterOperation(type: .move, uuid: e, parentUUID: a, index: 0)])
    }

    @Test func migrationKeepsIndependentDescendantsInTheirOriginalFolder() throws {
        let source = folder(b, index: 0, title: "Research")
        let legacy = SyncState(folderUUID: c, entries: [b: MappingEntry(safariUUID: d, lastSynced: source)])
        let snap = snapshot([safari(c, parent: a, index: 0, kind: .folder, title: "Chrome Bookmarks", url: nil),
                             safari(d, parent: c, index: 0, kind: .folder, title: "Research", url: nil),
                             safari(e, parent: d, index: 0, title: "Safari only")])
        let plan = try SyncPlanner.plan(chrome: [source], safari: snap, state: legacy, initialSyncConfirmed: true, changeThreshold: 25)
        #expect(plan.applyRequest == nil && plan.conflicts.contains { $0.guid == b })
        let resolved = try SyncPlanner.keepingSafariCopies(chrome: [source], safari: snap, state: legacy, conflicts: plan.conflicts, changeThreshold: 25)
        let ops = try #require(resolved.applyRequest).operations
        #expect(ops.count == 1 && ops.first?.type == .create && ops.first?.parentUUID == a)
    }

    @Test func keepBothDoesNotAdoptAnIdenticalReleasedCopy() throws {
        let first = bookmark(b, index: 0, title: "First")
        let second = bookmark(c, index: 1, title: "Second")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: d, lastSynced: first), c: MappingEntry(safariUUID: e, lastSynced: second)])
        let snap = snapshot([safari(e, parent: a, index: 0, title: "Second"), safari(d, parent: a, index: 1, title: "First")])
        let conflict = try SyncPlanner.plan(chrome: [first, second], safari: snap, state: state, initialSyncConfirmed: true, changeThreshold: 10)
        let plan = try SyncPlanner.keepingSafariCopies(chrome: [first, second], safari: snap, state: state, conflicts: conflict.conflicts, changeThreshold: 0)
        #expect(plan.adoptedGUIDs.isEmpty)
        #expect(try #require(plan.applyRequest).operations.contains { $0.type == .create })
        for conflict in conflict.conflicts {
            if let guid = conflict.guid { #expect(plan.proposedState.entries[guid]?.safariUUID != state.entries[guid]?.safariUUID) }
        }
    }

    @Test func legacyMigrationMovesOwnedItemsAndDeletesOnlyEmptyWrapper() throws {
        let item = bookmark(b, index: 0, title: "Owned")
        let state = SyncState(folderUUID: c, entries: [b: MappingEntry(safariUUID: d, lastSynced: item)])
        let wrapper = safari(c, parent: a, index: 0, kind: .folder, title: "Renamed", url: nil)
        let owned = safari(d, parent: c, index: 0, title: "Owned")
        let plan = try SyncPlanner.plan(chrome: [item], safari: snapshot([wrapper, owned]), state: state, initialSyncConfirmed: true, changeThreshold: 99)
        let request = try #require(plan.applyRequest)
        #expect(plan.migratesLegacyFolder && plan.requiresReview)
        #expect(plan.proposedState.folderUUID == a && plan.proposedState.entries[b]?.safariUUID == d)
        #expect(!request.createFolder && request.folderUUID == a && request.ownedUUIDs.contains(c))
        #expect(request.operations == [WriterOperation(type: .move, uuid: d, parentUUID: a, index: 1), WriterOperation(type: .delete, uuid: c)])

        let extra = safari(e, parent: c, index: 1, title: "Safari extra")
        let kept = try SyncPlanner.plan(chrome: [item], safari: snapshot([wrapper, owned, extra]), state: state, initialSyncConfirmed: true, changeThreshold: 99)
        #expect(try #require(kept.applyRequest).operations == [WriterOperation(type: .move, uuid: d, parentUUID: a, index: 1)])
        #expect(!(try #require(kept.applyRequest).ownedUUIDs.contains(c)))
    }

    @Test func migrationValidatesMappingsAndNeverUsesFolderName() throws {
        let item = bookmark(b, index: 0, title: "Owned")
        let state = SyncState(folderUUID: c, entries: [b: MappingEntry(safariUUID: d, lastSynced: item)])
        let namedFolder = safari(e, parent: a, index: 0, kind: .folder, title: "Chrome Bookmarks", url: nil)
        let missing = try SyncPlanner.plan(chrome: [item], safari: snapshot([namedFolder]), state: state, initialSyncConfirmed: true, changeThreshold: 0)
        #expect(missing.applyRequest == nil && !missing.conflicts.isEmpty && missing.migratesLegacyFolder)
        let wrapper = safari(c, parent: a, index: 1, kind: .folder, title: "Old", url: nil)
        let changed = safari(d, parent: c, index: 0, title: "Edited")
        let conflict = try SyncPlanner.plan(chrome: [item], safari: snapshot([namedFolder, wrapper, changed]), state: state, initialSyncConfirmed: true, changeThreshold: 0)
        #expect(conflict.applyRequest == nil && conflict.conflicts.contains { $0.guid == b })
    }

    @Test func emptyAndZeroOperationMigrationsRequireReview() throws {
        let wrapper = safari(c, parent: a, index: 0, kind: .folder, title: "Old", url: nil)
        let state = SyncState(folderUUID: c)
        let empty = try SyncPlanner.plan(chrome: [], safari: snapshot([wrapper]), state: state, initialSyncConfirmed: true, changeThreshold: 99)
        #expect(empty.migratesLegacyFolder && empty.requiresReview)
        #expect(try #require(empty.applyRequest).operations == [WriterOperation(type: .delete, uuid: c)])
        let extra = safari(d, parent: c, index: 0, title: "Extra")
        let noOp = try SyncPlanner.plan(chrome: [], safari: snapshot([wrapper, extra]), state: state, initialSyncConfirmed: true, changeThreshold: 99)
        #expect(noOp.migratesLegacyFolder && noOp.requiresReview && noOp.applyRequest == nil)
        #expect(noOp.proposedState.folderUUID == a)
    }

    @Test func oldEncodedPlanAndRequestStillDecode() throws {
        let request = """
        {"version":1,"action":"apply","expectedRevision":"r","folderUUID":"\(a)","createFolder":true,"ownedUUIDs":[],"operations":[]}
        """
        #expect(try JSONDecoder().decode(ApplyRequest.self, from: Data(request.utf8)).createFolder)
        let oldPlan = """
        {"proposedState":{"entries":{}},"conflicts":[],"changeCount":0,"requiresReview":false}
        """
        let plan = try JSONDecoder().decode(SyncPlan.self, from: Data(oldPlan.utf8))
        #expect(plan.adoptedGUIDs.isEmpty && !plan.migratesLegacyFolder)
    }

    @Test func adoptionMatchesDuplicateChildrenInChromeOrder() throws {
        let parent = folder(g, index: 0, title: "Parent")
        let first = bookmark(b, parent: g, index: 0, title: "Same")
        let second = bookmark(c, parent: g, index: 1, title: "Same")
        let snap = snapshot([safari(d, parent: a, index: 0, kind: .folder, title: "Parent", url: nil), safari(e, parent: d, index: 0, title: "Same")])
        let plan = try SyncPlanner.plan(chrome: [second, first, parent], safari: snap, state: SyncState(), initialSyncConfirmed: true, changeThreshold: 10, makeUUID: { self.f })
        #expect(plan.proposedState.entries[b]?.safariUUID == e)
        #expect(plan.proposedState.entries[c]?.safariUUID == f)
    }



    @Test func exactMatchingDistinguishesUnicodeURLBytes() throws {
        let composed = "https://example.com/café"
        let decomposed = "https://example.com/cafe\u{301}"
        let item = bookmark(b, index: 0, title: "Item", url: composed)
        let local = safari(c, parent: a, index: 0, title: "Item", url: decomposed)
        let initial = try SyncPlanner.plan(chrome: [item], safari: snapshot([local]), state: SyncState(), initialSyncConfirmed: true, changeThreshold: 10, makeUUID: { self.d })
        #expect(initial.adoptedGUIDs.isEmpty && initial.proposedState.entries[b]?.safariUUID == d)
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: c, lastSynced: item)])
        let deletion = try SyncPlanner.plan(chrome: [], safari: snapshot([local]), state: state, initialSyncConfirmed: true, changeThreshold: 10)
        #expect(deletion.applyRequest == nil && !deletion.conflicts.isEmpty)
    }

    @Test func keepingEditedChildPreservesItsDeletedFolder() throws {
        let parent = folder(b, index: 0, title: "Parent")
        let child = bookmark(c, parent: b, index: 0, title: "Original")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: d, lastSynced: parent), c: MappingEntry(safariUUID: e, lastSynced: child)])
        let snap = snapshot([safari(d, parent: a, index: 0, kind: .folder, title: "Parent", url: nil), safari(e, parent: d, index: 0, title: "Edited")])
        let conflict = try SyncPlanner.plan(chrome: [], safari: snap, state: state, initialSyncConfirmed: true, changeThreshold: 10)
        let plan = try SyncPlanner.keepingSafariCopies(chrome: [], safari: snap, state: state, conflicts: conflict.conflicts, changeThreshold: 10)
        #expect(plan.conflicts.isEmpty && plan.applyRequest == nil && plan.proposedState.entries.isEmpty)
    }

    @Test func missingSiblingDoesNotHideAnotherReorder() throws {
        let first = bookmark(b, index: 0, title: "A"), second = bookmark(c, index: 1, title: "B"), third = bookmark(d, index: 2, title: "C")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: e, lastSynced: first), c: MappingEntry(safariUUID: f, lastSynced: second), d: MappingEntry(safariUUID: g, lastSynced: third)])
        let snap = snapshot([safari(g, parent: a, index: 0, title: "C"), safari(f, parent: a, index: 1, title: "B")])
        let plan = try SyncPlanner.plan(chrome: [first, second, third], safari: snap, state: state, initialSyncConfirmed: true, changeThreshold: 10)
        #expect(plan.conflicts.contains { $0.guid == b })
        #expect(plan.conflicts.contains { $0.guid == c || $0.guid == d })
    }

}

extension BookmarkerCoreTests {
    @Test func rotatingFiftyManagedBookmarksNeedsOneMove() throws {
        let ids = (0..<50).map { _ in UUID().uuidString }
        let safariIDs = (0..<50).map { _ in UUID().uuidString }
        let original = ids.enumerated().map { bookmark($0.element, index: $0.offset, title: "\($0.offset)") }
        let entries = Dictionary(uniqueKeysWithValues: original.enumerated().map { ($0.element.guid, MappingEntry(safariUUID: safariIDs[$0.offset], lastSynced: $0.element)) })
        let snapshot = snapshot(original.enumerated().map { safari(safariIDs[$0.offset], parent: a, index: $0.offset, title: $0.element.title) })
        var desired = Array(original.dropFirst()) + [original[0]]
        for index in desired.indices { desired[index].index = index }
        let plan = try SyncPlanner.plan(chrome: desired, safari: snapshot, state: SyncState(folderUUID: a, entries: entries), initialSyncConfirmed: false, changeThreshold: 25)
        #expect(plan.applyRequest?.operations.count == 1)
        #expect(plan.applyRequest?.operations.first?.uuid == safariIDs[0])
        #expect(!plan.requiresReview)
    }

    @Test func keepBothPreservesCurrentDeletedDestination() throws {
        let sourceFolder = folder(b, index: 0, title: "Source")
        let destination = folder(c, index: 1, title: "Destination")
        let child = bookmark(d, parent: b, index: 0, title: "Child")
        let state = SyncState(folderUUID: a, entries: [b: MappingEntry(safariUUID: e, lastSynced: sourceFolder), c: MappingEntry(safariUUID: f, lastSynced: destination), d: MappingEntry(safariUUID: g, lastSynced: child)])
        let snap = snapshot([safari(e, parent: a, index: 0, kind: .folder, title: "Source", url: nil), safari(f, parent: a, index: 1, kind: .folder, title: "Destination", url: nil), safari(g, parent: f, index: 0, title: "Child")])
        let chrome = [sourceFolder, child]
        let conflict = try SyncPlanner.plan(chrome: chrome, safari: snap, state: state, initialSyncConfirmed: true, changeThreshold: 25)
        let resolved = try SyncPlanner.keepingSafariCopies(chrome: chrome, safari: snap, state: state, conflicts: conflict.conflicts, changeThreshold: 25)
        #expect(resolved.conflicts.isEmpty)
        #expect(!(resolved.applyRequest?.operations.contains { $0.type == .delete && $0.uuid == f } ?? false))
    }
}

extension BookmarkerCoreTests {
    @Test func reorderPreservesIndependentItemsAndProducesDesiredManagedOrder() throws {
        let ids = (0..<4).map { _ in UUID().uuidString }
        let safariIDs = (0..<4).map { _ in UUID().uuidString }
        let independent = [UUID().uuidString, UUID().uuidString]
        let original = ids.enumerated().map { bookmark($0.element, index: $0.offset, title: "\($0.offset)") }
        let entries = Dictionary(uniqueKeysWithValues: original.enumerated().map { ($0.element.guid, MappingEntry(safariUUID: safariIDs[$0.offset], lastSynced: $0.element)) })
        var order = [safariIDs[0], independent[0], safariIDs[1], safariIDs[2], independent[1], safariIDs[3]]
        let items = order.enumerated().map { position, id in
            safari(id, parent: a, index: position, title: safariIDs.firstIndex(of: id).map(String.init) ?? "Local")
        }
        let permutation = [2, 0, 3, 1]
        let desired = permutation.enumerated().map { position, index in var item = original[index]; item.index = position; return item }
        let plan = try SyncPlanner.plan(chrome: desired, safari: snapshot(items), state: SyncState(folderUUID: a, entries: entries), initialSyncConfirmed: false, changeThreshold: 25)
        for operation in try #require(plan.applyRequest).operations {
            #expect(operation.type == .move)
            order.removeAll { $0 == operation.uuid }
            order.insert(operation.uuid, at: try #require(operation.index))
        }
        #expect(order.filter { safariIDs.contains($0) } == permutation.map { safariIDs[$0] })
        #expect(order.filter { independent.contains($0) } == independent)
    }
}
