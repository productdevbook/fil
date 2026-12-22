import AppCore
import Foundation
import Testing
import TestSupport

@testable import ScanCore

/// Stop of a running scan or update (F-063, 10 §2.4, §2.5, §7). The engine holds `scan` or `update` until the job's
/// token is cancelled, so Stop always lands inside the engine call.
@MainActor @Suite(.serialized) struct StopTests {
    private func model(_ gate: GateEngine, scope: String, home: String) -> AppModel {
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        return AppModel(
            scope: .folder(scope), engine: gate, defaults: defaults, home: home,
            trasher: FixtureTrasher(folder: home + "/.Trash"), arguments: ["fil"])
    }

    private func snapshotExists(_ root: String, _ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: Snapshot.url(for: root, in: dir).path)
    }

    @Test func stopDuringAFirstScanShowsNothingAndSavesNothingThenRefreshRuns() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-first")
        defer { f.remove() }
        try populate(f)
        let gate = GateEngine(directory: dir)
        gate.hold(scan: true)
        let m = model(gate, scope: f.root, home: f.path("home"))
        #expect(!m.canStop)
        m.open(.folder(f.root))
        #expect(m.canStop && !m.isStopping)
        await gate.waitUntilHeld()
        #expect(gate.isHeld)
        m.stop()
        #expect(m.isStopping)
        await m.finished()

        #expect(m.state.phase == .stopped && m.view == nil)
        #expect(!m.isRunning && !m.canStop && !m.isStopping)
        #expect(m.statusLine == .stopped)
        #expect(gate.count(.save) == 0 && !snapshotExists(f.root, dir))

        // Refresh after Stop gets a fresh token and runs to the end.
        gate.hold()
        m.refresh()
        await m.finished()
        guard case .current(let summary) = m.state.phase else {
            Issue.record("not current: \(m.state.phase)")
            return
        }
        #expect(summary.kind == .fullScan)
        #expect(m.view?.totalCloneAware(of: 0) == Fixture.duBlockBytes(f.root))
        #expect(snapshotExists(f.root, dir))
    }

    @Test func stopDuringAnUpdateKeepsTheSnapshotViewWithoutAFullScanOrSave() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-update")
        defer { f.remove() }
        try populate(f)
        let gate = GateEngine(directory: dir)
        let first = model(gate, scope: f.root, home: f.path("home"))
        first.open(.folder(f.root))
        await first.finished()
        let snapshot = try Data(contentsOf: Snapshot.url(for: f.root, in: dir))
        #expect(gate.count(.scan) == 1 && gate.count(.save) == 1)

        // A new launch: the snapshot is loaded and the update is stopped.
        gate.hold(update: true)
        let m = model(gate, scope: f.root, home: f.path("home"))
        m.open(.folder(f.root))
        await gate.waitUntilHeld()
        #expect(m.state.phase == .updating && m.canStop)
        m.stop()
        await m.finished()

        #expect(m.state.phase == .stopped && !m.isRunning)
        let view = try #require(m.view)
        #expect(!view.isCurrent && m.isLastKnown)
        #expect(view.totalCloneAware(of: 0) == Fixture.duBlockBytes(f.root))
        #expect(gate.count(.update) == 1 && gate.count(.scan) == 1)
        #expect(gate.count(.save) == 1 && gate.count(.advance) == 0)
        #expect(try Data(contentsOf: Snapshot.url(for: f.root, in: dir)) == snapshot)
        #expect(m.statusLine == .lastKnownStopped(time: LastKnownTime.text(scanStart: view.scanStart)))
        let apps = try #require(view.node(at: f.path("apps")))
        #expect(m.trashNotice(for: [apps]) == .waitForScan)
    }

    @Test func stopDuringRescanKeepsTheViewOnScreenLabelled() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-rescan")
        defer { f.remove() }
        try populate(f)
        let gate = GateEngine(directory: dir)
        let m = model(gate, scope: f.root, home: f.path("home"))
        m.open(.folder(f.root))
        await m.finished()
        let before = try #require(m.view)
        #expect(before.isCurrent)

        gate.hold(scan: true)
        m.rescan()
        await gate.waitUntilHeld()
        m.stop()
        await m.finished()

        #expect(m.state.phase == .stopped)
        let after = try #require(m.view)
        #expect(after.currency == .lastKnown && after.scanStart == before.scanStart)
        #expect(after.folderCount == before.folderCount)
        #expect(after.totalCloneAware(of: 0) == before.totalCloneAware(of: 0))
        #expect(gate.count(.scan) == 2 && gate.count(.save) == 1)
    }

    @Test func stopDuringTheUpdateAfterARemovalRunsNoFullScan() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-removal")
        defer { f.remove() }
        try populate(f)
        try f.mkdir(".Trash")
        let gate = GateEngine(directory: dir)
        // The scope is the home folder: removal is allowed inside it, and the Cleanup tab follows its session.
        let m = model(gate, scope: f.root, home: f.root)
        m.open(.folder(f.root))
        await m.finished()
        let apps = try #require(m.view?.node(at: f.path("apps")))

        gate.hold(update: true)
        m.requestTrash([apps])
        m.confirmRemoval()
        await gate.waitUntilHeld()
        #expect(m.canStop && m.removedNodes.contains(apps))
        #expect(m.state.phase == .updatingAfterCleanup)
        let docs = try #require(m.view?.node(at: f.path("docs")))
        #expect(m.trashNotice(for: [docs]) == .waitForScan)
        m.stop()
        // The run has not ended yet: the notice speaks of the stop (10 §11).
        #expect(m.trashNotice(for: [docs]) == .waitForStop)
        #expect(m.trashRefusal(for: [docs]) == "Wait until the scan has stopped.")
        await m.finished()
        #expect(m.trashNotice(for: [docs]) == .waitForScan)

        #expect(m.state.phase == .stopped && m.isLastKnown)
        #expect(gate.count(.update) == 1 && gate.count(.scan) == 1 && gate.count(.save) == 1)
        #expect(m.removedNodes.isEmpty)
        #expect(m.cleanupPhase == .failed)
        #expect(f.exists(".Trash/apps") && !f.exists("apps"))

        gate.hold()
        m.refresh()
        await m.finished()
        let view = try #require(m.view)
        #expect(view.isCurrent && view.node(at: f.path("apps")) == nil)
    }

    @Test func stopReachesTheHomeSessionOfTheCleanupTab() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = try Fixture(label: "stop-home")
        let other = try Fixture(label: "stop-other")
        defer {
            home.remove()
            other.remove()
        }
        try home.mk("Library/Caches/com.example/a.bin", bytes: 200_000)
        try populate(other)
        let gate = GateEngine(directory: dir)
        let m = model(gate, scope: other.root, home: home.root)
        m.open(.folder(other.root))
        await m.finished()
        #expect(m.view?.isCurrent == true && !m.canStop)

        gate.hold(scan: true)
        m.tab = .cleanup
        await gate.waitUntilHeld()
        #expect(m.canStop)
        m.stop()
        await m.finished()

        #expect(m.cleanupPhase == .failed && m.candidates.isEmpty && !m.canStop && !m.isStopping)
        // The map's own result was not touched.
        #expect(m.view?.isCurrent == true)
        #expect(gate.count(.save) == 1)
    }

    @Test func aTokenCancelledBeforeTheCallStopsSystemEngineAndTheSession() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-system")
        defer { f.remove() }
        try populate(f)
        let engine = SystemEngine(snapshotDirectory: dir)
        let stopped = CancelToken()
        stopped.cancel()
        #expect(throws: CancellationError.self) {
            try engine.scan(rootPath: f.root, options: ScanOptions(), progress: ScanProgress(), cancel: stopped)
        }
        let tree = try engine.scan(
            rootPath: f.root, options: ScanOptions(), progress: ScanProgress(), cancel: CancelToken())
        guard case .failure(.cancelled) = engine.update(tree, options: ScanOptions(), cancel: stopped) else {
            Issue.record("update not cancelled")
            return
        }

        let rec = Recorder()
        let last = await ScanSession(rootPath: f.root, engine: engine).open(cancel: stopped) { rec.add($0) }
        #expect(last.phase == .stopped && last.view == nil && !last.isRunning)
        #expect(rec.states.map(\.phase) == [.stopped])
        #expect(!snapshotExists(f.root, dir))
    }

    @Test func statusLineForBothStoppedCases() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let iso = ISO8601DateFormatter()
        let f = try Fixture(label: "stop-label")
        defer { f.remove() }
        try populate(f)
        let tree = try Scanner.scan(f.root)
        tree.scanStart = Int64(iso.date(from: "2026-12-16T12:05:00Z")!.timeIntervalSince1970 * 1e9)
        let view = TreeView(tree: tree, currency: .lastKnown)
        let now = iso.date(from: "2026-12-16T15:00:00Z")!
        func line(_ v: TreeView?) -> StatusLine {
            StatusLine.make(
                state: SessionState(view: v, phase: .stopped), progress: ProgressSnapshot(), allocated: false,
                now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
        }
        #expect(line(view) == .lastKnownStopped(time: "12:05"))
        #expect(line(nil) == .stopped)
        #expect(!SessionState(view: view, phase: .stopped).isRunning)
    }
}
