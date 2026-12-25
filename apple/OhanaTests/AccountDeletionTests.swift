import Foundation
import Testing
@testable import Ohana

/// Deleting one's own account: what the server says goes, and how the app ends.
@MainActor
struct AccountDeletionTests {
    private static let account = """
    {"user":{"id":"u1","email":"anna@test","name":"Anna","preferredLanguage":"en","onboardingStep":"COMPLETED",
    "isAdmin":true,"hasPassword":true,"hasPasskey":false},"passkeys":[],"tokens":[],"sessions":0DELETION}
    """

    private func overview(_ deletion: String) throws -> AccountOverview {
        try JSONDecoder().decode(AccountOverview.self,
                                 from: Data(Self.account.replacingOccurrences(of: "DELETION", with: deletion).utf8))
    }

    @Test func decodesWhatGoesAndWhatStays() throws {
        let deletion = try #require(try overview("""
        ,"deletion":{"confirm":"password","blocked":null,"families":[{"id":"f1","name":"Krug","deleted":true},
        {"id":"f2","name":"Maier","deleted":false}]}
        """).deletion)
        #expect(deletion.byPassword && deletion.blocked == nil)
        #expect(deletion.deleting.map(\.name) == ["Krug"] && deletion.leaving.map(\.name) == ["Maier"])
        let blocked = try #require(try overview(
            #","deletion":{"confirm":"passkey","blocked":"last_admin","families":[]}"#).deletion)
        #expect(!blocked.byPassword && blocked.blocked == "last_admin")
        // An older server: no section.
        #expect(try overview("").deletion == nil)
    }

    // swiftlint:disable:next large_tuple - a fixture, taken apart where it is made
    private func app(_ server: ConsentServer) -> (app: AppModel, client: APIClient, forgotten: () -> Int) {
        AppModel.minimumSwitch = .milliseconds(10)
        let client = server.client()
        // swiftlint:disable:next identifier_name - the model's own property
        let me = UserAccount(id: "u1", email: "a@test", name: "A", preferredLanguage: "en", onboardingStep: "COMPLETED",
                             isAdmin: false, hasPassword: true, hasPasskey: false)
        let app = AppModel(preview: client.baseURL, me: me, families: [], client: client)
        var forgotten = 0
        // The real one is the whole app's (its Keychain, its folders): the tests' host.
        app.forgetSession = { client in
            forgotten += 1
            AIConsent.forget(server: client.baseURL)
        }
        return (app, client, { forgotten })
    }

    @Test func endsAsSignedOutWithoutAskingTheServerAgain() async throws {
        let server = ConsentServer()
        server.answer("DELETE /api/v1/me/account", #"{"ok":true}"#)
        let (app, client, forgotten) = app(server)
        AIConsent(api: FamilyAPI(client: client, familyID: "f1")).agree(to: TestConsent.settings().provider)
        try await app.deleteAccount(password: "secret")
        #expect(app.isDemo && app.serverURL == nil && app.me?.id != "u1" && app.switching == nil)
        #expect(forgotten() == 1)
        #expect(AIConsent(api: FamilyAPI(client: client, familyID: "f1"))
            .agreement(with: TestConsent.settings().provider) == nil)
        #expect(server.requests.map(\.line) == ["DELETE /api/v1/me/account"])
        #expect(server.requests.first?.json["currentPassword"] as? String == "secret")
    }

    @Test func aWrongPasswordChangesNothing() async {
        let server = ConsentServer()
        server.answer("DELETE /api/v1/me/account", #"{"error":"Current password is incorrect."}"#, status: 400)
        let (app, _, forgotten) = app(server)
        await #expect(throws: APIError.self) { try await app.deleteAccount(password: "no") }
        #expect(!app.isDemo && app.me?.id == "u1" && forgotten() == 0)
    }

    /// The account goes on the server's page while the app still asks: the refusal waits for the page.
    @Test func aRefusalMeanwhileWaitsForThePage() async throws {
        let server = ConsentServer()
        server.answer("GET /api/v1/me", #"{"error":"Unauthorized"}"#, status: 401)
        let (app, _, forgotten) = app(server)
        let deleted = await app.whileAccountMayGo {
            await app.refresh()
            #expect(!app.isDemo && forgotten() == 0)
            return true
        }
        #expect(deleted && app.isDemo && forgotten() == 1)

        // Closed without the page's word: the refusal counts then.
        let (other, _, count) = self.app(server)
        await other.whileAccountMayGo {
            await other.refresh()
            return false
        }
        #expect(other.isDemo && count() == 1)
        #expect(!server.requests.contains { $0.line.hasPrefix("DELETE") })
    }
}
