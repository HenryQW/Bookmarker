import Foundation

extension SyncPlanner {
    /// Keep the Safari versions of conflicting items. The next plan creates fresh Chrome copies.
    /// A missing or replaced destination requires restoring the destination first.
    public static func keepingSafariCopies(chrome: [ChromeItem], safari: SafariSnapshot, state: SyncState,
                                          conflicts: [SyncConflict], changeThreshold: Int) throws -> SyncPlan {
        try validateSafari(safari)
        try validateState(state)
        let root = safari.folderUUID
        let legacy = state.folderUUID.flatMap { id in safari.items.first { $0.uuid == id } }
        guard let folder = state.folderUUID, let root, !conflicts.isEmpty,
              folder == root || (legacy?.parentUUID == root && legacy?.kind == .folder) else {
            throw SyncError.invalidSnapshot("Restore the original destination before resolving conflicts.")
        }
        try validateChrome(chrome)
        var released = Set(conflicts.compactMap(\.guid))
        if conflicts.contains(where: { $0.guid == nil }) { released.formUnion(state.entries.keys) }
        let chromeByGUID = Dictionary(uniqueKeysWithValues: chrome.map { ($0.guid, $0) })
        // Preserve a released child with any ancestor Chrome would otherwise delete or move.
        for guid in Array(released) {
            var parent = state.entries[guid]?.lastSynced.parentGUID
            while let id = parent, let entry = state.entries[id] {
                let leavingLegacyRoot = folder != root && entry.lastSynced.parentGUID == nil
                if leavingLegacyRoot || chromeByGUID[id] == nil || chromeByGUID[id]?.parentGUID != entry.lastSynced.parentGUID {
                    released.insert(id)
                }
                parent = entry.lastSynced.parentGUID
            }
        }
        // Safari may have moved the released item under a different managed folder.
        let byUUID = Dictionary(uniqueKeysWithValues: state.entries.map { ($0.value.safariUUID, $0.key) })
        let safariByUUID = Dictionary(uniqueKeysWithValues: safari.items.map { ($0.uuid, $0) })
        for guid in Array(released) {
            var parent = state.entries[guid].flatMap { safariByUUID[$0.safariUUID]?.parentUUID }
            var seen = Set<String>()
            while let uuid = parent, seen.insert(uuid).inserted, let node = safariByUUID[uuid] {
                if let id = byUUID[uuid], let entry = state.entries[id] {
                    let leavingLegacyRoot = folder != root && entry.lastSynced.parentGUID == nil
                    if leavingLegacyRoot || chromeByGUID[id] == nil || chromeByGUID[id]?.parentGUID != entry.lastSynced.parentGUID {
                        released.insert(id)
                    }
                }
                parent = node.parentUUID
            }
        }
        // A released folder and all of its contents remain together in Safari.
        let groups = Dictionary(grouping: state.entries.values, by: { $0.lastSynced.parentGUID })
        var pending = Array(released)
        while let parent = pending.popLast() {
            for entry in groups[parent] ?? [] where released.insert(entry.lastSynced.guid).inserted {
                pending.append(entry.lastSynced.guid)
            }
        }
        var baseline = state
        baseline.entries = state.entries.filter { !released.contains($0.key) }
        for siblings in groups.values {
            let retained = siblings.filter { !released.contains($0.lastSynced.guid) }
            for (index, entry) in retained.sorted(by: { $0.lastSynced.index < $1.lastSynced.index }).enumerated() {
                baseline.entries[entry.lastSynced.guid]?.lastSynced.index = index
            }
        }
        return try plan(chrome: chrome, safari: safari, state: baseline, initialSyncConfirmed: true, changeThreshold: changeThreshold)
    }
}
