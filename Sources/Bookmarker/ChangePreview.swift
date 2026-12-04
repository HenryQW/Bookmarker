import SwiftUI
import BookmarkerCore

/// A search field consumes Return and Escape before SwiftUI's Done button receives them.
final class ChangePreviewWindow: NSWindow {
    var dismissDetails: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if let dismissDetails, event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let key = event.charactersIgnoringModifiers
            if key == "\u{1b}" || (key == "\r" && firstResponder is NSTextView) {
                dismissDetails()
                return
            }
        }
        super.sendEvent(event)
    }
}

struct ChangePreviewRow: Identifiable {
    struct Detail {
        let label: String
        let value: String
    }

    let id: String
    let group: String
    let systemImage: String
    let typeName: String
    let title: String
    let subtitle: String
    let previous: [Detail]
    let proposed: [Detail]
    /// The row saves a mapping to an existing Safari item. It writes nothing to Safari.
    var linked = false
    var cleanup = false

    var changedFields: [String] {
        guard group == "Update" || group == "Update and Move" else { return [] }
        return proposed.compactMap { detail in
            guard let old = previous.first(where: { $0.label == detail.label }), old.value != detail.value else { return nil }
            return detail.label
        }
    }
}

extension ChangePreviewRow {
    static func cleanupRows(library: CleanupLibrary, id: UUID) -> [ChangePreviewRow] {
        library.changes(for: id).compactMap { change in
            guard let item = change.after ?? change.before else { return nil }
            let paths = library.paths(for: id, guid: item.guid)
            func details(_ value: ChromeItem, path: String?) -> [Detail] {
                var result = [Detail(label: "Title", value: value.title)]
                if let url = value.url { result.append(Detail(label: "Address", value: url)) }
                result.append(Detail(label: "Folder", value: path ?? "Historical path unavailable"))
                result.append(Detail(label: "Position", value: String(value.index + 1)))
                return result
            }
            let group = change.after == nil ? "Cleanup: Exclude" : change.before == nil ? "Cleanup: Create" :
                change.before?.parentGUID != change.after?.parentGUID ? "Cleanup: Move" : "Cleanup: Update"
            return ChangePreviewRow(id: "cleanup-" + item.guid, group: group,
                                    systemImage: item.kind == .folder ? "folder" : "bookmark",
                                    typeName: item.kind == .folder ? "Folder" : "Bookmark", title: item.title,
                                    subtitle: item.url ?? "Folder", previous: change.before.map { details($0, path: paths.before) } ?? [],
                                    proposed: change.after.map { details($0, path: paths.after) } ?? [], cleanup: true)
        }
    }
    static func rows(plan: SyncPlan, previous: SyncState, snapshot: SafariSnapshot? = nil) -> [ChangePreviewRow] {
        let operations = plan.applyRequest?.operations ?? []
        let oldItems = previous.entries.mapValues(\.lastSynced)
        let newItems = plan.proposedState.entries.mapValues(\.lastSynced)
        let oldByUUID = Dictionary(uniqueKeysWithValues: previous.entries.values.map { ($0.safariUUID, $0.lastSynced) })
        let newByUUID = Dictionary(uniqueKeysWithValues: plan.proposedState.entries.values.map { ($0.safariUUID, $0.lastSynced) })

        let previousFolderTitle = snapshot?.items.first { $0.uuid == previous.folderUUID }?.title ?? "Chrome Bookmarks"
        func details(_ item: ChromeItem, in items: [String: ChromeItem], legacy: Bool = false) -> [Detail] {
            var names: [String] = []
            var parent = item.parentGUID
            while let id = parent, let folder = items[id] {
                names.append(folder.title)
                parent = folder.parentGUID
            }
            let path = ((legacy ? ["Safari Favorites", previousFolderTitle] : ["Safari Favorites"]) + names.reversed()).joined(separator: " / ")
            var result = [Detail(label: "Title", value: item.title)]
            if let url = item.url { result.append(Detail(label: "Address", value: url)) }
            result.append(Detail(label: "Folder", value: path))
            result.append(Detail(label: "Position among synced items", value: String(item.index + 1)))
            return result
        }

        var result: [ChangePreviewRow] = []
        let adopted = Set(plan.adoptedGUIDs)
        let operationsByUUID = Dictionary(grouping: operations, by: \.uuid)
        for guid in adopted.sorted() {
            guard let entry = plan.proposedState.entries[guid] else { continue }
            let item = entry.lastSynced
            let folder = item.kind == .folder
            result.append(ChangePreviewRow(id: "link-" + entry.safariUUID, group: "Link existing", systemImage: folder ? "folder" : "bookmark",
                                           typeName: folder ? "Folder" : "Bookmark", title: item.title, subtitle: item.url ?? "Folder",
                                           previous: [], proposed: details(item, in: newItems), linked: true))
        }
        var seen = Set<String>()
        for operation in operations where seen.insert(operation.uuid).inserted {
            if plan.migratesLegacyFolder, operation.uuid == previous.folderUUID, operation.type == .delete {
                result.append(ChangePreviewRow(id: operation.uuid, group: "Delete", systemImage: "folder", typeName: "Folder",
                                               title: previousFolderTitle, subtitle: "Empty former sync folder", previous: [.init(label: "Folder", value: "Safari Favorites")], proposed: []))
                continue
            }
            let old = oldByUUID[operation.uuid]
            let new = newByUUID[operation.uuid]
            let types = Set(operationsByUUID[operation.uuid, default: []].map(\.type))
            let group: String
            if types.contains(.create) { group = "Create" }
            else if new == nil { group = "Delete" }
            else if types.contains(.update) && types.contains(.move) { group = "Update and Move" }
            else if types.contains(.move) { group = "Move" }
            else { group = "Update" }
            let item = new ?? old
            result.append(ChangePreviewRow(
                id: operation.uuid, group: group,
                systemImage: item?.kind == .folder ? "folder" : "bookmark",
                typeName: item?.kind == .folder ? "Folder" : "Bookmark",
                title: item?.title ?? operation.uuid, subtitle: item?.url ?? "Folder",
                previous: old.map { details($0, in: oldItems, legacy: plan.migratesLegacyFolder) } ?? [],
                proposed: new.map { details($0, in: newItems) } ?? []
            ))
        }
        return result
    }
}

