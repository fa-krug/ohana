import SwiftUI

/// What a screen loads: nothing yet, in flight, there, the copy kept on the device, or failed
/// with a message.
enum LoadState<Value> {
    case idle
    case loading
    case loaded(Value)
    /// The copy kept on the device (`CachedGet.saved()`) from `date`, shown until the server
    /// answers: `updating` while it's asked, false once it couldn't be reached.
    case saved(Value, date: Date, updating: Bool)
    case failed(String)

    var value: Value? {
        switch self {
        case let .loaded(v), let .saved(v, _, _): v
        default: nil
        }
    }

    var isLoading: Bool {
        if case .loading = self { true } else { false }
    }

    /// What's shown is the copy on the device, not the server's latest: changes wait.
    var isSaved: Bool {
        if case .saved = self { true } else { false }
    }

    /// The copy on the device after the server couldn't be reached: worth loading again once
    /// the connection is back.
    var isStale: Bool {
        if case .saved(_, _, false) = self { true } else { false }
    }

    /// The server's answer once it's out of date (it was about yesterday) and is being loaded again:
    /// no more than a copy, so it stays quietly while the server can't be reached and is asked for
    /// again after that.
    var outdated: LoadState {
        if case let .loaded(value) = self { .saved(value, date: .now, updating: true) } else { self }
    }
}

extension LoadState {
    /// Runs `load`, keeping the old value on screen while reloading. With nothing on screen yet
    /// the copy on the device (`saved`) shows meanwhile, and stays when the server can't be
    /// reached.
    static func run(_ state: Binding<LoadState<Value>>, saved: () -> Saved<Value>? = { nil },
                    _ load: () async throws -> Value) async {
        state.wrappedValue = state.wrappedValue.updating(copy: saved)
        await finish(state, load)
    }

    /// `run`, with the copy on the device read and decoded off the main thread
    /// (`OffMainDecodable`): what showed before (the spinner) stays for the moment that takes.
    static func run(_ state: Binding<LoadState<Value>>, savedOffMain saved: () async -> Saved<Value>?,
                    _ load: () async throws -> Value) async {
        switch state.wrappedValue {
        case .loaded, .saved:
            state.wrappedValue = state.wrappedValue.updating(copy: { nil })
        case .idle, .loading, .failed:
            let copy = await saved()
            state.wrappedValue = state.wrappedValue.updating(copy: { copy })
        }
        await finish(state, load)
    }

    /// The state while the server is asked: a value stays (a copy as updating), with nothing
    /// shown the copy on the device, else the spinner.
    private func updating(copy saved: () -> Saved<Value>?) -> LoadState {
        switch self {
        case .loaded:
            self
        case let .saved(value, date, _):
            .saved(value, date: date, updating: true)
        case .idle, .loading, .failed:
            if let copy = saved() { .saved(copy.value, date: copy.date, updating: true) } else { .loading }
        }
    }

    private static func finish(_ state: Binding<LoadState<Value>>, _ load: () async throws -> Value) async {
        do {
            state.wrappedValue = .loaded(try await load())
        } catch is CancellationError {
            // The next load (a new task of the view) takes over.
        } catch {
            state.wrappedValue = state.wrappedValue.failing(error)
        }
    }

    /// Loads a GET kept on the device, made into what the screen shows.
    static func run<Answer>(_ state: Binding<LoadState<Value>>, _ get: CachedGet<Answer>,
                            _ transform: (Answer) -> Value) async {
        await run(state, saved: { get.saved().map { Saved(value: transform($0.value), date: $0.date) } }) {
            transform(try await get.fetch())
        }
    }

    /// The state after a load failed: the copy on the device stays while the failure may pass
    /// (offline, the server down; silently, unless the server answered with an error), a value
    /// from the server stays with the error in the banner.
    func failing(_ error: any Error) -> LoadState {
        switch self {
        case let .saved(value, date, _):
            if APIError.isTemporary(error) {
                ErrorBanner.shared.showUnlessUnreachable(error)
                return .saved(value, date: date, updating: false)
            }
            return .failed(error.localizedDescription)
        case .loaded:
            ErrorBanner.shared.show(error)
            return self
        case .idle, .loading, .failed:
            return .failed(error.localizedDescription)
        }
    }
}

