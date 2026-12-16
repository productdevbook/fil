import Foundation
@testable import ScanCore
import Testing
import TestSupport

// F-061: cooperative cancellation (chapter 01 §4.5, chapter 03 §7.3). Faults are the debug-only seams
// `DirFaults.cancelAfterDirs` and `HistoryFaults.cancelOnHistoryWait`.

/// `count` empty folders under `f`, `perParent` to a parent folder.
private func makeFolders(_ f: Fixture, under base: String, count: Int, perParent: Int = 50) throws {
    for i in 0..<count {
        try f.mkdir("\(base)/p\(i / perParent)/d\(i)")
    }
}

@Suite("Cancellation: full scan")
struct ScanCancellationTests {
    @Test("a token set before the call throws CancellationError without reading the root")
    func setBefore() throws {
        try Fixture.with { f in
            try f.mk("a/b", bytes: 5000)
            let token = CancelToken()
            token.cancel()
            token.cancel()  // idempotent
            #expect(token.isCancelled)
            let progress = ScanProgress()
            #expect(throws: CancellationError.self) {
                try Scanner.scan(f.root, progress: progress, cancel: token)
            }
            #expect(progress.dirs.load(ordering: .relaxed) == 0)
        }
    }

    @Test("cancelAfterDirs stops the walk: at most N + workers directories are read", arguments: [1, 8])
    func cancelAfterDirs(threads: Int) throws {
        try Fixture.with("cancel-scan") { f in
            try makeFolders(f, under: "t", count: 2000)
            let n = 100
            var o = ScanOptions(threads: threads)
            o.faults.cancelAfterDirs = n
            let token = CancelToken()
            let progress = ScanProgress()
            // Returning at all shows every worker exited (`run` waits for all of them).
            #expect(throws: CancellationError.self) {
                try Scanner.scan(f.root, options: o, progress: progress, cancel: token)
            }
            let dirs = progress.dirs.load(ordering: .relaxed)
            #expect(token.isCancelled)
            #expect(dirs >= Int64(n))
            #expect(dirs <= Int64(n + threads), "read \(dirs) directories")
        }
    }

    @Test("a token that is never set gives the same tree as no token")
    func unsetToken() throws {
        try Fixture.with { f in
            try makeFolders(f, under: "t", count: 300)
            try f.mk("t/p0/d0/file", bytes: 12_345)
            try f.mk("x/y", bytes: 999)
            let token = CancelToken()
            let with = try Scanner.scan(f.root, cancel: token)
            let without = try Scanner.scan(f.root)
            #expect(Totals(with) == Totals(without))
            #expect(with.root.totalAlloc == f.duBytes())
        }
    }
}

@Suite("Cancellation: incremental update", .serialized)
struct UpdateCancellationTests {
    private func snapshot(_ f: Fixture, in dir: URL) throws -> (url: URL, bytes: Data) {
        try Snapshot.save(try Scanner.scan(f.root), in: dir)
        let url = Snapshot.url(for: f.root, in: dir)
        return (url, try Data(contentsOf: url))
    }

    private func load(_ f: Fixture, in dir: URL) throws -> DiskTree {
        try #require(Snapshot.load(rootPath: f.root, privateSize: false, in: dir).tree)
    }

    private func failure(_ result: Result<UpdateReport, UpdateFailure>) -> UpdateFailure? {
        if case .failure(let why) = result { return why }
        return nil
    }

    /// After a cancelled update: the snapshot file is unchanged, and a fresh load and update of it equals `--full`.
    private func expectRecovers(_ f: Fixture, in dir: URL, snapshot: (url: URL, bytes: Data)) throws {
        #expect(try Data(contentsOf: snapshot.url) == snapshot.bytes, "the snapshot file changed")
        let tree = try load(f, in: dir)
        switch Incremental.update(tree) {
        case .success:
            #expect(Totals(tree) == Totals(try Scanner.scan(f.root)))
        case .failure(.historyGap):
            // fseventsd lost part of its log under test load (#51): a full scan would follow; nothing to compare.
            break
        case .failure(let why):
            Issue.record("update after a cancelled one failed: \(why)")
        }
    }

