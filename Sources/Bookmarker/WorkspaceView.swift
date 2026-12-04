import BookmarkerCore
import SwiftUI

struct WorkspaceView: View {
    enum Page: String, CaseIterable, Identifiable {
        case sync = "Sync", folders = "Folders", clean = "Cleanup", health = "Link Health", history = "History", settings = "Settings"
        var id: Self { self }
        var readsLibrary: Bool { self == .folders || self == .clean || self == .health }
        var symbol: String {
            switch self {
            case .sync: return "arrow.triangle.2.circlepath"
            case .folders: return "folder"
            case .clean: return "wand.and.stars"
            case .health: return "link"
            case .history: return "clock.arrow.circlepath"
            case .settings: return "gearshape"
            }
        }
    }

    @ObservedObject var model: SyncOverview
    let sync: () -> Void
    let review: () -> Void
    let changeLimit: () -> Void
    let loadLibrary: () -> Void
    let propose: ([ChromeItem], String) -> Void
    let inspect: (UUID) -> Void
    let undo: (UUID) -> Void
    @ObservedObject var navigation: WorkspaceNavigation
    let updates: Updates?
    @StateObject private var cleanup = CleanupToolsState()
    @StateObject private var health = HealthViewModel()
    @AppStorage(FolderViewMode.preferenceKey) private var folderViewMode = FolderViewMode.list
    private var page: Page { navigation.page }
    private var browsingFolders: Bool { page == .folders && model.libraryItems != nil }
    private var windowTitle: String {
        guard browsingFolders, let id = navigation.folderPath.last,
              let folder = model.libraryItems?.first(where: { $0.guid == id }) else { return page.rawValue }
        return folder.title.isEmpty ? "Untitled Folder" : folder.title
    }
    /// The selected batch, only while History still lists it.
    private var selectedBatch: HistoryEntry? { model.history.first { $0.id == navigation.batch } }
    private var batch: UUID? { selectedBatch?.id }

