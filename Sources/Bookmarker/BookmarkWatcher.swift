import CoreServices
import Foundation

/// FSEvents watches directories so a browser can replace its bookmark file atomically.
final class BookmarkWatcher {
    private final class Listener {
        let paths: Set<String>
        let changed: () -> Void
        init(paths: Set<String>, changed: @escaping () -> Void) {
            self.paths = paths
            self.changed = changed
        }
    }
    private var stream: FSEventStreamRef?

    init(files: [URL], changed: @escaping () -> Void) throws {
        // FSEvents reports physical paths, including /private for temporary directories.
        let files = files.map { file in
            let parent = file.deletingLastPathComponent()
            guard let physical = realpath(parent.path, nil) else { return file.standardizedFileURL }
            defer { free(physical) }
            return URL(fileURLWithPath: String(cString: physical)).appendingPathComponent(file.lastPathComponent)
        }
        let listener = Listener(paths: Set(files.map(\.path)), changed: changed)
        let directories = Array(Set(files.map { $0.deletingLastPathComponent().path }))
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(listener).toOpaque(),
            retain: { ptr in _ = Unmanaged<Listener>.fromOpaque(ptr!).retain(); return ptr },
            release: { ptr in Unmanaged<Listener>.fromOpaque(ptr!).release() }, copyDescription: nil)
        let options = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        let stream = withExtendedLifetime(listener) { FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            let listener = Unmanaged<Listener>.fromOpaque(info!).takeUnretainedValue()
            let reported = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            for index in 0..<count {
                if flags[index] & rescan != 0 || listener.paths.contains(reported[index] as! String) {
                    listener.changed()
                    return
                }
            }
        }, &context, directories as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, UInt32(options)) }
        guard let stream else {
            throw AppError.message("Cannot create the macOS bookmark watcher.")
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw AppError.message("Cannot start the macOS bookmark watcher.")
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
