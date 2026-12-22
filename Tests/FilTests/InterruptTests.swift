import Darwin
import Foundation
import Testing

/// Ctrl-C during the scan phase (chapter 05 §1.5, F-062): the debug fault `sigint-after <n>` makes the built binary
/// send itself SIGINT after `n` directories, so the tests stop it at a known point.
extension ErrorHandlingTests {
    /// 600 folders with one small file each; returns the root.
    private func interruptFixture(_ dir: String) throws -> String {
        let root = dir + "/root"
        for i in 0..<600 {
            let sub = root + "/d\(i / 20)/e\(i)"
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            try Data(count: 5_000).write(to: URL(fileURLWithPath: sub + "/f"))
        }
        return root
    }

    /// File name -> bytes for everything in the snapshot directory (empty when it does not exist).
    private func snapshotBytes(_ dir: String) -> [String: Data] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return Dictionary(
            uniqueKeysWithValues: names.map {
                ($0, (try? Data(contentsOf: URL(fileURLWithPath: dir + "/" + $0))) ?? Data())
            })
    }

    private static let sigint = ["FIL_TEST_FAULTS": "sigint-after 20"]

    private func expectInterrupted(_ r: Run, _ label: String) {
        #expect(r.status == 130, "\(label): status \(r.status), stderr \(r.stderr)")
        #expect(r.stderr.hasSuffix("fil: interrupted; no snapshot was saved\n"), "\(label): \(r.stderr)")
        #expect(r.stdout.isEmpty, "\(label): stdout \(r.stdout)")
    }

    @Test func interruptedFullScanSavesNoSnapshot() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let root = try interruptFixture(dir)
        let snap = dir + "/snap"
        let runs: [(String, [String])] = [
            ("scan", ["scan", root, "--full"]),
            ("scan --porcelain", ["scan", root, "--full", "--porcelain"]),
            ("list --json", ["list", "--json", "--home", root]),
            ("clean", ["clean", "npm-cache", "--home", root]),
            ("dupes", ["dupes", "--home", root]),
        ]
        for (label, args) in runs {
            expectInterrupted(try run(args, snapshotDir: snap, env: Self.sigint), label)
            #expect(snapshotBytes(snap).isEmpty, "\(label): a snapshot was written")
        }
    }

    @Test func interruptedUpdateKeepsTheOldSnapshotAndDoesNotRescan() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let root = try interruptFixture(dir)
        let snap = dir + "/snap"
        let first = try run(["list", "--json", "--home", root], snapshotDir: snap)
        #expect(first.status == 0, "\(first.stderr)")
        let before = snapshotBytes(snap)
        #expect(!before.isEmpty)
        // Change 100 folders so the update re-reads far more than 20 directories.
        for i in 0..<100 {
            try Data(count: 100).write(to: URL(fileURLWithPath: root + "/d\(i / 20)/e\(i)/g"))
        }
        let runs: [(String, [String])] = [
            ("scan", ["scan", root]),
            ("scan --porcelain", ["scan", root, "--porcelain"]),
            ("list --json", ["list", "--json", "--home", root]),
            ("clean", ["clean", "npm-cache", "--home", root]),
            ("dupes", ["dupes", "--home", root]),
        ]
        for (label, args) in runs {
            expectInterrupted(try run(args, snapshotDir: snap, env: Self.sigint), label)
            #expect(snapshotBytes(snap) == before, "\(label): the snapshot changed")
        }
    }
}
