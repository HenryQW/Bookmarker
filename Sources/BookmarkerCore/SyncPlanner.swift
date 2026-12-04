import Foundation

public enum SyncPlanner {
    public static func plan(
        chrome: [ChromeItem], safari: SafariSnapshot, state: SyncState,
        initialSyncConfirmed: Bool, changeThreshold: Int,
        makeUUID: () -> String = { UUID().uuidString }
    ) throws -> SyncPlan {
        guard changeThreshold >= 0 else { throw SyncError.invalidThreshold }
        try validateChrome(chrome)
        try validateSafari(safari)
        try validateState(state)
        let initial = state.folderUUID == nil
        if initial && !initialSyncConfirmed { throw SyncError.initialSyncNotConfirmed }
        guard let folderUUID = safari.folderUUID else { throw SyncError.invalidSnapshot("Missing Favorites UUID") }
        let migratesLegacyFolder = !initial && state.folderUUID != folderUUID
        var conflicts: [SyncConflict] = []
        func conflict(_ guid: String?, _ reason: String) { conflicts.append(SyncConflict(guid: guid, reason: reason)) }

        let chromeByGUID = Dictionary(uniqueKeysWithValues: chrome.map { ($0.guid, $0) })
        let oldByGUID = state.entries
        let safariByUUID = Dictionary(uniqueKeysWithValues: safari.items.map { ($0.uuid, $0) })
        if migratesLegacyFolder {
            if let legacy = state.folderUUID.flatMap({ safariByUUID[$0] }), legacy.parentUUID == folderUUID, legacy.kind == .folder {
                // The stored UUID, rather than a folder name, identifies the former destination.
            } else {
                conflict(nil, "The legacy destination folder is missing or changed")
            }
        }
        var managedUUIDs = Set(oldByGUID.values.map(\.safariUUID))
        for (guid, entry) in oldByGUID.sorted(by: { $0.key < $1.key }) {
            guard let item = safariByUUID[entry.safariUUID] else {
                conflict(guid, "Mapped Safari item is missing")
                continue
            }
            let previous = entry.lastSynced
            let expectedParent = previous.parentGUID.flatMap { oldByGUID[$0]?.safariUUID } ?? state.folderUUID
            if item.parentUUID != expectedParent || item.kind != previous.kind || !sameText(item.title, previous.title) || !sameText(item.url, previous.url) {
                conflict(guid, "Mapped Safari item was changed or moved")
            }
            if let next = chromeByGUID[guid], next.kind != previous.kind {
                conflict(guid, "A mapped item changed kind")
            }
        }
        // Compare owned order only; unmanaged insertions may shift absolute indexes.
        let oldGroups = Dictionary(grouping: oldByGUID.values, by: { $0.lastSynced.parentGUID ?? "" })
        for group in oldGroups.values {
            let expected = group.sorted { $0.lastSynced.index < $1.lastSynced.index }.map(\.safariUUID).filter { safariByUUID[$0] != nil }
            let actual = expected.compactMap { safariByUUID[$0] }.sorted { $0.index < $1.index }.map(\.uuid)
            if actual != expected {
                let moved = Set(actual.difference(from: expected).compactMap { change -> String? in
                    if case .insert(_, let id, _) = change { return id }; return nil
                })
                for entry in group where moved.contains(entry.safariUUID) {
                    conflict(entry.lastSynced.guid, "Mapped Safari item was reordered")
                }
            }
        }

        var children: [String: [String]] = [:]
        for item in safari.items.sorted(by: { $0.index < $1.index }) { children[item.parentUUID, default: []].append(item.uuid) }
        func hasUnmanaged(_ uuid: String) -> Bool {
            for child in children[uuid, default: []] {
                if !managedUUIDs.contains(child) || hasUnmanaged(child) { return true }
            }
            return false
        }
        for (guid, entry) in oldByGUID where entry.lastSynced.kind == .folder && hasUnmanaged(entry.safariUUID) {
            guard let next = chromeByGUID[guid] else {
                conflict(guid, "A deleted folder contains unmanaged Safari items")
                continue
            }
            if next.parentGUID != entry.lastSynced.parentGUID || (migratesLegacyFolder && next.parentGUID == nil) {
                conflict(guid, "A moved folder contains unmanaged Safari items")
            }
        }
        if !conflicts.isEmpty {
            return SyncPlan(applyRequest: nil, proposedState: state, conflicts: conflicts, changeCount: 0, requiresReview: true, migratesLegacyFolder: migratesLegacyFolder)
        }

        var allocated = Set(safari.items.map(\.uuid))
        if let folder = safari.folderUUID { allocated.insert(folder) }
        func freshUUID() throws -> String {
            let id = makeUUID()
            guard validUUID(id), allocated.insert(id).inserted else { throw SyncError.invalidGeneratedUUID }
            return id
        }
        var entries = oldByGUID
        var adoptedGUIDs: [String] = []
        var operations: [WriterOperation] = []
        var current = safariByUUID
        func destination(_ item: ChromeItem) -> String {
            item.parentGUID.flatMap { entries[$0]?.safariUUID } ?? folderUUID
        }
        func insert(_ uuid: String, parent: String, index: Int) {
            children[parent, default: []].insert(uuid, at: index)
        }
        func remove(_ uuid: String, parent: String) {
            children[parent]?.removeAll { $0 == uuid }
        }
        func isDescendant(_ possibleDescendant: String, of ancestor: String) -> Bool {
            var cursor = possibleDescendant
            while let node = current[cursor] {
                if cursor == ancestor { return true }
                cursor = node.parentUUID
            }
            return cursor == ancestor
        }
        // Create parents first, then move existing items when their target is reachable.
        let matches = initial ? initialMatches(chrome: chrome, safari: safari, root: folderUUID) : [:]
        var pending = chrome
        while !pending.isEmpty {
            var nextPending: [ChromeItem] = []
            var progressed = false
            for item in pending {
                if let parentGUID = item.parentGUID, entries[parentGUID] == nil { nextPending.append(item); continue }
                let parent = destination(item)
                if parent != folderUUID && current[parent] == nil { nextPending.append(item); continue }
                if entries[item.guid] == nil {
                    let match = matches[item.guid]
                    let uuid = try match ?? freshUUID()
                    entries[item.guid] = MappingEntry(safariUUID: uuid, lastSynced: item)
                    managedUUIDs.insert(uuid)
                    if match != nil { adoptedGUIDs.append(item.guid) }
                }
                let uuid = entries[item.guid]!.safariUUID
                if let existing = current[uuid] {
                    if existing.parentUUID != parent {
                        if isDescendant(parent, of: uuid) { nextPending.append(item); continue }
                        let index = children[parent, default: []].count
                        operations.append(WriterOperation(type: .move, uuid: uuid, parentUUID: parent, index: index))
                        remove(uuid, parent: existing.parentUUID)
                        insert(uuid, parent: parent, index: index)
                        current[uuid]!.parentUUID = parent
                    }
                    if !sameText(existing.title, item.title) || !sameText(existing.url, item.url) {
                        operations.append(WriterOperation(type: .update, uuid: uuid, title: item.title, url: item.url))
                        current[uuid]!.title = item.title
                        current[uuid]!.url = item.url
                    }
                } else {
                    let index = children[parent, default: []].count
                    operations.append(WriterOperation(type: .create, uuid: uuid, parentUUID: parent, index: index, kind: item.kind, title: item.title, url: item.url))
                    insert(uuid, parent: parent, index: index)
                    current[uuid] = SafariItem(uuid: uuid, parentUUID: parent, index: index, kind: item.kind, title: item.title, url: item.url)
                }
                progressed = true
            }
            guard progressed else { throw SyncError.invalidChrome("Cannot order bookmark moves") }
            pending = nextPending
        }
        // Remove deleted children before their parents, after moving retained children out.
        var deleted = Set(oldByGUID.keys.filter { chromeByGUID[$0] == nil }.map { oldByGUID[$0]!.safariUUID })
        while !deleted.isEmpty {
            let leaves = deleted.filter { children[$0, default: []].isEmpty }.sorted()
            guard !leaves.isEmpty else { throw SyncError.invalidState("Cannot safely delete nonempty folder") }
            for uuid in leaves {
                operations.append(WriterOperation(type: .delete, uuid: uuid))
                remove(uuid, parent: current[uuid]!.parentUUID)
                current.removeValue(forKey: uuid)
                deleted.remove(uuid)
            }
        }
        // Delete only the verified legacy folder, and only after its owned contents have moved.
        var deleteLegacy = false
        if migratesLegacyFolder, let legacy = state.folderUUID, children[legacy, default: []].isEmpty {
            operations.append(WriterOperation(type: .delete, uuid: legacy))
            remove(legacy, parent: folderUUID)
            current.removeValue(forKey: legacy)
            deleteLegacy = true
        }
        // Reorder managed siblings while keeping unmanaged siblings in their relative order.
        let groups = Dictionary(grouping: chrome, by: { destination($0) })
        let changed = Set(operations.map(\.uuid))
        for parent in groups.keys.sorted() {
            let desired = groups[parent]!.sorted { $0.index < $1.index }.map { entries[$0.guid]!.safariUUID }
            let desiredSet = Set(desired)
            let managed = children[parent, default: []].filter(desiredSet.contains)
            guard desired != managed else { continue }
            let positions = Dictionary(uniqueKeysWithValues: desired.enumerated().map { ($0.element, $0.offset) })
            // Keep a longest increasing subsequence of the current managed order.
            var tree = Array(repeating: -1, count: managed.count + 1)
            var lengths = Array(repeating: 0, count: managed.count)
            var scores = Array(repeating: 0, count: managed.count)
            var previous = Array(repeating: -1, count: managed.count)
            func better(_ lhs: Int, _ rhs: Int) -> Int {
                if lhs < 0 { return rhs }; if rhs < 0 { return lhs }
                if lengths[lhs] != lengths[rhs] { return lengths[lhs] > lengths[rhs] ? lhs : rhs }
                return scores[lhs] >= scores[rhs] ? lhs : rhs
            }
            for (index, uuid) in managed.enumerated() {
                var query = positions[uuid]!
                var best = -1
                while query > 0 { best = better(best, tree[query]); query -= query & -query }
                previous[index] = best
                lengths[index] = (best < 0 ? 0 : lengths[best]) + 1
                scores[index] = (best < 0 ? 0 : scores[best]) + (changed.contains(uuid) ? 0 : 1)
                var update = positions[uuid]! + 1
                while update < tree.count { tree[update] = better(tree[update], index); update += update & -update }
            }
            var cursor = -1, query = managed.count
            while query > 0 { cursor = better(cursor, tree[query]); query -= query & -query }
            var kept = Set<String>()
            while cursor >= 0 { kept.insert(managed[cursor]); cursor = previous[cursor] }
            for position in desired.indices.reversed() where !kept.contains(desired[position]) {
                let uuid = desired[position]
                remove(uuid, parent: parent)
                let index = position + 1 < desired.count
                    ? children[parent]!.firstIndex(of: desired[position + 1])! : children[parent, default: []].count
                operations.append(WriterOperation(type: .move, uuid: uuid, parentUUID: parent, index: index))
                insert(uuid, parent: parent, index: index)
            }
        }
        let proposed = SyncState(folderUUID: folderUUID, entries: Dictionary(uniqueKeysWithValues: chrome.map {
            ($0.guid, MappingEntry(safariUUID: entries[$0.guid]!.safariUUID, lastSynced: $0))
        }))
        let count = Set(operations.map(\.uuid)).count
        let request = operations.isEmpty ? nil : ApplyRequest(
            version: 1, action: "apply", expectedRevision: safari.revision, folderUUID: folderUUID,
            createFolder: false, ownedUUIDs: Array(Set(entries.values.map(\.safariUUID)).union(deleteLegacy ? [state.folderUUID!] : [])).sorted(), operations: operations
        )
        return SyncPlan(applyRequest: request, proposedState: proposed, conflicts: [], changeCount: count,
                        requiresReview: count > changeThreshold || !adoptedGUIDs.isEmpty || migratesLegacyFolder,
                        adoptedGUIDs: adoptedGUIDs, migratesLegacyFolder: migratesLegacyFolder)
    }

