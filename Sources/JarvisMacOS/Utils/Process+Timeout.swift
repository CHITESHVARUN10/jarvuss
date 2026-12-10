import Foundation

extension Process {
    /// Wait for the termination event with a monotonic deadline. A synchronous
    /// caller inside a Task also checks cancellation at bounded intervals.
    @discardableResult
    func runWithTimeout(_ timeout: TimeInterval) throws -> Bool {
        let exited = try launchObserved()
        return waitForExit(exited, timeout: timeout)
    }

    func launchObserved() throws -> DispatchSemaphore {
        let exited = DispatchSemaphore(value: 0)
        let previous = terminationHandler
        terminationHandler = { process in
            exited.signal()
            previous?(process)
        }
        do {
            try run()
        } catch {
            terminationHandler = previous
            throw error
        }
        return exited
    }

    func waitForExit(_ exited: DispatchSemaphore, timeout: TimeInterval) -> Bool {

        let deadline = DispatchTime.now() + timeout
        let observesCancellation = withUnsafeCurrentTask { $0 != nil }
        while isRunning {
            if Task<Never, Never>.isCancelled || DispatchTime.now() >= deadline {
                terminate()
                if exited.wait(timeout: .now() + 2) == .timedOut, isRunning {
                    kill(processIdentifier, SIGKILL)
                }
                return false
            }
            let nextCheck = observesCancellation ? min(deadline, .now() + .milliseconds(100)) : deadline
            if exited.wait(timeout: nextCheck) == .success { return true }
        }
        return true
    }
}