    @Test("a token set before the call returns .cancelled")
    func setBefore() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a/b", bytes: 5000)
                let snap = try snapshot(f, in: dir)
                try f.mk("a/c", bytes: 100)
                let tree = try load(f, in: dir)
                let token = CancelToken()
                token.cancel()
                guard case .cancelled? = failure(Incremental.update(tree, cancel: token)) else {
                    Issue.record("expected cancelled")
                    return
                }
                #expect(UpdateFailure.cancelled.description == "cancelled")
                try expectRecovers(f, in: dir, snapshot: snap)
            }
        }
    }

    @Test("a cancel while waiting for HistoryDone ends within 2 s and leaves no barrier folder")
    func cancelOnHistoryWait() throws {
        try withSnapshotDir { dir in
            try Fixture.with { f in
                try f.mk("a/b", bytes: 5000)
                let snap = try snapshot(f, in: dir)
                let tree = try load(f, in: dir)
                func barrierDirs() -> Set<String> {
                    let tmp = NSTemporaryDirectory()
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []
                    return Set(names.filter { $0.hasPrefix("Fil-fsevents.") })
                }
                let before = barrierDirs()
                var o = ScanOptions()
                o.faults.history.dropHistoryDone = true
                o.faults.history.cancelOnHistoryWait = true
                let token = CancelToken()
                let start = ContinuousClock.now
                let result = Incremental.update(tree, options: o, cancel: token)
                let elapsed = ContinuousClock.now - start
                guard case .cancelled? = failure(result) else {
                    Issue.record("expected cancelled, got \(String(describing: failure(result)))")
                    return
                }
                #expect(elapsed < .seconds(2), "took \(elapsed)")
                // Another test's update may hold its own barrier folder for a moment; ours is removed before the
                // return, so whatever is new must be gone shortly.
                let deadline = ContinuousClock.now + .seconds(5)
                var left = barrierDirs().subtracting(before)
                while !left.isEmpty && ContinuousClock.now < deadline {
                    usleep(100_000)
                    left = barrierDirs().subtracting(before)
                }
                #expect(left.isEmpty, "left behind: \(left)")
                try expectRecovers(f, in: dir, snapshot: snap)
            }
        }
    }

    @Test("a cancel during the re-reads returns .cancelled and applies no outcome")
    func cancelDuringRereads() throws {
        try withSnapshotDir { dir in
            try Fixture.with("cancel-reread") { f in
                for i in 0..<50 { try f.mk("c/d\(i)/old", bytes: 4096) }
                let snap = try snapshot(f, in: dir)
                for i in 0..<50 { try f.mk("c/d\(i)/new", bytes: 8192) }
                let tree = try load(f, in: dir)
                var o = ScanOptions()
                o.faults.cancelAfterDirs = 10
                let token = CancelToken()
                switch failure(Incremental.update(tree, options: o, cancel: token)) {
                case .cancelled?: break
                case .historyGap?: return  // #51 under test load: the update never reached the re-reads
                case let other: Issue.record("expected cancelled, got \(String(describing: other))")
                }
                #expect(token.isCancelled)
                try expectRecovers(f, in: dir, snapshot: snap)
            }
        }
    }

    @Test("a cancel during the walk of a new subtree returns .cancelled")
    func cancelDuringSubtreeWalk() throws {
        try withSnapshotDir { dir in
            try Fixture.with("cancel-walk") { f in
                try f.mk("keep/a", bytes: 4096)
                let snap = try snapshot(f, in: dir)
                try makeFolders(f, under: "new", count: 500)
                try f.mk("new/p0/d0/file", bytes: 20_000)
                let tree = try load(f, in: dir)
                var o = ScanOptions()
                o.faults.cancelAfterDirs = 50
                let token = CancelToken()
                switch failure(Incremental.update(tree, options: o, cancel: token)) {
                case .cancelled?: break
                case .historyGap?: return  // #51 under test load
                case let other: Issue.record("expected cancelled, got \(String(describing: other))")
                }
                #expect(token.isCancelled)
                try expectRecovers(f, in: dir, snapshot: snap)
            }
        }
    }

    @Test("applyTracked: re-reads stopped by the token apply no outcome (no folder is zeroed)")
    func noOutcomeAfterCancelledRereads() throws {
        try Fixture.with("cancel-apply") { f in
            for i in 0..<40 { try f.mk("c/d\(i)/file", bytes: 4096) }
            let tree = try Scanner.scan(f.root)
            let before = Totals(tree)
            var o = ScanOptions(threads: 1)
            o.faults.cancelAfterDirs = 3
            let token = CancelToken()
            var report = UpdateReport()
            let events = (0..<40).map { EventHistory.Event(path: f.path("c/d\($0)"), mustScanSubDirs: false) }
            let why = Incremental.applyTracked(events, to: tree, options: o, report: &report, cancel: token)
            guard case .cancelled? = why else {
                Issue.record("expected cancelled, got \(String(describing: why))")
                return
            }
            // Nothing changed on disk and nothing was applied: every folder keeps its sizes.
            #expect(report.dirsRead == 0)
            for i in tree.nodes.indices where !tree.nodes[i].isDead {
                let path = tree.path(of: i)
                #expect(
                    [tree.nodes[i].ownAlloc, tree.nodes[i].ownFiles] != [0, 0] || !path.contains("/c/d"),
                    "\(path) was zeroed")
            }
            #expect(Totals(tree) == before)
        }
    }
}
