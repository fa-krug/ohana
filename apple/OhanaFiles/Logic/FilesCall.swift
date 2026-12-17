import Foundation

/// A call of the system: work off its thread, answered once (the result, the error in the system's
/// terms, or at once that it was cancelled), with the progress the system shows and may cancel.
nonisolated enum FilesCall {
    /// `discard`: what to do with a result that came after the cancellation (nobody takes it).
    static func run<T: Sendable>(
        _ work: @escaping @Sendable (Progress) async throws -> T,
        discard: @escaping @Sendable (T) -> Void = { _ in },
        done: @escaping (Result<T, NSError>) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let once = FilesOnce(done)
        let task = Task {
            do {
                let result = try await work(progress)
                progress.completedUnitCount = progress.totalUnitCount
                if !once.call(.success(result)) { discard(result) }
            } catch {
                once.call(.failure(FilesProblem.from(error)))
            }
        }
        progress.cancellationHandler = {
            // First the answer: work that ends at this very moment is then told to discard its result.
            once.call(.failure(CocoaError(.userCancelled) as NSError))
            task.cancel()
        }
        return progress
    }
}

/// A completion handler, called by whoever comes first.
nonisolated private final class FilesOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((T) -> Void)?

    init(_ handler: @escaping (T) -> Void) { self.handler = handler }

    /// Whether this was the first.
    @discardableResult
    func call(_ value: T) -> Bool {
        let handler = lock.withLock {
            defer { self.handler = nil }
            return self.handler
        }
        handler?(value)
        return handler != nil
    }
}
