import Foundation
import Observation

/// Today, for what stays on screen past midnight or while the app sleeps: a view reading `day`
/// draws again when the day changes, a page whose answer is about today loads it again
/// (`.task(id:)` with it, `reloadsForNewDay`). `Day.today` is only right at the moment it's read.
@Observable
final class CurrentDay {
    static let shared = CurrentDay()

    private(set) var day: Day
    @ObservationIgnored private var started = false

    init(_ day: Day = .today) { self.day = day }

    /// Starts watching (once): the day changes, or the time zone. The app also asks on becoming
    /// active (`refresh`), whatever it slept through.
    func start() {
        guard !started else { return }
        started = true
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// Assigned only when it changed: views reading it draw again.
    func refresh(_ today: Day = .today) {
        if day != today { day = today }
    }
}
