import Foundation
import BookmarkerCore

struct PendingTransaction: Codable {
    let beforeRevision: String
    let previous: SyncState
    let proposed: SyncState
    let request: ApplyRequest
    var proposedCleanup: CleanupLibrary? = nil
}

struct StoredState: Codable {
    var committed = SyncState()
    var pending: PendingTransaction?
    // Older state files predate cleanup history.
    var cleanup: CleanupLibrary?
    var library: CleanupLibrary { cleanup ?? CleanupLibrary() }

    mutating func finish(_ transaction: PendingTransaction, applied: Bool) {
        committed = applied ? transaction.proposed : transaction.previous
        if applied, let next = transaction.proposedCleanup { cleanup = next }
        pending = nil
    }
}

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

struct WriterResponse: Decodable {
    let version: Int
    let ok: Bool
    let error: String?
    let revision: String?
    let folderUUID: String?
    let items: [SafariItem]?
    let definitelyUnchanged: Bool?
    let hasPendingChanges: Bool?
    let hasFolderUUID: Bool

    private enum CodingKeys: String, CodingKey { case version, ok, error, revision, folderUUID, items, hasPendingChanges, definitelyUnchanged }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        ok = try values.decode(Bool.self, forKey: .ok)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        revision = try values.decodeIfPresent(String.self, forKey: .revision)
        hasFolderUUID = values.contains(.folderUUID)
        folderUUID = try values.decodeIfPresent(String.self, forKey: .folderUUID)
        hasPendingChanges = try values.decodeIfPresent(Bool.self, forKey: .hasPendingChanges)
        definitelyUnchanged = try values.decodeIfPresent(Bool.self, forKey: .definitelyUnchanged)
        items = try values.decodeIfPresent([SafariItem].self, forKey: .items)
    }
}

struct WriterRefusal: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Writer {
    let executable: URL
    // The child holds the same flock through stderr, even if the app crashes.
    let lockFD: Int32

    func send<T: Encodable>(_ request: T) throws -> WriterResponse {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AppError.message("The bundled bookmark writer is missing. Rebuild the app.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AppError.message("Cannot create private writer output files.")
        }
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }
        let process = Process()
        process.executableURL = executable
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = FileHandle(fileDescriptor: lockFD, closeOnDealloc: false)
        let data = try JSONEncoder().encode(request)
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        let responseData = try Data(contentsOf: output)
        let response: WriterResponse
        do { response = try JSONDecoder().decode(WriterResponse.self, from: responseData) }
        catch {
            throw AppError.message("The bookmark writer returned an invalid response. Review the pending transaction before retrying.")
        }
        if response.version == 1, !response.ok, response.definitelyUnchanged == true, process.terminationReason == .exit, process.terminationStatus == 1 {
            throw WriterRefusal(message: response.error ?? "The bookmarks changed. Check again.")
        }
        guard response.version == 1, response.ok, process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw AppError.message(response.error ?? "The bookmark writer failed. Review the pending transaction before retrying.")
        }
        return response
    }

    func snapshot() throws -> SafariSnapshot {
        let response = try send(SnapshotRequest())
        guard let revision = response.revision, !revision.isEmpty, response.hasFolderUUID, let items = response.items else {
            throw AppError.message("The bookmark writer returned an incomplete snapshot.")
        }
        return SafariSnapshot(revision: revision, folderUUID: response.folderUUID, items: items, hasPendingChanges: response.hasPendingChanges ?? false)
    }
}

private struct SnapshotRequest: Encodable {
    let version = 1
    let action = "snapshot"
}

struct StateStore {
    let file: URL
    func load() throws -> StoredState {
        do { return try JSONDecoder().decode(StoredState.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return StoredState() }
        catch { throw AppError.message("Cannot read saved sync state: \(error.localizedDescription). Restore the state file before syncing.") }
    }
    func save(_ state: StoredState) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(state)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum RecoveryMatch: Equatable {
    case unchanged, matchesProposed, ambiguous
}

func recoveryMatch(_ pending: PendingTransaction, snapshot: SafariSnapshot) -> RecoveryMatch {
    if snapshot.revision == pending.beforeRevision { return .unchanged }
    let removed = Set(pending.request.operations.filter { $0.type == .delete }.map(\.uuid))
    guard removed.isDisjoint(with: snapshot.items.map(\.uuid)) else { return .ambiguous }
    do {
        var target = snapshot
        if let wrapper = pending.proposed.folderUUID, wrapper != snapshot.folderUUID {
            // The old writer reported only the descendants of its wrapper. Reconstruct that view
            // when reconciling a transaction from before the direct Favorites layout.
            guard let node = snapshot.items.first(where: { $0.uuid == wrapper }), node.kind == .folder,
                  node.parentUUID == snapshot.folderUUID else { return .ambiguous }
            let children = Dictionary(grouping: snapshot.items, by: \.parentUUID)
            var descendants = [SafariItem](), pendingIDs = [wrapper], visited = Set<String>()
            while let id = pendingIDs.popLast() {
                guard visited.insert(id).inserted else { return .ambiguous }
                let nested = children[id] ?? []
                descendants += nested
                pendingIDs += nested.filter { $0.kind == .folder }.map(\.uuid)
            }
            target = SafariSnapshot(revision: snapshot.revision, folderUUID: wrapper, items: descendants)
        }
        let plan = try SyncPlanner.plan(chrome: pending.proposed.entries.values.map(\.lastSynced), safari: target,
                                       state: pending.proposed, initialSyncConfirmed: false, changeThreshold: 0)
        return plan.conflicts.isEmpty && plan.applyRequest == nil ? .matchesProposed : .ambiguous
    } catch { return .ambiguous }
}
