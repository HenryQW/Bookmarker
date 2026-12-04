import SwiftUI
import BookmarkerCore

private func counted(_ count: Int, _ one: String, _ many: String) -> String {
    "\(count) \(count == 1 ? one : many)"
}

/// Field-level effect of a cleanup. A sibling position is not a change: it shifts when a neighbour moves or goes.
struct CleanupSummary: Equatable {
    private(set) var addresses = 0
    private(set) var titles = 0
    private(set) var moves = 0
    private(set) var removed = 0

    init(before: [ChromeItem], after: [ChromeItem]) {
        let kept = Dictionary(after.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        for old in before {
            guard let new = kept[old.guid] else {
                removed += 1
                continue
            }
            if new.url != old.url { addresses += 1 }
            if new.title != old.title { titles += 1 }
            if new.parentGUID != old.parentGUID { moves += 1 }
        }
    }

    var isEmpty: Bool { addresses + titles + moves + removed == 0 }
    var text: String {
        var parts: [String] = []
        if addresses > 0 { parts.append(counted(addresses, "address", "addresses")) }
        if titles > 0 { parts.append(counted(titles, "title", "titles")) }
        if moves > 0 { parts.append(counted(moves, "move", "moves")) }
        if removed > 0 { parts.append("\(removed) removed") }
        return parts.joined(separator: " · ")
    }
}

/// What the folder rules do to the library, before any other cleanup choice.
struct CleanupRuleEffects {
    struct Overlap: Equatable {
        let title: String
        let count: Int
        let destination: String
    }

    /// Bookmarks that each rule matches. A disabled rule is counted as if it were enabled.
    private(set) var matches: [UUID: [ChromeItem]] = [:]
    /// Bookmarks that the first matching rule sends to a different folder.
    private(set) var moves = 0
    private(set) var overlaps: [Overlap] = []

    init(items: [ChromeItem], rules: [CleanupRule]) {
        let folders = Set(items.filter { $0.kind == .folder }.map(\.guid))
        let probes = rules.map { rule -> (ChromeItem) -> Bool in
            var probe = rule
            probe.enabled = true
            return probe.matcher()
        }
        for item in items where item.kind == .bookmark {
            var winners: [CleanupRule] = []
            for (rule, probe) in zip(rules, probes) where probe(item) {
                matches[rule.id, default: []].append(item)
                if rule.enabled && folders.contains(rule.folderGUID) { winners.append(rule) }
            }
            guard let first = winners.first else { continue }
            if first.folderGUID != item.parentGUID { moves += 1 }
            if winners.count > 1 {
                overlaps.append(Overlap(title: item.title, count: winners.count, destination: first.folderGUID))
            }
        }
    }
}

final class CleanupToolsState: ObservableObject {
    enum Tool: String, CaseIterable, Identifiable {
        case suggestions = "Suggestions", duplicates = "Duplicates", rules = "Folder Rules"
        var id: Self { self }
    }

    @Published var tool: Tool = .suggestions
    @Published var rules: [CleanupRule]
    @Published var stripTracking = false
    @Published var cleanTitles = false
    @Published var previewRuleID: UUID?
    @Published var applyRules = false
    @Published var removed: Set<String> = []
    @Published var chosenTitles: [String: String] = [:]
    @Published var validationError: String?
    @Published private(set) var items: [ChromeItem]
    @Published private(set) var removedRule: (rule: CleanupRule, index: Int)?

    private(set) var duplicates: [CleanupDuplicate] = []
    private(set) var trackingCount = 0
    private(set) var titleCount = 0
    private var cachedEffects: (rules: [CleanupRule], effects: CleanupRuleEffects)?
    private var cachedOutput: (rules: [CleanupRule], options: CleanupOptions, output: [ChromeItem], summary: CleanupSummary)?

    init(items: [ChromeItem] = [], rules: [CleanupRule]? = nil) {
        if let rules {
            self.rules = rules
        } else {
            let data = UserDefaults.standard.data(forKey: "cleanupFolderRules")
            self.rules = data.flatMap { try? JSONDecoder().decode([CleanupRule].self, from: $0) } ?? []
        }
        self.items = items
        refreshCounts()
    }

