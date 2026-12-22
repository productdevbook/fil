import AppCore
import Foundation
import Testing
import TestSupport

@testable import ScanCore

private func run(_ session: ScanSession, forceFull: Bool = false) async -> [SessionState] {
    let rec = Recorder()
    await session.open(forceFull: forceFull) { rec.add($0) }
    return rec.states
}

@Suite struct SessionTests {
    @Test func noSnapshotScansThenIsCurrent() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Fixture.withAsync("session-none") { f in
            try populate(f)
            let states = await run(ScanSession(rootPath: f.root, engine: TestEngine(directory: dir)))
            #expect(states.count == 2)
            #expect(states[0].phase == .scanning(reason: nil) && states[0].view == nil)
            guard case .current(let summary) = states[1].phase else {
                Issue.record("not current: \(states[1].phase)")
                return
            }
            #expect(summary.kind == .fullScan && !summary.saveFailed)
            let view = try #require(states[1].view)
            #expect(view.isCurrent)
            #expect(view.totalCloneAware(of: 0) == Fixture.duBlockBytes(f.root))
            #expect(FileManager.default.fileExists(atPath: Snapshot.url(for: f.root, in: dir).path))
        }
    }

    @Test func failedUpdateKeepsTheViewTakenBeforeIt() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Fixture.withAsync("session-fail") { f in
            try populate(f)
            var engine = TestEngine(directory: dir)
            _ = await run(ScanSession(rootPath: f.root, engine: engine))
            guard case .success(let snap) = engine.system.load(rootPath: f.root, options: ScanOptions()) else {
                Issue.record("no snapshot")
                return
            }
            let nodeCount = snap.nodes.count
            let total = snap.root.totalCloneAware
            // A failed update leaves the tree partly changed; make that visible.
            engine.failUpdate = { tree in
                tree.nodes.removeLast()
                tree.nodes[0].totalCloneAware += 999_999
                return .historyUntrusted(flags: ["MustScanSubDirs"], path: "/x")
            }
            let states = await run(ScanSession(rootPath: f.root, engine: engine))

            #expect(states.count == 3)
            #expect(states[0].phase == .updating)
            let scanning = states[1]
            guard case .scanning(let reason) = scanning.phase else {
                Issue.record("not scanning: \(scanning.phase)")
                return
            }
            guard case .updateRefused(let why) = reason else {
                Issue.record("not refused: \(String(describing: reason))")
                return
            }
            #expect(why.contains("history untrusted"))
            let kept = try #require(scanning.view)
            #expect(kept.id == states[0].view?.id)
            #expect(kept.currency == .lastKnown)
            #expect(kept.folderCount == nodeCount)
            #expect(kept.totalCloneAware(of: 0) == total)
            guard case .current(let summary) = states[2].phase else {
                Issue.record("not current")
                return
            }
            #expect(summary.kind == .fullScan)
            #expect(states[2].view?.totalCloneAware(of: 0) == total)
        }
    }

    @Test func snapshotWithUncertainBytesIsNeverPublished() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Fixture.withAsync("session-uncertain") { f in
            try populate(f)
            var engine = TestEngine(directory: dir)
            _ = await run(ScanSession(rootPath: f.root, engine: engine))
            engine.transformLoaded = { $0.uncertainBytes = 4096 }
            let states = await run(ScanSession(rootPath: f.root, engine: engine))
            #expect(engine.updates.value == 0)
            #expect(states.count == 2)
            #expect(states[0].view == nil)
            #expect(states[0].phase == .scanning(reason: .uncertainBytes))
            #expect(states[1].view?.isCurrent == true)
        }
    }

    @Test func rescanKeepsTheOldViewLabelledWhileItRuns() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Fixture.withAsync("session-rescan") { f in
            try populate(f)
            let session = ScanSession(rootPath: f.root, engine: TestEngine(directory: dir))
            _ = await run(session)
            let states = await run(session, forceFull: true)
            #expect(states.count == 2)
            #expect(states[0].view?.currency == .lastKnown)
            #expect(states[0].phase == .scanning(reason: nil))
            #expect(states[1].view?.isCurrent == true)
        }
    }

    @Test func unreadableRootFailsWithoutAView() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let states = await run(
            ScanSession(rootPath: "/nonexistent-fil-test-root", engine: TestEngine(directory: dir)))
        #expect(states.last?.view == nil)
        #expect(states.last?.phase == .failed(message: "No such file or directory"))
    }
}

// Replays the real fseventsd history, like the ScanCore incremental tests: skip with `swift test --skip FSEvents`.
@Suite(.serialized) struct SessionFSEventsTests {
    @Test func snapshotShowsLastKnownThenCurrentWithTheChange() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Fixture.withAsync("session-snapshot") { f in
            try populate(f)
            let engine = TestEngine(directory: dir)
            let first = await run(ScanSession(rootPath: f.root, engine: engine))
            let firstView = try #require(first.last?.view)
            try f.mk("docs/new.bin", bytes: 400_000)
            try f.remove("apps/big/inner")

            // A new session, as after a relaunch.
            let states = await run(ScanSession(rootPath: f.root, engine: engine))
            let lastKnown = try #require(states.first)
            #expect(lastKnown.phase == .updating)
            let shown = try #require(lastKnown.view)
            #expect(shown.currency == .lastKnown)
            #expect(shown.scanStart == firstView.scanStart)
            #expect(shown.totalCloneAware(of: 0) == firstView.totalCloneAware(of: 0))

            let last = try #require(states.last)
            guard case .current = last.phase else {
                Issue.record("not current: \(last.phase)")
                return
            }
            let now = try #require(last.view)
            #expect(now.isCurrent && now.scanStart > shown.scanStart)
            #expect(now.totalCloneAware(of: 0) == Fixture.duBlockBytes(f.root))
            #expect(now.node(at: f.path("apps/big/inner")) == nil)
            #expect(now.totalFiles(of: 0) == shown.totalFiles(of: 0))  // one added, one removed
            for id in 0..<Int32(now.folderCount) {
                for c in now.children(of: id) { #expect(c > id) }
            }
        }
    }
}
