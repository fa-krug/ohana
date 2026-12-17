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
        case 408, 429, 502, 503, 504: self = .unreachable(message ?? "HTTP \(status)")
        default: self = .http(status: status, message: message)
        }
    }

    /// May pass by itself: worth trying again.
    var isTemporary: Bool {
        switch self {
        case .unreachable, .hashMismatch, .noSpace: true
        case let .http(status, _): status >= 500
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            String(localized: "Your session has ended. Open Ohana and sign in again.")
        case let .forbidden(message):
            message ?? String(localized: "You can only view this family’s files.")
        case let .notFound(message):
            message ?? String(localized: "This file isn’t on the server any more.")
        case let .conflict(message, _):
            message ?? String(localized: "There is already something with this name.")
        case .expired:
            String(localized: "The list of files has to be loaded again.")
        case let .tooLarge(message):
            message ?? String(localized: "This file is too large: Ohana takes files of up to 100 MB.")
        case let .hashMismatch(message):
            message ?? String(localized: "The file didn’t arrive complete. Try again.")
        case let .noSpace(message):
            message ?? String(localized: "Your Ohana server has no space left.")
        case let .http(status, message):
            message ?? String(localized: "The server answered with an error (\(status)).")
        case let .unreachable(message):
            message
        case .unreadable:
            String(localized: "The server sent something unexpected.")
        }
    }
}
