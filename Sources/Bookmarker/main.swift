import AppKit
import SwiftUI
import Foundation
import BookmarkerCore
import Darwin
import Combine

private let chromeURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Google/Chrome/Profile 1/AccountBookmarks")
private func readChrome() throws -> Data {
    do { return try Data(contentsOf: chromeURL) }
    catch let error as CocoaError where error.code == .fileReadNoPermission {
        throw AppError.message("macOS denied Bookmarker access to Chrome bookmarks. In System Settings, open Privacy & Security, then Full Disk Access. Enable Bookmarker, quit the utility, and reopen it.")
    }
}

private let supportURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ChromeToSafari", isDirectory: true)

private struct Candidate {
    let plan: SyncPlan
    let chromeData: Data
    let snapshot: SafariSnapshot
    let initial: Bool
    var proposedCleanup: CleanupLibrary? = nil
    var batchTitle: String? = nil
    var isUndo = false
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var item: NSStatusItem!
    private let menuLogo: NSImage? = {
        let image = Bundle.main.image(forResource: "BookmarkerMenu") ?? NSImage(systemSymbolName: "bookmark", accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }()
    private let navigation = WorkspaceNavigation()
    private let overview = SyncOverview()
    private lazy var window: NSWindow = {
        let content = WorkspaceView(model: overview, sync: syncNow, review: primaryAction, changeLimit: customThreshold,
                                    loadLibrary: loadLibrary, propose: proposeCleanup, inspect: inspectCleanup, undo: undoCleanup,
                                    navigation: navigation, updates: updates)
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.styleMask.insert(.fullSizeContentView)
        window.title = WorkspaceView.Page.sync.rawValue
        window.contentMinSize = NSSize(width: 800, height: 480)
        window.setContentSize(NSSize(width: 980, height: 650))
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("BookmarkerMainWindow")
        return window
    }()
    private let queue = DispatchQueue(label: "wang.henry.ChromeToSafari.sync")
    private var loadedChrome: Data?
    private var loadSequence = 0
    private let store = StateStore(file: supportURL.appendingPathComponent("state.json"))
    private var state = StoredState()
    private var writer: Writer!
    private var watcher: BookmarkWatcher?
    private var updates: Updates?
    private var needsCheck = false
    private var lockFD: Int32 = -1
    private var busy = false {
        didSet {
            if !busy && resumeAfterBusy {
                resumeAfterBusy = false
                DispatchQueue.main.async { [weak self] in self?.loadStateAndResume() }
            } else if !busy && needsCheck { DispatchQueue.main.async { [weak self] in self?.checkIfNeeded() } }
        }
    }
    private var candidate: Candidate?
    private var kind = SyncKind.working
    private var status = "Starting"
    private var detail = ""
    private var resumeAfterBusy = false
    private var stateUnavailable = false
    private var recoveryAmbiguous = false
    private var readOnlyPreview = false
    private typealias DisplayStatus = (kind: SyncKind, status: String, detail: String)
    private var displayStatus: DisplayStatus { (kind, status, detail) }

    private func restore(_ previous: DisplayStatus) {
        show(previous.kind, previous.status, previous.detail)
    }
    private var threshold: Int { UserDefaults.standard.object(forKey: "threshold") as? Int ?? 25 }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        configureMainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = ""
        overview.setLimit = { [weak self] in self?.setLimit($0) }
        do {
            try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lockFD = open(supportURL.appendingPathComponent("app.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                throw AppError.message("Another Bookmarker instance is already running.")
            }
            if Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil {
                updates = Updates { [weak self] in
                    guard let self else { return false }
                    return !self.busy && !self.stateUnavailable && self.state.pending == nil
                }
            }
            guard let executable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("BookmarkerWriter") else {
                throw AppError.message("The bundled bookmark writer is missing. Rebuild the app.")
            }
            writer = Writer(executable: executable, lockFD: lockFD)
            let safariURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Safari/Bookmarks.plist")
            do { watcher = try BookmarkWatcher(files: [chromeURL, safariURL]) { [weak self] in self?.bookmarkEvent() } }
            catch { NSLog("Bookmark watcher failed: %@", error.localizedDescription) }
            let notifications = NSWorkspace.shared.notificationCenter
            notifications.addObserver(self, selector: #selector(safariDidQuit(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
            notifications.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenUnlocked(_:)), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenLocked(_:)), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
            loadStateAndResume()
        } catch {
            show(.stopped, "Cannot start", error.localizedDescription)
        }
        updates?.start()
        refreshMenu()
        openWindow()
    }

