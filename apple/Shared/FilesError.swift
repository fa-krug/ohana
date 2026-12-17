import Foundation

/// What can go wrong with the family's files.
nonisolated enum FilesError: LocalizedError, Equatable, Sendable {
    /// 401: the device is signed out.
    case unauthorized
    /// 403: a viewer can't change files.
    case forbidden(String?)
    /// 404.
    case notFound(String?)
    /// 409: a taken name, a folder moved into itself, or (`item`) contents newer than the base.
    case conflict(String?, item: FilesItem?)
    /// 410: the anchor can't be continued from.
    case expired
    /// 413.
    case tooLarge(String?)
    /// 422: the bytes that arrived don't have the hash.
    case hashMismatch(String?)
    /// 507: the server's disk is full.
    case noSpace(String?)
    case http(status: Int, message: String?)
    /// No connection, no answer, or a gateway that can't reach the server.
    case unreachable(String)
    /// An answer that isn't what the route says.
    case unreadable(String)

    init(status: Int, body: Data) {
        let message = ServerErrorText.message(from: body)
        switch status {
        case 401: self = .unauthorized
        case 403: self = .forbidden(message)
        case 404: self = .notFound(message)
        case 409: self = .conflict(message, item: (try? JSONDecoder().decode(FilesItemAnswer.self, from: body))?.item)
        case 410: self = .expired
        case 413: self = .tooLarge(message)
        case 422: self = .hashMismatch(message)
        case 507: self = .noSpace(message)
        case 408, 429, 502, 503, 504: self = .unreachable(Self.noAnswer)
        default: self = .http(status: status, message: message)
        }
    }

    /// What `unreachable` says when the system has no words for it.
    static var noAnswer: String { String(localized: "The server can’t be reached right now.") }

    /// May pass by itself: worth trying again.
    var isTemporary: Bool {
        switch self {
        case .unreachable, .hashMismatch, .noSpace: true
        case let .http(status, _): status >= 500
        default: false
        }
    }

    /// In the app's language; what the server wrote (English) only for a status without words here.
    var errorDescription: String? {
        switch self {
        case .unauthorized:
            String(localized: "Your session has ended. Open Ohana and sign in again.")
        case .forbidden:
            String(localized: "You can only view this family’s files.")
        case .notFound:
            String(localized: "This isn’t on the server any more.")
        case .conflict(_, item: nil):
            String(localized: "This was changed or deleted in the meantime.")
        case .conflict:
            String(localized: "There is already something with this name.")
        case .expired:
            String(localized: "The list of files has to be loaded again.")
        case .tooLarge:
            String(localized: "This file is too large: Ohana takes files of up to 100 MB.")
        case .hashMismatch:
            String(localized: "The file didn’t arrive complete. Try again.")
        case .noSpace:
            String(localized: "Your Ohana server has no space left.")
        case let .http(status, message):
            Self.refusal(status, message)
        case let .unreachable(message):
            message
        case .unreadable:
            String(localized: "The server sent something unexpected.")
        }
    }

    private static func refusal(_ status: Int, _ message: String?) -> String {
        // Files and folders are refused for their name, or for how long it is with their folders' names.
        if status == 400 {
            return String(localized: "The server doesn’t take this name. With its folders it may be too long.")
        }
        if status < 500, let message { return message }
        return String(localized: "The server answered with an error (\(status)).")
    }
}

/// Why the server wouldn't take a name (`server/lib/knowledge/files/names.ts`): told before it is asked.
nonisolated enum FilesNameProblem: LocalizedError, Equatable, Sendable {
    /// Hidden files aren't kept.
    case hidden
    case characters
    case tooLong

    /// Nil for a name it takes (an empty one is the caller's to notice).
    init?(_ name: String) {
        let name = name.precomposedStringWithCanonicalMapping
        if name.hasPrefix(".") {
            self = .hidden
        } else if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "/" || $0 == "\\" }) {
            self = .characters
        } else if name.utf8.count > FilesAPI.maxNameBytes {
            self = .tooLong
        } else {
            return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .hidden: String(localized: "A name can’t begin with a dot.")
        case .characters: String(localized: "A name can’t contain / or \\.")
        case .tooLong: String(localized: "This name is too long.")
        }
    }
}