extension LoadState where Value: Decodable {
    /// Loads a GET kept on the device.
    static func run(_ state: Binding<LoadState<Value>>, _ get: CachedGet<Value>) async {
        await run(state, saved: get.saved, get.fetch)
    }
}

extension Binding {
    /// The state as a page reloads it, its changes animated (`Motion.change`): rows added, removed or
    /// moved by a change made here or elsewhere take their places instead of jumping there. The first
    /// value isn't (the page fades in, `LoadStateView`), nor the server's answer taking the copy's
    /// place unless `fromCopy`: editing starts then, and rows built differently for it would fade into
    /// themselves. For short pages, not the finance lists.
    func animatingReloads<T>(fromCopy: Bool = false) -> Binding where Value == LoadState<T> {
        let base = self
        return Binding {
            base.wrappedValue
        } set: { new in
            let old = base.wrappedValue
            if new.value != nil, old.value != nil, fromCopy || !old.isSaved {
                withAnimation(Motion.change) { base.wrappedValue = new }
            } else {
                base.wrappedValue = new
            }
        }
    }
}

/// Shows a `LoadState`: a spinner, the failure with a retry, or the content — the copy on the
/// device just like the server's, loaded again when the connection comes back.
struct LoadStateView<Value, Content: View>: View {
    let state: LoadState<Value>
    var retry: (() async -> Void)?
    /// The content stays the same view when the server's answer takes the copy's place (its scroll
    /// position too), instead of being built a second time. For content that keeps nothing it
    /// worked out from the first value in a `@State`.
    var keepsContent = false
    @ViewBuilder var content: (Value) -> Content

    var body: some View {
        // The content fades in for its spinner; the server's answer taking the copy's place doesn't.
        shown.fadesInContent(loaded: state.value != nil)
    }

    @ViewBuilder private var shown: some View {
        if keepsContent, let value = state.value {
            content(value)
                .reloadsWhenReconnected(stale: state.isStale, retry)
                .transition(.pageContent)
        } else {
            phases
        }
    }