    /// Call when the source library changes. Equal libraries keep the current draft.
    func updateLibrary(_ items: [ChromeItem]) {
        guard self.items != items else { return }
        let oldGroups = Dictionary(uniqueKeysWithValues: duplicates.map { ($0.id, $0.items) })
        let newGroups = Dictionary(uniqueKeysWithValues: CleanupTools.duplicates(items).map { ($0.id, $0.items) })
        func sameGroup(_ old: [ChromeItem], _ new: [ChromeItem]) -> Bool {
            func normalized(_ items: [ChromeItem]) -> [ChromeItem] {
                items.map { item in var copy = item; copy.index = 0; return copy }.sorted { $0.guid < $1.guid }
            }
            return normalized(old) == normalized(new)
        }
        let retained = Set(oldGroups.keys.filter { id in
            guard let old = oldGroups[id], let new = newGroups[id] else { return false }
            return sameGroup(old, new)
        })
        let validIDs = Set(retained.flatMap { oldGroups[$0, default: []].map(\.guid) })
        let oldRemoved = removed, oldTitles = chosenTitles
        removed.formIntersection(validIDs)
        chosenTitles = chosenTitles.filter { retained.contains($0.key) }
        self.items = items
        validationError = removed != oldRemoved || chosenTitles != oldTitles
            ? "Some duplicate choices changed because their group changed. Review them again." : nil
        cachedEffects = nil
        cachedOutput = nil
        refreshCounts()
    }

    private func refreshCounts() {
        let bookmarks = items.filter { $0.kind == .bookmark }
        duplicates = CleanupTools.duplicates(items)
        trackingCount = bookmarks.filter { item in item.url.map { CleanupTools.stripTracking($0) != $0 } ?? false }.count
        titleCount = bookmarks.filter { CleanupTools.cleanTitle($0.title) != $0.title }.count
    }

    func removeRule(_ id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        removedRule = (rules.remove(at: index), index)
    }

    func undoRemoveRule() {
        guard let removedRule else { return }
        rules.insert(removedRule.rule, at: min(removedRule.index, rules.count))
        self.removedRule = nil
    }

    var ruleEffects: CleanupRuleEffects {
        if let cachedEffects, cachedEffects.rules == rules { return cachedEffects.effects }
        let effects = CleanupRuleEffects(items: items, rules: rules)
        cachedEffects = (rules, effects)
        return effects
    }

    func proposal(options: CleanupOptions) -> (output: [ChromeItem], summary: CleanupSummary) {
        if let cachedOutput, cachedOutput.rules == rules, cachedOutput.options == options {
            return (cachedOutput.output, cachedOutput.summary)
        }
        let output = CleanupTools.result(items: items, rules: rules, options: options)
        let summary = CleanupSummary(before: items, after: output)
        cachedOutput = (rules, options, output, summary)
        return (output, summary)
    }
}

struct CleanupToolsView: View {
    let items: [ChromeItem]
    let blockedReason: String?
    let onApply: ([ChromeItem], String) -> Void

    @ObservedObject private var state: CleanupToolsState
    private var rules: [CleanupRule] { get { state.rules } nonmutating set { state.rules = newValue } }
    private var stripTracking: Bool { state.stripTracking }
    private var cleanTitles: Bool { state.cleanTitles }
    private var applyRules: Bool { state.applyRules }
    private var removed: Set<String> { get { state.removed } nonmutating set { state.removed = newValue } }
    private var chosenTitles: [String: String] { get { state.chosenTitles } nonmutating set { state.chosenTitles = newValue } }
    private let rulesKey = "cleanupFolderRules"

