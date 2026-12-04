import AppKit
import Foundation
import SwiftUI
import BookmarkerCore

enum LinkHealth: Equatable {
    case success, redirect, broken, temporary, restricted, unsupported
    /// Name resolution, the connection, or the secure handshake failed.
    case unreachable

    var label: String {
        switch self {
        case .success: return "Available"
        case .redirect: return "Redirected"
        case .broken: return "Broken"
        case .temporary: return "Temporarily unavailable"
        case .restricted: return "Access restricted"
        case .unsupported: return "Unsupported URL"
        case .unreachable: return "Could not connect"
        }
    }

    var symbol: String {
        switch self {
        case .success: return "checkmark.circle"
        case .redirect: return "arrow.uturn.right"
        case .broken: return "xmark.circle"
        case .temporary: return "clock"
        case .restricted: return "lock"
        case .unsupported: return "nosign"
        case .unreachable: return "exclamationmark.triangle"
        }
    }
}

/// Checks only the supplied URL. The caller decides when to start each check.
struct LinkHealthChecker {
    private let configuration: URLSessionConfiguration

    init(configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration
    }

    func check(_ address: String?) async throws -> LinkHealth {
        guard let address, let url = URL(string: address), Self.allowed(url) else { return .unsupported }
        try Task.checkCancellation()
        let delegate = HealthSessionDelegate()
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            var response = try await response(for: url, method: "HEAD", session: session, delegate: delegate)
            if response.statusCode == 405 || response.statusCode == 501 {
                try Task.checkCancellation()
                response = try await self.response(for: url, method: "GET", session: session, delegate: delegate)
            }
            try Task.checkCancellation()
            if let failure = delegate.redirectFailure { return failure }
            switch response.statusCode {
            case 200..<300:
                if let destination = response.url, delegate.redirected, Self.signInDestination(destination) { return .restricted }
                return delegate.redirected ? .redirect : .success
            case 300..<400: return .redirect
            case 401, 403, 407, 451: return .restricted
            case 408, 425, 429, 500..<600: return .temporary
            case 400..<500: return .broken
            default: return .temporary
            }
        } catch {
            try Task.checkCancellation()
            guard let code = (error as? URLError)?.code else { return .temporary }
            if code == .userCancelledAuthentication { return .restricted }
            return Self.connectionFailures.contains(code) ? .unreachable : .temporary
        }
    }

    private static let connectionFailures: [URLError.Code] = [
        .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed,
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
    ]

    private func response(for url: URL, method: String, session: URLSession,
                          delegate: HealthSessionDelegate) async throws -> HTTPURLResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if method == "GET" { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request, session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    static func signInDestination(_ url: URL) -> Bool {
        let segments = url.path.lowercased().split(separator: "/")
        return segments.contains { ["login", "signin", "sign-in", "log-in", "servicelogin"].contains($0) }
    }

    fileprivate static func allowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }
}

