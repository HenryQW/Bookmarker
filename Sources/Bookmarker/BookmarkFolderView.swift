import BookmarkerCore
import SwiftUI

enum FolderViewMode: String {
    case list, icons
    static let preferenceKey = "folderViewMode"
}

struct BookmarkFolderNode: Identifiable {
    let item: ChromeItem
    let children: [Self]?
    var id: String { item.guid }

    static func roots(in items: [ChromeItem]) -> [Self] {
        let siblings = Dictionary(grouping: items, by: \.parentGUID)
        func nodes(under parent: String?) -> [Self] {
            (siblings[parent] ?? []).sorted { $0.index < $1.index }.map { item in
                Self(item: item, children: item.kind == .folder ? nodes(under: item.guid) : nil)
            }
        }
        return nodes(under: nil)
    }

    static func validPath(_ path: [String], in roots: [Self]) -> [String] {
        var children = roots
        var valid = [String]()
        for id in path {
            guard let node = children.first(where: { $0.id == id }), let next = node.children else { break }
            valid.append(id)
            children = next
        }
        return valid
    }

    static func children(at path: [String], in roots: [Self]) -> [Self] {
        path.reduce(roots) { nodes, id in nodes.first(where: { $0.id == id })?.children ?? [] }
    }
}

struct BookmarkFolderView: View {
    private let items: [ChromeItem]
    private let roots: [BookmarkFolderNode]
    let mode: FolderViewMode
    let goBack: () -> Void

    @Binding var selection: Set<String>
    @Binding var path: [String]

    init(items: [ChromeItem], selection: Binding<Set<String>>, path: Binding<[String]>, mode: FolderViewMode, goBack: @escaping () -> Void) {
        self.goBack = goBack
        _path = path
        _selection = selection
        self.items = items
        self.mode = mode
        roots = BookmarkFolderNode.roots(in: items)
    }

    private func actions(for ids: Set<String>) -> BookmarkLinkActions {
        BookmarkLinkActions(items: items.filter { ids.contains($0.guid) })
    }

    private func activate(_ node: BookmarkFolderNode) {
        if node.children != nil {
            path.append(node.id)
            selection.removeAll()
        } else {
            actions(for: [node.id]).open()
        }
    }

    var body: some View {
        Group {
            if items.isEmpty {
                WorkspaceMessage("No bookmarks in this Chrome profile.")
            } else if mode == .list {
                list
            } else {
                icons
            }
        }
        .onAppear { reconcileSelectionAndPath(in: roots) }
        .onChange(of: items) { updated in
            reconcileSelectionAndPath(in: BookmarkFolderNode.roots(in: updated))
        }
        .onChange(of: mode) { mode in
            // A selection inside an expanded outline can be below the current grid folder.
            if mode == .icons, !selection.isEmpty {
                let selected = items.filter { selection.contains($0.guid) }
                if let first = selected.first, selected.allSatisfy({ $0.parentGUID == first.parentGUID }) {
                    let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.guid, $0) })
                    var ancestors = [String](), parent = first.parentGUID
                    while let id = parent, let folder = byID[id] {
                        ancestors.append(id)
                        parent = folder.parentGUID
                    }
                    path = ancestors.reversed()
                }
            }
            reconcileSelectionAndPath(in: roots)
        }
    }

    private func reconcileSelectionAndPath(in roots: [BookmarkFolderNode]) {
        let valid = BookmarkFolderNode.validPath(path, in: roots)
        if valid != path {
            path = valid
            selection.removeAll()
        } else if mode == .icons {
            selection.formIntersection(BookmarkFolderNode.children(at: path, in: roots).map(\.id))
        } else {
            selection.formIntersection(items.map(\.guid))
        }
    }

    private var list: some View {
        let addresses = actions(for: selection).addresses
        return List(BookmarkFolderNode.children(at: path, in: roots), children: \.children, selection: $selection) { node in
            let item = node.item
            let title = item.title.isEmpty ? item.url ?? "Untitled Folder" : item.title
            HStack {
                Label(title, systemImage: item.kind == .folder ? "folder" : "bookmark")
                    .layoutPriority(1)
                if let address = item.url, !item.title.isEmpty {
                    Spacer(minLength: 12)
                    Text(address).foregroundStyle(.secondary).truncationMode(.middle)
                }
            }
            .lineLimit(1)
            .help(item.url ?? title)
            .tag(node.id)
        }
        .listStyle(.inset)
        .copyable(addresses.isEmpty ? [] : [addresses.joined(separator: "\n")])
        .contextMenu(forSelectionType: String.self) { ids in
            actions(for: ids)
        } primaryAction: { ids in
            actions(for: ids).open()
        }
        .accessibilityLabel("Bookmark folders and bookmarks")
        .onExitCommand(perform: goBack)
    }

    private var icons: some View {
        let nodes = BookmarkFolderNode.children(at: path, in: roots)
        return Group {
            if nodes.isEmpty {
                WorkspaceMessage("This folder is empty.")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110, maximum: 150))], spacing: 16) {
                        ForEach(nodes) { node in
                            let title = node.item.title.isEmpty ? node.item.url ?? "Untitled Folder" : node.item.title
                            Button {
                                if NSEvent.modifierFlags.contains(.command) {
                                    if selection.contains(node.id) { selection.remove(node.id) } else { selection.insert(node.id) }
                                } else {
                                    selection = [node.id]
                                }
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: node.children == nil ? "bookmark" : "folder.fill")
                                        .font(.system(size: 40))
                                        .foregroundStyle(node.children == nil ? Color.secondary : Color.blue)
                                    Text(title).lineLimit(2).multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity, minHeight: 90)
                                .padding(4)
                                .background(selection.contains(node.id) ? Color.accentColor.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(node.item.url ?? title)
                            .accessibilityLabel(title)
                            .accessibilityAddTraits(selection.contains(node.id) ? .isSelected : [])
                            .accessibilityAction(named: Text("Open")) { activate(node) }
                            .simultaneousGesture(TapGesture(count: 2).onEnded { activate(node) })
                            .contextMenu {
                                if node.children != nil {
                                    Button("Open Folder") { activate(node) }
                                } else {
                                    actions(for: selection.contains(node.id) ? selection : [node.id])
                                }
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .background {
            Button("Open Selected") {
                if let node = nodes.first(where: { selection == [$0.id] }) { activate(node) }
            }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(selection.count != 1)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onExitCommand(perform: goBack)
    }
}
