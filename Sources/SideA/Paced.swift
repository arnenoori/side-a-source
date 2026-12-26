import Foundation

/// Runs its work at once, one run at a time, and starts the next at least `spacing` after the last ended. Asked while it
/// runs or rests, it runs once more afterwards, however often it was asked: the last change is always seen.
@MainActor
final class Paced {
    private let spacing: Duration
    private let work: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var again = false

    init(spacing: Duration, work: @escaping @MainActor () async -> Void) {
        self.spacing = spacing
        self.work = work
    }

    func run() {
        guard task == nil else { again = true; return }
        task = Task {
            repeat {
                again = false
                await work()
                try? await Task.sleep(for: spacing)
            } while again
            task = nil
        }
    }
}