final class HealthSessionDelegate: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var redirects = 0
    private var blockedRedirect: LinkHealth?
    private var cancelled = false
    private var currentTask: URLSessionDataTask?
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?

    func start(_ request: URLRequest, session: URLSession, continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        let task = session.dataTask(with: request)
        currentTask = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = currentTask
        let pending = continuation
        continuation = nil
        currentTask = nil
        lock.unlock()
        task?.cancel()
        pending?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<HTTPURLResponse, Error>, task: URLSessionTask) {
        lock.lock()
        guard currentTask === task else { lock.unlock(); return }
        let pending = continuation
        continuation = nil
        currentTask = nil
        lock.unlock()
        pending?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        if let response = response as? HTTPURLResponse { finish(.success(response), task: dataTask) }
        else { finish(.failure(URLError(.badServerResponse)), task: dataTask) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(.failure(error ?? URLError(.badServerResponse)), task: task)
    }
    var redirected: Bool {
        lock.lock(); defer { lock.unlock() }
        return redirects > 0
    }
    var redirectFailure: LinkHealth? {
        lock.lock(); defer { lock.unlock() }
        return blockedRedirect
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock()
        let allowed = request.url.map(LinkHealthChecker.allowed) ?? false
        if !allowed { blockedRedirect = .restricted }
        else if redirects >= 5 { blockedRedirect = .temporary }
        let follow = blockedRedirect == nil
        if follow { redirects += 1 }
        lock.unlock()
        guard follow else {
            completionHandler(nil)
            return
        }
        var clean = request
        for header in ["Authorization", "Proxy-Authorization", "Cookie", "Referer"] {
            clean.setValue(nil, forHTTPHeaderField: header)
        }
        completionHandler(clean)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            // Declining a credential challenge can otherwise surface as a generic cancelled request.
            finish(.failure(URLError(.userCancelledAuthentication)), task: task)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

enum LinkCheckState: Equatable {
    case notChecked, waiting, checking, result(LinkHealth)

    var label: String {
        switch self {
        case .notChecked: return "Not checked"
        case .waiting: return "Waiting"
        case .checking: return "Checking…"
        case .result(let health): return health.label
        }
    }

    /// Order of the Status column: problems first, links without a result last.
    var rank: Int {
        switch self {
        case .result(.broken): return 0
        case .result(.unreachable): return 1
        case .result(.restricted): return 2
        case .result(.temporary): return 3
        case .result(.unsupported): return 4
        case .result(.redirect): return 5
        case .result(.success): return 6
        case .checking: return 7
        case .waiting: return 8
        case .notChecked: return 9
        }
    }
}

struct HealthRow: Identifiable {
    let item: ChromeItem
    let state: LinkCheckState

    var id: String { item.guid }
    var title: String { item.title.isEmpty ? "Untitled" : item.title }
    var address: String { item.url ?? "" }
    var rank: Int { state.rank }
}

/// Holds the selection and the results of Link Health. The owner decides how long they live.
/// A check starts only from `start`, with the links that the caller passes.
@MainActor
final class HealthViewModel: ObservableObject {
    struct Outcome: Equatable {
        let url: String?
        let health: LinkHealth
    }

    @Published var selection = Set<String>()
    @Published var search = ""
    /// Empty keeps the library order.
    @Published var sortOrder: [KeyPathComparator<HealthRow>] = []
    @Published private(set) var results: [String: Outcome] = [:]
    @Published private(set) var waiting = Set<String>()
    @Published private(set) var current: String?
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var checking = false
    private(set) var task: Task<Void, Never>?

    /// A result belongs to the address that was checked. An edited address reads as not checked.
    func state(for item: ChromeItem) -> LinkCheckState {
        if current == item.guid { return .checking }
        if waiting.contains(item.guid) { return .waiting }
        if let outcome = results[item.guid], outcome.url == item.url { return .result(outcome.health) }
        return .notChecked
    }

    /// The bookmarks that match the search, in the order that the table shows.
    func rows(_ items: [ChromeItem]) -> [HealthRow] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = items.filter { $0.kind == .bookmark }
            .map { HealthRow(item: $0, state: state(for: $0)) }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.address.localizedCaseInsensitiveContains(query) }
        return sortOrder.isEmpty ? rows : rows.sorted(using: sortOrder)
    }

    /// Drops selected rows that the search or a reload hid, so a check never includes an unseen link.
    func keepVisibleSelection(_ items: [ChromeItem]) {
        let visible = selection.intersection(rows(items).map(\.id))
        if visible != selection { selection = visible }
    }

    /// Checks the given links one at a time. An earlier result stays until a new result replaces it.
    func start(_ items: [ChromeItem],
               check: @escaping @Sendable (String?) async throws -> LinkHealth = { try await LinkHealthChecker().check($0) }) {
        guard !items.isEmpty, !checking else { return }
        checking = true
        completed = 0
        total = items.count
        waiting = Set(items.map(\.guid))
        task = Task {
            for item in items {
                if Task.isCancelled { break }
                self.waiting.remove(item.guid)
                self.current = item.guid
                do {
                    let health = try await check(item.url)
                    try Task.checkCancellation()
                    self.results[item.guid] = Outcome(url: item.url, health: health)
                    self.completed += 1
                } catch { break }
            }
            self.waiting = []
            self.current = nil
            self.checking = false
            self.task = nil
        }
    }

    func cancel() { task?.cancel() }
}

struct HealthView: View {
    let items: [ChromeItem]
    @ObservedObject var model: HealthViewModel

