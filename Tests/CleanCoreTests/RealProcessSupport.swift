import Foundation

// Helpers for the tests that start real child processes (TimeoutTests, RemovalCommandTests, GenericRulesTests).
// Rules they follow, so a loaded or starved runner cannot fail them:
//  - the child tells the test when it is ready (a marker file written by the child itself), and the test waits for
//    that with a generous deadline instead of guessing how long a spawn takes;
//  - the test never polls the process table (`pgrep`, `OpenPaths.snapshot()`) to learn that; both cost far more
//    than a stat and spawn processes of their own;
//  - a process is "gone" when kill(pid, 0) fails with ESRCH, waited for with the same kind of deadline;
//  - nothing here blocks a thread of the concurrency pool: waits are `Task.sleep`.

/// How long a test waits for something that must happen. A bound on a hang, never part of a claim.
let realProcessDeadline = Duration.seconds(60)

/// Waits until `path` exists. False when the deadline passes.
func awaitFile(_ path: String, deadline: Duration = realProcessDeadline) async -> Bool {
    let end = ContinuousClock.now + deadline
    while ContinuousClock.now < end {
        if FileManager.default.fileExists(atPath: path) { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// The pid a child wrote to `path` (see `markerScript`), once it exists.
func awaitPid(_ path: String, deadline: Duration = realProcessDeadline) async -> pid_t? {
    guard await awaitFile(path, deadline: deadline) else { return nil }
    return (try? String(contentsOfFile: path, encoding: .utf8))
        .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

/// True once `pid` no longer exists (kill(pid, 0) fails with ESRCH). Polls because a kill lands a moment after
/// the runner returns.
func processGone(_ pid: pid_t, deadline: Duration = .seconds(30)) async -> Bool {
    let end = ContinuousClock.now + deadline
    while ContinuousClock.now < end {
        if kill(pid, 0) == -1 && errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// A `sh -c` argv that runs `body` after writing its own pid, atomically, to `marker`. `body` runs with the marker
/// already visible, so a test that waited for it knows the child is running; put traps in `before`, which runs
/// first. `body` normally ends in `exec /bin/sleep 120` (the pid is then the sleeper's).
func markerScript(_ marker: String, before: String = "", body: String = "exec /bin/sleep 120") -> [String] {
    [
        "/bin/sh", "-c",
        "\(before)\necho $$ > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"\n\(body)", "sh", marker,
    ]
}
