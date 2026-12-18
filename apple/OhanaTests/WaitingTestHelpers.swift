import Foundation

/// Waits until `condition` holds (at most three seconds); whether it did.
func until(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
