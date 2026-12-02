import Foundation

public enum BookmarkKind: String, Codable, Sendable {
    case bookmark, folder
}

public struct ChromeItem: Codable, Equatable, Sendable {
    public var guid: String
    public var parentGUID: String?
    public var index: Int
    public var kind: BookmarkKind
    public var title: String
    public var url: String?

    public init(guid: String, parentGUID: String?, index: Int, kind: BookmarkKind, title: String, url: String?) {
        self.guid = guid
        self.parentGUID = parentGUID
        self.index = index
        self.kind = kind
        self.title = title
        self.url = url
    }
}

public struct SafariItem: Codable, Equatable, Sendable {
    public var uuid: String
    public var parentUUID: String
    public var index: Int
    public var kind: BookmarkKind
    public var title: String
    public var url: String?

    public init(uuid: String, parentUUID: String, index: Int, kind: BookmarkKind, title: String, url: String?) {
        self.uuid = uuid
        self.parentUUID = parentUUID
        self.index = index
        self.kind = kind
        self.title = title
        self.url = url
    }
}

public struct SafariSnapshot: Codable, Equatable, Sendable {
    public var revision: String
    public var folderUUID: String?
    public var items: [SafariItem]

    public var hasPendingChanges: Bool

    public init(revision: String, folderUUID: String?, items: [SafariItem], hasPendingChanges: Bool = false) {
        self.hasPendingChanges = hasPendingChanges
        self.revision = revision
        self.folderUUID = folderUUID
        self.items = items
    }
}

public struct MappingEntry: Codable, Equatable, Sendable {
    public var safariUUID: String
    public var lastSynced: ChromeItem

    public init(safariUUID: String, lastSynced: ChromeItem) {
        self.safariUUID = safariUUID
        self.lastSynced = lastSynced
    }
}

public struct SyncState: Codable, Equatable, Sendable {
    public var folderUUID: String?
    public var entries: [String: MappingEntry]

    public init(folderUUID: String? = nil, entries: [String: MappingEntry] = [:]) {
        self.folderUUID = folderUUID
        self.entries = entries
    }
}

public struct WriterOperation: Codable, Equatable, Sendable {
    public enum OperationType: String, Codable, Sendable { case create, update, move, delete }
    public var type: OperationType
    public var uuid: String
    public var parentUUID: String?
    public var index: Int?
    public var kind: BookmarkKind?
    public var title: String?
    public var url: String?

    public init(type: OperationType, uuid: String, parentUUID: String? = nil, index: Int? = nil, kind: BookmarkKind? = nil, title: String? = nil, url: String? = nil) {
        self.type = type
        self.uuid = uuid
        self.parentUUID = parentUUID
        self.index = index
        self.kind = kind
        self.title = title
        self.url = url
    }

    private enum CodingKeys: String, CodingKey { case type, uuid, parentUUID, index, kind, title, url }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(uuid, forKey: .uuid)
        try container.encodeIfPresent(parentUUID, forKey: .parentUUID)
        try container.encodeIfPresent(index, forKey: .index)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(title, forKey: .title)
        if type == .create || type == .update {
            try container.encode(url, forKey: .url)
        }
    }
}

public struct ApplyRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let action: String
    public let expectedRevision: String
    public let folderUUID: String
    public let createFolder: Bool
    public let ownedUUIDs: [String]
    public let operations: [WriterOperation]
}

public struct SyncConflict: Codable, Equatable, Sendable {
    public var guid: String?
    public var reason: String
}

public struct SyncPlan: Codable, Equatable, Sendable {
    public let applyRequest: ApplyRequest?
    public let proposedState: SyncState
    public let conflicts: [SyncConflict]
    public let changeCount: Int
    public let requiresReview: Bool
    public let adoptedGUIDs: [String]
    public let migratesLegacyFolder: Bool

    public init(applyRequest: ApplyRequest?, proposedState: SyncState, conflicts: [SyncConflict],
                changeCount: Int, requiresReview: Bool, adoptedGUIDs: [String] = [],
                migratesLegacyFolder: Bool = false) {
        self.applyRequest = applyRequest
        self.proposedState = proposedState
        self.conflicts = conflicts
        self.changeCount = changeCount
        self.requiresReview = requiresReview
        self.adoptedGUIDs = adoptedGUIDs
        self.migratesLegacyFolder = migratesLegacyFolder
    }

    private enum CodingKeys: String, CodingKey {
        case applyRequest, proposedState, conflicts, changeCount, requiresReview, adoptedGUIDs, migratesLegacyFolder
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        applyRequest = try values.decodeIfPresent(ApplyRequest.self, forKey: .applyRequest)
        proposedState = try values.decode(SyncState.self, forKey: .proposedState)
        conflicts = try values.decode([SyncConflict].self, forKey: .conflicts)
        changeCount = try values.decode(Int.self, forKey: .changeCount)
        requiresReview = try values.decode(Bool.self, forKey: .requiresReview)
        adoptedGUIDs = try values.decodeIfPresent([String].self, forKey: .adoptedGUIDs) ?? []
        migratesLegacyFolder = try values.decodeIfPresent(Bool.self, forKey: .migratesLegacyFolder) ?? false
    }
}

public enum SyncError: Error, Equatable {
    case invalidChrome(String)
    case invalidSnapshot(String)
    case invalidState(String)
    case initialSyncNotConfirmed
    case invalidThreshold
    case invalidGeneratedUUID
}
