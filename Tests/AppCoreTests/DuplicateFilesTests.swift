import Foundation
import ScanCore
import Synchronization
import Testing
import TestSupport

@testable import AppCore
@testable import CleanCore

private let mib = 1 << 20
private let minBytes = Int64(2 * mib)

/// The real plan and compare with a threshold of 2 MiB, no look at the process table, and a compare that can be held
/// inside a read until its token is cancelled.
private final class SmallFinder: DuplicateFinder {
    private let state = Mutex((hold: false, held: false, light: [Bool](), onMain: false))
    func hold(_ on: Bool) { state.withLock { $0.hold = on } }
    var isHeld: Bool { state.withLock { $0.held } }
    var light: [Bool] { state.withLock { $0.light } }
    var ranOnMain: Bool { state.withLock { $0.onMain } }

    func plan(tree: DiskTree, home: String, listed: [Candidate]) -> Duplicates.Plan {
        Duplicates.plan(tree: tree, home: home, listed: listed, isInUse: { _ in false }, minBytes: minBytes)
    }

    func compare(_ plan: Duplicates.Plan, light: Bool, progress: DuplicateProgress, cancel: CancelToken) throws
        -> Duplicates.Result
    {
        state.withLock {
            $0.light.append(light)
            $0.onMain = $0.onMain || Thread.isMainThread
        }
        var reading = Duplicates.Reading(bufferBytes: mib)
        reading.beforeRead = { [self] _, _ in
            guard state.withLock({ $0.hold }) else { return }
            state.withLock { $0.held = true }
            let deadline = ContinuousClock.now + .seconds(10)
            while !cancel.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
        }
        return try Duplicates.compare(plan, reading, progress: progress, cancel: cancel)
    }
}

/// The section "Duplicate files" (F-105, 09 §9.6).
@MainActor @Suite(.serialized) struct DuplicateFilesTests {
    private struct Setup {
        let dir: URL
        let home: Fixture
        let trash: Fixture
        let gate: GateEngine
        let finder = SmallFinder()
        let model: AppModel

        /// `Movies/a`, `Desktop/copy a` and `Downloads/a` are equal, and so are `Movies/b` and `Desktop/b`.
        @MainActor init(_ label: String) throws {
            dir = try snapshotDirectory()
            home = try Fixture(label: label)
            trash = try Fixture(label: label + "-trash")
            for (byte, names) in [(1, ["Movies/a", "Desktop/copy a", "Downloads/a"]), (2, ["Movies/b", "Desktop/b"])] {
                for name in names {
                    let url = URL(fileURLWithPath: home.path(name))
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: UInt8(byte), count: (2 + byte) * mib).write(to: url)
                    // The allocated size is known once the file is written out.
                    let h = try FileHandle(forWritingTo: url)
                    try h.synchronize()
                    try h.close()
                }
            }
            gate = GateEngine(directory: dir, largeFileMin: minBytes)
            let trashRoot = trash.root
            model = AppModel(
                scope: .folder(home.root), engine: gate,
                defaults: UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!,
                home: home.root, trasher: FixtureTrasher(folder: trashRoot), trashRoots: { _ in [trashRoot] },
                duplicateFinder: finder, arguments: ["fil"])
        }

        func remove() {
            home.remove()
            trash.remove()
            try? FileManager.default.removeItem(at: dir)
        }

        @MainActor func open() async {
            model.open(.folder(home.root))
            await model.finished()
            #expect(model.cleanupPhase == .ready && model.duplicatesPhase == .idle)
        }

        /// The section with its result.
        @MainActor func find() async {
            model.findDuplicates()
            #expect(model.duplicatesPhase == .comparing && model.isRunning && model.canStop)
            await model.finished()
            #expect(model.duplicatesPhase == .ready && !model.isRunning && !model.canStop)
        }

