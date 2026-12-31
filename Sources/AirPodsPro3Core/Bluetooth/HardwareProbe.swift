import Foundation

/// One blocking operation per subsystem, with at most one trailing refresh.
/// A stalled daemon must never block the UI or accumulate a timer backlog.
@MainActor
final class HardwareProbe {
    nonisolated let queue: DispatchQueue
    private var running = false
    private var pending: (() -> Void)?

    init(_ name: String) {
        queue = DispatchQueue(label: "com.saku.SequoiaPods." + name, qos: .userInitiated)
    }

    func read<Value>(_ work: @escaping @Sendable () -> Value,
                     apply: @escaping @MainActor (Value) -> Void) {
        if running {
            pending = { [weak self] in self?.read(work, apply: apply) }
            return
        }
        running = true
        queue.async {
            let value = work()
            DispatchQueue.main.async {
                apply(value)
                self.running = false
                let next = self.pending
                self.pending = nil
                next?()
            }
        }
    }
}

enum HardwareListenerQueue {
    static let shared = DispatchQueue(label: "com.saku.SequoiaPods.listenerRegistration")
}
