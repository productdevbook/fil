import Foundation
import Synchronization
import Testing
import TestSupport

@testable import AppCore
@testable import ScanCore

/// Stands in for Finder: records what the model asks and never sends an Apple Event or touches the real Trash.
private final class FakeEmptier: TrashEmptier {
    private struct State {
        var permission = TrashEmptierPermission.granted
        var result = TrashEmptierResult.done
        var permissionCalls = 0
        var emptyCalls = 0
        var hold = false
    }
    private let state = Mutex(State())
    var permissionCalls: Int { state.withLock { $0.permissionCalls } }
    var emptyCalls: Int { state.withLock { $0.emptyCalls } }
    func set(permission: TrashEmptierPermission = .granted, result: TrashEmptierResult = .done) {
        state.withLock {
            $0.permission = permission
            $0.result = result
        }
    }
    func hold(_ on: Bool) { state.withLock { $0.hold = on } }

    func permission() async -> TrashEmptierPermission {
        state.withLock {
            $0.permissionCalls += 1
            return $0.permission
        }
    }
    func empty() async -> TrashEmptierResult {
        state.withLock { $0.emptyCalls += 1 }
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock({ $0.hold }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state.withLock { $0.result }
    }
}

@MainActor @Suite(.serialized) struct EmptyTrashTests {
    private func model(_ f: Fixture, _ emptier: FakeEmptier, engine: (any ScanEngine)? = nil) throws -> AppModel {
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        let scanEngine: any ScanEngine
        if let engine {
            scanEngine = engine
        } else {
            scanEngine = SystemEngine(snapshotDirectory: try snapshotDirectory())
        }
        return AppModel(
            scope: .folder(f.path("home")), engine: scanEngine,
            defaults: defaults, home: f.path("home"), trasher: FixtureTrasher(folder: f.path("home/.Trash")),
            space: { _ in VolumeSpace(bytes: 1_000, volumeName: "Fixture") },
            trashRoots: { _ in [f.path("home/.Trash")] }, emptier: emptier, emptyingRefresh: .milliseconds(10),
            arguments: ["fil"])
    }

    private func fixture(_ label: String) throws -> Fixture {
        let f = try Fixture(label: label)
        try f.mk("home/work/a.bin", bytes: 50_000)
        try f.mk("home/.Trash/old.bin", bytes: 40_000)
        return f
    }

    @Test func nothingIsSentBeforeTheConfirmation() async throws {
        let f = try fixture("empty-confirm")
        defer { f.remove() }
        let fake = FakeEmptier()
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        #expect(m.canEmptyTrash)
        m.requestEmptyTrash()
        #expect(m.emptyTrashRequested)
        #expect(fake.permissionCalls == 0 && fake.emptyCalls == 0)
        m.cancelEmptyTrash()
        await m.finished()
        #expect(!m.emptyTrashRequested && fake.permissionCalls == 0 && fake.emptyCalls == 0)
        // Confirming without a request does nothing either.
        m.confirmEmptyTrash()
        await m.finished()
        #expect(fake.permissionCalls == 0 && !m.isEmptyingTrash)
    }

    @Test func deniedShowsTheAlertAndSendsNothing() async throws {
        let f = try fixture("empty-denied")
        defer { f.remove() }
        let fake = FakeEmptier()
        fake.set(permission: .denied)
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(m.emptyTrashProblem == .denied)
        #expect(fake.permissionCalls == 1 && fake.emptyCalls == 0)
        #expect(!m.isEmptyingTrash && m.canEmptyTrash == true)
        m.emptyTrashProblem = nil
        // A later click checks the permission again.
        fake.set(permission: .granted)
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(fake.permissionCalls == 2 && fake.emptyCalls == 1)
    }

    @Test func otherPermissionResultsAreShownAndSendNothing() async throws {
        let f = try fixture("empty-perm-other")
        defer { f.remove() }
        let fake = FakeEmptier()
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        fake.set(permission: .finderNotRunning)
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(m.emptyTrashProblem == .finderNotRunning)
        fake.set(permission: .failed(-1))
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(m.emptyTrashProblem == .couldNotAsk(-1) && fake.emptyCalls == 0)
    }

    @Test func grantedSendsOnceThenMeasuresAndUpdates() async throws {
        let f = try fixture("empty-granted")
        defer { f.remove() }
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeEmptier()
        let engine = TestEngine(directory: dir)
        let m = try model(f, fake, engine: engine)
        m.open(.folder(f.path("home")))
        await m.finished()
        guard case .size = m.trashSize?.display(allocated: false) else {
            Issue.record("Trash not measured")
            return
        }
        let updates = engine.updates.value
        fake.hold(true)
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        for _ in 0..<500 where fake.emptyCalls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fake.emptyCalls == 1 && m.isEmptyingTrash && m.finderIsEmptying)
        #expect(!m.canEmptyTrash)
        // Finder, not Fil, removes the files.
        try FileManager.default.removeItem(atPath: f.path("home/.Trash/old.bin"))
        fake.hold(false)
        await m.finished()
        #expect(fake.permissionCalls == 1 && fake.emptyCalls == 1)
        #expect(!m.isEmptyingTrash && !m.finderIsEmptying && m.emptyTrashProblem == nil)
        #expect(m.trashSize?.display(allocated: false) == .empty)
        #expect(engine.updates.value > updates)
        #expect(!m.canEmptyTrash)
    }

