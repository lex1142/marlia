import Foundation

/// Reads from the disk on a background thread, but waits for a moment first.
///
/// A local folder is read in a few milliseconds, and code that navigates relies on having the
/// items right away (select the first one, no flash of an empty list). A sleeping disk or a
/// network share can take seconds, and reading on the main thread froze every window for that
/// long. So: the result comes back directly if it's ready within `patience`, otherwise the
/// caller gets nil, shows "Loading…", and `late` delivers the result when it's there.
enum BoundedRead {
    static let patience: TimeInterval = 0.15

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T?
        private var abandoned = false

        /// True if nobody is waiting anymore, so the value has to be delivered late.
        func put(_ new: T) -> Bool { lock.lock(); defer { lock.unlock() }; value = new; return abandoned }
        /// The value, or a note that the caller has stopped waiting — decided under one lock,
        /// so a result is always delivered exactly once.
        func takeOrAbandon() -> T? { lock.lock(); defer { lock.unlock() }; if value == nil { abandoned = true }; return value }
    }

    @MainActor
    static func run<T>(patience: TimeInterval = BoundedRead.patience, _ work: @escaping () -> T,
                       late: @escaping @MainActor (T) -> Void) -> T? {
        let box = Box<T>()
        let ready = DispatchSemaphore(value: 0)
        // The main thread waits for this one, hence its own QoS.
        DispatchQueue.global(qos: .userInteractive).async {
            let value = work()
            if box.put(value) {
                DispatchQueue.main.async { MainActor.assumeIsolated { late(value) } }
            }
            ready.signal()
        }
        _ = ready.wait(timeout: .now() + patience)
        return box.takeOrAbandon()
    }
}
