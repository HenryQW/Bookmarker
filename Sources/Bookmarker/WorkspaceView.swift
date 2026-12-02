import BookmarkerCore
import SwiftUI

struct WorkspaceView: View {
    enum Page: String, CaseIterable, Identifiable {
        case sync = "Sync", clean = "Cleanup", health = "Link Health", history = "History"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .sync: return "arrow.triangle.2.circlepath"
            case .clean: return "wand.and.stars"
            case .health: return "link"
            case .history: return "clock.arrow.circlepath"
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
    @StateObject private var navigation = WorkspaceNavigation()
    @StateObject private var cleanup = CleanupToolsState()
    @StateObject private var health = HealthViewModel()
    private var page: Page { navigation.page }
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
                case .clean, .health:
                    if let items = model.libraryItems {
                        if page == .clean {
                            CleanupToolsView(items: items, state: cleanup,
                                             blockedReason: model.canSync ? nil : model.status,
                                             onApply: propose)
                        } else {
                            HealthView(items: items, model: health)
                        }
                    } else if let error = model.libraryError {
                        WorkspaceMessage(error) {
                            Button("Reload Bookmarks", action: loadLibrary).keyboardShortcut("r", modifiers: .command)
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
            .navigationTitle(page.rawValue)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        navigation.columns = navigation.columns == .detailOnly ? .all : .detailOnly
                    } label: {
                        Label("Toggle Sidebar", systemImage: "sidebar.left")
                    }
                    .help("Show or hide the sidebar")
                    .keyboardShortcut("s", modifiers: [.control, .command])
                }
                if (page == .clean || page == .health) && model.libraryItems != nil {
                    ToolbarItem {
                        Button(action: loadLibrary) { Label("Reload Bookmarks", systemImage: "arrow.clockwise") }
                            .help("Reload Bookmarks").keyboardShortcut("r", modifiers: .command)
                    }
                }
            }
        }
        .onChange(of: page) { page in
            if page == .clean || page == .health { loadLibrary() }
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

private final class WorkspaceNavigation: ObservableObject {
    @Published var columns: NavigationSplitViewVisibility = .all
    @Published var page: WorkspaceView.Page = .sync
    @Published var historyOrder = [KeyPathComparator(\HistoryEntry.date, order: .reverse)]
    @Published var batch: UUID?
}
