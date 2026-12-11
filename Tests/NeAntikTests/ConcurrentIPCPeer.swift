import Foundation
import os

/// The production sender and receiver are separate processes with bounded I/O.
func startIPCPeer<T: Sendable>(_ operation: @Sendable @escaping () throws -> T) -> () throws -> T {
    let result = OSAllocatedUnfairLock(initialState: Result<T, Error>?.none)
    let done = DispatchGroup()
    DispatchQueue.global().async(group: done) {
        let completed = Result { try operation() }
        result.withLock { $0 = completed }
    }
    return {
        done.wait()
        return try result.withLock { $0! }.get()
    }
}
