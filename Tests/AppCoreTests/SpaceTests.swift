import AppCore
import CleanCore
import Foundation
import Synchronization
import Testing
import TestSupport

/// Free space, the Trash and what a run moved (F-064, 10 §3, §4, §7). Every Trash folder is a fixture folder.
@Suite struct TrashLocationsTests {
    private let uid: uid_t = 501

    @Test func homeVolumeHasOnlyTheHomeTrash() {
        let same = VolumeIdentity(root: "/", device: 1)
        let roots = TrashLocations.roots(home: "/h", scannedRoot: "/h/proj", uid: uid, volumeOf: { _ in same })
        #expect(roots == ["/h/.Trash"])
    }

    @Test func anotherVolumeAddsItsTrashesFolder() {
        let roots = TrashLocations.roots(
            home: "/h", scannedRoot: "/Volumes/Ext/data", uid: uid,
            volumeOf: {
                $0.hasPrefix("/Volumes/Ext")
                    ? VolumeIdentity(root: "/Volumes/Ext", device: 9) : VolumeIdentity(root: "/", device: 1)
            })
        #expect(roots == ["/h/.Trash", "/Volumes/Ext/.Trashes/501"])
    }

    @Test func unknownVolumeFallsBackToTheHomeTrash() {
        #expect(TrashLocations.roots(home: "/h", scannedRoot: "/x", uid: uid, volumeOf: { _ in nil }) == ["/h/.Trash"])
    }
}

@Suite struct TrashMeasureTests {
    @Test func sizeEqualsDuOfTheFixture() throws {
        try Fixture.with("trash-size") { f in
            try f.mk(".Trash/a/big.bin", bytes: 300_000)
            try f.mk(".Trash/b.bin", bytes: 20_000)
            let size = TrashMeasure.measure(roots: [f.path(".Trash")])
            #expect(size.complete && size.opened)
            #expect(size.cloneAware == Fixture.duBlockBytes(f.path(".Trash")))
            #expect(size.files == 2)
            #expect(size.display(allocated: false) == .size(size.cloneAware))
        }
    }

    @Test func missingRootCountsZeroAndEmptyTrashIsEmpty() throws {
        try Fixture.with("trash-missing") { f in
            #expect(TrashMeasure.measure(roots: [f.path(".Trash")]) == TrashSize())
            try f.mkdir(".Trash")
            #expect(TrashMeasure.measure(roots: [f.path(".Trash")]).display(allocated: false) == .empty)
        }
    }

    @Test func rootsAreSummed() throws {
        try Fixture.with("trash-sum") { f in
            try f.mk(".Trash/a.bin", bytes: 100_000)
            try f.mk("other/b.bin", bytes: 50_000)
            let both = TrashMeasure.measure(roots: [f.path(".Trash"), f.path("other"), f.path("missing")])
            #expect(both.cloneAware == Fixture.duBlockBytes(f.path(".Trash")) + Fixture.duBlockBytes(f.path("other")))
            #expect(both.complete && both.opened)
        }
    }

    @Test func unreadableRootIsUnknownNotZero() throws {
        try Fixture.with("trash-denied") { f in
            try f.mk(".Trash/a.bin", bytes: 100_000)
            try f.chmod(".Trash", 0o000)
            defer { try? f.chmod(".Trash", 0o755) }
            let size = TrashMeasure.measure(roots: [f.path(".Trash")])
            #expect(!size.opened && !size.complete)
            #expect(size.display(allocated: false) == .unknown)
        }
    }

    @Test func unreadableFolderInsideGivesAtLeast() throws {
        try Fixture.with("trash-partial") { f in
            try f.mk(".Trash/ok/a.bin", bytes: 100_000)
            try f.mk(".Trash/locked/b.bin", bytes: 100_000)
            try f.chmod(".Trash/locked", 0o000)
            defer { try? f.chmod(".Trash/locked", 0o755) }
            let size = TrashMeasure.measure(roots: [f.path(".Trash")])
            #expect(size.opened && !size.complete)
            guard case .atLeast(let n) = size.display(allocated: false) else {
                Issue.record("not at least: \(size)")
                return
            }
            #expect(n > 0)
        }
    }
}

@Suite struct VolumeSpaceTests {
    @Test func temporaryFolderHasSpaceAndAMissingPathHasNone() throws {
        try Fixture.with("space") { f in
            let space = try #require(VolumeSpace.available(at: f.root))
            #expect(space.bytes > 0)
            #expect(VolumeSpace.available(at: f.path("missing")) == nil)
        }
    }
}

@Suite struct RunSummaryTests {
    private func candidate(_ id: String, _ bytes: Int64, _ removal: Removal) -> Candidate {
        Candidate(id: id, ruleId: "r", path: "/h/" + id, bytes: bytes, safety: .safe, removal: removal)
    }

    @Test func sumsTrashedAndCommandBytesSeparately() {
        let items = [
            candidate("a", 100, .trash), candidate("b", 50, .trash), candidate("c", 7, .command(argv: ["t", "x"])),
            candidate("d", 3, .command(argv: ["t", "x"])), candidate("e", 1000, .trash),
        ]
        var run = RemovalRun(origin: .cleanup, plan: RemovalPlan(selected: items))
        #expect(run.summary == nil)
        run.outcomes = [
            "a": .trashed(URL(fileURLWithPath: "/t/a")), "b": .trashed(URL(fileURLWithPath: "/t/b")),
            "c": .commandRan, "d": .commandShared, "e": .failed(.pathChanged),
        ]
        let summary = run.summary
        #expect(summary?.trashedBytes == 150 && summary?.trashedItems == 2)
        #expect(summary?.removedBytes == 10 && summary?.removedItems == 2)
    }

