import FileProvider
import Foundation
import Synchronization

/// Lets waiting changes go on without the app. The system holds back whatever failed because the
/// server couldn't be reached, was full or didn't know the device, until someone says that is over.
/// Any call that works says so (not more often than it makes sense: what still fails would be tried
/// again and again), and while the server can't be reached it is asked now and then.
nonisolated final class FilesRecovery: Sendable {
    struct Timing: Sendable {
        /// Between two releases of what waits for the server; twice as long each time it fails again
        /// right away (one file the server can't take), up to `full`.
        var unreachable: Duration = .seconds(30)
        /// Between two releases of what the server had no space for (each try sends a whole file).
        var full: Duration = .seconds(900)
        /// When to ask a server that can't be reached; the last one goes on.
        var probes: [Duration] = [15, 30, 60, 120, 300, 900].map { .seconds($0) }
    }

    private struct State {
        /// What may be held back; at the start unknown, so also what an earlier process left.
        var waiting: Set<Int> = [
            NSFileProviderError.Code.serverUnreachable.rawValue, NSFileProviderError.Code.insufficientQuota.rawValue
        ]
        var released: [Int: ContinuousClock.Instant] = [:]
        var scheduled: Set<Int> = []
        /// How often in a row the server's release came too early.
        var early = 0
        var probing = false
    }

    private let timing: Timing
    private let probe: @Sendable () async -> Bool
    private let release: @Sendable (NSFileProviderError.Code) -> Void
    private let state = Mutex(State())

    init(
        timing: Timing = Timing(), probe: @escaping @Sendable () async -> Bool,
        release: @escaping @Sendable (NSFileProviderError.Code) -> Void
    ) {
        self.timing = timing
        self.probe = probe
        self.release = release
    }

    /// A call failed.
    func failed(_ error: NSError) {
        guard error.domain == NSFileProviderErrorDomain, let code = NSFileProviderError.Code(rawValue: error.code),
            [.serverUnreachable, .insufficientQuota, .notAuthenticated].contains(code)
        else { return }
        let starts = state.withLock { state in
            state.waiting.insert(code.rawValue)
            guard code == .serverUnreachable else { return false }
            if let last = state.released[code.rawValue] {
                state.early = last.duration(to: .now) < timing.unreachable * 2 ? min(state.early + 1, 5) : 0
            }
            guard !state.probing else { return false }
            state.probing = true
            return true
        }
        if starts { Task { await ask() } }
        if code == .insufficientQuota { schedule(code, after: timing.full) }
    }

    /// The server answered a call. `stored`: it took a file, so it has space.
    func succeeded(stored: Bool = false) {
        let (waiting, early) = state.withLock { ($0.waiting, $0.early) }
        for raw in waiting {
            guard let code = NSFileProviderError.Code(rawValue: raw) else { continue }
            let pause: Duration =
                switch code {
                case .serverUnreachable: min(timing.unreachable * (1 << early), timing.full)
                case .insufficientQuota: stored ? .zero : timing.full
                default: .zero
                }
            let last = state.withLock { $0.released[raw] }
            let left = last.map { pause - ($0.duration(to: .now)) } ?? .zero
            if left > .zero { schedule(code, after: left) } else { letGo(code) }
        }
    }

    private func letGo(_ code: NSFileProviderError.Code) {
        let first = state.withLock { state in
            state.released[code.rawValue] = .now
            return state.waiting.remove(code.rawValue) != nil
        }
        if first { release(code) }
    }

    private func schedule(_ code: NSFileProviderError.Code, after delay: Duration) {
        guard state.withLock({ $0.scheduled.insert(code.rawValue).inserted }) else { return }
        Task {
            try? await Task.sleep(for: delay)
            state.withLock { _ = $0.scheduled.remove(code.rawValue) }
            letGo(code)
        }
    }

    private func ask() async {
        var round = 0
        while state.withLock({ $0.waiting.contains(NSFileProviderError.Code.serverUnreachable.rawValue) }) {
            try? await Task.sleep(for: timing.probes[min(round, timing.probes.count - 1)])
            round += 1
            if await probe() { break }
        }
        state.withLock { $0.probing = false }
        succeeded()
    }
}
