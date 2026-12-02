import Foundation
import Testing
@testable import Bookmarker

struct BookmarkWatcherTests {
    @Test func watchesInPlaceWritesAndRepeatedAtomicReplacements() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("AccountBookmarks")
        let destination = directory.appendingPathComponent("Bookmarks.plist")
        let notified = DispatchSemaphore(value: 0)
        let watcher = try await MainActor.run {
            try BookmarkWatcher(files: [source, destination]) { notified.signal() }
        }
        defer { withExtendedLifetime(watcher) {} }
        let unrelated = directory.appendingPathComponent("History")
        try Data([0]).write(to: unrelated)
        #expect(notified.wait(timeout: .now() + 1.5) == .timedOut)
        for (index, target) in [source, source, destination, destination].enumerated() {
            let options: Data.WritingOptions = index == 3 ? [] : .atomic
            try Data([UInt8(index)]).write(to: target, options: options)
            try #require(notified.wait(timeout: .now() + 6) == .success)
        }
    }
}
