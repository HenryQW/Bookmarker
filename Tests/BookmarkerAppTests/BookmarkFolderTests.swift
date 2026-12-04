import BookmarkerCore
import Testing
@testable import Bookmarker

struct BookmarkFolderTests {
    @Test func hierarchyUsesParentIdentityAndSiblingOrder() throws {
        func item(_ id: String, _ parent: String?, _ index: Int, _ kind: BookmarkKind) -> ChromeItem {
            ChromeItem(guid: id, parentGUID: parent, index: index, kind: kind, title: "Same name",
                       url: kind == .bookmark ? "https://example.com" : nil)
        }
        let tree = BookmarkFolderNode.roots(in: [item("link", "nested", 0, .bookmark), item("empty", nil, 1, .folder),
                                                 item("nested", "outer", 1, .folder), item("outer", nil, 0, .folder),
                                                 item("sibling", "outer", 0, .bookmark)])
        #expect(tree.map(\.id) == ["outer", "empty"])
        #expect(tree[1].children?.isEmpty == true)
        let children = try #require(tree[0].children)
        #expect(children.map(\.id) == ["sibling", "nested"])
        #expect(children[0].children == nil)
        #expect(children[1].children?.map(\.id) == ["link"])
    }

    @Test func iconNavigationRecoversFromDeletedOrMovedFolders() {
        func folder(_ id: String, _ parent: String?, _ index: Int = 0) -> ChromeItem {
            ChromeItem(guid: id, parentGUID: parent, index: index, kind: .folder, title: id, url: nil)
        }
        let outer = folder("outer", nil)
        let inner = folder("inner", "outer")
        let empty = folder("empty", "inner")
        let roots = BookmarkFolderNode.roots(in: [empty, inner, outer])
        #expect(BookmarkFolderNode.validPath(["outer", "inner", "empty"], in: roots) == ["outer", "inner", "empty"])
        #expect(BookmarkFolderNode.children(at: ["outer", "inner", "empty"], in: roots).isEmpty)
        let reloaded = BookmarkFolderNode.roots(in: [outer, folder("inner", nil), empty])
        #expect(BookmarkFolderNode.validPath(["outer", "inner", "empty"], in: reloaded) == ["outer"])
        #expect(BookmarkFolderNode.validPath(["outer"], in: []).isEmpty)
    }

    @MainActor @Test func openingUsesOnlyWebBookmarksAndLimitsTheBatch() {
        func link(_ address: String) -> ChromeItem {
            ChromeItem(guid: address, parentGUID: nil, index: 0, kind: .bookmark, title: "Example", url: address)
        }
        let local = link("file:///tmp/bookmark")
        let web = link("https://example.test")
        #expect(!BookmarkLinkActions(items: [local]).canOpen)
        let mixed = BookmarkLinkActions(items: [local, web])
        #expect(mixed.canOpen)
        #expect(mixed.addresses == ["file:///tmp/bookmark", "https://example.test"])
        #expect(BookmarkLinkActions(items: Array(repeating: web, count: 10)).canOpen)
        #expect(!BookmarkLinkActions(items: Array(repeating: web, count: 11)).canOpen)
    }
}
