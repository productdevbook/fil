import AppCore
import CleanCore
import Foundation
import MapCore
import Testing
import TestSupport

/// Moves into a folder of the fixture instead of the user's Trash.
struct FixtureTrasher: Trasher {
    let folder: String
    func trash(_ url: URL) throws -> URL? {
        let dest = URL(fileURLWithPath: folder).appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }
}

@Suite struct TrashGuardTests {
    private let home = "/Users/code"

    private func check(_ path: String, id: UInt64 = 7, crumbs: [String] = []) -> TrashGuard.Refusal? {
        TrashGuard.check(path: path, fileID: id, home: home, breadcrumb: crumbs)
    }

    @Test func refusesExactlyTheFoldersOfTheSpec() {
        // 1: outside the home folder
        for p in [
            "/", "/System", "/Library", "/Applications", "/Applications/X.app", "/Users", "/Users/other",
            "/private/var", "/usr/local", "/Volumes/Backup/x", "/Users/code2/x", "/System/Volumes/Data/Users/code/x",
        ] {
            #expect(check(p) == .outsideHome, "\(p)")
        }
        // 2 and 3: home itself and its standard folders
        for p in [
            "/Users/code", "/Users/code/", "/Users/code/Desktop", "/Users/code/Documents",
            "/Users/code/Downloads", "/Users/code/Library", "/Users/code/Movies", "/Users/code/Music",
            "/Users/code/Pictures", "/Users/code/Public", "/Users/code/Applications", "/Users/code/.Trash",
        ] {
            #expect(check(p) == .systemFolder, "\(p)")
        }
        // 4: direct children of ~/Library, but not what is below them or beside them
        for p in [
            "/Users/code/Library/Caches", "/Users/code/Library/Application Support",
            "/Users/code/Library/Mail", "/Users/code/Library/Preferences",
        ] {
            #expect(check(p) == .systemFolder, "\(p)")
        }
        // 4b: cloud-sync roots and app data: the folders, and what is directly inside the sync roots
        for p in [
            "/Users/code/Library/CloudStorage", "/Users/code/Library/CloudStorage/Dropbox",
            "/Users/code/Library/CloudStorage/GoogleDrive-me@example.com",
            "/Users/code/Library/Mobile Documents", "/Users/code/Library/Mobile Documents/com~apple~CloudDocs",
            "/Users/code/Library/Containers", "/Users/code/Library/Group Containers",
        ] {
            #expect(check(p) == .syncsOrHoldsAppData, "\(p)")
        }
        #expect(check("/Users/code/Library/CloudStorage/Dropbox/Photos") == nil)
        #expect(check("/Users/code/Library/Mobile Documents/com~apple~CloudDocs/Docs") == nil)
        #expect(check("/Users/code/Library/Containers/com.example.app") == nil)
        #expect(check("/Users/code/Library/Group Containers/group.example") == nil)
        #expect(check("/Users/code/Library/Caches/com.x") == nil)
        #expect(check("/Users/code/Library2") == nil)
        #expect(check("/Users/code/Library2/Caches") == nil)
        #expect(check("/Users/code/Desktop/old") == nil)
        // 5: inside the Trash
        #expect(check("/Users/code/.Trash/thing") == .insideTrash)
        // two levels below home
        #expect(check("/Users/code/dev/project") == nil)
        // 6: the breadcrumb
        let crumbs = ["/Users/code", "/Users/code/dev", "/Users/code/dev/project"]
        #expect(check("/Users/code/dev/project", crumbs: crumbs) == .onBreadcrumb)
        #expect(check("/Users/code/dev/project/node_modules", crumbs: crumbs) == nil)
        // unknown identity
        #expect(check("/Users/code/dev/project", id: 0) == .unknownIdentity)
    }

    @Test func reasonsAreTheSpecTexts() {
        #expect(TrashGuard.Refusal.outsideHome.reason.hasPrefix("Fil moves items to the Trash only inside your home"))
        #expect(
            TrashGuard.Refusal.systemFolder.reason
                == "This is a system or user folder that macOS and apps expect to exist.")
        #expect(TrashGuard.Refusal.syncsOrHoldsAppData.reason.hasPrefix("This folder syncs to the cloud"))
        #expect(TrashGuard.Refusal.onBreadcrumb.reason == "Go up a level to move the folder you are in.")
        #expect(TrashGuard.Refusal.unknownIdentity.reason.contains("Refresh and try again"))
    }
}

@Suite struct RemovalPlanTests {
    private func c(_ id: String, _ removal: Removal, bytes: Int64, safety: Safety = .safe) -> Candidate {
        Candidate(
            id: id, ruleId: "r", path: "/h/\(id)", bytes: bytes, safety: safety, removal: removal,
            fileID: FileID(dev: 1, ino: 2))
    }

