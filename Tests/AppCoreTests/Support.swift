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
    func update(_ tree: DiskTree, options: ScanOptions) -> Result<UpdateReport, UpdateFailure> {
        updates.bump()
        if let why = failUpdate?(tree) { return .failure(why) }
        return system.update(tree, options: options)
    }
    func scan(rootPath: String, options: ScanOptions, progress: ScanProgress) throws -> DiskTree {
        onScan?()
        return try system.scan(rootPath: rootPath, options: options, progress: progress)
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
