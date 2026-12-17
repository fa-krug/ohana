import Testing
@testable import Ohana

/// iPhone: a link's target isn't left under what was pushed over the page (`PhonePageStack`).
@MainActor struct PhonePageStackTests {
    private final class Marker: PhonePageMarker {
        var isOnScreen: Bool
        init(isOnScreen: Bool) { self.isOnScreen = isOnScreen }
    }

    private let context = FamilyContext(
        family: FamilySummary(id: "demo", name: "Demo", role: .editor, memberCount: 1),
        api: FamilyAPI(client: APIClient(demo: DemoServer()), familyID: "demo")
    )
    /// The root of the page on screen (the stack holds it weakly).
    private let root = Marker(isOnScreen: true)

    init() { context.pageStack.marker = root }

    @Test func aRouteFromAnUncoveredPageKeepsTheStack() {
        context.open(.recipe(id: "r1"))
        #expect(context.pageStack.id == 0)
        #expect(context.takeRoute(for: .meals) == .recipe(id: "r1"))
    }

    @Test(arguments: [AppRoute.mealPlan, .recipe(id: "r2"), .module(.meals), .calendarDay(Day("2026-12-20")!)])
    func aRouteOverAPushedPageGoesToAnotherStack(route: AppRoute) {
        root.isOnScreen = false
        context.open(route)
        #expect(context.pageStack.id == 1)
        // The old stack's page doesn't get it.
        #expect(context.takeRoute(for: route.module) == nil)

        context.pageStackReplaced()
        #expect(context.takeRoute(for: route.module) == route)
        // Once only.
        context.pageStackReplaced()
        #expect(context.pendingRoute == nil)
    }

    @Test func theLastOfTwoRoutesWins() {
        root.isOnScreen = false
        context.open(.recipe(id: "r1"))
        context.open(.mealPlan)
        context.pageStackReplaced()
        #expect(context.takeRoute(for: .meals) == .mealPlan)
    }

    @Test func theShellHearsOfEveryPageOpenedWhoeverTakesTheRoute() {
        context.open(.mealPlan)
        _ = context.takeRoute(for: .meals)
        #expect(context.pagesOpened == 1)
        // The assistant's own route keeps its sheet.
        context.open(.assistantChat(id: nil))
        #expect(context.pagesOpened == 1)
        // Over a pushed page: once the new stack is there.
        root.isOnScreen = false
        context.open(.recipe(id: "r1"))
        #expect(context.pagesOpened == 1)
        context.pageStackReplaced()
        #expect(context.pagesOpened == 2)
    }

    @Test func fromTheFamilyPageTheStackStays() {
        root.isOnScreen = false
        context.pageStack.showsFamilyPage = true
        context.open(.mealPlan)
        #expect(context.pageStack.id == 0)
        #expect(context.pendingRoute == .mealPlan)
    }

    @Test func withoutAPageReportingTheStackStays() {
        // iPad, Mac; a family not on screen yet.
        context.pageStack.marker = nil
        context.open(.mealPlan)
        #expect(context.pageStack.id == 0)
        #expect(context.pendingRoute == .mealPlan)
    }

    @Test func aRouteIntoAModuleThatIsOffLeavesThePushedPage() {
        context.serverInfo = ServerInfo(name: "Ohana", version: "0.2.0", apiVersion: 1, modules: ["meals"])
        root.isOnScreen = false
        context.open(.financeTransactions(categoryID: nil))
        #expect(context.pageStack.id == 0)
        #expect(context.pendingRoute == nil)
    }
}