    @Test func nothingRemovedGivesNoSummary() {
        var run = RemovalRun(origin: .map, plan: RemovalPlan(selected: [candidate("a", 5, .trash)]))
        run.outcomes = ["a": .failed(.pathChanged)]
        #expect(run.summary == nil)
    }
}

/// Counts the measurements the model asks for; every measurement reads a fixture folder.
private final class Measurer: Sendable {
    private let state = Mutex((calls: 0, block: false, roots: [[String]]()))
    var calls: Int { state.withLock { $0.calls } }
    var roots: [[String]] { state.withLock { $0.roots } }
    func block(_ on: Bool) { state.withLock { $0.block = on } }
    func measure(_ roots: [String]) -> TrashSize {
        state.withLock {
            $0.calls += 1
            $0.roots.append(roots)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock({ $0.block }), ContinuousClock.now < deadline { usleep(1_000) }
        return TrashMeasure.measure(roots: roots)
    }
}

@MainActor @Suite(.serialized) struct TrashModelTests {
    private func model(_ engine: any ScanEngine, _ f: Fixture, _ m: Measurer, free: Int64 = 1_000) -> AppModel {
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        return AppModel(
            scope: .folder(f.root), engine: engine, defaults: defaults, home: f.path("home"),
            trasher: FixtureTrasher(folder: f.path("home/.Trash")),
            space: { _ in VolumeSpace(bytes: free, volumeName: "Fixture") },
            trashRoots: { _ in [f.path("home/.Trash")] }, trashMeasurer: { m.measure($0) }, arguments: ["fil"])
    }

    @Test func aRunEndsWithFreeSpaceAndOneTrashMeasurement() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "trash-model")
        defer { f.remove() }
        try populate(f)
        try f.mk("home/.Trash/old.bin", bytes: 40_000)
        let measurer = Measurer()
        let m = model(SystemEngine(snapshotDirectory: dir), f, measurer)
        #expect(m.volumeSpace == nil && m.trashSize == nil)
        m.open(.folder(f.root))
        await m.finished()
        #expect(m.volumeSpace?.bytes == 1_000)
        #expect(measurer.calls == 1)
        #expect(measurer.roots == [[f.path("home/.Trash")]])
        #expect(m.trashSize?.cloneAware == Fixture.duBlockBytes(f.path("home/.Trash")))
        #expect(m.trashMeasuredAt != nil && !m.isMeasuringTrash)
    }

    @Test func noMeasurementStartsWhileAScanRunsAndOneFollowsWhenItEnds() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "trash-gated")
        defer { f.remove() }
        try populate(f)
        let gate = GateEngine(directory: dir)
        gate.hold(scan: true)
        let measurer = Measurer()
        let m = model(gate, f, measurer)
        m.open(.folder(f.root))
        await gate.waitUntilHeld()
        m.requestTrashMeasure()
        m.appBecameActive()
        try await Task.sleep(for: .milliseconds(100))
        #expect(measurer.calls == 0 && !m.isMeasuringTrash)
        m.stop()
        await m.finished()
        #expect(m.state.phase == .stopped)
        #expect(measurer.calls == 1)
    }

    @Test func requestsWhileMeasuringRunOnceAfterwards() async throws {
        let f = try Fixture(label: "trash-coalesce")
        defer { f.remove() }
        let measurer = Measurer()
        measurer.block(true)
        let m = model(SystemEngine(snapshotDirectory: try snapshotDirectory()), f, measurer)
        m.requestTrashMeasure()
        for _ in 0..<500 where measurer.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(measurer.calls == 1 && m.isMeasuringTrash)
        m.requestTrashMeasure()
        m.requestTrashMeasure()
        measurer.block(false)
        await m.finished()
        #expect(measurer.calls == 2 && !m.isMeasuringTrash)
    }

    @Test func aRemovalGrowsTheTrashAfterTheUpdateAndNeverDuringIt() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "trash-removal")
        defer { f.remove() }
        try f.mk("home/work/big/a.bin", bytes: 200_000)
        try f.mkdir("home/.Trash")
        let measurer = Measurer()
        let m = model(SystemEngine(snapshotDirectory: dir), f, measurer)
        m.open(.folder(f.path("home")))
        await m.finished()
        #expect(m.trashSize?.display(allocated: false) == .empty)
        let calls = measurer.calls

        let v = try #require(m.view)
        let big = try #require(v.node(at: f.path("home/work/big")))
        m.requestTrash([big])
        #expect(m.removalRequest != nil)
        m.confirmRemoval()
        await m.finished()
        #expect(m.removalRun?.summary?.trashedItems == 1)
        #expect(measurer.calls > calls)
        guard case .size(let n) = m.trashSize?.display(allocated: false) else {
            Issue.record("Trash not measured: \(String(describing: m.trashSize))")
            return
        }
        #expect(n >= 200_000)
    }
}
