import SwiftUI
import Testing
@testable import Ohana

/// Pages about today that stay on screen past midnight, or while the app sleeps.
@MainActor
struct CurrentDayTests {
    private let saturday = Day(year: 2026, month: 12, day: 26)
    private let sunday = Day(year: 2026, month: 12, day: 27)

    @Test func followsTheDay() {
        let today = CurrentDay(saturday)
        today.refresh(sunday)
        #expect(today.day == sunday)
        today.refresh()
        #expect(today.day == .today)
    }

    /// Yesterday's answer stays while the server can't be reached, as a copy that is asked for again.
    @Test func yesterdaysAnswerIsACopy() async {
        var state = LoadState<String>.loaded("Saturday").outdated
        #expect(state.value == "Saturday")
        #expect(state.isSaved)
        let binding = Binding(get: { state }, set: { state = $0 })
        await LoadState.run(binding) { throw URLError(.notConnectedToInternet) }
        #expect(state.value == "Saturday")
        #expect(state.isStale)
        await LoadState.run(binding) { "Sunday" }
        #expect(state.value == "Sunday")
        #expect(!state.isSaved)
        #expect(LoadState<String>.idle.outdated.value == nil)
    }

    #if os(macOS)
    private final class Loads {
        var days: [Day] = []
    }

    private struct Page: View {
        let today: CurrentDay
        let loads: Loads
        @State private var state: LoadState<Day> = .idle

        var body: some View {
            Text(state.value?.description ?? "–")
                .reloadsForNewDay($state, id: 0, today: today) {
                    loads.days.append(today.day)
                    state = .loaded(today.day)
                }
        }
    }

    @Test func aPageOnScreenLoadsTheNewDay() async {
        let today = CurrentDay(saturday)
        let loads = Loads()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(today: today, loads: loads))
        window.orderFront(nil)
        defer { window.close() }

        #expect(await until { loads.days == [saturday] })
        today.refresh(sunday)
        #expect(await until { loads.days == [saturday, sunday] })
    }
    #endif
}
