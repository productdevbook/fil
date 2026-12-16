import Darwin

/// The process's disk I/O policy around a scan (light mode, 09 §11). `begin` saves the current policy and asks for
/// `IOPOL_THROTTLE`; `end` puts the saved one back. Process scope, so the scan workers and the update's
/// `concurrentPerform` threads are covered; it is never left set outside a scan, because a command started later
/// would inherit it.
public struct IOPolicy: Sendable {
    private let saved: Int32

    /// Throttles the process; the returned value restores it.
    public static func begin() -> IOPolicy {
        let saved = current
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)
        return IOPolicy(saved: saved)
    }

    public func end() { _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, saved) }

    /// The process's disk policy now.
    public static var current: Int32 { getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS) }

    /// Runs `body` throttled when `light`, and restores the policy after it, also when it throws.
    public static func run<T>(light: Bool, _ body: () throws -> T) rethrows -> T {
        guard light else { return try body() }
        let policy = begin()
        defer { policy.end() }
        return try body()
    }
}