struct ChangePreview: View {
    let title: String
    let summary: String
    let rows: [ChangePreviewRow]
    let applyTitle: String?
    @ObservedObject var availability: PreviewAvailability
    let onApply: () -> Void
    let onCancel: () -> Void

    private let search = State(initialValue: "")
    private let expanded = State(initialValue: Set<String>())
    @FocusState private var cancelFocused: Bool

    private var groups: [String] {
        var seen = Set<String>()
        return rows.map(\.group).filter { seen.insert($0).inserted }
    }

    private func matches(_ row: ChangePreviewRow) -> Bool {
        guard !search.wrappedValue.isEmpty else { return true }
        let values = [row.group, row.typeName, row.title, row.subtitle] + (row.previous + row.proposed).flatMap { [$0.label, $0.value] }
        return values.contains { $0.localizedCaseInsensitiveContains(search.wrappedValue) }
    }

    /// Totals never depend on the search. A read-only sheet has no Safari writes to count.
    private var totals: String {
        func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
        guard applyTitle != nil else { return counted(rows.count, "change") }
        let cleanup = rows.filter(\.cleanup).count
        let linked = rows.filter(\.linked).count
        let safari = ChangeSummary(safariWrites: rows.count - linked - cleanup, linkedItems: linked).text
        return cleanup == 0 ? safari : safari + " · " + counted(cleanup, "cleanup change")
    }

    private func isExpanded(_ id: String) -> Binding<Bool> {
        Binding(get: { expanded.wrappedValue.contains(id) },
                set: { if $0 { expanded.wrappedValue.insert(id) } else { expanded.wrappedValue.remove(id) } })
    }

