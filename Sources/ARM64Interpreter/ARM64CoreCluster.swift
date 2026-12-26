import Foundation

/// One decision made with the worker's condition held. The cluster releases
/// that condition before running a slice, and checks again after every wake.
public enum ARM64CoreAction: Sendable {
    case park
    case wait(nanoseconds: UInt64)
    case run(@Sendable () -> Void)
}

/// Host adapter for a persistent secondary vCPU. Supply a distinct worker
/// and condition per core. Update readiness and signal under the same lock.
/// Only the cluster calls nextAction and the two lifecycle hooks.
public protocol ARM64CoreWorker: AnyObject, Sendable {
    var condition: NSCondition { get }
    func nextAction() -> ARM64CoreAction
    /// Called under condition once when shutdown is requested.
    func willStop()
    /// Called on the worker thread outside the lock after the last slice.
    func didStop()
}

public extension ARM64CoreWorker {
    func willStop() {}
    func didStop() {}
}

/// The primary core stays on the caller. Each secondary owns one persistent
/// thread. A host can plug in its own memory map, timer and interrupt policy.
public final class ARM64CoreCluster: Sendable {
    private final class Slot: @unchecked Sendable {
        let worker: any ARM64CoreWorker
        let finished = DispatchGroup()
        weak var thread: Thread?
        private var stopping = false // protected by worker.condition

        init(_ worker: any ARM64CoreWorker) {
            self.worker = worker
            finished.enter()
        }

        func stop() {
            worker.condition.withLock {
                guard !stopping else { return }
                stopping = true
                worker.willStop()
                worker.condition.signal()
            }
        }

        func run() {
            let condition = worker.condition
            defer {
                worker.didStop()
                finished.leave()
            }
            condition.lock()
            while !stopping {
                switch worker.nextAction() {
                case .park:
                    condition.wait()
                case .wait(let ns):
                    if ns > 0 {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: Double(ns) / 1e9))
                    }
                case .run(let slice):
                    condition.unlock()
                    autoreleasepool(invoking: slice)
                    condition.lock()
                }
            }
            condition.unlock()
        }
    }

    private let slots: [Slot]
    public var coreCount: Int { slots.count + 1 }

    public init(secondaries: [any ARM64CoreWorker]) {
        let slots = secondaries.map(Slot.init)
        self.slots = slots
        for (index, slot) in slots.enumerated() {
            let thread = Thread { slot.run() }
            slot.thread = thread
            thread.name = "pinecone-vcpu-\(index + 1)"
            // Reserve userInteractive for host input and display work.
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Stop all workers before joining any of them. Call from the host,
    /// outside worker callbacks and without holding any worker conditions.
    public func stop() {
        for slot in slots { slot.stop() }
        // A callback can release the last reference to the owning VM. Never
        // join our own thread if that triggers destruction inside a slice.
        for slot in slots where slot.thread !== Thread.current { slot.finished.wait() }
    }

    deinit { stop() }
}