        /// The files of each group, by name below home.
        @MainActor var names: [[String]] {
            model.duplicateGroups.map { $0.files.map { String($0.path.dropFirst(home.root.count + 1)) } }
        }
    }

    private func id(_ name: String) -> String { "duplicates:" + name }

    @Test func copiesAreFoundOnRequestAndNothingIsPreselected() async throws {
        let s = try Setup("dup-find")
        defer { s.remove() }
        let m = s.model
        // Nothing to look at yet.
        m.findDuplicates()
        #expect(m.duplicatesPhase == .idle && !m.isRunning)
        await s.open()
        #expect(s.finder.light.isEmpty)
        await s.find()
        #expect(s.names.map(Set.init) == [["Movies/a", "Desktop/copy a", "Downloads/a"], ["Movies/b", "Desktop/b"]])
        #expect(m.duplicateChoice.isEmpty && !m.canMoveDuplicates && m.duplicatesSkipped == 0)
        #expect(s.finder.light == [false] && !s.finder.ranOnMain)
        // The candidates of the tab are not touched, and Clean… never takes a duplicate.
        #expect(!m.candidates.contains { $0.ruleId == Duplicates.ruleId })
        m.lightMode = true
        await s.find()
        #expect(s.finder.light == [false, true])
    }

    @Test func stopEndsACompareWithoutAResult() async throws {
        let s = try Setup("dup-stop")
        defer { s.remove() }
        let m = s.model
        await s.open()
        s.finder.hold(true)
        m.findDuplicates()
        for _ in 0..<1000 where !s.finder.isHeld { try await Task.sleep(for: .milliseconds(10)) }
        #expect(s.finder.isHeld && m.canStop && !m.canScan && !m.canEmptyTrash)
        // Refresh and removals wait for it.
        let updates = s.gate.count(.update)
        m.refresh()
        m.requestCleanup()
        #expect(m.removalRequest == nil && s.gate.count(.update) == updates)
        // The notice speaks of what runs.
        let folder = try #require(m.view?.node(at: s.home.path("Movies")))
        #expect(m.trashNotice(for: [folder]) == .waitForCompare)
        m.stop()
        #expect(m.trashNotice(for: [folder]) == .waitForCompareStop)
        await m.finished()
        #expect(m.duplicatesPhase == .stopped && m.duplicateGroups.isEmpty)
        #expect(!m.isRunning && !m.canStop && !m.isStopping)
        // The scan's own result is still current, and the button works again.
        #expect(m.view?.isCurrent == true && m.canFindDuplicates)
        s.finder.hold(false)
        await s.find()
        #expect(m.duplicateGroups.count == 2)
    }

    @Test func oneFileOfAGroupAlwaysStays() async throws {
        let s = try Setup("dup-keep")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        let group = try #require(m.duplicateGroups.first)
        #expect(group.kept(choice: [])?.id == group.files[0].id)
        let ids = group.files.map(\.id)
        // The default kept copy may be chosen; the next file is kept then.
        m.toggleDuplicate(ids[0])
        #expect(group.kept(choice: m.duplicateChoice)?.id == ids[1])
        m.toggleDuplicate(ids[1])
        #expect(!group.canToggle(group.files[2], choice: m.duplicateChoice))
        m.toggleDuplicate(ids[2])
        #expect(m.duplicateChoice == [ids[0], ids[1]])
        #expect(m.duplicateBytes == Int64(2 * 3 * mib))
        // Every way of clicking: the plan never holds all the files of a group.
        for id in m.duplicateGroups.flatMap(\.files).map(\.id) where !m.duplicateChoice.contains(id) {
            m.toggleDuplicate(id)
        }
        m.requestDuplicateRemoval()
        let plan = try #require(m.removalRequest?.plan)
        #expect(m.removalRequest?.origin == .duplicates && plan.commands.isEmpty)
        let moving = Set(plan.items.map(\.id))
        #expect(moving == m.duplicateChoice && moving.count == 3)
        for g in m.duplicateGroups {
            let staying = g.files.filter { !moving.contains($0.id) }
            #expect(staying.count == 1)
            for c in plan.items where g.files.contains(where: { $0.id == c.id }) {
                #expect(c.duplicate?.keptPath == staying.first?.path)
            }
            #expect(g.candidates(choice: Set(g.files.map(\.id))) == nil)
        }
        m.cancelRequest()
        // Unchecking works.
        m.toggleDuplicate(ids[0])
        #expect(!m.duplicateChoice.contains(ids[0]))
    }

    @Test func movedCopiesLeaveTheirGroupAndTheOthersStay() async throws {
        let s = try Setup("dup-move")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        let first = try #require(m.duplicateGroups.first)
        let second = try #require(m.duplicateGroups.last)
        // The default kept copy of the first group and one file of the second.
        m.toggleDuplicate(first.files[0].id)
        m.toggleDuplicate(second.files[1].id)
        m.requestDuplicateRemoval()
        m.confirmRemoval()
        await m.finished()
        #expect(m.removalRun?.summary?.trashedItems == 2)
        #expect(!FileManager.default.fileExists(atPath: first.files[0].path))
        // The update after the section's own removal keeps the results; a group with one file is gone.
        #expect(m.duplicatesPhase == .ready && m.duplicateChoice.isEmpty && m.view?.isCurrent == true)
        #expect(m.duplicateGroups.map { $0.files.map(\.id) } == [first.files.dropFirst().map(\.id)])

        // The moved file is never the kept copy again.
        m.dismissRun()
        m.toggleDuplicate(first.files[1].id)
        #expect(!m.duplicateGroups[0].canToggle(first.files[2], choice: m.duplicateChoice))
        m.requestDuplicateRemoval()
        let plan = try #require(m.removalRequest?.plan)
        #expect(plan.items.map(\.id) == [first.files[1].id])
        #expect(plan.items.first?.duplicate?.keptPath == first.files[2].path)
        m.confirmRemoval()
        await m.finished()
        #expect(m.removalRun?.summary?.trashedItems == 1)
        #expect(FileManager.default.fileExists(atPath: first.files[2].path))
        #expect(m.duplicatesPhase == .ready && m.duplicateGroups.isEmpty)
    }

    @Test func aKeptCopyThatChangedLeavesItsGroupAndNothingMoves() async throws {
        let s = try Setup("dup-changed")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        let group = try #require(m.duplicateGroups.first)
        for f in group.files.dropFirst() { m.toggleDuplicate(f.id) }
        #expect(m.duplicateChoice.count == 2)
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: group.files[0].path))
        try h.write(contentsOf: Data([9]))
        try h.close()
        m.requestDuplicateRemoval()
        m.confirmRemoval()
        await m.finished()
        for f in group.files.dropFirst() {
            guard case .failed(.keptCopyChanged)? = m.removalRun?.outcomes[f.id] else {
                Issue.record("moved without its copy: \(f.path)")
                return
            }
            #expect(FileManager.default.fileExists(atPath: f.path))
        }
        // The two others are still copies of each other, and one of them has to stay: none is checked any more.
        #expect(m.duplicateGroups.first?.files.map(\.id) == group.files.dropFirst().map(\.id))
        #expect(m.duplicateChoice.isEmpty)
    }

    @Test func aFileThatAnotherRunKeptFromMovingStaysInItsGroup() async throws {
        let s = try Setup("dup-busy")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        let group = try #require(m.duplicateGroups.first)
        m.toggleDuplicate(group.files[1].id)
        let copy = try #require(group.candidates(choice: m.duplicateChoice)?.first)
        for why in [Cleanup.Failure.duplicatesBusy, .mixedRun, .system("x")] {
            m.updateDuplicates(after: [(copy, .failed(why))])
            #expect(m.duplicateGroups.first?.files.map(\.id) == group.files.map(\.id))
            #expect(m.duplicateChoice == [copy.id])
        }
        m.updateDuplicates(after: [(copy, .failed(.sharesData))])
        #expect(m.duplicateGroups.first?.files.contains { $0.id == copy.id } == false)
    }

    @Test func aRefreshOrAnotherRemovalDropsTheResults() async throws {
        let s = try Setup("dup-refresh")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        m.toggleDuplicate(m.duplicateGroups[0].files[1].id)
        m.refresh()
        #expect(m.duplicatesPhase == .idle && m.duplicateGroups.isEmpty && m.duplicateChoice.isEmpty)
        await m.finished()
        #expect(m.duplicatesPhase == .idle)

        await s.find()
        let folder = try #require(m.view?.node(at: s.home.path("Desktop")))
        #expect(m.trashNotice(for: [folder]) != nil)  // a standard folder is refused; a cleanup item goes instead
        m.removalRequest = RemovalRequest(
            origin: .cleanup,
            plan: RemovalPlan(selected: [
                Candidate(
                    id: "tool", ruleId: "docker", path: "x", bytes: 1, safety: .safe,
                    removal: .command(argv: ["/usr/bin/true"]))
            ]))
        m.confirmRemoval()
        await m.finished()
        #expect(m.duplicatesPhase == .idle && m.duplicateGroups.isEmpty)
    }

    @Test func aStoppedUpdateAfterItsOwnRemovalDropsTheResults() async throws {
        let s = try Setup("dup-own-stop")
        defer { s.remove() }
        let m = s.model
        await s.open()
        await s.find()
        m.toggleDuplicate(m.duplicateGroups[0].files[1].id)
        m.requestDuplicateRemoval()
        s.gate.hold(update: true)
        m.confirmRemoval()
        await s.gate.waitUntilHeld()
        #expect(m.duplicatesPhase == .ready && m.duplicateGroups.first?.files.count == 2)
        m.stop()
        await m.finished()
        #expect(m.isLastKnown && m.cleanupPhase == .failed)
        #expect(m.duplicatesPhase == .idle && !m.canFindDuplicates)
    }
}