    var body: some View {
        let shown = Dictionary(grouping: rows.filter(matches), by: \.group)
        let shownCount = shown.values.reduce(0) { $0 + $1.count }
        let groupTotals = Dictionary(grouping: rows, by: \.group).mapValues(\.count)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title3.weight(.semibold))
                    Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                HStack {
                    SearchField(prompt: "Search changes", text: search.projectedValue)
                        .frame(maxWidth: 300)
                    Spacer(minLength: 12)
                    Text(totals).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                List {
                    ForEach(groups, id: \.self) { group in
                        if let visible = shown[group] {
                            let total = groupTotals[group] ?? visible.count
                            Section {
                                ForEach(visible) { row in rowView(row) }
                            } header: {
                                Label {
                                    Text("\(group) · \(visible.count)\(visible.count == total ? "" : " of \(total)")")
                                } icon: {
                                    Image(systemName: groupSymbol(group))
                                        .foregroundStyle(group == "Delete" ? Color(nsColor: .systemRed) : .secondary)
                                }
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                }
                .listStyle(.bordered)
                .overlay {
                    if shownCount == 0 {
                        WorkspaceMessage.search(query: search.wrappedValue, empty: "No changes", noMatches: "No matching changes")
                    }
                }
            }
            .padding(20)
            WorkspaceActionBar {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        if !search.wrappedValue.isEmpty {
                            Text("Showing \(shownCount) of \(rows.count)." + (applyTitle == nil ? "" : " Search only filters this list."))
                                .monospacedDigit()
                        }
                        if let reason = availability.reason { Text(reason) }
                    }.font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if let applyTitle {
                        // Plain Return does not approve a write.
                        Button("Cancel", action: onCancel)
                            .keyboardShortcut(.cancelAction)
                            .focused($cancelFocused)
                        Button(applyTitle, action: onApply)
                            .buttonStyle(.borderedProminent).disabled(availability.reason != nil)
                            .keyboardShortcut(.return, modifiers: .command)
                    } else {
                        Button("Done", action: onCancel)
                            .keyboardShortcut(.defaultAction)
                            .focused($cancelFocused)
                    }
                }
            }
        }
        .frame(minWidth: 540, idealWidth: 680, maxWidth: .infinity,
               minHeight: 400, idealHeight: 600, maxHeight: .infinity)
        .onAppear { cancelFocused = true }
    }

    private func groupSymbol(_ group: String) -> String {
        switch group {
        case "Create": return "plus.circle"
        case "Delete": return "minus.circle"
        case "Move": return "arrow.right.circle"
        case "Update and Move": return "arrow.triangle.2.circlepath"
        case "Link existing": return "link"
        default: return "pencil"
        }
    }

    private func rowView(_ row: ChangePreviewRow) -> some View {
        DisclosureGroup(isExpanded: isExpanded(row.id)) {
            HStack(alignment: .top, spacing: 24) {
                if !row.previous.isEmpty { detailView("Previous", row.previous) }
                if !row.proposed.isEmpty { detailView("New", row.proposed) }
            }.padding(.leading, 28).padding(.vertical, 6)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: row.systemImage).frame(width: 22).foregroundStyle(.secondary)
                    .accessibilityLabel(row.typeName)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title.isEmpty ? "Untitled" : row.title).font(.body.weight(.medium)).lineLimit(1)
                    Text(row.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    let fields = row.changedFields
                    if !fields.isEmpty {
                        Text("Changed fields · \(fields.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
    }

    private func detailView(_ heading: String, _ details: [ChangePreviewRow.Detail]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(heading).font(.body.weight(.medium)).foregroundStyle(.secondary)
            ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                VStack(alignment: .leading, spacing: 1) {
                    Text(detail.label).font(.callout).foregroundStyle(.secondary)
                    Text(detail.value.isEmpty ? "(empty)" : detail.value)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

final class PreviewAvailability: ObservableObject {
    @Published var reason: String?
}

/// The native search field. Escape clears the text first, and the clear button is standard.
struct SearchField: NSViewRepresentable {
    let prompt: String
    let text: Binding<String>

    func makeCoordinator() -> Coordinator { Coordinator(text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text.wrappedValue { field.stringValue = text.wrappedValue }
    }

    @MainActor
    final class Coordinator: NSObject {
        private let text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        @objc func changed(_ sender: NSSearchField) { text.wrappedValue = sender.stringValue }
    }
}
