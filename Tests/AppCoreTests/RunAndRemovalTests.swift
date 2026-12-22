import Foundation
import MapCore
import Synchronization
import Testing
import TestSupport

@testable import AppCore
@testable import CleanCore

/// Holds a command whose argv is `hold` until `release`; every command succeeds and none runs.
private final class HoldingRunner: CommandRunner {
    private let state = Mutex((held: false, released: false))
    var isHeld: Bool { state.withLock { $0.held } }
    func release() { state.withLock { $0.released = true } }

    func run(_ argv: [String], timeout: Duration) async -> CommandResult {
        guard argv == ["hold"] else { return .success("") }
        state.withLock { $0.held = true }
        for _ in 0..<2000 where !state.withLock({ $0.released }) { try? await Task.sleep(for: .milliseconds(5)) }
        return .success("")
    }
}

/// A removal never acts on old numbers and never overlaps a run; its rows fill one by one (F-105, 09 §9.4, §9.7).
@MainActor @Suite(.serialized) struct RunAndRemovalTests {
    /// The map shows `other`; the Cleanup tab lists the caches of `home`.
    private struct Setup {
        let dir: URL
        let home: Fixture
        let other: Fixture
        let trash: Fixture
        let gate: GateEngine
        let runner = HoldingRunner()
        let model: AppModel

        @MainActor init(_ label: String) throws {
            dir = try snapshotDirectory()
            home = try Fixture(label: label + "-home")
            other = try Fixture(label: label + "-other")
            trash = try Fixture(label: label + "-trash")
            for name in ["com.example.a", "com.example.b"] {
                try home.mk("Library/Caches/\(name)/f", bytes: 2_000_000)
            }
            try populate(other)
            gate = GateEngine(directory: dir)
            let trashRoot = trash.root
            model = AppModel(
                scope: .folder(other.root), engine: gate,
                defaults: UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!, home: home.root,
                trasher: FixtureTrasher(folder: trashRoot), runner: runner, trashRoots: { _ in [trashRoot] },
                arguments: ["fil"])
        }

        func remove() {
            for f in [home, other, trash] { f.remove() }
            try? FileManager.default.removeItem(at: dir)
        }

        /// The map is current and the Cleanup tab lists both caches, checked.
        @MainActor func openWithCleanupTab() async {
            model.open(.folder(other.root))
            await model.finished()
            model.tab = .cleanup
            await model.finished()
            #expect(model.cleanupPhase == .ready && model.selectedCount == 2 && model.canClean)
        }
    }

    @Test func aStoppedUpdateAfterACleaningInAnotherScopeEmptiesTheTab() async throws {
        let s = try Setup("run-stop")
        defer { s.remove() }
        await s.openWithCleanupTab()
        let m = s.model
        let scans = s.gate.count(.scan)
        let answers = try #require(m.tools).simulators
        s.gate.hold(update: true)
        m.requestCleanup()
        m.confirmRemoval()
        await s.gate.waitUntilHeld()
        #expect(!s.home.exists("Library/Caches/com.example.a"))
        m.stop()
        await m.finished()

        #expect(m.state.phase == .stopped && m.isLastKnown)
        #expect(m.cleanupPhase == .failed && m.candidates.isEmpty && m.selectedCount == 0 && m.cleanupTotal == nil)
        m.requestCleanup()
        #expect(m.removalRequest == nil && !m.canClean)
        // Nothing was started by itself after the Stop.
        #expect(s.gate.count(.scan) == scans && !m.isRunning)

        s.gate.hold()
        m.retryCleanup()
        await m.finished()
        #expect(m.cleanupPhase == .ready && !m.candidates.contains { $0.ruleId == "app-caches" })
        // The tools were asked again: what they said before the cleaning is old.
        #expect(try #require(m.tools).simulators != answers)
    }

    @Test func itCountsAsRunningUntilTheCleanupListIsNewToo() async throws {
        let s = try Setup("run-chain")
        defer { s.remove() }
        let m = s.model
        for root in [s.home.root, s.other.root] {
            m.open(.folder(root))
            await m.finished()
            m.tab = .cleanup
            await m.finished()
            #expect(m.cleanupPhase == .ready)
            let name = "com.example.new\(root == s.home.root ? 1 : 2)"
            try s.home.mk("Library/Caches/\(name)/f", bytes: 2_000_000)
            m.rescan()
            // The first moment at which something could be cleaned or scanned again.
            while m.isRunning { await Task.yield() }
            #expect(m.candidates.contains { $0.path.hasSuffix(name) }, "\(name)")
            #expect(m.view?.isCurrent == true)
            await m.finished()
        }
    }

    @Test func aStopWhileTheResultIsSavedStartsNoScanOfTheHomeFolder() async throws {
        let s = try Setup("run-late-stop")
        defer { s.remove() }
        await s.openWithCleanupTab()
        let m = s.model
        func calls() -> Int { s.gate.count(.load) + s.gate.count(.update) + s.gate.count(.scan) }
        s.gate.hold(save: true)
        m.rescan()
        await s.gate.waitUntilHeld()
        var before = calls()
        m.stop()
        s.gate.hold()
        await m.finished()
        // The result was complete: it is shown. The list of the home folder stays as it was.
        #expect(m.view?.isCurrent == true && !m.isRunning && !m.canStop)
        #expect(calls() == before && m.cleanupPhase == .ready && m.canClean)

        // After a cleaning the list is old, so nothing is listed.
        s.gate.hold(save: true)
        m.requestCleanup()
        m.confirmRemoval()
        await s.gate.waitUntilHeld()
        before = calls()
        m.stop()
        s.gate.hold()
        await m.finished()
        #expect(calls() == before && m.cleanupPhase == .failed && m.candidates.isEmpty)
    }

