import CleanCore
import Foundation
import MapCore
import Testing
import TestSupport

@testable import AppCore

/// The Cleanup tab never shows old results as current, whatever scope the last scan was in (09 §9.1, §9.5).
@MainActor @Suite(.serialized) struct CleanupTabTests {
    private func model(scope: Scope, home: String, _ dir: URL, trash: String? = nil) -> AppModel {
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        return AppModel(
            scope: scope, engine: SystemEngine(snapshotDirectory: dir), defaults: defaults, home: home,
            trasher: FixtureTrasher(folder: trash ?? home), arguments: ["fil"])
    }

    private func cacheBytes(_ m: AppModel) -> Int64 {
        m.candidates.filter { $0.ruleId == "app-caches" }.reduce(0) { $0 + $1.bytes }
    }

    @Test func refreshInAnotherScopeBringsTheCleanupTabUpToDate() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = try Fixture(label: "tab-home")
        let other = try Fixture(label: "tab-other")
        defer {
            home.remove()
            other.remove()
        }
        try home.mk("Library/Caches/com.example/a.bin", bytes: 2_000_000)
        try populate(other)
        let m = model(scope: .folder(other.root), home: home.root, dir)
        m.open(.folder(other.root))
        await m.finished()
        m.tab = .cleanup
        await m.finished()
        #expect(m.cleanupPhase == .ready)
        let before = cacheBytes(m)
        #expect(before >= 2_000_000)

        // The home folder changes while another scope is shown; Rescan there still updates the tab.
        try home.mk("Library/Caches/com.example/b.bin", bytes: 3_000_000)
        m.rescan()
        await m.finished()
        #expect(m.cleanupPhase == .ready)
        #expect(cacheBytes(m) >= before + 3_000_000)

        try home.mk("Library/Caches/com.example/c.bin", bytes: 1_500_000)
        let afterRescan = cacheBytes(m)
        m.refresh()
        await m.finished()
        #expect(cacheBytes(m) >= afterRescan + 1_500_000)
    }

    @Test func noCurrentHomeTreeIsAFailedPhaseWithARetry() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "tab-failed")
        defer { f.remove() }
        try populate(f)
        let home = f.path("home")
        let m = model(scope: .folder(f.root), home: home, dir)
        m.open(.folder(f.root))
        await m.finished()
        m.tab = .cleanup
        await m.finished()
        #expect(m.cleanupPhase == .failed && m.candidates.isEmpty && !m.isRunning)

        try f.mk("home/Library/Caches/com.example/a.bin", bytes: 2_000_000)
        m.retryCleanup()
        #expect(m.cleanupPhase == .scanning)
        await m.finished()
        #expect(m.cleanupPhase == .ready && cacheBytes(m) >= 2_000_000)
    }

    @Test func choicesOutliveAStoppedRefreshButNotACleaning() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "tab-choices")
        let trash = try Fixture(label: "tab-choices-trash")
        defer {
            f.remove()
            trash.remove()
        }
        for name in ["com.example.a", "com.example.b"] {
            try f.mk("Library/Caches/\(name)/f", bytes: 2_000_000)
        }
        try f.mk("web/package.json", bytes: 10)
        try f.mk("web/node_modules/f", bytes: 2_000_000)
        let m = model(scope: .folder(f.root), home: f.root, dir, trash: trash.root)
        m.tab = .cleanup
        m.open(.folder(f.root))
        await m.finished()
        let (a, b) = ("app-caches:Library/Caches/com.example.a", "app-caches:Library/Caches/com.example.b")
        let modules = "project-artifacts:web/node_modules"
        let first = try #require(m.candidates.first { $0.id == a })
        let review = try #require(m.candidates.first { $0.id == modules })
        #expect(m.cleanupSelection.ids == [a, b])
        m.cleanupSelection.set(first, to: false)
        m.cleanupSelection.set(review, to: true)
        m.refresh()
        m.stop()
        await m.finished()
        m.refresh()
        await m.finished()
        #expect(m.cleanupSelection.ids == [b, modules])

        // Cleaned, then made again by the tool: a review item starts unchecked.
        m.removalRequest = RemovalRequest(origin: .cleanup, plan: RemovalPlan(selected: [review]))
        m.confirmRemoval()
        while m.removalRun?.isFinished != true { await Task.yield() }
        await m.finished()
        try f.mk("web/node_modules/f", bytes: 2_000_000)
        m.refresh()
        await m.finished()
        #expect(m.candidates.contains { $0.id == modules })
        #expect(m.cleanupSelection.ids == [b])
    }

    @Test func aCommandOutcomeIsNotMarkedAsMovedToTheTrash() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "tab-command")
        defer { f.remove() }
        try populate(f)
        let m = model(scope: .folder(f.root), home: f.root, dir)
        m.open(.folder(f.root))
        await m.finished()
        let apps = try #require(m.view?.node(at: f.path("apps")))
        let tool = Candidate(
            id: "tool:apps", ruleId: "docker", path: f.path("apps"), bytes: 1, safety: .safe,
            removal: .command(argv: ["/usr/bin/true"]))
        m.removalRequest = RemovalRequest(origin: .cleanup, plan: RemovalPlan(selected: [tool]))
        m.confirmRemoval()
        while m.removalRun?.isFinished != true { await Task.yield() }
        if case .commandRan = m.removalRun?.outcomes["tool:apps"] {} else { Issue.record("command did not run") }
        #expect(!m.removedNodes.contains(apps) && m.removedNodes.isEmpty)
        await m.finished()
        #expect(f.exists("apps") && m.view?.isCurrent == true)
    }

    @Test func returnAndEscapeActOnlyOnTheDiskMap() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "tab-keys")
        defer { f.remove() }
        try populate(f)
        let m = model(scope: .folder(f.root), home: f.root, dir)
        m.open(.folder(f.root))
        await m.finished()
        let apps = try #require(m.view?.node(at: f.path("apps")))
        m.select(folder: apps, extend: false)
        m.tab = .cleanup
        m.returnPressed()
        #expect(m.shown == 0 && m.selection == [apps])
        m.tab = .diskMap
        m.returnPressed()
        #expect(m.shown == apps)
        m.tab = .cleanup
        m.escapePressed()
        #expect(m.shown == apps)
        m.tab = .diskMap
        m.escapePressed()
        #expect(m.shown == 0)
    }
}

