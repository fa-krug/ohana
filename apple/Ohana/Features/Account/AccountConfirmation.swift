import SwiftUI

/// A destructive action waiting for its confirmation.
struct AccountConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let button: String
    var message: String?
    let action: () -> Void
}

extension View {
    /// Asks before an `AccountConfirmation`'s action.
    func accountConfirmation(_ item: Binding<AccountConfirmation?>) -> some View {
        alert(
            Text(item.wrappedValue?.title ?? ""),
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            presenting: item.wrappedValue
        ) { confirmation in
            Button(confirmation.button, role: .destructive) { confirmation.action() }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            if let message = confirmation.message { Text(message) }
        }
    }
}
