import Foundation

/// Match each Safari identity at most once, within the corresponding parent. Reserve
/// identical subtrees first when several sibling folders share a name.
func initialMatches(chrome: [ChromeItem], safari: SafariSnapshot, root: String) -> [String: String] {
    struct Fields: Hashable {
        let kind: BookmarkKind
        let title: Data
        let url: Data?
        init(_ kind: BookmarkKind, _ title: String, _ url: String?) {
            self.kind = kind
            self.title = Data(title.utf8)
            self.url = url.map { Data($0.utf8) }
        }
    }
    struct Shape: Hashable { let fields: Fields; let children: [Int] }
    let source = Dictionary(grouping: chrome.sorted { $0.index < $1.index }, by: \.parentGUID)
    let target = Dictionary(grouping: safari.items.sorted { $0.index < $1.index }, by: \.parentUUID)
    var shapes: [Shape: Int] = [:], chromeShapes: [String: Int] = [:], safariShapes: [String: Int] = [:]
    func intern(_ shape: Shape) -> Int {
        if let id = shapes[shape] { return id }
        let id = shapes.count
        shapes[shape] = id
        return id
    }
    func chromeShape(_ item: ChromeItem) -> Int {
        if let id = chromeShapes[item.guid] { return id }
        let id = intern(Shape(fields: Fields(item.kind, item.title, item.url), children: (source[item.guid] ?? []).map(chromeShape)))
        chromeShapes[item.guid] = id
        return id
    }
    func safariShape(_ item: SafariItem) -> Int {
        if let id = safariShapes[item.uuid] { return id }
        let id = intern(Shape(fields: Fields(item.kind, item.title, item.url), children: (target[item.uuid] ?? []).map(safariShape)))
        safariShapes[item.uuid] = id
        return id
    }
    var matches: [String: String] = [:]
    var parents: [(String?, String)] = [(nil, root)]
    while let (chromeParent, safariParent) = parents.popLast() {
        let candidates = Dictionary(grouping: target[safariParent] ?? []) { Fields($0.kind, $0.title, $0.url) }
        for (fields, siblings) in Dictionary(grouping: source[chromeParent] ?? [], by: { Fields($0.kind, $0.title, $0.url) }) {
            guard let local = candidates[fields] else { continue }
            var used = Set<String>()
            if fields.kind == .folder && (local.count > 1 || siblings.count > 1) {
                var identical = Dictionary(grouping: local.reversed(), by: safariShape)
                for item in siblings {
                    if let exact = identical[chromeShape(item)]?.popLast() {
                        matches[item.guid] = exact.uuid
                        used.insert(exact.uuid)
                    }
                }
            }
            for (item, existing) in zip(siblings.filter { matches[$0.guid] == nil }, local.filter { !used.contains($0.uuid) }) {
                matches[item.guid] = existing.uuid
            }
            if fields.kind == .folder {
                for item in siblings {
                    if let peer = matches[item.guid] { parents.append((item.guid, peer)) }
                }
            }
        }
    }
    return matches
}
