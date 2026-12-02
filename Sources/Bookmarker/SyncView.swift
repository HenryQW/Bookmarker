import SwiftUI
import BookmarkerCore

enum SyncKind {
    case ok, working, attention, stopped

    var symbol: String {
        switch self {
        case .ok, .working: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .stopped: return "xmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .ok, .working: return .green
        case .attention: return .orange
        case .stopped: return .red
        }
    }
}

/// The one name and the one set of choices for the review limit in the window and both menus.
enum ReviewLimit {
    static let name = "Review Limit"
    static let presets = [0, 10, 25, 50, 100]
    static let explanation = "A sync that changes more items than this limit waits for your review. A folder counts as one item."

    static func title(_ value: Int) -> String {
        value == 0 ? "Every change" : value == 1 ? "1 item" : "\(value) items"
    }

    static func parse(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), value >= 0 else { return nil }
        return value
    }
}

/// Both Sync and its review sheet distinguish writes from existing items that will be linked.
struct ChangeSummary: Equatable {
    let safariWrites: Int
    let linkedItems: Int
    var text: String {
        let writes = "\(safariWrites) Safari \(safariWrites == 1 ? "change" : "changes")"
        return linkedItems == 0 ? writes : "\(writes) · \(linkedItems) linked"
    }
}

@MainActor
final class SyncOverview: ObservableObject {
    @Published var libraryItems: [ChromeItem]?
    @Published var libraryError: String?
    @Published var history: [HistoryEntry] = []
    @Published var kind = SyncKind.working
    @Published var status = "Starting"
    @Published var detail = ""
    @Published var changes: ChangeSummary?
    @Published var threshold = 25
    @Published var actionTitle = "Sync Now"
    @Published var canAct = false
    @Published var showsSyncNow = false
    @Published var canSync = false
    @Published var canChangeLimit = true
    @Published var monitoringUnavailable = false
    var setLimit: (Int) -> Void = { _ in }
}

struct SyncView: View {
    @ObservedObject var model: SyncOverview
    let sync: () -> Void
    let review: () -> Void
    let changeLimit: () -> Void

    private let customLimit = -1
    private var limit: Binding<Int> {
        Binding(get: { model.threshold }, set: { value in
            // Let the pop-up menu close before the custom dialog runs.
            if value == customLimit { DispatchQueue.main.async(execute: changeLimit) } else { model.setLimit(value) }
        })
    }

    var body: some View {
        GeometryReader { geometry in
            Form {
                Group {
                    Section {
                        HStack(alignment: .top, spacing: 12) {
                            Group {
                                if model.kind == .working {
                                    ProgressView().controlSize(.regular)
                                } else {
                                    Image(systemName: model.kind.symbol).font(.system(size: 26))
                                        .foregroundStyle(model.kind.tint)
                                }
                            }
                            .frame(width: 30, height: 30).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.status).font(.title2.weight(.semibold))
                                    .accessibilityAddTraits(.isHeader)
                                    .accessibilityValue(model.kind == .working ? "In progress" : "")
                                Text("Google Chrome · Profile 1 → Safari · Favorites")
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("From Google Chrome, Profile 1, to Safari Favorites")
                                if let changes = model.changes {
                                    Text(changes.text).font(.body.weight(.medium)).monospacedDigit()
                                }
                                if !model.detail.isEmpty {
                                    Text(model.detail).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if model.monitoringUnavailable {
                                    Label("Automatic monitoring unavailable", systemImage: "exclamationmark.triangle")
                                }
                                HStack(spacing: 8) {
                                    Button(model.actionTitle, action: review).buttonStyle(.borderedProminent).disabled(!model.canAct)
                                    if model.showsSyncNow {
                                        Button("Sync Now", action: sync).disabled(!model.canSync)
                                    }
                                }.padding(.top, 4)
                            }
                        }
                    }
                    Section {
                        Picker(ReviewLimit.name, selection: limit) {
                            ForEach(ReviewLimit.presets, id: \.self) { Text(ReviewLimit.title($0)).tag($0) }
                            if !ReviewLimit.presets.contains(model.threshold) {
                                Text(ReviewLimit.title(model.threshold)).tag(model.threshold)
                            }
                            Divider()
                            Text("Custom…").tag(customLimit)
                        }
                        .disabled(!model.canChangeLimit)
                    } footer: {
                        Text(ReviewLimit.explanation)
                    }
                }.frame(minWidth: max(0, geometry.size.width - 60), alignment: .leading)
            }
            .formStyle(.grouped)
        }
    }
}
