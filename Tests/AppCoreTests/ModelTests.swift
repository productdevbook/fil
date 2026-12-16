import AppCore
import Foundation
import MapCore
import Testing
import TestSupport

@MainActor @Suite(.serialized) struct ModelTests {
    private func model(_ dir: URL) -> AppModel {
        let defaults = UserDefaults(suiteName: "fil-test-\(UUID().uuidString)")!
        // No Trash folder is measured: this model's home is the real one.
        return AppModel(
            engine: SystemEngine(snapshotDirectory: dir), defaults: defaults, trashRoots: { _ in [] })
    }

    @Test func opensAFolderScopeAndNavigates() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "model")
        defer { f.remove() }
        do {
            try populate(f)
            let m = model(dir)
            m.open(.folder(f.root))
            #expect(m.isRunning)
            await m.finished()
            let view = try #require(m.view)
            #expect(m.state.phase != .idle && !m.isRunning && !m.isLastKnown)
            #expect(m.shown == 0 && !m.canZoomOut)

            let rows = m.rows
            #expect(rows.map(\.name).prefix(2) == ["apps", "docs"])
            #expect(rows.last?.kind == .files)
            #expect(rows[0].bytes >= rows[1].bytes)

            let apps = rows[0].id
            m.select(folder: apps, extend: false)
            m.zoomIntoSelection()
            #expect(m.shown == apps && m.selection.isEmpty)
            #expect(m.breadcrumb == [0, apps])
            #expect(view.path(of: apps) == f.path("apps"))
            #expect(!m.layout(size: CGSize(width: 400, height: 300)).tiles.isEmpty)
            m.zoomOut()
            #expect(m.shown == 0)
            m.zoomOut()
            #expect(m.shown == 0)
        }
    }

    @Test func sizeModeIsKept() {
        let name = "fil-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let a = AppModel(defaults: defaults)
        #expect(a.sizeMode == .cloneAware)
        a.setSizeMode(.allocated)
        #expect(AppModel(defaults: defaults).sizeMode == .allocated)
        defaults.removePersistentDomain(forName: name)
    }

    @Test func scopeRootsAndTitles() throws {
        #expect(Scope.disk.root == "/")
        #expect(!Scope.disk.title.isEmpty)
        #expect(Scope.home.root == Scope.resolved(NSHomeDirectory()))
        #expect(Scope.folder("/usr/local").title == "local")
        #expect(Scope.resolved("/nonexistent-fil-test") == nil)
    }
}
