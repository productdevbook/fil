import AppCore
import Foundation
import Synchronization
import TestSupport

@testable import ScanCore

/// Collects the states a session publishes, in order.
final class Recorder: Sendable {
    private let box = Mutex<[SessionState]>([])
    func add(_ s: SessionState) { box.withLock { $0.append(s) } }
    var states: [SessionState] { box.withLock { $0 } }
}

/// ScanCore with a private snapshot folder and hooks to inject failures. Counts what the session asks for.
struct TestEngine: ScanEngine {
    let directory: URL
    var transformLoaded: (@Sendable (DiskTree) -> Void)?
    var failUpdate: (@Sendable (DiskTree) -> UpdateFailure?)?
    var onScan: (@Sendable () -> Void)?
    let updates = Counter()

    final class Counter: Sendable {
        private let n = Mutex(0)
        func bump() { n.withLock { $0 += 1 } }
        var value: Int { n.withLock { $0 } }
    }

    var system: SystemEngine { SystemEngine(snapshotDirectory: directory) }

    func load(rootPath: String, options: ScanOptions) -> Result<DiskTree, Snapshot.LoadFailure> {
        let r = system.load(rootPath: rootPath, options: options)
        if case .success(let t) = r { transformLoaded?(t) }
        return r
    }
    func update(_ tree: DiskTree, options: ScanOptions, cancel: CancelToken) -> Result<UpdateReport, UpdateFailure> {
        updates.bump()
        if let why = failUpdate?(tree) { return .failure(why) }
        return system.update(tree, options: options, cancel: cancel)
    }
    func scan(rootPath: String, options: ScanOptions, progress: ScanProgress, cancel: CancelToken) throws -> DiskTree {
        onScan?()
        return try system.scan(rootPath: rootPath, options: options, progress: progress, cancel: cancel)
    }
    func advance(_ tree: DiskTree) -> Bool { system.advance(tree) }
    func save(_ tree: DiskTree) throws { try system.save(tree) }
}

/// A fresh snapshot folder, removed with `remove()`.
func snapshotDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fil-test-snap-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func populate(_ f: Fixture) throws {
    try f.mk("apps/big/a.bin", bytes: 300_000)
    try f.mk("apps/big/inner/b.bin", bytes: 120_000)
    try f.mk("apps/small.bin", bytes: 20_000)
    try f.mk("docs/c.txt", bytes: 70_000)
    try f.mk("docs/more/d.txt", bytes: 5_000)
    try f.mk("top.bin", bytes: 10_000)
}

/// ScanCore on a private snapshot folder whose `scan` and `update` can be held until the job's token is cancelled,
/// as a long scan would be (F-063, 10 §7). Counts every call; a held call ends as ScanCore ends a cancelled one.
final class GateEngine: ScanEngine {
    enum Call: Hashable { case load, update, scan, advance, save }

    private struct State {
        var holdScan = false
        var holdUpdate = false
        var holdSave = false
        var held = false
        var policyInside: Int32?
        var counts: [Call: Int] = [:]
    }

    let directory: URL
    /// Threshold of the scan's large-file table; nil keeps ScanCore's.
    let largeFileMin: Int64?
    private let state = Mutex(State())

    init(directory: URL, largeFileMin: Int64? = nil) {
        self.directory = directory
        self.largeFileMin = largeFileMin
    }

    private func adjusted(_ options: ScanOptions) -> ScanOptions {
        var options = options
        if let largeFileMin { options.largeFileMin = largeFileMin }
        return options
    }

    var system: SystemEngine { SystemEngine(snapshotDirectory: directory) }

    /// `save` holds the write of the snapshot, whole or advanced, until the next call: it has no token to wait for.
    func hold(scan: Bool = false, update: Bool = false, save: Bool = false) {
        state.withLock {
            $0.holdScan = scan
            $0.holdUpdate = update
            $0.holdSave = save
        }
    }
    func count(_ call: Call) -> Int { state.withLock { $0.counts[call, default: 0] } }
    /// A held call is waiting for its token.
    var isHeld: Bool { state.withLock { $0.held } }
    /// The process's disk I/O policy seen inside the last held call.
    var policyInside: Int32? { state.withLock { $0.policyInside } }

    /// Waits (up to 10 s) until a held call waits for its token.
    func waitUntilHeld() async {
        for _ in 0..<1000 where !isHeld { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func bump(_ call: Call) { state.withLock { $0.counts[call, default: 0] += 1 } }

    /// True when the call was held and its token was cancelled.
    private func waitForToken(_ cancel: CancelToken, held: (State) -> Bool) -> Bool {
        let hold = state.withLock {
            guard held($0) else { return false }
            $0.held = true
            $0.policyInside = IOPolicy.current
            return true
        }
        guard hold else { return false }
        defer { state.withLock { $0.held = false } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !cancel.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
        return cancel.isCancelled
    }

    private func waitWhileSaveIsHeld() {
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock({
            $0.held = $0.holdSave
            return $0.holdSave
        }), ContinuousClock.now < deadline { usleep(1_000) }
    }

    func load(rootPath: String, options: ScanOptions) -> Result<DiskTree, Snapshot.LoadFailure> {
        bump(.load)
        return system.load(rootPath: rootPath, options: adjusted(options))
    }
    func update(_ tree: DiskTree, options: ScanOptions, cancel: CancelToken) -> Result<UpdateReport, UpdateFailure> {
        bump(.update)
        if waitForToken(cancel, held: \.holdUpdate) { return .failure(.cancelled) }
        return system.update(tree, options: adjusted(options), cancel: cancel)
    }
    func scan(rootPath: String, options: ScanOptions, progress: ScanProgress, cancel: CancelToken) throws -> DiskTree {
        bump(.scan)
        if waitForToken(cancel, held: \.holdScan) { throw CancellationError() }
        return try system.scan(rootPath: rootPath, options: adjusted(options), progress: progress, cancel: cancel)
    }
    func advance(_ tree: DiskTree) -> Bool {
        bump(.advance)
        waitWhileSaveIsHeld()
        return system.advance(tree)
    }
    func save(_ tree: DiskTree) throws {
        bump(.save)
        waitWhileSaveIsHeld()
        try system.save(tree)
    }
}