@MainActor @Suite(.serialized) struct LaunchArgumentTests {
    @Test func overridesComeFromTheLaunchArgumentsOnly() throws {
        let args = ["fil", "-FilHome", "/tmp/x", "-FilTab", "cleanup", "-Last"]
        #expect(LaunchArguments.value(for: "FilHome", in: args) == "/tmp/x")
        #expect(LaunchArguments.value(for: "FilTab", in: args) == "cleanup")
        #expect(LaunchArguments.value(for: "Last", in: args) == nil)
        #expect(LaunchArguments.value(for: "Missing", in: args) == nil)
        // The program name is not an option.
        #expect(LaunchArguments.value(for: "x", in: ["-x", "y"]) == nil)

        let fixture = try Fixture(label: "launch-home")
        defer { fixture.remove() }
        #expect(Scope.home(arguments: ["fil", "-FilHome", fixture.root]) == Scope.resolved(fixture.root))
        #expect(Scope.home(arguments: ["fil"]) == Scope.resolved(NSHomeDirectory()))
    }

    @Test func storedDefaultsHaveNoEffect() throws {
        // A stray `defaults write` lands in the persistent domain; the app must not read it.
        let suite = "fil-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("cleanup", forKey: "FilTab")
        defaults.set("/", forKey: "FilHome")
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppModel(defaults: defaults, arguments: ["fil"]).tab == .diskMap)
        #expect(AppModel(defaults: defaults, arguments: ["fil", "-FilTab", "cleanup"]).tab == .cleanup)
        let standard = UserDefaults.standard
        standard.set("/", forKey: "FilHome")
        defer { standard.removeObject(forKey: "FilHome") }
        #expect(Scope.home(arguments: ["fil"]) != "/")
        #expect(Scope.homePath != "/")
    }
}
