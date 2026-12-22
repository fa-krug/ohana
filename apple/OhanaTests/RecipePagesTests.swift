import Foundation
import SwiftUI
import Testing
@testable import Ohana

/// The recipe lists longer than one answer (`RecipePages`), the plan's recipes kept on the device
/// (`MealPlanRecipes`) and the photo sizes asked for (`RemoteImageStore`).
@MainActor
struct RecipePagesTests {
    private func cache() -> ResponseCache {
        ResponseCache(directory: FileManager.default.temporaryDirectory
            .appending(path: "ohana-recipe-pages-tests-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    /// The API of a server (`host`) with `count` recipes.
    private func api(_ host: String, count: Int, cache: ResponseCache? = nil) -> FamilyAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecipePagesProtocol.self]
        RecipePagesProtocol.setCount(host, count)
        let client = APIClient(baseURL: URL(string: "https://\(host)")!, token: nil,
                               session: URLSession(configuration: config), cache: cache)
        return FamilyAPI(client: client, familyID: "f1")
    }

    @Test func thePlansRecipesAreAllPagesInOrderAndKept() async throws {
        let api = api("plan-pages.example", count: 250, cache: cache())
        #expect(await MealPlanRecipes.saved(api) == nil)
        let all = try await MealPlanRecipes.fetch(api)
        #expect(all.map(\.id) == (0..<250).map { "r\($0)" })
        #expect(await MealPlanRecipes.saved(api)?.value == all)
        // From the file too, as after a launch.
        ResponseCache.waitForWrites()
        let directory = try #require(api.client.cache).directory
        let client = APIClient(baseURL: api.client.baseURL, token: nil, cache: ResponseCache(directory: directory))
        let later = FamilyAPI(client: client, familyID: "f1")
        #expect(await MealPlanRecipes.saved(later)?.value == all)
    }

    @Test func withoutTheServerTheKeptRecipesStay() async throws {
        let host = "plan-down.example"
        let api = api(host, count: 120, cache: cache())
        _ = try await MealPlanRecipes.fetch(api)
        RecipePagesProtocol.setCount(host, nil)
        var state: LoadState<[MealPlanRecipeOption]> = .idle
        await MealPlanRecipes.load(Binding(get: { state }, set: { state = $0 }), api)
        #expect(state.isStale)
        #expect(state.value?.count == 120)
    }

    @Test func aRefreshKeepsMoreThanAHundredRows() async {
        let api = api("list-pages.example", count: 260)
        let list = RecipeListModel()
        let query = RecipeListModel.Query(list: .known, query: "", sort: .nameAsc, tags: [])
        await list.reload(api, query)
        while list.items.count <= 150 { await list.loadMore(api) }
        let before = list.items.map(\.id)
        await list.reload(api, query)
        #expect(Array(list.items.map(\.id).prefix(before.count)) == before)
        #expect(Set(list.items.map(\.id)).count == list.items.count)
        #expect(list.hasMore == (list.items.count < 260))
    }

    @Test func aChangeOnlyTellsTheViewsOfItsArea() {
        let family = FamilyContext(family: FamilySummary(id: "f1", name: "F", role: .editor, memberCount: 1),
                                   api: api("areas.example", count: 0))
        nonisolated(unsafe) var told = false
        withObservationTracking { _ = family.revision(.mealPlan) } onChange: { told = true }
        family.didChange(.recipes)
        #expect(!told)
        #expect(family.revision(.recipes) == 1)
        family.didChange(.mealPlan)
        #expect(told)
        #expect(family.revision(.mealPlan) == 1)
    }

    @Test func asksForTheSmallestPhotoThatFits() {
        #expect(RemoteImageStore.size(for: 64) == 200)
        #expect(RemoteImageStore.size(for: 200) == 200)
        #expect(RemoteImageStore.size(for: 201) == 800)
        #expect(RemoteImageStore.size(for: RemoteImageStore.fullSize) == nil)
        let cache = cache()
        let files = [nil, 200, 800].map { RemoteImageStore.file(cache, path: "/api/images/recipes/a_1.webp", size: $0) }
        #expect(Set(files).count == 3)
    }
}

/// A server with some recipes per host, answering GET recipes by `offset` and `limit` (at most
/// 100, as the server); no count: 503.
nonisolated final class RecipePagesProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    static func setCount(_ host: String, _ count: Int?) {
        lock.withLock { counts[host] = count }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let count = Self.lock.withLock { Self.counts[url.host() ?? ""] }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func number(_ name: String) -> Int { query.first { $0.name == name }?.value.flatMap(Int.init) ?? 0 }
        let first = number("offset")
        let end = min(count ?? 0, first + min(100, number("limit")))
        let items: [[String: Any]] = (first..<max(first, end)).map {
            ["id": "r\($0)", "title": "Recipe \($0)", "description": "", "listType": "KNOWN", "defaultServings": 2,
             "image": "", "createdAt": "2026-01-01T00:00:00.000Z", "updatedAt": "2026-01-01T00:00:00.000Z",
             "tags": [String]()]
        }
        let answer: [String: Any] = ["items": items, "totalCount": count ?? 0]
        let body = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
        let status = count == nil ? 503 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
