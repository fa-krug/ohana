import Foundation
import UniformTypeIdentifiers

/// Names that stay on the device: what systems and apps leave beside the family's files.
nonisolated enum FilesIgnore {
    /// Hidden files (.DS_Store, "._x"; the server takes none), Office's and LibreOffice's lock and
    /// temporary files, what Windows leaves, a sandboxed app's half-saved file, unfinished downloads.
    /// Looked at again whenever the name changes, so a finished download is uploaded.
    static func isLocal(_ name: String) -> Bool {
        let lower = name.lowercased()
        if name.hasPrefix(".") || name.hasPrefix("~$") { return true }
        if lower == "icon\r" || lower == "thumbs.db" || lower == "desktop.ini" { return true }
        if name.hasPrefix("~"), lower.hasSuffix(".tmp") { return true }
        if [".crdownload", ".download", ".part"].contains(where: { lower.hasSuffix($0) }) { return true }
        return name.range(of: #"\.sb-[0-9a-f]{8}-[A-Za-z0-9]{6}$"#, options: .regularExpression) != nil
    }
}

/// Why the family's files can't take something: it stays on the device, and the system shows this.
nonisolated enum FilesRefusal: LocalizedError, Equatable, Sendable {
    case package(String)
    case symbolicLink(String)
    case tooLarge(String)
    /// The family's files have no folders: tags take their place.
    case folder(String)

    var errorDescription: String? {
        switch self {
        case let .package(name):
            String(
                localized: """
                    “\(name)” is a package of several files, which Ohana can’t store. Compress it or save it as a \
                    single file. It stays on this device.
                    """)
        case let .symbolicLink(name):
            String(localized: "“\(name)” only points to another file. Put the file itself here instead.")
        case let .tooLarge(name):
            String(localized: "“\(name)” is too large: Ohana takes files of up to 100 MB. It stays on this device.")
        case let .folder(name):
            String(
                localized: """
                    “\(name)” is a folder, and Ohana has no folders: put the files themselves here and give them \
                    tags instead. It stays on this device.
                    """)
        }
    }
}

nonisolated enum FilesTypes {
    /// What a file of this name is. Always a single file's type: a ".pages" or ".rtfd" here is one file.
    static func type(ofFile name: String) -> UTType {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? .data : UTType(filenameExtension: ext, conformingTo: .data) ?? .data
    }

    static func isFolder(_ type: UTType?) -> Bool { type?.conforms(to: .directory) ?? false }

    /// A folder that shows as one file (an app, an older Pages document).
    static func isPackage(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return type.conforms(to: .package) || type.conforms(to: .bundle)
    }

    static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
    }
}

/// The name of the second file that keeps a device's contents when the server has others.
nonisolated enum FilesConflictName {
    /// "Budget (Conflict MacBook 2026-12-17 09.30).xlsx". The date is the local contents' own, so
    /// trying again after a crash makes the same name.
    static func make(_ name: String, device: String, date: Date, timeZone: TimeZone = .current) -> String {
        let device = String(device.map { "/\\:".contains($0) || $0.isNewline ? "-" : $0 }.prefix(40))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let time = stamp(date, timeZone: timeZone)
        return adding(String(localized: "(Conflict \(device.isEmpty ? "Ohana" : device) \(time))"), to: name)
    }

    /// "2026-12-17 09.30", for a file's name.
    static func stamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        date.formatted(Date.VerbatimFormatStyle(
            format: """
                \(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \
                \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)
                """,
            locale: Locale(identifier: "en_US_POSIX"), timeZone: timeZone, calendar: Calendar(identifier: .gregorian)))
    }

    /// "Budget \(addition).xlsx": the addition before the extension, the name cut to the 255 bytes it may have.
    static func adding(_ addition: String, to name: String) -> String {
        let ext = (name as NSString).pathExtension
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let tail = " " + addition + (ext.isEmpty ? "" : "." + ext)
        while !stem.isEmpty, stem.utf8.count + tail.utf8.count > 255 { stem.removeLast() }
        return stem + tail
    }

    /// "Budget 2.xlsx": the same name with a number, when something else has it.
    static func numbered(_ name: String, _ number: Int) -> String {
        number > 1 ? adding(String(number), to: name) : name
    }
}

/// The position in the family's changes as the system keeps it: the server's anchor (which expires
/// by itself when the account's role changes), with the version of how items are shown.
nonisolated struct FilesAnchor: Equatable, Sendable {
    /// Raised when an item's mapping changes: every device then reads its list again. 2: no folders.
    static let version = "2"

    var server: String

    var data: Data { Data("\(Self.version)|\(server)".utf8) }

    init(server: String) { self.server = server }

    /// Nil for one of another version (or not from here).
    init?(_ data: Data) {
        let parts = (String(bytes: data, encoding: .utf8) ?? "")
            .split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == Self.version, !parts[1].isEmpty else { return nil }
        self.init(server: String(parts[1]))
    }
}
