#if os(macOS)
import CoreServices
import Foundation

/// Says when something in a folder (or its subfolders) changes, a moment later and once for a burst of
/// changes: file system events, while it exists. The folder's security scope is held meanwhile.
final class InboxWatcher {
    /// How long a burst is gathered, in seconds.
    static let latency: CFTimeInterval = 2

    let folder: URL
    private var stream: FSEventStreamRef?
    private let access: Bool
    private let target: Target

    /// What the stream calls: it has no room for a closure.
    private final class Target {
        let changed: () -> Void

        init(_ changed: @escaping () -> Void) {
            self.changed = changed
        }
    }

    /// Nil when the system can't watch the folder; the app then looks every 15 minutes.
    init?(folder: URL, changed: @escaping () -> Void) {
        self.folder = folder
        access = folder.startAccessingSecurityScopedResource()
        target = Target(changed)
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(target).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            // The stream's queue is the main one, and the watcher stops it before it goes.
            MainActor.assumeIsolated { Unmanaged<Target>.fromOpaque(info).takeUnretainedValue().changed() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder.path(percentEncoded: false)] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency,
                                               flags) else {
            if access { folder.stopAccessingSecurityScopedResource() }
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    isolated deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        if access { folder.stopAccessingSecurityScopedResource() }
    }
}
#endif
