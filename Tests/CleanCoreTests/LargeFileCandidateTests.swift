@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-071 (chapter 04 §12.2): `RuleContext.makeFile(rule:largeFile:safety:note:)` on the scan's large-file table.

@Suite("file candidates from the large-file table")
struct LargeFileCandidateTests {
    @Test("a record becomes a file candidate with its alloc; a hard-linked one and a claimed one do not")
    func fromRecords() throws {
        try Fixture.with("home") { f in
            try f.mk("d/big.bin", bytes: 3 << 20)
            try f.mk("d/linked.bin", bytes: 3 << 20)
            try f.link("d/linked.bin", to: "e/second.bin")
            var options = ScanOptions(strictHardlinks: false)
            options.largeFileMin = 2 << 20
            let tree = try Scanner.scan(f.root, options: options)
            let ctx = RuleContext(
                home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
                tools: Cleanup.startToolQueries(home: f.root), isInUse: { _ in false })
            let big = try #require(tree.largeFiles.first { $0.name == "big.bin" })
            let c = try #require(ctx.makeFile(rule: "r", largeFile: big, safety: .review))
            #expect(c.isFile && c.path == f.path("d/big.bin") && c.id == "r:d/big.bin" && c.bytes == big.alloc)
            #expect(c.fileID?.ino == big.fileID)
            #expect(ctx.makeFile(rule: "r", largeFile: big, safety: .review) == nil)  // claimed
            for name in ["linked.bin", "second.bin"] {
                let r = try #require(tree.largeFiles.first { $0.name == name })
                #expect(ctx.makeFile(rule: "r", largeFile: r, safety: .review) == nil, "\(name)")
            }
        }
    }
}
