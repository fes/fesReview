import UIKit

// Cover finite work that starts in fesReview. The system picker and cloud provider
// own their own transfers. Never hold an assertion while waiting for a user choice.
@MainActor
final class BackgroundTransfer {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var cancel: (() -> Void)?

    func finish() {
        cancel = nil
        guard identifier != .invalid else { return }
        let task = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    static func hold(_ name: String) -> BackgroundTransfer {
        let transfer = BackgroundTransfer()
        transfer.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak transfer] in
            MainActor.assumeIsolated {
                transfer?.cancel?()
                transfer?.finish()
            }
        }
        return transfer
    }

    static func run<Value: Sendable>(
        _ name: String, operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let transfer = hold(name)
        defer { transfer.finish() }
        let worker = Task.detached(priority: .userInitiated) { try operation() }
        transfer.cancel = { worker.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        } catch is CancellationError {
            throw ReviewError(
                "The transfer was interrupted. Your working review is safe. Reopen fesReview and retry.")
        }
    }
}