    @objc private func openWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        showPage(.settings)
    }

    private var canNavigate: Bool { window.attachedSheet == nil && NSApp.modalWindow == nil }

    private func showPage(_ page: WorkspaceView.Page) {
        guard canNavigate else { return }
        navigation.page = page
        openWindow()
    }

    @objc private func selectPage(_ sender: NSMenuItem) {
        if let page = WorkspaceView.Page(rawValue: sender.title) { showPage(page) }
    }

    @objc private func toggleSidebar() {
        guard window.isKeyWindow, canNavigate else { return }
        navigation.toggleSidebar()
    }

    @objc private func reloadBookmarks() {
        guard window.isKeyWindow, canNavigate, navigation.page.readsLibrary else { return }
        loadLibrary()
    }

    // The AppKit Edit menu falls back here when the SwiftUI icon grid has the selection.
    private var selectedIconLinks: BookmarkLinkActions? {
        guard window.isKeyWindow, canNavigate, navigation.page == .folders,
              UserDefaults.standard.string(forKey: FolderViewMode.preferenceKey) == FolderViewMode.icons.rawValue,
              !navigation.bookmarkSelection.isEmpty, let items = overview.libraryItems else { return nil }
        return BookmarkLinkActions(items: items.filter {
            $0.parentGUID == navigation.folderPath.last && navigation.bookmarkSelection.contains($0.guid)
        })
    }

    @objc(copy:) private func copySelectedIcons(_ sender: Any?) { selectedIconLinks?.copyAddresses() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copySelectedIcons(_:)): return selectedIconLinks?.addresses.isEmpty == false
        case #selector(selectPage(_:)):
            item.state = item.title == navigation.page.rawValue ? .on : .off
            return canNavigate
        case #selector(openSettings): return canNavigate
        case #selector(toggleSidebar):
            item.title = navigation.columns == .detailOnly ? "Show Sidebar" : "Hide Sidebar"
            return window.isKeyWindow && canNavigate
        case #selector(reloadBookmarks): return window.isKeyWindow && canNavigate && navigation.page.readsLibrary
        case #selector(customThreshold): return !busy && canNavigate
        default: return true
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWindow()
        return true
    }

    private func configureMainMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = submenu("Bookmarker")
        app.addItem(withTitle: "About Bookmarker", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: ReviewLimit.name + "…", action: #selector(customThreshold), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Bookmarker", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Bookmarker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        edit.addItem(.separator())
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let view = submenu("View")
        for page in WorkspaceView.Page.allCases where page != .settings {
            view.addItem(withTitle: page.rawValue, action: #selector(selectPage(_:)), keyEquivalent: "").target = self
        }
        view.addItem(.separator())
        let sidebar = view.addItem(withTitle: "Hide Sidebar", action: #selector(toggleSidebar), keyEquivalent: "s")
        sidebar.target = self
        sidebar.keyEquivalentModifierMask = [.control, .command]
        view.addItem(withTitle: "Reload Bookmarks", action: #selector(reloadBookmarks), keyEquivalent: "r").target = self
        let windows = submenu("Window")
        windows.addItem(withTitle: "Open Bookmarker", action: #selector(openWindow), keyEquivalent: "1").target = self
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readOnlyPreview { return .terminateNow }
        if busy {
            if window.attachedSheet != nil {
                alert(title: "Review Is Open", text: "Close the bookmark review before quitting Bookmarker.")
                return .terminateCancel
            }
            alert(title: "Sync in Progress", text: "Wait for the current bookmark operation to finish before quitting.")
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher = nil
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if lockFD >= 0 { close(lockFD) }
    }

    private func refreshMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func entry(_ title: String, symbol: String, action: Selector? = nil, key: String = "") -> NSMenuItem {
            let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
            row.setSymbol(symbol)
            row.target = self
            return row
        }
        func note(_ title: String) {
            let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            row.isEnabled = false
            menu.addItem(row)
        }

        // The status, one line of detail, and the action that answers them come first.
        if #available(macOS 14.0, *) { menu.addItem(.sectionHeader(title: status)) } else { note(status) }
        var changes: ChangeSummary?
        if !stateUnavailable, state.pending == nil, let candidate, candidate.plan.conflicts.isEmpty {
            changes = ChangeSummary(safariWrites: candidate.plan.changeCount, linkedItems: candidate.plan.adoptedGUIDs.count)
        }
        if let line = changes?.text ?? detail.split(separator: "\n").first.map(String.init) {
            note(line.count > 80 ? String(line.prefix(79)) + "…" : line)
            menu.items.last?.toolTip = detail
        }
        if watcher == nil && writer != nil {
            let warning = entry("Automatic monitoring unavailable", symbol: "exclamationmark.triangle")
            warning.isEnabled = false
            menu.addItem(warning)
        }

        let review: NSMenuItem?
        if writer == nil {
            review = nil
        } else if stateUnavailable {
            review = entry("Retry State Access", symbol: "arrow.clockwise", action: #selector(primaryAction))
        } else if state.pending != nil {
            review = entry(recoveryAmbiguous ? "Check Recovery Again…" : "Review Recovery…", symbol: "clock.arrow.circlepath", action: #selector(primaryAction))
        } else if let candidate {
            review = candidate.plan.conflicts.isEmpty
                ? entry("Review Changes…", symbol: "list.bullet.rectangle", action: #selector(primaryAction))
                : entry("Resolve Conflicts…", symbol: "arrow.triangle.branch", action: #selector(primaryAction))
        } else {
            review = nil
        }
        if let review {
            review.isEnabled = !busy
            menu.addItem(review)
        }
        let sync = entry("Sync Now", symbol: "arrow.triangle.2.circlepath", action: #selector(syncNow))
        sync.isEnabled = !busy && !stateUnavailable && state.pending == nil && writer != nil
        menu.addItem(sync)
        menu.addItem(.separator())
        menu.addItem(entry("Open Bookmarker", symbol: "macwindow", action: #selector(openWindow)))
        menu.addItem(.separator())

        let limits = NSMenu()
        for value in ReviewLimit.presets {
            let option = entry(ReviewLimit.title(value), symbol: value == 0 ? "list.bullet.rectangle" : "number", action: #selector(setThreshold(_:)))
            option.tag = value
            option.state = value == threshold ? .on : .off
            limits.addItem(option)
        }
        limits.addItem(.separator())
        let preset = ReviewLimit.presets.contains(threshold)
        let custom = entry(preset ? "Custom…" : "Custom (\(ReviewLimit.title(threshold)))…", symbol: "pencil", action: #selector(customThreshold))
        custom.state = preset ? .off : .on
        limits.addItem(custom)
        let limitItem = entry(ReviewLimit.name, symbol: "slider.horizontal.3")
        limitItem.submenu = limits
        limitItem.isEnabled = !busy
        menu.addItem(limitItem)
        menu.addItem(entry("Settings…", symbol: "gearshape", action: #selector(openSettings)))
        menu.addItem(.separator())
        let quit = entry("Quit Bookmarker", symbol: "power", action: #selector(NSApplication.terminate(_:)), key: "q")
        quit.target = NSApp
        menu.addItem(quit)
        overview.history = state.library.historyWithCounts.map { entry, count in
            HistoryEntry(id: entry.id, name: entry.name, date: entry.date, changeCount: count)
        }
        overview.kind = kind
        overview.status = status
        overview.detail = detail
        overview.changes = changes
        // The window shows one prominent action: the menu's review action, else Sync Now.
        // Without a writer, no bookmark action is safe, so the action is to quit.
        overview.actionTitle = review?.title ?? (writer == nil ? quit.title : sync.title)
        overview.canAct = review?.isEnabled ?? (writer == nil || sync.isEnabled)
        overview.showsSyncNow = review != nil && state.pending == nil
        overview.canSync = sync.isEnabled
        overview.canChangeLimit = !busy
        overview.threshold = threshold
        overview.monitoringUnavailable = watcher == nil && writer != nil
        item.menu = menu
        let needsAttention = kind == .attention || kind == .stopped
        item.button?.image = needsAttention ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil) : menuLogo
        item.button?.setAccessibilityLabel("Bookmarker: \(status)")
        item.button?.toolTip = "Bookmarker: \(status)"
        updates?.resumeInstallIfReady()
    }

    private func show(_ kind: SyncKind, _ status: String, _ detail: String = "") {
        self.kind = kind; self.status = status; self.detail = detail
    }

    @objc private func customThreshold() {
        guard !busy else { return }
        let alert = NSAlert()
        alert.messageText = ReviewLimit.name
        alert.informativeText = ReviewLimit.explanation + " Enter a whole number. Enter 0 to review every change."
        let field = NSTextField(string: String(threshold))
        field.frame.size = NSSize(width: 180, height: 24)
        field.setAccessibilityLabel(ReviewLimit.name)
        alert.accessoryView = field
        // Save is unavailable while the entry is invalid, so the dialog stays open and keeps the entry.
        let validation = LimitEntry(save: alert.addButton(withTitle: "Save"))
        field.delegate = validation
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        // The field holds its delegate weakly.
        let response = withExtendedLifetime(validation) { alert.runModal() }
        guard response == .alertFirstButtonReturn, let value = ReviewLimit.parse(field.stringValue) else { return }
        saveLimit(value)
    }

    @objc private func setThreshold(_ sender: NSMenuItem) { setLimit(sender.tag) }

    private func setLimit(_ value: Int) {
        guard !busy else { return }
        saveLimit(value)
    }

    private func saveLimit(_ value: Int) {
        // A new limit applies from the next check. A check here could write to Safari without a review.
        UserDefaults.standard.set(value, forKey: "threshold")
        refreshMenu()
    }

    @objc private func syncNow() {
        guard !busy, !stateUnavailable, state.pending == nil, writer != nil else { return }
        candidate = nil
        check()
    }
    @objc private func primaryAction() {
        guard !busy else { return }
        guard writer != nil else { NSApp.terminate(nil); return }
        if stateUnavailable { loadStateAndResume(); return }
        if state.pending != nil { recover() }
        else if let candidate, !candidate.plan.conflicts.isEmpty { resolve(candidate) }
        else if let candidate { review(candidate) }
        else { check() }
    }
    @objc private func safariDidQuit(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == "com.apple.Safari" { bookmarkEvent() }
    }

    @objc private func didWake(_ notification: Notification) {
        if stateUnavailable { loadStateAndResume() } else { bookmarkEvent() }
    }

    @objc private func screenLocked(_ notification: Notification) {
        stateUnavailable = true
        candidate = nil
        show(.attention, "Sync paused", StateUnavailable().localizedDescription)
        refreshMenu()
    }

    @objc private func screenUnlocked(_ notification: Notification) {
        if stateUnavailable { loadStateAndResume() }
    }

    private func loadStateAndResume() {
        guard writer != nil else { return }
        guard !busy else { resumeAfterBusy = true; return }
        do {
            let previousLibrary = state.library
            state = try store.load()
            stateUnavailable = false
            if previousLibrary != state.library && navigation.page.readsLibrary { loadLibrary() }
            if state.pending != nil { show(.attention, "Recovery required", "Review the interrupted sync before continuing.") }
            else if state.committed.folderUUID == nil { show(.attention, "First sync needs review", "Choose Sync Now to review the first sync.") }
            else { check() }
        } catch is StateUnavailable {
            stateUnavailable = true
            show(.attention, "Sync paused", StateUnavailable().localizedDescription)
        } catch { writer = nil; fail(error) }
        refreshMenu()
    }

    private func bookmarkEvent() {
        needsCheck = true
        checkIfNeeded()
    }

    private func checkIfNeeded() {
        guard needsCheck, !busy, !stateUnavailable, candidate == nil, state.pending == nil,
              state.committed.folderUUID != nil, writer != nil else { return }
        check()
    }

    private func check() {
        guard !busy, !stateUnavailable, state.pending == nil, writer != nil else { return }
        needsCheck = false
        busy = true; show(.working, "Checking bookmarks"); refreshMenu()
        let previous = state.committed, threshold = self.threshold, writer = self.writer!, library = state.library
        queue.async {
            let result: Result<Candidate, Error> = Result {
                let data = try readChrome()
                let chrome = try library.effective(ChromeBookmarks.parse(data))
                let snapshot = try writer.snapshot()
                let initial = previous.folderUUID == nil
                let plan = try SyncPlanner.plan(chrome: chrome, safari: snapshot, state: previous,
                                                initialSyncConfirmed: true, changeThreshold: threshold)
                return Candidate(plan: plan, chromeData: data, snapshot: snapshot, initial: initial)
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .failure(let error): self.fail(error)
                case .success(let candidate):
                    guard !self.stateUnavailable else { self.refreshMenu(); return }
                    if !candidate.plan.conflicts.isEmpty {
                        let count = candidate.plan.conflicts.count
                        // A conflict without an item is a missing or changed former sync folder. Keep Both cannot resolve it.
                        if candidate.plan.conflicts.allSatisfy({ $0.guid != nil }) {
                            self.candidate = candidate
                            self.show(.attention, "Conflicts need attention",
                                      "\(count) \(count == 1 ? "conflict" : "conflicts") found. Choose Resolve Conflicts… to see the affected bookmarks and keep both versions.")
                        } else {
                            self.show(.attention, "Conflicts need attention",
                                      "Bookmarker cannot resolve this conflict. Move the former sync folder back to the top level of Safari Favorites, or restore the Safari bookmarks from a backup. Then choose Sync Now.\n" + self.conflictList(candidate.plan, previous: previous))
                        }
                    } else if candidate.initial || candidate.plan.migratesLegacyFolder || !candidate.plan.adoptedGUIDs.isEmpty || candidate.plan.changeCount > self.threshold {
                        self.candidate = candidate
                        self.show(.attention, candidate.initial ? "First sync needs review" : "Changes need review")
                    } else if candidate.plan.applyRequest == nil {
                        do {
                            var saved = self.state
                            saved.committed = candidate.plan.proposedState
                            if saved.committed != self.state.committed { try self.store.save(saved) }
                            self.state = saved
                            let count = saved.committed.entries.count
                            self.show(.ok, candidate.snapshot.hasPendingChanges ? "Waiting for Safari to sync with iCloud" : "Local bookmarks are up to date",
                                      "Checked \(count) \(count == 1 ? "item" : "items"). Last checked: \(Date().formatted()).")
                        } catch { self.fail(error) }
                    } else { self.apply(candidate); return }
                    self.refreshMenu()
                }
            }
        }
    }

    private func loadLibrary() {
        loadSequence += 1
        let sequence = loadSequence, library = state.library
        overview.libraryError = nil
        queue.async {
            let result = Result { () -> (Data, [ChromeItem]) in
                let data = try readChrome()
                return (data, try library.effective(ChromeBookmarks.parse(data)))
            }
            DispatchQueue.main.async {
                guard sequence == self.loadSequence else { return }
                guard library == self.state.library else { self.loadLibrary(); return }
                switch result {
                case .success(let (data, items)):
                    self.loadedChrome = data
                    self.overview.libraryItems = items
                case .failure(let error):
                    self.loadedChrome = nil
                    self.overview.libraryItems = nil
                    self.overview.libraryError = self.errorMessage(error)
                }
            }
        }
    }

    private func proposeCleanup(_ edited: [ChromeItem], name: String) {
        guard let data = loadedChrome, let before = overview.libraryItems else { return }
        planCleanup(title: name) { library, raw, currentData in
            guard data == currentData, try library.effective(raw) == before else {
                throw AppError.message("Bookmarks changed. Reload the library and select the changes again.")
            }
            try library.record(before: before, after: edited, name: name)
        }
    }

    private func inspectCleanup(_ id: UUID) {
        guard !busy, window.attachedSheet == nil, let batch = state.library.history.first(where: { $0.id == id }) else { return }
        let rows = ChangePreviewRow.cleanupRows(library: state.library, id: id)
        readOnlyPreview = true
        busy = true; refreshMenu()
        presentPreview(title: batch.name, summary: batch.date.formatted(), rows: rows, applyTitle: nil) { _ in
            self.readOnlyPreview = false
            self.busy = false; self.refreshMenu()
        }
    }

    private func undoCleanup(_ id: UUID) {
        guard let batch = state.library.history.first(where: { $0.id == id }) else { return }
        planCleanup(title: "Undo \(batch.name)", isUndo: true) { library, raw, _ in try library.undo(id: id, raw: raw) }
    }

    private func planCleanup(title: String, isUndo: Bool = false, edit: @escaping (inout CleanupLibrary, [ChromeItem], Data) throws -> Void) {
        guard !busy, !stateUnavailable, state.pending == nil, let writer else { return }
        let previous = state.committed, library = state.library, limit = threshold, previousStatus = displayStatus
        busy = true
        show(.working, "Preparing review"); refreshMenu()
        queue.async {
            let result = Result { () -> Candidate in
                let data = try readChrome(), raw = try ChromeBookmarks.parse(data)
                var proposed = library
                try edit(&proposed, raw, data)
                let snapshot = try writer.snapshot()
                let plan = try SyncPlanner.plan(chrome: proposed.effective(raw), safari: snapshot, state: previous,
                                                initialSyncConfirmed: true, changeThreshold: limit)
                guard plan.conflicts.isEmpty else {
                    throw AppError.message("Resolve the Safari conflicts in Sync before applying a cleanup or undo.")
                }
                return Candidate(plan: plan, chromeData: data, snapshot: snapshot, initial: previous.folderUUID == nil,
                                 proposedCleanup: proposed, batchTitle: title, isUndo: isUndo)
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let proposal):
                    self.review(proposal, previousStatus: previousStatus)
                case .failure(let error):
                    self.restore(previousStatus); self.refreshMenu()
                    self.alert(title: isUndo ? "Cannot Prepare Undo" : "Cannot Prepare Cleanup", text: self.errorMessage(error))
                }
            }
        }
    }

    private func conflictList(_ plan: SyncPlan, previous: SyncState) -> String {
        plan.conflicts.map { conflict in
            (conflict.guid.flatMap { previous.entries[$0]?.lastSynced.title }.map { "\($0): " } ?? "") + conflict.reason
        }.joined(separator: "\n")
    }

    private func resolve(_ conflict: Candidate) {
        let explanation = "Keep the conflicting Safari bookmarks and folders as independent copies. Sync the current Chrome versions as new items."
        busy = true; refreshMenu()
        guard confirm(title: "Keep Both Versions?", consequence: explanation + " Safari does not change until you approve the review.",
                      list: conflictList(conflict.plan, previous: state.committed), accept: "Keep Both") else {
            busy = false; refreshMenu(); return
        }
        show(.working, "Preparing review"); refreshMenu()
        let old = state, writer = self.writer!, store = self.store, limit = threshold
        queue.async {
            let result = Result { () -> (Candidate?, StoredState?) in
                guard try readChrome() == conflict.chromeData,
                      try writer.snapshot().revision == conflict.snapshot.revision else { return (nil, nil) }
                let chrome = try old.library.effective(ChromeBookmarks.parse(conflict.chromeData))
                let plan = try SyncPlanner.keepingSafariCopies(chrome: chrome, safari: conflict.snapshot, state: old.committed,
                                                              conflicts: conflict.plan.conflicts, changeThreshold: limit)
                guard plan.conflicts.isEmpty else { throw AppError.message("The bookmark structure changed. Check again before resolving it.") }
                if plan.applyRequest == nil && !plan.migratesLegacyFolder {
                    guard try readChrome() == conflict.chromeData,
                          try writer.snapshot().revision == conflict.snapshot.revision else { return (nil, nil) }
                    var saved = old; saved.committed = plan.proposedState
                    if saved.committed != old.committed { try store.save(saved) }
                    return (nil, saved)
                }
                return (Candidate(plan: plan, chromeData: conflict.chromeData, snapshot: conflict.snapshot, initial: false), nil)
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .failure(let error): self.fail(error)
                case .success(let (resolved, saved)):
                    if let saved {
                        self.needsCheck = false
                        self.state = saved; self.candidate = nil
                        self.show(.ok, "Sync state saved", "Choose Sync Now to check bookmarks again."); self.refreshMenu(); return
                    }
                    guard let resolved else {
                        self.needsCheck = false; self.candidate = nil
                        self.show(.attention, "Bookmarks changed", "Choose Sync Now to review the latest bookmarks."); self.refreshMenu(); return
                    }
                    self.candidate = resolved
                    self.show(.attention, "Review resolved changes", explanation); self.refreshMenu(); self.review(resolved)
                }
            }
        }
    }

    private func review(_ candidate: Candidate, previousStatus: DisplayStatus? = nil) {
        guard !busy, window.attachedSheet == nil else { return }
        var rows = ChangePreviewRow.rows(plan: candidate.plan, previous: state.committed, snapshot: candidate.snapshot)
        if let proposed = candidate.proposedCleanup {
            do {
                let raw = try ChromeBookmarks.parse(candidate.chromeData)
                var preview = CleanupLibrary()
                try preview.record(before: state.library.effective(raw), after: proposed.effective(raw), name: "Review")
                if let id = preview.history.first?.id { rows += ChangePreviewRow.cleanupRows(library: preview, id: id) }
            } catch {
                alert(title: "Cannot Prepare Cleanup", text: errorMessage(error))
                return
            }
        }
        var summary = candidate.plan.migratesLegacyFolder
            ? "Move previously synced bookmarks directly into Safari Favorites."
            : "Sync Chrome Profile 1 directly into Safari Favorites, keeping the same folders and bookmark order."
        if !candidate.plan.adoptedGUIDs.isEmpty {
            summary += " Matching Safari items will be linked to Chrome for future updates and deletions."
        }
        let applyTitle: String
        var title = candidate.batchTitle ?? (candidate.initial ? "Confirm First Sync" : "Review Bookmark Changes")
        if candidate.proposedCleanup != nil {
            let action = candidate.isUndo ? "Undo Batch" : "Apply Cleanup"
            let history = candidate.isUndo ? "Undo this batch and remove it from History." : "Apply this cleanup and save it in History."
            if candidate.initial {
                title = candidate.isUndo ? "Review Undo and Start Syncing" : "Review Cleanup and Start Syncing"
                summary = "\(history) Start the first sync from Chrome to Safari Favorites. Review all resulting changes."
                applyTitle = "\(action) and Start Syncing"
            } else if candidate.plan.migratesLegacyFolder {
                title = candidate.isUndo ? "Review Undo and Move Synced Bookmarks" : "Review Cleanup and Move Synced Bookmarks"
                summary = "\(history) Move previously synced bookmarks directly into Safari Favorites. Review all resulting changes, including pending Chrome updates."
                applyTitle = "\(action) and Move Bookmarks"
            } else {
                summary = "\(history) Review the resulting Safari changes, including any pending Chrome updates."
                applyTitle = action
            }
            if !candidate.plan.adoptedGUIDs.isEmpty {
                summary += " Matching Safari items will be linked to Chrome for future updates and deletions."
            }
            if candidate.plan.applyRequest == nil { summary += " This saves state only; Safari bookmarks will not change." }
        } else if candidate.plan.applyRequest == nil {
            if rows.isEmpty { summary = "Safari Favorites already matches Chrome. Save the sync settings to continue." }
            applyTitle = candidate.initial ? "Start Syncing" : "Save Mapping"
        } else {
            let count = candidate.plan.changeCount
            applyTitle = "Sync \(count) \(count == 1 ? "Change" : "Changes")"
        }
        busy = true
        refreshMenu()
        presentPreview(title: title, summary: summary,
                       rows: rows, applyTitle: applyTitle, safariWrite: candidate.plan.applyRequest != nil) { approved in
            self.busy = false
            if approved {
                if candidate.proposedCleanup == nil { self.candidate = nil }
                self.apply(candidate, previousStatus: previousStatus)
            } else {
                if let previousStatus { self.restore(previousStatus) }
                self.refreshMenu()
            }
        }
    }

    private func presentPreview(title: String, summary: String, rows: [ChangePreviewRow], applyTitle: String?,
                                safariWrite: Bool = false,
                                completion: @escaping (Bool) -> Void) {
        openWindow()
        let sheet = ChangePreviewWindow()
        let availability = PreviewAvailability()
        var observation: AnyCancellable?
        if safariWrite {
            observation = NSWorkspace.shared.publisher(for: \.runningApplications).sink { apps in
                availability.reason = apps.contains { $0.bundleIdentifier == "com.apple.Safari" } ? "Quit Safari to save these changes." : nil
            }
        }
        func finish(_ approved: Bool) {
            sheet.dismissDetails = nil
            observation?.cancel()
            window.endSheet(sheet)
            sheet.contentViewController = nil
            completion(approved)
        }
        if applyTitle == nil { sheet.dismissDetails = { finish(false) } }
        let view = ChangePreview(title: title, summary: summary, rows: rows, applyTitle: applyTitle, availability: availability,
                                 onApply: { finish(true) }, onCancel: { finish(false) })
        sheet.styleMask = [.titled, .resizable]
        sheet.contentViewController = NSHostingController(rootView: view)
        sheet.setContentSize(NSSize(width: min(780, window.contentLayoutRect.width - 20),
                                    height: min(540, window.contentLayoutRect.height - 20)))
        window.beginSheet(sheet)
    }

    private func apply(_ candidate: Candidate, previousStatus: DisplayStatus? = nil) {
        guard !stateUnavailable, state.pending == nil, writer != nil else { return }
        guard let request = candidate.plan.applyRequest else {
            // Linking existing items and undoing inactive overrides can change only the saved state.
            busy = true; show(.working, "Saving sync state"); refreshMenu()
            let writer = self.writer!, store = self.store, old = state
            queue.async {
                let result = Result { () -> StoredState in
                    guard try readChrome() == candidate.chromeData,
                          try writer.snapshot().revision == candidate.snapshot.revision else {
                        throw AppError.message("Bookmarks changed after review. Preview the operation again.")
                    }
                    _ = try store.load()
                    var saved = old
                    if let library = candidate.proposedCleanup { saved.cleanup = library }
                    saved.committed = candidate.plan.proposedState
                    if saved.committed != old.committed || saved.library != old.library { try store.save(saved) }
                    return saved
                }
                DispatchQueue.main.async {
                    self.busy = false
                    switch result {
                    case .success(let saved):
                        self.state = saved; self.candidate = nil
                        self.show(.ok, "Sync state saved", "The Safari bookmarks already match.")
                        if self.loadedChrome != nil { self.loadLibrary() }
                        self.refreshMenu()
                    case .failure(let error):
                        if error is StateUnavailable {
                            self.stateUnavailable = true; self.candidate = nil
                            self.show(.attention, "Sync paused", StateUnavailable().localizedDescription); self.refreshMenu()
                        } else { self.applyError(error, candidate: candidate, previousStatus: previousStatus) }
                    }
                }
            }
            return
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty {
            if let previousStatus {
                restore(previousStatus); refreshMenu()
                alert(title: candidate.isUndo ? "Cannot Undo Batch" : "Cannot Apply Cleanup", text: "Quit Safari and review the operation again.")
            } else {
                self.candidate = nil
                show(.attention, "Waiting for Safari to quit", "Quit Safari to apply changes. The next check will use the latest bookmarks.")
                refreshMenu()
            }
            return
        }
        busy = true; show(.working, "Applying changes"); refreshMenu()
        let writer = self.writer!, store = self.store, old = state
        queue.async {
            let result: Result<StoredState, Error> = Result {
                guard try readChrome() == candidate.chromeData else {
                    throw AppError.message("Chrome bookmarks changed after review. Check again.")
                }
                _ = try store.load()
                var pending = old
                pending.pending = PendingTransaction(beforeRevision: candidate.snapshot.revision, previous: old.committed,
                                                     proposed: candidate.plan.proposedState, request: request, proposedCleanup: candidate.proposedCleanup)
                try store.save(pending)
                // Do not start the writer if protection made the pending record unreadable.
                _ = try store.load()
                let response: WriterResponse
                do { response = try writer.send(request) }
                catch let refusal as WriterRefusal {
                    try store.save(old)
                    throw refusal
                }
                guard let revision = response.revision, !revision.isEmpty else {
                    throw AppError.message("The writer did not confirm the new revision. Review recovery.")
                }
                pending.finish(pending.pending!, applied: true)
                try store.save(pending)
                return pending
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let saved): self.state = saved; self.candidate = nil; if self.loadedChrome != nil { self.loadLibrary() }; self.show(.ok, "Saved to Safari on this Mac", "Last synced: \(Date().formatted()).")
                case .failure(let error):
                    do { self.state = try store.load() }
                    catch is StateUnavailable {
                        self.stateUnavailable = true
                        self.candidate = nil
                        self.show(.attention, "Sync paused", StateUnavailable().localizedDescription)
                        self.refreshMenu(); return
                    } catch { self.writer = nil; self.fail(error); return }
                    if self.state.pending != nil {
                        self.show(.attention, "Recovery required", self.errorMessage(error) + "\nReview the interrupted sync before continuing.")
                    } else {
                        self.applyError(error, candidate: candidate, previousStatus: previousStatus)
                    }
                }
                self.refreshMenu()
            }
        }
    }

    private func applyError(_ error: Error, candidate: Candidate, previousStatus: DisplayStatus?) {
        if let previousStatus {
            restore(previousStatus); refreshMenu()
            alert(title: candidate.isUndo ? "Cannot Undo Batch" : "Cannot Apply Cleanup", text: errorMessage(error))
        } else if error is WriterRefusal {
            show(.attention, "Changes not applied", errorMessage(error)); refreshMenu()
        } else {
            fail(error)
        }
    }

    private func recover() {
        guard let pending = state.pending else { return }
        busy = true; recoveryAmbiguous = false; show(.working, "Checking recovery"); refreshMenu()
        let writer = self.writer!
        queue.async {
            let result = Result { try writer.snapshot() }
            DispatchQueue.main.async {
                switch result {
                case .failure(let error): self.busy = false; self.fail(error)
                case .success(let snapshot):
                    let match = recoveryMatch(pending, snapshot: snapshot)
                    let approved: Bool
                    switch match {
                    case .unchanged:
                        approved = self.confirm(title: "Discard the Interrupted Sync?",
                                                consequence: "The managed Safari bookmarks still match the state before the interrupted sync, and proposed new items are absent. Bookmarker clears the pending transaction. Choose Sync Now when you want to check again.",
                                                accept: "Discard Pending Sync")
                    case .matchesProposed:
                        approved = self.confirm(title: "Accept the Interrupted Sync?",
                                                consequence: "Safari currently matches the proposed managed bookmarks. This does not prove which process made the changes. Bookmarker saves this mapping as the last sync.",
                                                accept: "Accept Mapping")
                    case .ambiguous:
                        self.recoveryAmbiguous = true
                        self.show(.attention, "Recovery needs manual review",
                                  "Safari does not match either safe recovery result. Do not remove the state file. Restore the bookmark and state backups or inspect them, then choose Check Recovery Again…\nSupport folder: \((supportURL.path as NSString).abbreviatingWithTildeInPath)")
                        self.busy = false; self.refreshMenu(); return
                    }
                    if approved {
                        self.finishRecovery(pending, snapshot: snapshot, match: match)
                        return
                    }
                    self.busy = false
                    self.show(.attention, "Recovery required", "Review the interrupted sync before continuing."); self.refreshMenu()
                }
            }
        }
    }

    private func finishRecovery(_ pending: PendingTransaction, snapshot: SafariSnapshot, match: RecoveryMatch) {
        busy = true; show(.working, "Finishing recovery", detail); refreshMenu()
        let writer = self.writer!, store = self.store, old = state
        queue.async {
            let result: Result<StoredState, Error> = Result {
                guard try writer.snapshot().revision == snapshot.revision else {
                    throw AppError.message("Safari changed during recovery. Review it again.")
                }
                var saved = old
                saved.finish(pending, applied: match == .matchesProposed)
                try store.save(saved)
                return saved
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let saved):
                    self.state = saved
                    if self.loadedChrome != nil { self.loadLibrary() }
                    self.show(.ok, "Recovery complete", "Choose Sync Now to continue syncing.")
                case .failure(let error): self.fail(error)
                }
                self.refreshMenu()
            }
        }
    }

    private func fail(_ error: Error) {
        show(.stopped, "Sync stopped", errorMessage(error))
        refreshMenu()
    }

    private func errorMessage(_ error: Error) -> String {
        guard let syncError = error as? SyncError else { return error.localizedDescription }
        switch syncError {
        case .invalidChrome(let reason): return "Cannot read Chrome bookmarks: \(reason). Check Profile 1 AccountBookmarks."
        case .invalidSnapshot(let reason): return "Cannot use the Safari snapshot: \(reason). Check Safari bookmarks before retrying."
        case .invalidState(let reason): return "Cannot use the saved mapping: \(reason). Restore the state file before syncing."
        case .initialSyncNotConfirmed: return "Review and confirm the first sync before applying it."
        case .invalidThreshold: return "The review limit is invalid. Choose a review limit and retry."
        case .invalidGeneratedUUID: return "Cannot allocate a unique bookmark identifier. Check again."
        }
    }

    private func scrollingText(_ text: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 240))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false; view.isSelectable = true; view.string = text
        view.font = .preferredFont(forTextStyle: .body)
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.isVerticallyResizable = true; view.autoresizingMask = [.width]
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        if let container = view.textContainer, let layout = view.layoutManager {
            layout.ensureLayout(for: container)
            let contentHeight = ceil(layout.usedRect(for: container).height) + 2 * view.textContainerInset.height + 2
            scroll.setFrameSize(NSSize(width: scroll.frame.width, height: min(240, contentHeight)))
        }
        return scroll
    }

    private func alert(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        if text.count > 500 || text.contains("\n") { alert.accessoryView = scrollingText(text) }
        else { alert.informativeText = text }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// The consequence is the informative text; `list` holds only the affected items.
    /// Cancel is the first button, so Return starts no action and Escape cancels.
    private func confirm(title: String, consequence: String, list: String? = nil, accept: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = consequence
        if let list { alert.accessoryView = scrollingText(list) }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: accept)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private final class LimitEntry: NSObject, NSTextFieldDelegate {
    private let save: NSButton
    init(save: NSButton) { self.save = save }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        save.isEnabled = ReviewLimit.parse(field.stringValue) != nil
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
