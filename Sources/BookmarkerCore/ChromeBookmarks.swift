import Foundation

public enum ChromeBookmarks {
    private struct File: Decodable { let roots: Roots }
    private struct Roots: Decodable {
        let bookmark_bar: Node
        let other: Node?
        let synced: Node?
    }
    private struct Node: Decodable {
        let type: String
        let guid: String?
        let name: String?
        let url: String?
        let children: [Node]?
    }

    public static func parse(_ data: Data) throws -> [ChromeItem] {
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: data) }
        catch { throw SyncError.invalidChrome("Malformed AccountBookmarks JSON") }
        guard file.roots.bookmark_bar.type == "folder", let children = file.roots.bookmark_bar.children else {
            throw SyncError.invalidChrome("Missing bookmark bar folder")
        }
        var result: [ChromeItem] = []
        var seen = Set<String>()
        func visit(_ nodes: [Node], parent: String?) throws {
            for (index, node) in nodes.enumerated() {
                guard let rawGUID = node.guid, let guid = UUID(uuidString: rawGUID)?.uuidString,
                      seen.insert(guid).inserted, let title = node.name else {
                    throw SyncError.invalidChrome("Missing or duplicate bookmark identity")
                }
                let kind: BookmarkKind
                switch node.type {
                case "url":
                    guard let url = node.url, !url.isEmpty, node.children == nil else {
                        throw SyncError.invalidChrome("Invalid bookmark")
                    }
                    kind = .bookmark
                case "folder":
                    guard node.url == nil, node.children != nil else {
                        throw SyncError.invalidChrome("Invalid folder")
                    }
                    kind = .folder
                default: throw SyncError.invalidChrome("Unknown bookmark kind")
                }
                result.append(ChromeItem(guid: guid, parentGUID: parent, index: index, kind: kind, title: title, url: node.url))
                if let children = node.children { try visit(children, parent: guid) }
            }
        }
        var topLevel = children
        for root in [file.roots.other, file.roots.synced].compactMap({ $0 }) {
            guard root.type == "folder", let items = root.children else {
                throw SyncError.invalidChrome("Invalid additional bookmark root")
            }
            if !items.isEmpty { topLevel.append(root) }
        }
        try visit(topLevel, parent: nil)
        return result
    }
}