    private static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (left?, right?): return left.utf8.elementsEqual(right.utf8)
        default: return false
        }
    }

    private static func validUUID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString == value }

    public static func validateChrome(_ items: [ChromeItem]) throws {
        var ids = Set<String>()
        for item in items {
            guard validUUID(item.guid), ids.insert(item.guid).inserted, item.index >= 0,
                  (item.kind == .folder && item.url == nil) || (item.kind == .bookmark && !(item.url ?? "").isEmpty) else {
                throw SyncError.invalidChrome("Invalid or duplicate Chrome item")
            }
        }
        let nodes = Dictionary(uniqueKeysWithValues: items.map { ($0.guid, $0) })
        for item in items {
            var seen = Set<String>([item.guid])
            var parent = item.parentGUID
            while let id = parent {
                guard seen.insert(id).inserted, let node = nodes[id], node.kind == .folder else {
                    throw SyncError.invalidChrome("Invalid Chrome parent or cycle")
                }
                parent = node.parentGUID
            }
        }
        for group in Dictionary(grouping: items, by: { $0.parentGUID ?? "" }).values {
            guard group.map(\.index).sorted() == Array(0..<group.count) else { throw SyncError.invalidChrome("Invalid sibling indexes") }
        }
    }

    static func validateSafari(_ snapshot: SafariSnapshot) throws {
        guard !snapshot.revision.isEmpty else { throw SyncError.invalidSnapshot("Missing revision") }
        guard let folder = snapshot.folderUUID else { throw SyncError.invalidSnapshot("Missing Favorites UUID") }
        guard validUUID(folder) else { throw SyncError.invalidSnapshot("Invalid folder UUID") }
        var ids: Set<String> = [folder]
        for item in snapshot.items {
            guard validUUID(item.uuid), ids.insert(item.uuid).inserted, item.index >= 0,
                  (item.kind == .folder && item.url == nil) || (item.kind == .bookmark && !(item.url ?? "").isEmpty) else {
                throw SyncError.invalidSnapshot("Invalid or duplicate Safari item")
            }
        }
        let nodes = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.uuid, $0) })
        for item in snapshot.items {
            var seen: Set<String> = [item.uuid]
            var parent = item.parentUUID
            while parent != folder {
                guard seen.insert(parent).inserted, let node = nodes[parent], node.kind == .folder else {
                    throw SyncError.invalidSnapshot("Invalid Safari parent or cycle")
                }
                parent = node.parentUUID
            }
        }
        for group in Dictionary(grouping: snapshot.items, by: \.parentUUID).values {
            guard group.map(\.index).sorted() == Array(0..<group.count) else { throw SyncError.invalidSnapshot("Invalid sibling indexes") }
        }
    }

    static func validateState(_ state: SyncState) throws {
        guard state.folderUUID.map(validUUID) ?? state.entries.isEmpty else { throw SyncError.invalidState("Invalid destination UUID") }
        guard Set(state.entries.values.map(\.safariUUID)).count == state.entries.count,
              state.entries.values.allSatisfy({ validUUID($0.safariUUID) && $0.safariUUID != state.folderUUID }),
              state.entries.allSatisfy({ $0.key == $0.value.lastSynced.guid }) else {
            throw SyncError.invalidState("Invalid mapping")
        }
        do { try validateChrome(state.entries.values.map(\.lastSynced)) }
        catch { throw SyncError.invalidState("Invalid mapping baseline") }
    }
}