    /// No run starts under a confirmation (09 §9.7): the update after emptying waits until it is closed.
    @Test func theUpdateAfterEmptyingWaitsForAnOpenConfirmation() async throws {
        let f = try fixture("empty-overlap")
        defer { f.remove() }
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeEmptier()
        let engine = TestEngine(directory: dir)
        let m = try model(f, fake, engine: engine)
        m.open(.folder(f.path("home")))
        await m.finished()
        let updates = engine.updates.value
        fake.hold(true)
        let work = try #require(m.view?.node(at: f.path("home/work")))
        m.requestTrash([work])
        #expect(m.removalRequest != nil)
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        #expect(!m.canFindDuplicates)
        for _ in 0..<500 where fake.emptyCalls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try f.remove("home/.Trash/old.bin")
        fake.hold(false)
        await m.finished()
        #expect(!m.isEmptyingTrash && !m.isRunning && m.removalRequest != nil)
        #expect(engine.updates.value == updates)
        m.cancelRequest()
        await m.finished()
        #expect(engine.updates.value == updates + 1)
        #expect(m.view?.totalFiles(of: 0) == 1)
    }

    /// What is moved to the Trash while Finder empties it could be deleted for good.
    @Test func nothingIsMovedOrCleanedWhileFinderEmpties() async throws {
        let f = try fixture("empty-refuse")
        defer { f.remove() }
        try f.mk("home/Library/Caches/com.example.a/a.bin", bytes: 2 << 20)
        let fake = FakeEmptier()
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        let work = try #require(m.view?.node(at: f.path("home/work")))
        #expect(m.trashNotice(for: [work]) == nil && m.canClean)
        m.requestCleanup()
        let request = try #require(m.removalRequest)

        fake.hold(true)
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        // At once: the event is sent as soon as the permission is known.
        #expect(!m.finderIsEmptying && m.trashNotice(for: [work]) == .waitForEmptying)
        for _ in 0..<500 where fake.emptyCalls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // The confirmation that was open is refused with the reason.
        m.confirmRemoval()
        #expect(m.removalRequest == nil && m.removalRun == nil && m.notice == .waitForEmptying)
        m.notice = nil
        #expect(!m.canClean && m.busyNotice == .waitForEmptying)
        m.requestCleanup()
        #expect(m.removalRequest == nil)
        m.requestTrash([work])
        #expect(m.removalRequest == nil && m.notice == .waitForEmptying)
        fake.hold(false)
        await m.finished()
        #expect(f.exists("home/work/a.bin") && f.exists("home/Library/Caches/com.example.a/a.bin"))
        #expect(m.busyNotice == nil && m.canClean)

        // The other way round: nothing is sent while a removal runs.
        m.requestEmptyTrash()
        #expect(m.emptyTrashRequested)
        m.removalRequest = request
        m.confirmRemoval()
        m.confirmEmptyTrash()
        #expect(!m.isEmptyingTrash && !m.emptyTrashRequested)
        await m.finished()
        #expect(fake.emptyCalls == 1 && m.removalRun?.summary?.trashedItems == 1)
    }

    @Test func aReplyErrorIsShownAndTheTrashIsMeasuredAgain() async throws {
        let f = try fixture("empty-error")
        defer { f.remove() }
        let fake = FakeEmptier()
        fake.set(result: .failed("busy"))
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        let at = m.trashMeasuredAt
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(m.emptyTrashProblem == .finderFailed("busy"))
        #expect(m.trashMeasuredAt != at && !m.isEmptyingTrash)
    }

    @Test func aCancelledDialogSaysNothing() async throws {
        let f = try fixture("empty-cancelled")
        defer { f.remove() }
        let fake = FakeEmptier()
        fake.set(result: .cancelled)
        let m = try model(f, fake)
        m.open(.folder(f.path("home")))
        await m.finished()
        m.requestEmptyTrash()
        m.confirmEmptyTrash()
        await m.finished()
        #expect(m.emptyTrashProblem == nil && !m.isEmptyingTrash)
    }

    @Test func theButtonIsOffWhileAScanRunsAndWhenTheTrashIsEmpty() async throws {
        let f = try fixture("empty-disabled")
        defer { f.remove() }
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = GateEngine(directory: dir)
        gate.hold(scan: true)
        let fake = FakeEmptier()
        let m = try model(f, fake, engine: gate)
        m.open(.folder(f.path("home")))
        await gate.waitUntilHeld()
        #expect(!m.canEmptyTrash)
        m.requestEmptyTrash()
        #expect(!m.emptyTrashRequested)
        m.stop()
        await m.finished()
        #expect(m.canEmptyTrash)

        try FileManager.default.removeItem(atPath: f.path("home/.Trash/old.bin"))
        m.requestTrashMeasure()
        await m.finished()
        #expect(m.trashSize?.display(allocated: false) == .empty)
        #expect(!m.canEmptyTrash)
        m.requestEmptyTrash()
        #expect(!m.emptyTrashRequested && fake.permissionCalls == 0)
    }
}
