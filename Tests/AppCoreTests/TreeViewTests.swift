@testable import AppCore
import CleanCore
import Foundation
import MapCore
import Testing
import TestSupport

@testable import ScanCore

@Suite struct TreeViewTests {
    /// Live children found the slow way: by walking the nodes and comparing parents.
    private func walkedChildren(_ nodes: [DirNode], of id: Int) -> [Int32] {
        nodes.indices.filter { $0 > 0 && nodes[$0].parent == Int32(id) }.map(Int32.init)
    }

    @Test func childIndexMatchesWalkingTheNodes() throws {
        try Fixture.with("treeview") { f in
            try populate(f)
            let tree = try Scanner.scan(f.root)
            let view = TreeView(tree: tree, currency: .current)
            for id in tree.nodes.indices {
                let kids = view.children(of: Int32(id))
                #expect(Array(kids) == walkedChildren(tree.nodes, of: id))
                #expect(kids.allSatisfy { $0 > Int32(id) })
            }
            #expect(view.folderCount == tree.nodes.count)
            #expect(view.path(of: view.node(at: f.path("apps/big/inner"))!) == f.path("apps/big/inner"))
        }
    }

    @Test func deadNodesNeverAppear() {
        // 0 root, 1 a, 2 a/x (dead), 3 a/x/y (dead), 4 b, 5 a/z
        func node(_ parent: Int32, _ name: String) -> DirNode { DirNode(parent: parent, name: name) }
        let nodes = [
            node(-1, "/r"), node(0, "a"), node(DirNode.dead, "x"), node(DirNode.dead, "y"), node(0, "b"),
            node(1, "z"),
        ]
        let view = TreeView(
            rootPath: "/r", rootDev: 1, scanStart: 0, fullScanStart: nil, nodes: nodes, currency: .current,
            safety: [:])
        #expect(Array(view.children(of: 0)) == [1, 4])
        #expect(Array(view.children(of: 1)) == [5])
        #expect(view.children(of: 2).isEmpty)
        #expect(view.folderCount == 4)
        #expect(view.contains(1) && !view.contains(2) && !view.contains(3))
        #expect(view.node(at: "/r/a/z") == 5)
        #expect(view.node(at: "/r/a/x") == nil)
    }

    @Test(arguments: [MapSizeMode.cloneAware, .allocated])
    func layoutTilesCarryTheNodeBytes(mode: MapSizeMode) throws {
        try Fixture.with("treeview-map") { f in
            try populate(f)
            let tree = try Scanner.scan(f.root)
            let view = TreeView(tree: tree, currency: .current)
            let layout = MapLayouter.build(view, node: 0, size: CGSize(width: 800, height: 600), mode: mode)
            let folders = layout.tiles.filter { $0.depth == 0 && $0.folder != nil }
            #expect(folders.count == 2)
            for t in folders {
                let n = tree.nodes[Int(t.folder!)]
                #expect(t.bytes == (mode == .cloneAware ? n.totalCloneAware : n.totalAlloc))
            }
        }
    }

    @Test func safetyComesFromTheCandidateMap() {
        let nodes = [DirNode(parent: -1, name: "/r"), DirNode(parent: 0, name: "a")]
        let view = TreeView(
            rootPath: "/r", rootDev: 1, scanStart: 0, fullScanStart: nil, nodes: nodes, currency: .current,
            safety: [1: .safe])
        #expect(view.safety(of: 1) == .safe)
        #expect(view.safety(of: 0) == nil)
    }

    /// The hover bar names the rule (09 §7.4): the folder's own, or that of the folder its colour comes from.
    @Test func aColouredFolderKnowsItsRule() {
        func node(_ parent: Int32, _ name: String) -> DirNode { DirNode(parent: parent, name: name) }
        let nodes = [node(-1, "/r"), node(0, "a"), node(1, "b"), node(0, "c")]
        func c(_ rule: String, _ path: String, _ safety: Safety, _ removal: Removal = .trash) -> Candidate {
            Candidate(id: rule + path, ruleId: rule, path: path, bytes: 1, safety: safety, removal: removal)
        }
        let view = TreeView(
            rootPath: "/r", rootDev: 1, scanStart: 0, fullScanStart: nil, nodes: nodes, currency: .current, safety: [:]
        ).colouring([
            c("app-caches", "/r/a", .safe), c("docker", "/r/a", .review), c("logs", "/r/a", .safe),
            c("trash", "/r/c", .safe, .none),
        ])
        // The most careful candidate gives the colour and the title.
        #expect(view.safety(of: 1) == .review && view.ruleId(covering: 1) == "docker")
        #expect(view.safety(of: 2) == nil && view.ruleId(covering: 2) == "docker")
        #expect(view.ruleId(covering: 0) == nil && view.ruleId(covering: 3) == nil)
        #expect(view.with(currency: .lastKnown).ruleId(covering: 1) == "docker")
    }
}
