import SwiftUI

/// The app's privacy policy, on its website (`docs/legal/privacy.md`).
enum PrivacyPolicy {
    static let url = URL(string: "https://ohana.fa-krug.de/legal/privacy")!
}

/// Opens the privacy policy in the browser: in the settings, where a server is connected and where
/// consent is asked for.
struct PrivacyPolicyLink: View {
    var body: some View {
        Link(destination: PrivacyPolicy.url) {
            Label("Privacy Policy", systemImage: "hand.raised")
        }
    }
}