    @Test func showInDiskMapAlsoShowsTheScannedFolder() async throws {
        let s = try Setup("run-show")
        defer { s.remove() }
        let m = s.model
        m.open(.folder(s.other.root))
        await m.finished()
        m.showInDiskMap(path: s.other.path("apps/big"))
        #expect(m.selection == [try #require(m.view?.node(at: s.other.path("apps/big")))])
        #expect(m.shown == m.view?.node(at: s.other.path("apps")))
        // The folder of a duplicate that lies directly in the scanned one.
        m.tab = .cleanup
        await m.finished()
        m.showInDiskMap(path: s.other.root)
        #expect(m.tab == .diskMap && m.shown == 0 && m.selection.isEmpty)
    }

    @Test func aFailedUpdateAfterACleaningInAnotherScopeEmptiesTheTab() async throws {
        let s = try Setup("run-fail")
        defer { s.remove() }
        await s.openWithCleanupTab()
        let m = s.model
        // The folder on the map goes away: neither the update nor the full scan after it can succeed.
        s.other.remove()
        m.requestCleanup()
        m.confirmRemoval()
        await m.finished()
        guard case .failed = m.state.phase else {
            Issue.record("not failed: \(m.state.phase)")
            return
        }
        #expect(m.cleanupPhase == .failed && m.candidates.isEmpty)
    }

    @Test func nothingIsCleanedOnLastKnownNumbers() async throws {
        let s = try Setup("run-old")
        defer { s.remove() }
        await s.openWithCleanupTab()
        let m = s.model
        s.gate.hold(update: true)
        m.refresh()
        await s.gate.waitUntilHeld()
        #expect(!m.canClean)
        m.stop()
        await m.finished()
        #expect(m.isLastKnown && !m.isRunning && m.selectedCount == 2)
        #expect(!m.canClean)
        m.requestCleanup()
        #expect(m.removalRequest == nil)

        // A confirmation that is open all the same is refused, with the reason.
        m.removalRequest = RemovalRequest(origin: .cleanup, plan: RemovalPlan(selected: m.candidates))
        m.confirmRemoval()
        #expect(m.removalRequest == nil && m.removalRun == nil && m.notice == .waitForScan)
        #expect(s.home.exists("Library/Caches/com.example.a"))
    }

    @Test func noRunStartsUnderAConfirmationAndNoRemovalUnderARun() async throws {
        let s = try Setup("run-overlap")
        defer { s.remove() }
        let m = s.model
        m.open(.folder(s.other.root))
        await m.finished()
        // The home folder of this model holds the folder that is moved, so that the request passes the guard.
        m.removalRequest = RemovalRequest(
            origin: .cleanup,
            plan: RemovalPlan(selected: [
                Candidate(
                    id: "x", ruleId: "app-caches", path: s.home.path("Library/Caches/com.example.a"), bytes: 1,
                    safety: .safe)
            ]))
        #expect(!m.canScan)
        let calls = s.gate.count(.load) + s.gate.count(.scan) + s.gate.count(.update)
        m.refresh()
        m.rescan()
        m.open(.folder(s.home.root))
        #expect(!m.isRunning && m.scope == .folder(s.other.root))
        await m.finished()
        #expect(s.gate.count(.load) + s.gate.count(.scan) + s.gate.count(.update) == calls)
        #expect(m.removalRequest != nil)

        // The Cleanup tab opens under the sheet (Cmd-2) and scans the home folder: confirming is refused.
        s.gate.hold(scan: true)
        m.tab = .cleanup
        await s.gate.waitUntilHeld()
        #expect(m.isRunning)
        m.confirmRemoval()
        #expect(m.removalRequest == nil && m.removalRun == nil && m.notice == .waitForScan)
        m.stop()
        await m.finished()
        #expect(s.home.exists("Library/Caches/com.example.a"))

        m.removalRequest = RemovalRequest(origin: .cleanup, plan: RemovalPlan(selected: []))
        m.cancelRequest()
        #expect(m.canScan)
    }

    @Test func rowsFillAsOutcomesArrive() async throws {
        let s = try Setup("run-rows")
        defer { s.remove() }
        let m = s.model
        m.open(.folder(s.other.root))
        await m.finished()
        func item(_ id: String, _ argv: [String]) -> Candidate {
            Candidate(id: id, ruleId: "docker", path: id, bytes: 1, safety: .safe, removal: .command(argv: argv))
        }
        m.removalRequest = RemovalRequest(
            origin: .cleanup,
            plan: RemovalPlan(selected: [item("a", ["first"]), item("b", ["hold"]), item("c", ["last"])]))
        m.confirmRemoval()
        for _ in 0..<1000 where !(s.runner.isHeld && m.removalRun?.outcomes["a"] != nil) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(s.runner.isHeld && m.removalRun?.isFinished == false)
        guard case .commandRan? = m.removalRun?.outcomes["a"] else {
            Issue.record("the first row is empty while the second item runs")
            return
        }
        #expect(m.removalRun?.outcomes.count == 1)

        // Stop: the held item ends, the third is not touched, and the first row stays.
        m.stopRemoval()
        s.runner.release()
        await m.finished()
        let run = try #require(m.removalRun)
        #expect(run.isFinished && run.stoppedEarly && run.outcomes["a"] != nil && run.outcomes["c"] == nil)
    }
}
