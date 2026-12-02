import AppKit
import Combine
import Sparkle

@MainActor
final class Updates: NSObject, SPUUpdaterDelegate, ObservableObject {
    enum Channel: String { case stable, beta }

    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    private let safeToRestart: () -> Bool
    private var postponedInstall: (() -> Void)?
    private var observations: [NSKeyValueObservation] = []

    @Published var channel: Channel {
        didSet {
            UserDefaults.standard.set(channel.rawValue, forKey: "updateChannel")
            controller.updater.resetUpdateCycleAfterShortDelay()
        }
    }

    var automaticChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticDownloads: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }
    var allowsAutomaticDownloads: Bool { controller.updater.allowsAutomaticUpdates }
    var canCheck: Bool { controller.updater.canCheckForUpdates }

    init(safeToRestart: @escaping () -> Bool) {
        self.safeToRestart = safeToRestart
        channel = UserDefaults.standard.string(forKey: "updateChannel").flatMap(Channel.init(rawValue:)) ?? .stable
        super.init()
        let updater = controller.updater
        observations = [
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in self?.changed() },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] _, _ in self?.changed() },
            updater.observe(\.allowsAutomaticUpdates, options: [.new]) { [weak self] _, _ in self?.changed() },
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in self?.changed() }
        ]
    }

    private nonisolated func changed() {
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }

    func start() { controller.startUpdater() }

    func feedURLString(for updater: SPUUpdater) -> String? {
        channel == .beta ? "https://github.com/HenryQW/Bookmarker/releases/download/beta/appcast.xml" : nil
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard !safeToRestart() else { return false }
        postponedInstall = installHandler
        return true
    }

    func resumeInstallIfReady() {
        guard let install = postponedInstall, safeToRestart() else { return }
        postponedInstall = nil
        install()
    }

    func check() {
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }
}

extension NSMenuItem {
    func setSymbol(_ name: String) {
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        if #available(macOS 27.0, *) { preferredImageVisibility = .visible }
    }
}