    var body: some View {
        NavigationSplitView(columnVisibility: $navigation.columns) {
            // A non-optional selection keeps one page selected at all times.
            List(selection: $navigation.page) {
                ForEach(Page.allCases) { item in
                    Label {
                        Text(item.rawValue)
                    } icon: {
                        if item == .sync && (model.kind == .attention || model.kind == .stopped) {
                            if page == .sync {
                                Image(systemName: model.kind.symbol)
                            } else {
                                Image(systemName: model.kind.symbol).foregroundStyle(model.kind.tint)
                            }
                        } else {
                            Image(systemName: item.symbol)
                        }
                    }
                    .accessibilityValue(item == .sync ? model.status : "")
                    .help(item == .sync ? model.status : item.rawValue)
                    .tag(item)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 155, ideal: 180, max: 240)
        } detail: {
            VStack(spacing: 0) {
                switch page {
                case .sync:
                    SyncView(model: model, sync: sync, review: review, changeLimit: changeLimit)
                case .settings:
                    if let updates {
                        UpdatesSettingsView(updates: updates)
                    } else {
                        WorkspaceMessage("Software updates are unavailable in this build.")
                    }
                case .history:
                    if model.history.isEmpty {
                        WorkspaceMessage("Approved cleanup batches appear here.") {
                            Button("Open Cleanup") { navigation.page = .clean }
                        }
                    } else {
                        Table(model.history.sorted(using: navigation.historyOrder), selection: $navigation.batch, sortOrder: $navigation.historyOrder) {
                            TableColumn("Batch", value: \.name) { entry in
                                Text(entry.name).lineLimit(1).help(entry.name)
                            }.width(min: 160, ideal: 360)
                            TableColumn("Changes", value: \.changeCount) { entry in
                                Text(entry.countText)
                                    .monospacedDigit()
                            }.width(min: 60, ideal: 72, max: 86)
                            TableColumn("Date", value: \.date) { entry in
                                Text(entry.dateText)
                                    .foregroundStyle(.secondary).help(entry.date.formatted())
                            }.width(min: 170, ideal: 185, max: 210)
                        }
                        .tableStyle(.inset(alternatesRowBackgrounds: false))
                        .copyable(selectedBatch.map { ["\($0.name)\t\($0.countText)\t\($0.dateText)"] } ?? [])
                        // Return or a double-click opens the read-only details.
                        .contextMenu(forSelectionType: UUID.self) { ids in
                            if let id = ids.first {
                                Button("Details…") { inspect(id) }.disabled(!model.canChangeLimit)
                                Button("Review Undo…") { undo(id) }.disabled(!model.canSync)
                            }
                        } primaryAction: { ids in
                            if let id = ids.first, model.canChangeLimit { inspect(id) }
                        }
                    }
                case .folders, .clean, .health:
                    if let items = model.libraryItems {
                        if page == .folders {
                            BookmarkFolderView(items: items, selection: $navigation.bookmarkSelection,
                                               path: $navigation.folderPath, mode: folderViewMode, goBack: navigation.goBack)
                        } else if page == .clean {
                            CleanupToolsView(items: items, state: cleanup,
                                             blockedReason: model.canSync ? nil : model.status,
                                             onApply: propose)
                        } else {
                            HealthView(items: items, model: health)
                        }
                    } else if let error = model.libraryError {
                        WorkspaceMessage(error) {
                            Button("Reload Bookmarks", action: loadLibrary)
                        }
                    } else {
                        ProgressView("Reading bookmarks…")
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if page == .history && !model.history.isEmpty {
                    WorkspaceActionBar {
                        HStack(spacing: 8) {
                            Text(batch == nil ? "Select a batch to see its changes." : model.canSync ? "1 batch selected" : model.status)
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer(minLength: 12)
                            Button("Details…") { if let batch { inspect(batch) } }
                                .keyboardShortcut("i", modifiers: .command)
                                .disabled(batch == nil || !model.canChangeLimit)
                            Button("Review Undo…") { if let batch { undo(batch) } }
                                .keyboardShortcut(.delete, modifiers: .command)
                                .disabled(batch == nil || !model.canSync)
                        }
                    }
                }
            }
            .navigationTitle(windowTitle)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        navigation.toggleSidebar()
                    } label: {
                        Label("Toggle Sidebar", systemImage: "sidebar.left")
                    }
                    .help("Show or hide the sidebar")
                }
                if browsingFolders && (folderViewMode == .icons || !navigation.folderPath.isEmpty) {
                    ToolbarItem(placement: .navigation) {
                        Button(action: navigation.goBack) { Label("Back", systemImage: "chevron.backward") }
                            .labelStyle(.iconOnly)
                            .help("Go to the enclosing folder")
                            .keyboardShortcut("[", modifiers: .command)
                            .disabled(navigation.folderPath.isEmpty)
                    }
                }
                if page == .folders {
                    ToolbarItem {
                        Picker("Folder view", selection: $folderViewMode) {
                            Label("List", systemImage: "list.bullet").tag(FolderViewMode.list)
                            Label("Icons", systemImage: "square.grid.2x2").tag(FolderViewMode.icons)
                        }
                        .pickerStyle(.segmented)
                        .help("Choose folder view")
                    }
                }
                if page.readsLibrary && model.libraryItems != nil {
                    ToolbarItem {
                        Button(action: loadLibrary) { Label("Reload Bookmarks", systemImage: "arrow.clockwise") }
                            .help("Reload Bookmarks")
                    }
                }
            }
        }
        .onChange(of: page) { page in
            if page.readsLibrary { loadLibrary() }
        }
        .frame(minWidth: 800, minHeight: 480)
    }
}

/// A message for an empty workspace, with an optional action below it.
struct WorkspaceMessage<Action: View>: View {
    let text: String
    @ViewBuilder let action: () -> Action

    init(_ text: String, @ViewBuilder action: @escaping () -> Action) {
        self.text = text
        self.action = action
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .textSelection(.enabled)
            action()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension WorkspaceMessage where Action == EmptyView {
    init(_ text: String) { self.init(text) { EmptyView() } }

    @ViewBuilder static func search(query: String, empty: String, noMatches: String) -> some View {
        if #available(macOS 14, *), !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            WorkspaceMessage(query.isEmpty ? empty : noMatches)
        }
    }
}

struct WorkspaceActionBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            content().padding(.horizontal, 20).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.background(.bar)
    }
}

struct HistoryEntry: Identifiable {
    let id: UUID
    let name: String
    let date: Date
    /// Zero means the count was unavailable.
    var changeCount = 0
    var countText: String { changeCount > 0 ? String(changeCount) : "Unknown" }
    var dateText: String { date.formatted(date: .abbreviated, time: .shortened) }
}

final class WorkspaceNavigation: ObservableObject {
    @Published var columns: NavigationSplitViewVisibility = .all
    func toggleSidebar() { columns = columns == .detailOnly ? .all : .detailOnly }

    @Published var page: WorkspaceView.Page = .sync
    @Published var historyOrder = [KeyPathComparator(\HistoryEntry.date, order: .reverse)]
    @Published var bookmarkSelection = Set<String>()
    @Published var folderPath = [String]()
    @Published var batch: UUID?

    func goBack() {
        guard !folderPath.isEmpty else { return }
        folderPath.removeLast()
        bookmarkSelection.removeAll()
    }
}
