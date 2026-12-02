import AppKit
import Sparkle
import Testing
@testable import Bookmarker

@MainActor
struct UpdatesTests {
    @Test func channelAndPostponedRestart() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "updateChannel")
        defer {
            if let previous { defaults.set(previous, forKey: "updateChannel") }
            else { defaults.removeObject(forKey: "updateChannel") }
        }
        defaults.set("stable", forKey: "updateChannel")
        var safe = false, installs = 0
        let updates = Updates { safe }
        let checks = updates.automaticChecks, downloads = updates.automaticDownloads
        defer {
            updates.automaticChecks = checks
            updates.automaticDownloads = downloads
        }
        updates.automaticChecks = true
        #expect(updates.automaticChecks)
        #expect(updates.allowsAutomaticDownloads)
        updates.automaticDownloads = true
        #expect(updates.automaticDownloads)
        updates.automaticChecks = false
        #expect(!updates.allowsAutomaticDownloads)
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        #expect(updates.channel == .stable)
        #expect(updates.feedURLString(for: updater) == nil)
        updates.channel = .beta
        #expect(defaults.string(forKey: "updateChannel") == "beta")
        #expect(updates.feedURLString(for: updater) == "https://github.com/HenryQW/Bookmarker/releases/download/beta/appcast.xml")
        updates.channel = .stable
        #expect(updates.feedURLString(for: updater) == nil)

        let item = try #require(SUAppcastItem(dictionary: ["sparkle:version": "2", "link": "https://example.com"]))
        #expect(updates.updater(updater, shouldPostponeRelaunchForUpdate: item) { installs += 1 })
        updates.resumeInstallIfReady()
        #expect(installs == 0)
        safe = true
        updates.resumeInstallIfReady()
        updates.resumeInstallIfReady()
        #expect(installs == 1)
        #expect(!updates.updater(updater, shouldPostponeRelaunchForUpdate: item) { installs += 1 })
    }
}
