import Foundation
import os
import PushKit

/// Pushes to the File Provider extension: when another device changes the family's files, the system
/// has the extension look at once. PushKit's token goes to the relay as `kind: "fileprovider"`, the
/// relay's to the server with this device's domain ids (random, so the relay learns nothing).
/// Nothing shows and nothing asks the user; without it the app signals the extension itself
/// (`FilesDomains`).
final class FilesPush: NSObject {
    static let shared = FilesPush()

    /// What the server was last told, and should be.
    struct Registration: Equatable {
        var token: Data
        /// Family id → domain id.
        var domains: [String: String]
        /// One connection's server and account.
        var client: ObjectIdentifier
    }

    private var registry: PKPushRegistry?
    private var client: APIClient?
    private var domains: [String: String] = [:]
    private var registered: Registration?
    private var busy = false

    func update(client: APIClient, info: ServerInfo?, domains records: [FilesDomainRecord]) {
        guard PushNotifications.isAvailable(info), !records.isEmpty else {
            let wasRegistered = registered != nil
            stop()
            if wasRegistered {
                Task { _ = try? await client.send(.delete, "/api/v1/me/push/files", as: JSONValue.self) }
            }
            return
        }
        self.client = client
        domains = Dictionary(records.map { ($0.familyID, $0.id) }, uniquingKeysWith: { first, _ in first })
        if registry == nil {
            let registry = PKPushRegistry(queue: .main)
            registry.delegate = self
            registry.desiredPushTypes = [.fileProvider]
            self.registry = registry
        }
        registerIfNeeded()
    }

    /// Signed out: the server forgets the device with its token.
    func stop() {
        client = nil
        domains = [:]
        registered = nil
    }

    /// Once per connection, token and set of domains; after a failure the next time the app is in front.
    func registerIfNeeded() {
        guard !busy, let client, let relay = PushNotifications.relay,
            let token = registry?.pushToken(for: .fileProvider)
        else { return }
        let wanted = Registration(token: token, domains: domains, client: ObjectIdentifier(client))
        guard wanted != registered else { return }
        busy = true
        Task {
            var failed = false
            do {
                let relayToken = try await PushNotifications.registerWithRelay(
                    relay, apnsToken: token, kind: "fileprovider")
                let _: JSONValue = try await client.send(
                    .put, "/api/v1/me/push/files",
                    body: FilesPushInput(relayToken: relayToken, domains: wanted.domains))
                if self.client === client { registered = wanted }
            } catch {
                failed = true
                PushNotifications.log.error("No push for the files: \(error.localizedDescription, privacy: .public)")
            }
            busy = false
            // The token or the families changed meanwhile.
            if !failed { registerIfNeeded() }
        }
    }
}

/// PUT /api/v1/me/push/files.
nonisolated struct FilesPushInput: Encodable, Equatable, Sendable {
    let relayToken: String
    let domains: [String: String]
}

extension FilesPush: nonisolated PKPushRegistryDelegate {
    // The registry's queue is the main one.
    nonisolated func pushRegistry(
        _ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType
    ) {
        MainActor.assumeIsolated { FilesPush.shared.registerIfNeeded() }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated { FilesPush.shared.registered = nil }
    }
}
