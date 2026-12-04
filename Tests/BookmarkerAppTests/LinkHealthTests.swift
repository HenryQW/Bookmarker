import Foundation
import Testing
import BookmarkerCore
@testable import Bookmarker

private final class HealthProtocol: URLProtocol {
    static let lock = NSLock()
    static var requests: [URLRequest] = []
    static var statuses: [Int] = []
    static var stopped = false

    static func reset(_ statuses: [Int]) {
        lock.lock(); defer { lock.unlock() }
        requests = []
        self.statuses = statuses
        stopped = false
    }

    static func snapshot() -> ([URLRequest], Bool) {
        lock.lock(); defer { lock.unlock() }
        return (requests, stopped)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let status = Self.statuses.removeFirst()
        Self.lock.unlock()
        if status == 0 { return }
        if status < 0 {
            let code = URLError.Code(rawValue: status) ?? .unknown
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.stopped = true
    }
}

@Suite(.serialized)
struct LinkHealthTests {
    @Test func checksOnlyRequestedURLsAndFallsBackToBoundedGet() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HealthProtocol.self]
        let checker = LinkHealthChecker(configuration: config)
        HealthProtocol.reset([405, 200, 501, 200, 404, 429, 403, 302, 200, URLError.timedOut.rawValue])

        #expect(try await checker.check("file:///tmp/bookmark") == .unsupported)
        #expect(try await checker.check("https://user@example.test") == .unsupported)
        #expect(try await checker.check("https://example.test/fallback") == .success)
        #expect(try await checker.check("https://example.test/fallback-501") == .success)
        #expect(try await checker.check("https://example.test/missing") == .broken)
        #expect(try await checker.check("https://example.test/busy") == .temporary)
        #expect(try await checker.check("https://example.test/private") == .restricted)
        #expect(try await checker.check("https://example.test/redirect") == .redirect)
        #expect(try await checker.check("https://example.test/ok") == .success)
        #expect(try await checker.check("https://example.test/timeout") == .temporary)

        let requests = HealthProtocol.snapshot().0
        #expect(requests.count == 10)
        #expect(requests[0].httpMethod == "HEAD")
        #expect(requests[1].httpMethod == "GET")
        #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=0-0")
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil && $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    @Test func nameAndSecureConnectionFailuresReadAsCouldNotConnect() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HealthProtocol.self]
        let checker = LinkHealthChecker(configuration: config)
        HealthProtocol.reset([URLError.cannotFindHost.rawValue, URLError.secureConnectionFailed.rawValue])

        #expect(try await checker.check("https://missing.test/") == .unreachable)
        #expect(try await checker.check("https://badtls.test/") == .unreachable)
        #expect(LinkHealth.unreachable.label == "Could not connect")
        #expect(HealthProtocol.snapshot().0.count == 2)
    }

    @Test @MainActor func requestCancellationLeavesTheRestOfTheBatchRunning() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HealthProtocol.self]
        let checker = LinkHealthChecker(configuration: config)
        HealthProtocol.reset([URLError.userCancelledAuthentication.rawValue, URLError.cancelled.rawValue, 200])
        let items = (0..<3).map {
            ChromeItem(guid: "link-\($0)", parentGUID: nil, index: $0, kind: .bookmark,
                       title: "Example", url: "https://example.test/\($0)")
        }
        let model = HealthViewModel()
        model.start(items) { try await checker.check($0) }
        await model.task?.value
        #expect(model.completed == 3)
        #expect(items.map { model.state(for: $0) } == [.result(.restricted), .result(.temporary), .result(.success)])
    }

    @Test func cancelledCheckDoesNotSendRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HealthProtocol.self]
        HealthProtocol.reset([])
        let checker = LinkHealthChecker(configuration: config)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await checker.check("https://example.test/cancelled")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(HealthProtocol.snapshot().0.isEmpty)
    }
    @Test func redirectsStripCredentialsAndStopAtLimit() throws {
        let delegate = HealthSessionDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = try #require(URL(string: "https://example.test/start"))
        let task = session.dataTask(with: original)
        let response = try #require(HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil, headerFields: nil))
        var request = URLRequest(url: try #require(URL(string: "https://other.test/")))
        for header in ["Authorization", "Proxy-Authorization", "Cookie", "Referer"] {
            request.setValue("private", forHTTPHeaderField: header)
        }
        for _ in 0..<5 {
            var redirected: URLRequest?
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { redirected = $0 }
            let safe = try #require(redirected)
            for header in ["Authorization", "Proxy-Authorization", "Cookie", "Referer"] {
                #expect(safe.value(forHTTPHeaderField: header) == nil)
            }
        }
        var followed = true
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { followed = $0 != nil }
        #expect(!followed)
        #expect(delegate.redirectFailure == .temporary)

        let invalid = HealthSessionDelegate()
        request.url = URL(string: "https://user@example.test/")
        invalid.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { followed = $0 != nil }
        #expect(!followed)
        #expect(invalid.redirectFailure == .restricted)
    }

    @Test func cancellationStopsAnActiveRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HealthProtocol.self]
        HealthProtocol.reset([0])
        let task = Task { try await LinkHealthChecker(configuration: config).check("https://example.test/wait") }
        for _ in 0..<100 where HealthProtocol.snapshot().0.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(HealthProtocol.snapshot().0.count == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        for _ in 0..<100 where !HealthProtocol.snapshot().1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(HealthProtocol.snapshot().1)
    }

}

private final class CheckCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count
    }
}

/// These tests pass their own check function, so they send no request.
struct HealthViewModelTests {
    private func bookmarks(_ count: Int) -> [ChromeItem] {
        (0..<count).map {
            ChromeItem(guid: "link-\($0)", parentGUID: nil, index: $0, kind: .bookmark, title: "Link \($0)", url: "https://example.test/\($0)")
        }
    }

    @Test @MainActor func cancelKeepsEarlierResultsAndChecksNoFurtherLink() async throws {
        let items = bookmarks(12)
        let model = HealthViewModel()
        model.start(items) { _ in .success }
        await model.task?.value
        #expect(model.completed == 12)
        #expect(items.allSatisfy { model.state(for: $0) == .result(.success) })

        let calls = CheckCounter()
        model.start(items) { _ in
            if calls.next() < 3 { return .broken }
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .broken
        }
        let run = model.task
        for _ in 0..<200 where calls.value < 3 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(model.checking)
        #expect(model.state(for: items[2]) == .checking)
        #expect(model.state(for: items[3]) == .waiting)

        model.cancel()
        await run?.value
        #expect(calls.value == 3)
        #expect(!model.checking)
        #expect(model.completed == 2)
        #expect(model.total == 12)
        let expected: [LinkCheckState] = [.result(.broken), .result(.broken)] + Array(repeating: .result(.success), count: 10)
        #expect(items.map { model.state(for: $0) } == expected)
    }

    @Test @MainActor func resultFollowsTheCheckedAddressAndSearchNarrowsTheSelection() async {
        let items = bookmarks(3)
        let model = HealthViewModel()
        model.start([items[0]]) { _ in .redirect }
        await model.task?.value
        var edited = items[0]
        edited.url = "https://example.test/moved"
        #expect(model.state(for: items[0]) == .result(.redirect))
        #expect(model.state(for: edited) == .notChecked)

        model.selection = Set(items.map(\.guid))
        model.search = "link 1"
        model.keepVisibleSelection(items)
        #expect(model.rows(items).map(\.id) == ["link-1"])
        #expect(model.selection == ["link-1"])
    }
}
