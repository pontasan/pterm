import Foundation

/// Reader-writer lock whose holders all run at the priority of the most urgent thread that
/// may wait for it.
///
/// `pthread_rwlock` does not lend the waiter's priority to the holder. A background thread
/// that is preempted inside the lock while the machine is busy would keep the main thread
/// waiting for as long as the scheduler leaves it off a core, which the user sees as a
/// terminal that stops answering the wheel and the keyboard while every other application
/// stays fluid. So every thread below user-interactive takes that priority for exactly as
/// long as it waits for and holds the lock: nothing less urgent than the main thread can
/// then stand between the main thread and the lock.
///
/// The lock is not recursive, and `pthread_rwlock` does not say so: a thread that asks for
/// the lock it already holds waits for itself forever, or only once a writer happens to be
/// queued between its two requests. Every acquisition therefore checks the locks the thread
/// holds and stops the process at the request that would have hung it.
final class ReadWriteLock {
    private var rawLock = pthread_rwlock_t()

    /// The locks each thread holds, in a block of `heldCapacity` slots owned by the thread.
    private static let heldCapacity = 8
    private static let heldKey: pthread_key_t = {
        var key = pthread_key_t()
        let result = pthread_key_create(&key) { $0.deallocate() }
        precondition(result == 0, "pthread_key_create failed: \(result)")
        return key
    }()

    @inline(__always)
    private static func heldByThisThread() -> UnsafeMutablePointer<UnsafeRawPointer?> {
        if let existing = pthread_getspecific(heldKey) {
            return existing.assumingMemoryBound(to: UnsafeRawPointer?.self)
        }
        let slots = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: heldCapacity)
        slots.initialize(repeating: nil, count: heldCapacity)
        let result = pthread_setspecific(heldKey, slots)
        precondition(result == 0, "pthread_setspecific failed: \(result)")
        return slots
    }

    /// Records that this thread is about to ask for the lock, and returns where it did.
    @inline(__always)
    private func enter() -> UnsafeMutablePointer<UnsafeRawPointer?> {
        let identity = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let slots = Self.heldByThisThread()
        var free: UnsafeMutablePointer<UnsafeRawPointer?>?
        for index in 0..<Self.heldCapacity {
            let slot = slots + index
            if slot.pointee == identity {
                preconditionFailure("ReadWriteLock requested by the thread that already holds it")
            }
            if free == nil, slot.pointee == nil { free = slot }
        }
        guard let free else {
            preconditionFailure("A thread holds more than \(Self.heldCapacity) ReadWriteLocks at once")
        }
        free.pointee = identity
        return free
    }

    @inline(__always)
    private func raiseToLockPriority() -> pthread_override_t? {
        guard qos_class_self().rawValue < QOS_CLASS_USER_INTERACTIVE.rawValue else { return nil }
        return pthread_override_qos_class_start_np(pthread_self(), QOS_CLASS_USER_INTERACTIVE, 0)
    }

    @inline(__always)
    private func restorePriority(_ override: pthread_override_t?) {
        guard let override else { return }
        let result = pthread_override_qos_class_end_np(override)
        precondition(result == 0, "pthread_override_qos_class_end_np failed: \(result)")
    }

    init() {
        let result = pthread_rwlock_init(&rawLock, nil)
        precondition(result == 0, "pthread_rwlock_init failed: \(result)")
    }

    deinit {
        let result = pthread_rwlock_destroy(&rawLock)
        precondition(result == 0, "pthread_rwlock_destroy failed: \(result)")
    }

    func withReadLock<T>(_ body: () throws -> T) rethrows -> T {
        let held = enter()
        let priority = raiseToLockPriority()
        let result = pthread_rwlock_rdlock(&rawLock)
        precondition(result == 0, "pthread_rwlock_rdlock failed: \(result)")
        defer {
            let unlockResult = pthread_rwlock_unlock(&rawLock)
            precondition(unlockResult == 0, "pthread_rwlock_unlock failed: \(unlockResult)")
            restorePriority(priority)
            held.pointee = nil
        }
        return try body()
    }

    func tryWithReadLock<T>(_ body: () throws -> T) rethrows -> T? {
        let held = enter()
        let priority = raiseToLockPriority()
        let result = pthread_rwlock_tryrdlock(&rawLock)
        if result == EBUSY {
            restorePriority(priority)
            held.pointee = nil
            return nil
        }
        precondition(result == 0, "pthread_rwlock_tryrdlock failed: \(result)")
        defer {
            let unlockResult = pthread_rwlock_unlock(&rawLock)
            precondition(unlockResult == 0, "pthread_rwlock_unlock failed: \(unlockResult)")
            restorePriority(priority)
            held.pointee = nil
        }
        return try body()
    }

    func withWriteLock<T>(_ body: () throws -> T) rethrows -> T {
        let held = enter()
        let priority = raiseToLockPriority()
        let result = pthread_rwlock_wrlock(&rawLock)
        precondition(result == 0, "pthread_rwlock_wrlock failed: \(result)")
        defer {
            let unlockResult = pthread_rwlock_unlock(&rawLock)
            precondition(unlockResult == 0, "pthread_rwlock_unlock failed: \(unlockResult)")
            restorePriority(priority)
            held.pointee = nil
        }
        return try body()
    }
}