    @Test func splitsInListOrderAndSkipsInfoOnly() {
        let list = [
            c("a", .trash, bytes: 100),
            c("b", .command(argv: ["xcrun", "simctl", "delete", "unavailable"]), bytes: 50),
            c("info", .none, bytes: 999),
            c("d", .trash, bytes: 5),
            c("e", .command(argv: ["docker", "builder", "prune", "-f"]), bytes: 7),
        ]
        var selection = CleanupSelection()
        selection.update(candidates: list)
        for item in list { selection.set(item, to: true) }
        let plan = RemovalPlan(selected: selection.selected(in: list))
        #expect(plan.items.map(\.id) == ["a", "b", "d", "e"])
        #expect(plan.trash.map(\.id) == ["a", "d"])
        #expect(plan.commands.map(\.line) == ["xcrun simctl delete unavailable", "docker builder prune -f"])
        #expect(plan.totalBytes == selection.totalBytes(in: list))
        #expect(plan.trashBytes == 105 && plan.commandBytes == 57)
        #expect(RemovalPlan(selected: [c("info", .none, bytes: 1)]).isEmpty)
    }
}

@MainActor @Suite(.serialized) struct MapRemovalTests {
    private func model(_ f: Fixture, _ dir: URL) throws -> AppModel {
        try f.mkdir(".Trash")
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        return AppModel(
            scope: .folder(f.root), engine: SystemEngine(snapshotDirectory: dir), defaults: defaults, home: f.root,
            trasher: FixtureTrasher(folder: f.path(".Trash")))
    }

    @Test func trashedFolderIsMarkedThenGone() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "map-trash")
        defer { f.remove() }
        do {
            try populate(f)
            let m = try model(f, dir)
            m.open(.folder(f.root))
            await m.finished()
            let before = try #require(m.view)
            let apps = try #require(before.node(at: f.path("apps")))
            let bytes = before.totalCloneAware(of: apps)
            #expect(m.trashRefusal(for: [apps]) == nil)

            m.requestTrash([apps])
            let request = try #require(m.removalRequest)
            #expect(request.plan.trash.map(\.ruleId) == ["map"] && request.plan.trash[0].id == "map:apps")
            m.confirmRemoval()
            while m.removalRun?.isFinished != true { await Task.yield() }
            // The update has not published a view yet: the node is still there, drawn as removed.
            #expect(m.removedNodes.contains(apps))
            #expect(m.isRunning)
            if case .trashed = m.removalRun?.outcomes["map:apps"] {} else { Issue.record("not trashed") }
            await m.finished()

            let after = try #require(m.view)
            #expect(after.node(at: f.path("apps")) == nil)
            let moved = try #require(after.node(at: f.path(".Trash/apps")))
            #expect(after.totalCloneAware(of: moved) == bytes)
            #expect(m.removedNodes.isEmpty && !m.isRunning && after.isCurrent)
            #expect(f.exists(".Trash/apps/big/a.bin") && !f.exists("apps"))
        }
    }

    @Test func protectedAndStaleSelectionsAreRefused() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "map-refuse")
        defer { f.remove() }
        do {
            try populate(f)
            let m = try model(f, dir)
            m.open(.folder(f.root))
            await m.finished()
            let v = try #require(m.view)
            // The scan root is on the breadcrumb, and ".Trash" is a folder of home that stays.
            #expect(m.trashRefusal(for: [0]) != nil)
            let trash = try #require(v.node(at: f.path(".Trash")))
            #expect(m.trashRefusal(for: [trash]) == TrashGuard.Refusal.systemFolder.reason)
            let apps = try #require(v.node(at: f.path("apps")))
            let docs = try #require(v.node(at: f.path("docs")))
            m.zoom(into: apps)
            #expect(m.trashRefusal(for: [apps]) == TrashGuard.Refusal.onBreadcrumb.reason)
            m.requestTrash([apps])
            #expect(m.removalRequest == nil && m.notice != nil)
            // One refused folder refuses the whole action and names it.
            #expect(m.trashRefusal(for: [apps, docs])?.contains("apps") == true)
            #expect(f.exists("apps") && f.exists("docs"))
        }
    }

    @Test func nestedSelectionIsMovedOnce() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "map-nested")
        defer { f.remove() }
        do {
            try populate(f)
            let m = try model(f, dir)
            m.open(.folder(f.root))
            await m.finished()
            let v = try #require(m.view)
            let apps = try #require(v.node(at: f.path("apps")))
            let big = try #require(v.node(at: f.path("apps/big")))
            let inner = try #require(v.node(at: f.path("apps/big/inner")))
            let docs = try #require(v.node(at: f.path("docs")))
            let one = MapRemoval.candidates(for: [apps, big, inner], in: v, home: f.root, mode: .cloneAware)
            #expect(one.map(\.path) == [f.path("apps")])
            #expect(one[0].bytes == v.totalCloneAware(of: apps))
            let two = MapRemoval.candidates(for: [big, docs, inner], in: v, home: f.root, mode: .cloneAware)
            #expect(Set(two.map(\.path)) == [f.path("apps/big"), f.path("docs")])
            #expect(two.reduce(0) { $0 + $1.bytes } == v.totalCloneAware(of: big) + v.totalCloneAware(of: docs))
        }
    }
}
