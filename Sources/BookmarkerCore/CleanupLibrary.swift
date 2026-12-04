import Foundation

/// Persistent, in-memory cleanup decisions. The caller owns storage and recovery.
public struct CleanupLibrary: Codable, Equatable, Sendable {
    public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let date: Date
    }

    public enum Error: LocalizedError, Equatable {
        case invalidItems(String)
        case unknownBatch
        case unsafeUndo

        public var errorDescription: String? {
            switch self {
            case .invalidItems(let reason): return reason
            case .unknownBatch: return "This cleanup batch is no longer in History."
            case .unsafeUndo: return "A later cleanup depends on this batch. Review the later batch for undo first."
            }
        }
    }

    private struct Change: Codable, Equatable, Sendable {
        var before: ChromeItem?
        var after: ChromeItem?
        // Nil denotes an older record whose purpose is unknown.
        var duplicateSurvivors: [ChromeItem]? = nil
    }
    private struct Batch: Codable, Equatable, Sendable {
        var entry: HistoryEntry
        var changes: [Change]
        var beforePaths: [String: String]? = nil
        var afterPaths: [String: String]? = nil

        var visibleChanges: [Change] {
            var outgoing: [String?: [Int]] = [:]
            var incoming: [String?: [Int]] = [:]
            for change in changes {
                if let before = change.before, change.after == nil || change.after?.parentGUID != before.parentGUID {
                    outgoing[before.parentGUID, default: []].append(before.index)
                }
                if let after = change.after, change.before == nil || change.before?.parentGUID != after.parentGUID {
                    incoming[after.parentGUID, default: []].append(after.index)
                }
            }
            for parent in outgoing.keys { outgoing[parent]!.sort() }
            for parent in incoming.keys { incoming[parent]!.sort() }

            func count(_ positions: [Int], before index: Int, inclusive: Bool = false) -> Int {
                var low = 0, high = positions.count
                while low < high {
                    let middle = low + (high - low) / 2
                    if positions[middle] < index || (inclusive && positions[middle] == index) { low = middle + 1 }
                    else { high = middle }
                }
                return low
            }
            return changes.filter { change in
                guard let before = change.before, let after = change.after else { return true }
                var withoutIndex = before
                withoutIndex.index = after.index
                guard withoutIndex == after else { return true }

                // Compare ranks after removing departures and arrivals from each sibling list.
                let oldRank = before.index - count(outgoing[before.parentGUID] ?? [], before: before.index)
                let newRank = after.index - count(incoming[after.parentGUID] ?? [], before: after.index, inclusive: true)
                return oldRank != newRank
            }
        }
    }
    private var batches: [Batch] = []
    public var history: [HistoryEntry] { batches.map(\.entry) }

    public var historyWithCounts: [(entry: HistoryEntry, count: Int)] {
        batches.map { ($0.entry, $0.visibleChanges.count) }
    }

    public init() {}

    public static func stripTracking(_ url: String) -> String {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host != nil, let query = components.percentEncodedQuery else { return url }
        let parts = query.split(separator: "&", omittingEmptySubsequences: false)
        let names = parts.map { part -> String in
            let raw = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return (raw.removingPercentEncoding ?? raw).lowercased()
        }
        let sensitive = ["sign", "sig", "token", "auth", "key", "credential", "expires", "expiry", "policy", "hmac", "hash", "secret", "session", "jwt", "oauth", "saml", "assertion", "ticket", "state", "code", "x-amz-", "x-goog-", "x-ms-"]
        let sensitiveNames: Set<String> = ["exp", "se", "sp", "st", "mac"]
        guard !names.contains(where: { name in sensitiveNames.contains(name) || sensitive.contains(where: { name.contains($0) }) }) else { return url }
        let tracking: Set<String> = ["fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid", "igshid", "yclid"]
        let kept = zip(parts, names).filter { !($0.1.hasPrefix("utm_") || tracking.contains($0.1)) }.map { String($0.0) }
        guard kept.count != parts.count else { return url }
        // Work on the original string to avoid normalizing escapes, ports, or fragments.
        guard let question = url.firstIndex(of: "?"), url[..<question].firstIndex(of: "#") == nil else { return url }
        let fragment = url[question...].firstIndex(of: "#").map { String(url[$0...]) } ?? ""
        return String(url[..<question]) + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + fragment
    }

    /// Applies recorded decisions to a fresh Chrome snapshot without changing it.
    public func effective(_ raw: [ChromeItem]) throws -> [ChromeItem] {
        try Self.validate(raw)
        var items = raw
        for batch in batches { items = try Self.apply(batch, to: items) }
        return items
    }

    /// Records only fields that differ. New items retain the GUID supplied by the caller.
    public mutating func record(before: [ChromeItem], after: [ChromeItem], name: String) throws {
        try Self.validate(before)
        try Self.validate(after)
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.guid, $0) })
        let new = Dictionary(uniqueKeysWithValues: after.map { ($0.guid, $0) })
        let removedKeys = Set(before.compactMap { item -> String? in
            guard new[item.guid] == nil, let url = item.url else { return nil }
            return Self.stripTracking(url)
        })
        var retainedByAddress = [String: [ChromeItem]]()
        if !removedKeys.isEmpty {
            for item in before where new[item.guid] != nil {
                guard let url = item.url else { continue }
                let key = Self.stripTracking(url)
                if removedKeys.contains(key) { retainedByAddress[key, default: []].append(item) }
            }
        }
        let ids = Set(old.keys).union(new.keys).sorted()
        let changes = ids.compactMap { id -> Change? in
            guard old[id] != new[id] else { return nil }
            let removed = old[id]
            let survivors: [ChromeItem]? = removed.flatMap { item in
                guard new[id] == nil, item.kind == .bookmark, let url = item.url else { return nil }
                return retainedByAddress[Self.stripTracking(url)] ?? []
            }
            return Change(before: old[id], after: new[id], duplicateSurvivors: survivors)
        }
        guard !changes.isEmpty else { return }
        func paths(_ items: [ChromeItem]) -> [String: String] {
            let nodes = Dictionary(uniqueKeysWithValues: items.map { ($0.guid, $0) })
            return Dictionary(uniqueKeysWithValues: items.filter { old[$0.guid] != new[$0.guid] }.map { item in
                var names = [String](), parent = item.parentGUID
                while let id = parent, let folder = nodes[id] { names.append(folder.title); parent = folder.parentGUID }
                return (item.guid, (["Safari Favorites"] + names.reversed()).joined(separator: " / "))
            })
        }
        batches.append(Batch(entry: HistoryEntry(id: UUID(), name: name, date: Date()), changes: changes,
                             beforePaths: paths(before), afterPaths: paths(after)))
    }

    /// Removes one batch and rebases later field changes against the current source.
    /// Throws without changing the library when a structural dependency is unsafe.
    public mutating func undo(id: UUID, raw: [ChromeItem]) throws {
        guard let position = batches.firstIndex(where: { $0.entry.id == id }) else { throw Error.unknownBatch }
        try Self.validate(raw)
        var prior = raw
        for batch in batches.prefix(position) { prior = try Self.apply(batch, to: prior) }
        var replacement = batches
        replacement.remove(at: position)
        if position == batches.count - 1 {
            batches = replacement
            return
        }
        var old = try Self.apply(batches[position], to: prior)
        var next = prior
        var removed: [String: Change] = [:]
        for change in batches[position].changes {
            guard let item = change.before ?? change.after, removed[item.guid] == nil else {
                throw Error.invalidItems("Invalid batch changes")
            }
            removed[item.guid] = change
        }
        for index in position..<replacement.count {
            let original = replacement[index]
            let oldByID = Dictionary(uniqueKeysWithValues: old.map { ($0.guid, $0) })
            let newByID = Dictionary(uniqueKeysWithValues: next.map { ($0.guid, $0) })
            for changeIndex in replacement[index].changes.indices {
                var change = replacement[index].changes[changeIndex]
                guard var before = change.before, let after = change.after else {
                    guard let guid = (change.before ?? change.after)?.guid else {
                        throw Error.invalidItems("Empty change")
                    }
                    if oldByID[guid] != newByID[guid] { throw Error.unsafeUndo }
                    continue
                }
                if oldByID[before.guid] == nil && newByID[before.guid] == nil {
                    if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after {
                        if before.kind != after.kind && a.kind != b.kind && before.kind == b.kind { before.kind = a.kind }
                        if before.title != after.title && a.title != b.title && before.title == b.title { before.title = a.title }
                        if before.url != after.url && a.url != b.url && before.url == b.url { before.url = a.url }
                        if before.parentGUID != after.parentGUID && a.parentGUID != b.parentGUID && before.parentGUID == b.parentGUID { before.parentGUID = a.parentGUID }
                        if before.index != after.index && a.index != b.index && before.index == b.index { before.index = a.index }
                        change.before = before
                        replacement[index].changes[changeIndex] = change
                    }
                    continue
                }
                guard let was = oldByID[before.guid], let now = newByID[before.guid] else { throw Error.unsafeUndo }
                if before.kind != after.kind {
                    if was.kind == before.kind { before.kind = now.kind }
                    else if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after,
                            a.kind != b.kind && before.kind == b.kind { before.kind = a.kind }
                }
                if before.title != after.title {
                    if was.title == before.title { before.title = now.title }
                    else if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after,
                            a.title != b.title && before.title == b.title { before.title = a.title }
                }
                if before.url != after.url {
                    if was.url == before.url { before.url = now.url }
                    else if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after,
                            a.url != b.url && before.url == b.url { before.url = a.url }
                }
                if before.parentGUID != after.parentGUID {
                    if was.parentGUID == before.parentGUID { before.parentGUID = now.parentGUID }
                    else if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after,
                            a.parentGUID != b.parentGUID && before.parentGUID == b.parentGUID { before.parentGUID = a.parentGUID }
                }
                if before.index != after.index {
                    if was.index == before.index { before.index = now.index }
                    else if let earlier = removed[before.guid], let a = earlier.before, let b = earlier.after,
                            a.index != b.index && before.index == b.index { before.index = a.index }
                }
                change.before = before
                replacement[index].changes[changeIndex] = change
            }
            old = try Self.apply(original, to: old)
            do { next = try Self.apply(replacement[index], to: next) }
            catch { throw Error.unsafeUndo }
        }
        batches = replacement
    }

    private static func apply(_ batch: Batch, to input: [ChromeItem]) throws -> [ChromeItem] {
        let original = Dictionary(uniqueKeysWithValues: input.map { ($0.guid, $0) })
        var items = original
        var order = input.map(\.guid)
        let addedFolders = Set(batch.changes.compactMap { change in
            change.before == nil && change.after?.kind == .folder ? change.after?.guid : nil
        })
        let exclusions = Set(batch.changes.compactMap { $0.after == nil ? $0.before?.guid : nil })
        let needsLegacyLookup = batch.changes.contains { $0.after == nil && $0.before?.kind == .bookmark && $0.duplicateSurvivors == nil }
        let legacyAddresses = needsLegacyLookup ? Set(input.compactMap { item in
            exclusions.contains(item.guid) ? nil : item.url.map(stripTracking)
        }) : []
        var positioned = Set<String>()
        var changedIDs = Set<String>()
        for change in batch.changes {
            guard let guid = (change.before ?? change.after)?.guid, changedIDs.insert(guid).inserted,
                  change.before == nil || change.after == nil || change.before?.guid == change.after?.guid else {
                throw Error.invalidItems("Invalid batch changes")
            }
            switch (change.before, change.after) {
            case (nil, let after?):
                guard items[after.guid] == nil else { throw Error.invalidItems("Synthetic GUID collides with source") }
                items[after.guid] = after
                order.append(after.guid)
                positioned.insert(after.guid)
            case (let before?, nil):
                guard let current = items[before.guid] else { continue }
                // An edited or moved source item is no longer the item the user removed.
                let survivorIsPresent: Bool
                if let survivors = change.duplicateSurvivors {
                    survivorIsPresent = survivors.isEmpty || survivors.contains { survivor in
                        guard let actual = original[survivor.guid] else { return false }
                        return actual.kind == .bookmark && actual.url.map(stripTracking) == survivor.url.map(stripTracking)
                    }
                } else if before.kind == .bookmark {
                    // Old records did not identify retained duplicates. Do not hide the last copy.
                    survivorIsPresent = before.url.map { legacyAddresses.contains(stripTracking($0)) } ?? false
                } else { survivorIsPresent = true }
                if survivorIsPresent && current.kind == before.kind && current.title == before.title && current.url == before.url && current.parentGUID == before.parentGUID {
                    items.removeValue(forKey: before.guid)
                }
            case (let before?, let after?):
                guard var current = items[before.guid] else { continue }
                if before.kind != after.kind && current.kind == before.kind { current.kind = after.kind }
                if before.title != after.title && current.title == before.title { current.title = after.title }
                if before.url != after.url && current.url == before.url { current.url = after.url }
                let destinationExists = after.parentGUID.map { items[$0]?.kind == .folder || addedFolders.contains($0) } ?? true
                if before.parentGUID != after.parentGUID && current.parentGUID == before.parentGUID && destinationExists {
                    current.parentGUID = after.parentGUID
                    positioned.insert(before.guid)
                }
                if current.parentGUID == after.parentGUID && before.index != after.index && current.index == before.index {
                    current.index = after.index
                    positioned.insert(before.guid)
                }
                items[before.guid] = current
            case (nil, nil): throw Error.invalidItems("Empty change")
            }
        }
        // Explicit placements win ties with newly inserted source siblings.
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var result = order.compactMap { items[$0] }
        let groups = Dictionary(grouping: result, by: \.parentGUID)
        for group in groups.values {
            let sorted = group.sorted {
                if $0.index != $1.index { return $0.index < $1.index }
                if positioned.contains($0.guid) != positioned.contains($1.guid) { return positioned.contains($0.guid) }
                return rank[$0.guid]! < rank[$1.guid]!
            }
            for (index, item) in sorted.enumerated() { items[item.guid]!.index = index }
        }
        result = order.compactMap { items[$0] }
        try validate(result)
        return result
    }

    private static func validate(_ items: [ChromeItem]) throws {
        do { try SyncPlanner.validateChrome(items) }
        catch SyncError.invalidChrome(let reason) { throw Error.invalidItems(reason) }
    }
}

extension CleanupLibrary {
    public func changes(for id: UUID) -> [(before: ChromeItem?, after: ChromeItem?)] {
        batches.first { $0.entry.id == id }?.visibleChanges.map { ($0.before, $0.after) } ?? []
    }
}

extension CleanupLibrary {
    public func paths(for id: UUID, guid: String) -> (before: String?, after: String?) {
        guard let batch = batches.first(where: { $0.entry.id == id }) else { return (nil, nil) }
        return (batch.beforePaths?[guid], batch.afterPaths?[guid])
    }
}