    @ViewBuilder private var phases: some View {
        switch state {
        case .idle, .loading:
            PageLoadingView()
                .transition(.identity)
        case let .failed(message):
            ContentUnavailableView {
                Label("Couldn’t load", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                if let retry {
                    Button("Try again") { Task { await retry() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        case let .loaded(value):
            content(value)
                .transition(.pageContent)
        case let .saved(value, _, _):
            content(value)
                .reloadsWhenReconnected(stale: state.isStale, retry)
                .transition(.pageContent)
        }
    }
}

/// A page's spinner while it loads: nothing at first (the copy on the device, or a quick answer,
/// is usually there within a moment), then the spinner fades in. So a page opening doesn't flash
/// a spinner before its content.
struct PageLoadingView: View {
    /// How long the page stays empty before the spinner shows.
    static let delay: Duration = .milliseconds(400)
    @State private var shown = false
    /// How many are on screen: the launch's loading screen waits for the first page's content
    /// (`AppShell.firstPageShown`).
    private(set) static var onScreen = 0

    var body: some View {
        ProgressView()
            .controlSize(.large)
            .opacity(shown ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { Self.onScreen += 1 }
            .onDisappear { Self.onScreen -= 1 }
            .task {
                try? await Task.sleep(for: Self.delay)
                guard !Task.isCancelled else { return }
                withAnimation(Motion.fade) { shown = true }
            }
    }
}

/// A screen showing its copy on the device after the server couldn't be reached (`stale`) loads
/// again when the connection comes back, or the app does (just awake, a request may fail before
/// the network is up). Nothing shows: the copy looks like the server's.
private struct ReloadWhenReconnected: ViewModifier {
    let stale: Bool
    let reload: (() async -> Void)?
    @State private var connectivity = Connectivity.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: connectivity.isOnline) { _, online in
                if online { reloadIfStale() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { reloadIfStale() }
            }
    }

    private func reloadIfStale() {
        if stale, let reload { Task { await reload() } }
    }
}

/// See `reloadsForNewDay`.
private struct ReloadForNewDay<Value, ID: Hashable>: ViewModifier {
    @Binding var state: LoadState<Value>
    let id: ID
    let today: CurrentDay
    let load: () async -> Void

    private struct Key: Hashable {
        let id: ID
        let day: Day
    }

    func body(content: Content) -> some View {
        let day = today.day
        content
            .onChange(of: day) { state = state.outdated }
            .task(id: Key(id: id, day: day)) { await load() }
    }
}

extension View {
    /// `.task(id:)` for a page whose answer is about today: loads again when the day changes too,
    /// also while the app slept (`CurrentDay`); until then yesterday's answer is only a copy.
    func reloadsForNewDay<Value>(_ state: Binding<LoadState<Value>>, id: some Hashable, today: CurrentDay = .shared,
                                 _ load: @escaping () async -> Void) -> some View {
        modifier(ReloadForNewDay(state: state, id: id, today: today, load: load))
    }

    /// Loads again when the connection or the app comes back while `stale` (see `ReloadWhenReconnected`).
    func reloadsWhenReconnected(stale: Bool, _ reload: (() async -> Void)?) -> some View {
        modifier(ReloadWhenReconnected(stale: stale, reload: reload))
    }
}

/// Errors of actions (saving, deleting) shown as a glass banner at the top of the window; the
/// app tells only of errors, never of success. Sheets show it too when their content has
/// `.errorBanner()`, but only the frontmost one: the places that can show it sign in while on
/// screen, and the latest to appear (the sheet on top) shows it.
@Observable
final class ErrorBanner {
    static let shared = ErrorBanner()
    private(set) var message: String?
    private var hideTask: Task<Void, Never>?
    /// The overlays on screen, in the order they appeared.
    private var hosts: [UUID] = []

    func appeared(_ host: UUID) {
        hosts.removeAll { $0 == host }
        hosts.append(host)
    }

    func disappeared(_ host: UUID) { hosts.removeAll { $0 == host } }

    func isFront(_ host: UUID) -> Bool { hosts.last == host }

    func show(_ error: any Error) {
        if error is CancellationError { return }
        show(error.localizedDescription)
    }

    func show(_ text: String) {
        message = text
        // VoiceOver reads it out at a high priority.
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
        hideTask?.cancel()
        // It stays until dismissed while VoiceOver runs.
        if Self.voiceOverRunning { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { message = nil }
        }
    }

    private static var voiceOverRunning: Bool {
        #if os(iOS)
        UIAccessibility.isVoiceOverRunning
        #else
        NSWorkspace.shared.isVoiceOverEnabled
        #endif
    }

    func dismiss() { message = nil }
}

/// Runs an action, showing its error in the banner. For buttons: `Button { perform { … } }`.
func perform(_ action: @escaping () async throws -> Void) {
    Task {
        do { try await action() } catch { ErrorBanner.shared.show(error) }
    }
}

struct ErrorBannerOverlay: ViewModifier {
    @State private var banner = ErrorBanner.shared
    @State private var host = UUID()

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) { shown }
            .onAppear { banner.appeared(host) }
            .onDisappear { banner.disappeared(host) }
    }

    /// The animation is the banner's own: around the content it also animated whatever the page
    /// changed along with an error.
    private var shown: some View {
        ZStack(alignment: .top) {
            if let message = banner.message, banner.isFront(host) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.callout)
                        .padding(.vertical, 10)
                    Button { banner.dismiss() } label: { Image(systemName: "xmark").iconHitTarget() }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss")
                }
                .padding(.leading, 16)
                #if os(iOS)
                // The rest of its trailing margin is in the button's 44 points.
                .padding(.trailing, 4)
                #else
                .padding(.trailing, 12)
                #endif
                .glassEffect(.regular.tint(Color.red.opacity(0.15)), in: .capsule)
                .padding(.top, 8)
                .transition(.banner(edge: .top))
            }
        }
        .animation(Motion.banner, value: banner.message)
    }
}

/// The banner for content that is a sheet only on compact width (the assistant's panel): elsewhere the
/// window's own banner shows above it already.
struct CompactErrorBanner: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .compact {
            content.modifier(ErrorBannerOverlay())
        } else {
            content
        }
    }
}

extension View {
    func errorBanner() -> some View { modifier(ErrorBannerOverlay()) }
    func errorBannerWhenCompact() -> some View { modifier(CompactErrorBanner()) }
}