    init(items: [ChromeItem], state: CleanupToolsState, blockedReason: String?, onApply: @escaping ([ChromeItem], String) -> Void) {
        folders = items.filter { $0.kind == .folder }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.guid, $0) })
        validFolderIDs = Set(foldersByID.keys)
        self.items = items
        self.blockedReason = blockedReason
        self.onApply = onApply
        self.state = state
    }

    private let folders: [ChromeItem]
    private let foldersByID: [String: ChromeItem]
    private let validFolderIDs: Set<String>
    private var duplicates: [CleanupDuplicate] { state.duplicates }
    private var options: CleanupOptions {
        var titles: [String: String] = [:]
        for group in duplicates {
            if let title = chosenTitles[group.id] {
                for item in group.items where !removed.contains(item.guid) { titles[item.guid] = title }
            }
        }
        return CleanupOptions(stripTracking: stripTracking, cleanTitles: cleanTitles, applyRules: applyRules, removedGUIDs: removed, titles: titles)
    }
    private var hasInvalidRule: Bool { rules.contains { ruleError($0) != nil } }

    var body: some View {
        let proposal = state.proposal(options: options)
        Group {
            if state.items == items {
                switch state.tool {
                case .suggestions: suggestionsSection
                case .duplicates: duplicatesSection
                case .rules: rulesSection(state.ruleEffects)
                }
            } else {
                ProgressView("Updating cleanup…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .disabled(blockedReason != nil)
        .toolbar {
            ToolbarItem {
                Picker("Cleanup tool", selection: $state.tool) {
                    ForEach(CleanupToolsState.Tool.allCases) { tool in
                        let count = tool == .duplicates ? duplicates.count : tool == .rules ? rules.count : 0
                        Text(count == 0 ? tool.rawValue : "\(tool.rawValue) (\(count))").tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Cleanup tool")
                .fixedSize()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actionBar(output: proposal.output, summary: proposal.summary) }
        .onAppear { state.updateLibrary(items) }
        .onChange(of: items) { state.updateLibrary($0) }
        .onChange(of: rules) { value in
            if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: rulesKey) }
        }
    }

    // MARK: Suggestions

    private var suggestionsSection: some View {
        GeometryReader { geometry in
            Form {
                Group {
                    Section {
                        effectToggle("Remove known tracking parameters", effect: counted(state.trackingCount, "link", "links"),
                                     hint: "Links with recognized signing or authentication parameters stay unchanged. Review other links before applying.",
                                     isOn: $state.stripTracking)
                            .disabled(state.trackingCount == 0)
                        effectToggle("Clean title spacing and repeated site suffixes", effect: counted(state.titleCount, "title", "titles"), isOn: $state.cleanTitles)
                            .disabled(state.titleCount == 0)
                    }
                }.frame(minWidth: max(0, geometry.size.width - 60), alignment: .leading)
            }
            .formStyle(.grouped)
        }
    }

    /// A switch with the number of bookmarks that it changes in the whole library.
    private func effectToggle(_ title: String, effect: String, hint: String? = nil, isOn: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: isOn) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(effect).font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
            .toggleStyle(.switch)
            .accessibilityLabel(Text("\(title), \(effect)"))
            .accessibilityHint(Text(hint ?? ""))
            if let hint {
                Text(hint).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: Duplicates

    @ViewBuilder private var duplicatesSection: some View {
        let groups = duplicates
        if groups.isEmpty {
            WorkspaceMessage("No duplicates found.")
        } else {
            let extra = groups.reduce(0) { $0 + $1.items.count - 1 }
            VStack(spacing: 0) {
                HStack {
                    Button("Keep First Copy in Each Group") {
                        removed = Set(groups.flatMap { $0.items.dropFirst().map(\.guid) })
                    }
                    Button("Keep All") { removed = [] }.disabled(removed.isEmpty)
                    Spacer(minLength: 8)
                    Text("\(counted(groups.count, "group", "groups")), \(counted(extra, "extra copy", "extra copies"))")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
                List {
                    ForEach(groups) { group in
                        duplicateGroup(group)
                            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
                            .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 0))
                    }
                }
                .listStyle(.plain)
                .padding(.leading, 12)
                .padding(.trailing, 10)
            }
        }
    }

    private func duplicateGroup(_ group: CleanupDuplicate) -> some View {
        let kept = group.items.filter { !removed.contains($0.guid) }.count
        let title = group.items.first.map { $0.title.isEmpty ? "Untitled" : $0.title } ?? "Untitled"
        let host = URLComponents(string: group.id)?.host ?? group.id
        return DisclosureGroup {
            Text("Checked copies stay. Cleared copies are removed after you review the changes.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Title for kept copies", selection: Binding<String?>(
                get: { chosenTitles[group.id] },
                set: { chosenTitles[group.id] = $0 }
            )) {
                Text("Keep each title").tag(nil as String?)
                ForEach(Array(Set(group.items.map(\.title))).sorted(), id: \.self) { name in
                    Text(name.isEmpty ? "Untitled" : name).tag(name as String?)
                }
            }
            ForEach(group.items, id: \.guid) { item in duplicateCopy(item, in: group, kept: kept) }
        } label: {
            HStack {
                (Text(verbatim: title) + Text(verbatim: " · \(host)").foregroundColor(.secondary))
                    .font(.body).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text("\(group.items.count) copies, keeping \(kept)")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func duplicateCopy(_ item: ChromeItem, in group: CleanupDuplicate, kept: Int) -> some View {
        let lastKept = !removed.contains(item.guid) && kept == 1
        return Toggle(isOn: Binding(
            get: { !removed.contains(item.guid) },
            set: { keep in
                if keep { removed.remove(item.guid) }
                else if group.items.filter({ !removed.contains($0.guid) }).count > 1 { removed.insert(item.guid) }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep \(item.title.isEmpty ? "Untitled" : item.title)").fixedSize(horizontal: false, vertical: true)
                Text(location(item)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(item.url ?? "").font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(lastKept)
        .help(lastKept ? "Each group keeps at least one copy." : "Clear to remove this copy.")
    }

    // MARK: Folder rules

    private func rulesSection(_ effects: CleanupRuleEffects) -> some View {
        GeometryReader { geometry in
            Form {
                Group {
                    Section {
                        effectToggle("Apply folder rules", effect: counted(effects.moves, "move", "moves"),
                                     hint: "Rules run from top to bottom. The first matching rule decides the folder.",
                                     isOn: $state.applyRules)
                    }
                    Section {
                        ForEach($state.rules) { $rule in
                            ruleRow($rule, matches: effects.matches[rule.id] ?? [])
                        }
                        Button("Add Rule") { rules.append(CleanupRule()) }
                        if state.removedRule != nil {
                            HStack {
                                Text("Rule removed").foregroundStyle(.secondary)
                                Button("Undo") { state.undoRemoveRule() }
                            }
                        }
                        if applyRules && !effects.overlaps.isEmpty { overlapNotice(effects.overlaps) }
                    }
                }.frame(minWidth: max(0, geometry.size.width - 60), alignment: .leading)
            }
            .formStyle(.grouped)
        }
    }

    private func ruleRow(_ rule: Binding<CleanupRule>, matches: [ChromeItem]) -> some View {
        let value = rule.wrappedValue
        return HStack(alignment: .top, spacing: 8) {
            Toggle("Rule enabled", isOn: rule.enabled)
                .toggleStyle(.checkbox).labelsHidden().frame(height: 24)
            VStack(alignment: .leading, spacing: 6) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("Match")
                        HStack(spacing: 8) {
                            Picker("Match", selection: rule.field) {
                                ForEach(CleanupRule.Field.allCases) { field in Text(field.rawValue.capitalized).tag(field) }
                            }.labelsHidden().fixedSize()
                            TextField("Pattern", text: rule.pattern, prompt: Text(blockedReason == nil ? patternPrompt(value.field) : ""))
                                .labelsHidden().accessibilityLabel("Pattern").textFieldStyle(.roundedBorder)
                                .frame(maxWidth: .infinity)
                            Group {
                                if rules.count > 1 {
                                    Button { move(value.id, by: -1) } label: { actionIcon("Move rule up", "arrow.up") }
                                        .help("Move rule up").disabled(rules.first?.id == value.id)
                                    Button { move(value.id, by: 1) } label: { actionIcon("Move rule down", "arrow.down") }
                                        .help("Move rule down").disabled(rules.last?.id == value.id)
                                }
                                Button { state.removeRule(value.id) } label: { actionIcon("Remove rule", "minus.circle") }
                                    .help("Remove rule")
                            }.buttonStyle(.borderless)
                        }
                    }
                    GridRow {
                        Text("Move to")
                        HStack(spacing: 8) {
                            Picker("Move to", selection: rule.folderGUID) {
                                Text("Choose folder").tag("")
                                if !value.folderGUID.isEmpty && !validFolderIDs.contains(value.folderGUID) {
                                    Text("Missing folder").tag(value.folderGUID)
                                }
                                ForEach(folders, id: \.guid) { folder in Text(location(folder)).tag(folder.guid) }
                            }
                            .pickerStyle(.menu).labelsHidden().lineLimit(1)
                            .frame(maxWidth: 240, alignment: .leading)
                            Spacer(minLength: 8)
                            if value.validPattern {
                                matchPreviewButton(ruleID: value.id, matches: matches)
                            }
                        }
                    }
                }
                if let error = ruleError(value) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func matchPreviewButton(ruleID: UUID, matches: [ChromeItem]) -> some View {
        let count = counted(matches.count, "match", "matches")
        return Button(count) { state.previewRuleID = ruleID }
            .buttonStyle(.link)
            .font(.callout).monospacedDigit().fixedSize()
            .disabled(matches.isEmpty)
            .accessibilityHint("Show matching bookmarks")
            .popover(isPresented: Binding(
                get: { state.previewRuleID == ruleID && !matches.isEmpty },
                set: { if !$0 && state.previewRuleID == ruleID { state.previewRuleID = nil } }
            )) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(count).font(.headline).padding(12)
                    Divider()
                    List(matches, id: \.guid) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title.isEmpty ? "Untitled" : item.title).font(.body)
                            Text(item.url ?? "").foregroundStyle(.secondary).truncationMode(.middle)
                                .help(item.url ?? "")
                            Text(location(item)).foregroundStyle(.secondary)
                        }
                        .font(.callout).lineLimit(1).textSelection(.enabled)
                        .padding(.vertical, 3)
                    }
                    .listStyle(.plain)
                    .frame(height: CGFloat(min(matches.count, 5)) * 64)
                }
                .frame(width: 360)
            }
    }

    private func actionIcon(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
    }

    private func overlapNotice(_ overlaps: [CleanupRuleEffects.Overlap]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("\(counted(overlaps.count, "bookmark matches", "bookmarks match")) more than one rule. The first rule in the list decides the folder.",
                  systemImage: "info.circle")
            ForEach(Array(overlaps.prefix(5).enumerated()), id: \.offset) { _, overlap in
                Text(verbatim: "\(overlap.title.isEmpty ? "Untitled" : overlap.title): \(overlap.count) rules, moves to \(folderName(overlap.destination))")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if overlaps.count > 5 {
                Text("and \(overlaps.count - 5) more").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func patternPrompt(_ field: CleanupRule.Field) -> String {
        switch field {
        case .domain: return "Domain name"
        case .title: return "Text in the title"
        case .path: return "Path to match"
        case .regex: return "Regular expression for the address"
        }
    }

    /// The reason an enabled rule cannot run, in the order the user fixes it.
    private func ruleError(_ rule: CleanupRule) -> String? {
        guard rule.enabled else { return nil }
        if rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a pattern." }
        if !rule.validPattern { return "This regular expression is not valid." }
        if rule.folderGUID.isEmpty { return "Choose a destination folder." }
        if !validFolderIDs.contains(rule.folderGUID) { return "The destination folder no longer exists. Choose another folder." }
        return nil
    }

    // MARK: Review

    /// The combined draft stays visible below every tool.
    private func actionBar(output: [ChromeItem], summary: CleanupSummary) -> some View {
        let blocked = applyRules && hasInvalidRule
        let selection = summary.isEmpty ? "All tools: no changes selected" : "All tools: \(summary.text)"
        return WorkspaceActionBar {
            VStack(alignment: .leading, spacing: 8) {
                if let error = state.validationError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(blockedReason.map { "\($0) · \(selection)" } ?? selection)
                            .foregroundStyle(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                        if blockedReason == nil && blocked {
                            Label("Fix or disable the marked folder rules to continue.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.callout)
                    Spacer(minLength: 8)
                    Button("Review Cleanup…") {
                        if let error = CleanupTools.validationError(items) ?? CleanupTools.validationError(output) {
                            state.validationError = error
                        } else {
                            state.validationError = nil
                            onApply(output, "Cleanup and folder rules")
                        }
                    }
                    .disabled(blockedReason != nil || state.items != items || blocked || summary.isEmpty)
                }
            }
        }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules.indices.contains(index + offset) else { return }
        rules.swapAt(index, index + offset)
    }
    private func folderName(_ guid: String) -> String { foldersByID[guid]?.title ?? "Missing folder" }
    private func location(_ item: ChromeItem) -> String {
        var parts = [item.kind == .folder ? item.title : ""]
        var parent = item.parentGUID
        var seen = Set<String>()
        while let id = parent, seen.insert(id).inserted, let folder = foldersByID[id] {
            parts.insert(folder.title, at: 0)
            parent = folder.parentGUID
        }
        let path = parts.filter { !$0.isEmpty }.joined(separator: " / ")
        return path.isEmpty ? "Top level" : path
    }
}