    var body: some View {
        let rows = model.rows(items)
        let selected = rows.filter { model.selection.contains($0.id) }.map(\.item)
        let shown: String = model.search.isEmpty ? (rows.count == 1 ? "1 bookmark" : "\(rows.count) bookmarks") : "\(rows.count) found"
        VStack(spacing: 0) {
            Table(rows, selection: $model.selection, sortOrder: $model.sortOrder) {
                TableColumn("Bookmark", value: \.title) { row in
                    Text(row.title).lineLimit(1).help(row.title)
                }
                .width(min: 130, ideal: 235)
                TableColumn("Status", value: \.rank) { row in
                    HealthStatusLabel(state: row.state)
                }
                .width(min: 160, ideal: 160, max: 190)
                TableColumn("Address", value: \.address) { row in
                    Text(row.address.isEmpty ? "No address" : row.address)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(row.address)
                }
                .width(min: 160, ideal: 220)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .copyable(selected.isEmpty ? [] : [selected.compactMap(\.url).joined(separator: "\n")])
            .contextMenu(forSelectionType: String.self) { ids in
                BookmarkLinkActions(items: items.filter { ids.contains($0.guid) })
            }
            .overlay {
                if rows.isEmpty {
                    WorkspaceMessage.search(query: model.search, empty: "No bookmarks to check", noMatches: "No matching bookmarks")
                }
            }
            WorkspaceActionBar { footer(selected, shown: shown) }
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: "Search bookmarks")
        .onChange(of: items) { newItems in model.keepVisibleSelection(newItems) }
        .onChange(of: model.search) { _ in model.keepVisibleSelection(items) }
        .onAppear { model.keepVisibleSelection(items) }
    }

    private func footer(_ selected: [ChromeItem], shown: String) -> some View {
        // The button names the exact number of links that a click checks.
        let checkTitle: String = selected.isEmpty ? "Check Selected Links" : (selected.count == 1 ? "Check 1 Link" : "Check \(selected.count) Links")
        return HStack(spacing: 12) {
            if model.checking {
                Text("Checking \(min(model.completed + 1, model.total)) of \(model.total)").font(.callout).monospacedDigit()
                ProgressView(value: Double(model.completed), total: Double(max(model.total, 1)))
                    .frame(maxWidth: 220)
                    .accessibilityLabel("Link check progress")
                Spacer()
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
            } else {
                Text(idleStatus(selected.count, shown: shown)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button(checkTitle) { model.start(selected) }.disabled(selected.isEmpty)
            }
        }
    }

    private func idleStatus(_ count: Int, shown: String) -> String {
        var parts = [shown]
        if model.total > 0 {
            parts.append(model.completed == model.total ? "Checked \(model.total)" : "Stopped after \(model.completed) of \(model.total)")
        }
        parts.append(count == 0 ? "Select bookmarks to check their links" : "\(count) selected")
        return parts.joined(separator: " · ")
    }
}

/// Each result has a symbol and words, so no state depends on colour.
private struct HealthStatusLabel: View {
    let state: LinkCheckState

    var body: some View {
        switch state {
        case .notChecked, .waiting:
            Text(state.label).foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(state.label)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.label)
        case .result(let health):
            Label {
                Text(health.label)
            } icon: {
                Image(systemName: health.symbol).foregroundStyle(color(for: health))
            }
        }
    }

    private func color(for health: LinkHealth) -> Color {
        switch health {
        case .success: return Color(nsColor: .systemGreen)
        case .redirect: return Color(nsColor: .systemBlue)
        case .broken: return Color(nsColor: .systemRed)
        case .temporary, .restricted, .unreachable: return Color(nsColor: .systemOrange)
        case .unsupported: return .secondary
        }
    }
}

/// Commands act only on the bookmark rows the user chose.
struct BookmarkLinkActions: View {
    let addresses: [String]
    private let links: [URL]

    init(items: [ChromeItem]) {
        addresses = items.compactMap(\.url)
        links = addresses.compactMap(URL.init(string:)).filter(LinkHealthChecker.allowed)
    }

    var canOpen: Bool { (1...10).contains(links.count) }

    func open() {
        guard canOpen else { return }
        for link in links { NSWorkspace.shared.open(link) }
    }

    func copyAddresses() {
        guard !addresses.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addresses.joined(separator: "\n"), forType: .string)
    }

    var body: some View {
        if !addresses.isEmpty {
            Button(links.count > 1 ? "Open \(links.count) Links" : "Open Link", action: open)
                .disabled(!canOpen)
            Button(addresses.count > 1 ? "Copy \(addresses.count) Addresses" : "Copy Address", action: copyAddresses)
        }
    }
}
