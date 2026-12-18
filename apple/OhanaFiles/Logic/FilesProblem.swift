import FileProvider
import Foundation

/// Errors as the system understands them: only NSFileProviderErrorDomain and NSCocoaErrorDomain are
/// allowed (NSFileProviderReplicatedExtension.h). Which one decides what happens next: tried again
/// once it is said to be resolved (`serverUnreachable`, `insufficientQuota`, `notAuthenticated`:
/// `FilesRecovery`, the app), given up until the file changes (`cannotSynchronize`), or the file
/// leaves the device (`noSuchItem`).
nonisolated enum FilesProblem {
    /// Stays on the device, without an error.
    static var excluded: NSError { make(.excludedFromSync) }
    static var expired: NSError { make(.syncAnchorExpired) }
    static var signedOut: NSError { make(.notAuthenticated, FilesError.unauthorized.errorDescription) }

    static func make(
        _ code: NSFileProviderError.Code, _ message: String? = nil, underlying: (any Error)? = nil
    ) -> NSError {
        var info: [String: Any] = [:]
        if let message {
            info[NSLocalizedDescriptionKey] = message
            info[NSLocalizedFailureReasonErrorKey] = message
        }
        if let underlying { info[NSUnderlyingErrorKey] = underlying as NSError }
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: info)
    }

    /// Nothing the system has a name for: it tries again.
    static func transient(_ error: any Error) -> NSError {
        NSError(
            domain: NSCocoaErrorDomain, code: NSXPCConnectionReplyInvalid,
            userInfo: [NSUnderlyingErrorKey: error as NSError])
    }

    static func isCode(_ code: NSFileProviderError.Code, _ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSFileProviderErrorDomain && error.code == code.rawValue
    }

    /// The server doesn't have the item any more.
    static func isGone(_ error: any Error) -> Bool { isCode(.noSuchItem, error) }

    static func from(_ error: any Error) -> NSError {
        switch error {
        case is CancellationError:
            return CocoaError(.userCancelled) as NSError
        case let error as FilesRefusal:
            return make(.cannotSynchronize, error.errorDescription)
        case let error as FilesError:
            guard let code = code(of: error) else { return transient(error) }
            return make(code, error.errorDescription, underlying: error)
        default:
            let error = error as NSError
            return [NSFileProviderErrorDomain, NSCocoaErrorDomain].contains(error.domain) ? error : transient(error)
        }
    }

    private static func code(of error: FilesError) -> NSFileProviderError.Code? {
        switch error {
        case .unauthorized: .notAuthenticated
        case .expired: .syncAnchorExpired
        case .noSpace: .insufficientQuota
        // Which item is missing is the caller's to say (`FilesProvider.missing`). Without that the
        // system mustn't take a file off the device.
        case .unreachable, .notFound: .serverUnreachable
        case .hashMismatch, .unreadable: nil
        case .http: error.isTemporary ? .serverUnreachable : .cannotSynchronize
        case .forbidden, .conflict, .tooLarge: .cannotSynchronize
        }
    }
}
