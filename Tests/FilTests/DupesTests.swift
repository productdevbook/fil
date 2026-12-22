import Darwin
import Foundation
import Testing

@testable import fil

/// `fil dupes` (chapter 05 §11) on fixture homes. The large-file table starts at 50 MiB, so the fixtures are real files
/// of that size. `--yes` runs only where the move must fail, so nothing reaches the real Trash.
@Suite(.serialized) struct DupesTests {
    let cli = ErrorHandlingTests()

    /// `count` bytes that do not compress and are the same for the same `seed`.
    static func bytes(_ count: Int, seed: UInt64) -> Data {
        var x = seed
        var words = [UInt64](repeating: 0, count: count / 8 + 1)
        for i in words.indices {
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            words[i] = x
        }
        return words.withUnsafeBytes { Data($0.prefix(count)) }
    }

    static func put(_ path: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// Two groups: `a.mov` in Movies, Desktop and Downloads, and `b.bin` in a repository (it stays), with a clone, and
    /// in Files.
    static func makeHome(_ home: String) throws {
        let a = bytes(50 << 20, seed: 1), b = bytes(52 << 20, seed: 2)
        for dir in ["Movies", "Desktop", "Downloads"] { try put("\(home)/\(dir)/a.mov", a) }
        try FileManager.default.createDirectory(atPath: home + "/repo/.git", withIntermediateDirectories: true)
        try put(home + "/repo/b.bin", b)
        try put(home + "/Files/b.bin", b)
    }

    static func files(_ home: String) -> [String] { (FileManager.default.subpaths(atPath: home) ?? []).sorted() }

    static func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func listsDryRunsAndRefuses() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home", snap = root + "/snap"
        try Self.makeHome(home)
        let before = Self.files(home)
        func dupes(_ args: [String], env: [String: String] = [:]) throws -> ErrorHandlingTests.Run {
            try cli.run(["dupes"] + args + ["--home", home], snapshotDir: snap, env: env)
        }
        let (movies, desktop, downloads) = (
            "duplicates:Movies/a.mov", "duplicates:Desktop/a.mov", "duplicates:Downloads/a.mov"
        )

        // A dry run writes no snapshot.
        let one = try dupes([desktop])
        #expect(one.status == 0 && one.stderr.isEmpty, "\(one.stderr)")
        #expect(
            one.stdout == """
                Would clean  \(home)
                    52.4 MB  review   duplicates:Desktop/a.mov  -> Trash

                Would move 52.4 MB to the Trash; space is freed once the Trash is emptied.
                Dry run, nothing changed; add --yes to do it.

                """)
        #expect(Self.files(snap).isEmpty)

        let doc = try Self.json(try dupes(["--json"]).stdout)
        #expect(Set(doc.keys) == ["home", "compared", "groups", "skipped"] && doc["home"] as? String == home)
        let compared = try #require(doc["compared"] as? [String: Int])
        #expect(compared == ["files": 5, "bytes": 3 * (50 << 20) + 2 * (52 << 20)])
        #expect((doc["skipped"] as? [Any])?.isEmpty == true)
        let groups = try #require(doc["groups"] as? [[String: Any]])
        try #require(groups.count == 2)
        let a = groups[0], b = groups[1]
        #expect(Set(a.keys) == ["id", "sha256", "size", "bytes", "kept", "files"])
        let aID = try #require(a["id"] as? String), bID = try #require(b["id"] as? String)
        #expect(aID == "duplicates#" + (a["sha256"] as? String ?? "").prefix(12))
        #expect(a["kept"] as? String == movies && a["size"] as? Int == 50 << 20 && a["bytes"] as? Int == 100 << 20)
        let rows = try #require(a["files"] as? [[String: Any]])
        #expect(rows.map { $0["id"] as? String } == [movies, desktop, downloads])
        for row in rows {
            #expect(Set(row.keys) == ["id", "path", "bytes", "added", "stays", "alsoAt"])
            #expect(row["stays"] is NSNull && (row["added"] as? Int ?? 0) > 0)
        }
        #expect((b["files"] as? [[String: Any]])?.first?["stays"] as? String == "inRepository")

        let list = try dupes([])
        #expect(list.status == 0 && list.stderr.isEmpty, "\(list.stderr)")
        func pad(_ rel: String, _ longest: String) -> String {
            UI.pad("\(home)/\(rel)", home.count + 1 + longest.count)
        }
        #expect(
            list.stdout == """
                Duplicate files  \(home)
                  159.4 MB can be freed  2 groups

                  52.4 MB each  3 copies  id \(aID)
                      kept    \(home)/Movies/a.mov
                     52.4 MB  \(pad("Desktop/a.mov", "Downloads/a.mov"))  id \(desktop)
                     52.4 MB  \(home)/Downloads/a.mov  id \(downloads)

                  54.5 MB each  2 copies  id \(bID)
                      stays   \(pad("repo/b.bin", "Files/b.bin"))  in a git repository
                     54.5 MB  \(home)/Files/b.bin  id duplicates:Files/b.bin

                Move copies to the Trash with: fil dupes <id> --yes

                """)
        #expect(!Self.files(snap).isEmpty, "a listing saves the snapshot, as fil list does")

        // Selectors: a group id and 'duplicates' choose what is offered; naming the kept copy keeps another one.
        func chosen(_ ids: [String]) throws -> [String] {
            let items = try Self.json(try dupes(ids + ["--json"]).stdout)["items"] as? [[String: Any]] ?? []
            #expect(items.allSatisfy { $0["rule"] as? String == "duplicates" && $0["outcome"] as? String == "planned" })
            return items.compactMap { $0["id"] as? String }
        }
        #expect(try chosen([aID]) == [desktop, downloads])
        #expect(try chosen(["duplicates"]) == [desktop, downloads, "duplicates:Files/b.bin"])
        #expect(try chosen([downloads, movies, downloads]) == [downloads, movies])

        let refused: [([String], String)] = [
            (["nothing"], "fil: nothing matches 'nothing'\n"),
            (["duplicates:no/such"], "fil: nothing matches 'duplicates:no/such'\n"),
            (["duplicates#0"], "fil: nothing matches 'duplicates#0'\n"),
            ([aID, movies], "fil: at least one copy has to stay: \(aID)\n"),
            (["duplicates:repo/b.bin"], "fil: duplicates:repo/b.bin cannot be moved: in a git repository\n"),
        ]
        for (ids, message) in refused {
            // --yes too: one wrong id stops the whole run, although the others could be moved.
            for args in [ids, [desktop] + ids + ["--yes"]] {
                let r = try dupes(args)
                #expect(r.status == 1 && r.stdout.isEmpty && r.stderr == message, "\(args): \(r.stdout)\(r.stderr)")
            }
        }

        // Ctrl-C in the middle of the first read.
        for args in [[], ["--json"], [desktop, "--yes"]] {
            let r = try dupes(args, env: ["FIL_TEST_FAULTS": "sigint-comparing"])
            #expect(r.status == 130 && r.stdout.isEmpty, "\(args): \(r.status) \(r.stdout)")
            #expect(r.stderr == "fil: interrupted while comparing; nothing was moved\n")
        }
        #expect(Self.files(home) == before, "nothing moved")
    }

    /// A combining mark right after the colon of the id or the slash of a folder is one `Character` with it.
    @Test func aNameThatStartsWithACombiningMarkCanBeChosen() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home", snap = root + "/snap"
        let a = Self.bytes(50 << 20, seed: 4)
        for name in ["Files/a.bin", "\u{301}a.bin"] { try Self.put(home + "/" + name, a) }
        for name in ["Files/a.bin", "\u{301}a.bin"] {
            #expect(isDuplicatesSelector("duplicates:" + name))
            let r = try cli.run(["dupes", "duplicates:" + name, "--json", "--home", home], snapshotDir: snap)
            #expect(r.status == 0, "\(r.stderr)")
            let items = try #require(try Self.json(r.stdout)["items"] as? [[String: Any]])
            #expect(items.map { $0["id"] as? String } == ["duplicates:" + name])
            #expect(items.first?["outcome"] as? String == "planned")
        }
        let clean = try cli.run(["clean", "duplicates:\u{301}a.bin", "--home", home], snapshotDir: snap)
        #expect(clean.status == 2 && clean.stderr.contains("use 'fil dupes' for duplicates"), "\(clean.stderr)")
    }

    @Test func aFailedMoveExitsThreeAndAClonedCopyStays() throws {
        let root = try ErrorHandlingTests.tempDir()
        let home = root + "/home", snap = root + "/snap"
        defer {
            chmod(home + "/Desktop", 0o755)
            try? FileManager.default.removeItem(atPath: root)
        }
        let a = Self.bytes(50 << 20, seed: 3)
        try Self.put(home + "/Movies/a.mov", a)
        try Self.put(home + "/Desktop/a.mov", a)
        #expect(clonefile(home + "/Movies/a.mov", home + "/Movies/longer.mov", 0) == 0)
        let clone = try cli.run(["dupes", "duplicates:Movies/longer.mov", "--home", home], snapshotDir: snap)
        #expect(clone.status == 1)
        #expect(clone.stderr == "fil: duplicates:Movies/longer.mov cannot be moved: shares its data\n")

        guard getuid() != 0 else { return }  // root ignores the permission bits
        // A read-only parent makes the move fail, so nothing reaches the Trash.
        #expect(chmod(home + "/Desktop", 0o555) == 0)
        // A Ctrl-C after the last read: not even tried.
        for _ in 0..<5 {
            let late = try cli.run(
                ["dupes", "duplicates", "--yes", "--home", home], snapshotDir: snap,
                env: ["FIL_TEST_FAULTS": "sigint-compared"])
            #expect(late.status == 130 && late.stdout.isEmpty, "\(late.status) \(late.stdout)")
            #expect(late.stderr == "fil: interrupted while comparing; nothing was moved\n")
        }
        // One right before the first move: nothing is tried either.
        let first = try cli.run(
            ["dupes", "duplicates", "--yes", "--home", home], snapshotDir: snap,
            env: ["FIL_TEST_FAULTS": "sigint-removing"])
        #expect(first.status == 130)
        #expect(first.stdout == "Nothing was cleaned.\nInterrupted; the remaining items were not touched.\n")
        let r = try cli.run(["dupes", "duplicates", "--yes", "--home", home], snapshotDir: snap)
        #expect(r.status == 3, "\(r.stdout)\(r.stderr)")
        #expect(r.stdout.contains("duplicates:Desktop/a.mov  failed: "), "\(r.stdout)")
        #expect(r.stdout.hasSuffix("Nothing was cleaned.\n1 item failed.\n"), "\(r.stdout)")
        #expect(FileManager.default.fileExists(atPath: home + "/Desktop/a.mov"))
    }

    @Test func noDuplicatesAndUsageErrors() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home", snap = root + "/snap"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        for ids in [[], ["duplicates"]] {
            let r = try cli.run(["dupes"] + ids + ["--home", home], snapshotDir: snap)
            #expect(r.status == 0 && r.stdout == "No duplicate files of 50 MB or more.\n", "\(r.stdout)\(r.stderr)")
        }
        let cases: [([String], String, String)] = [
            (["dupes", "--yes"], "dupes --yes needs at least one id", "dupes"),
            (["dupes", "--min"], "unknown option --min for 'fil dupes'", "dupes"),
            (["clean", "duplicates"], "use 'fil dupes' for duplicates", "clean"),
            (["clean", "logs", "duplicates:a", "--yes"], "use 'fil dupes' for duplicates", "clean"),
            (["clean", "duplicates#0123"], "use 'fil dupes' for duplicates", "clean"),
        ]
        for (args, message, command) in cases {
            let r = try cli.run(args + ["--home", home], snapshotDir: snap)
            #expect(r.status == 2 && r.stdout.isEmpty, "\(args)")
            #expect(r.stderr == "fil: \(message)\nRun 'fil help \(command)' for usage.\n", "\(args)")
        }
    }

    @Test func progressUsesTheUnitOfTheTotal() {
        #expect(humanPart(1_234_000_000, of: 3_300_000_000) == "1.2 of 3.3 GB")
        #expect(humanPart(40_000_000, of: 3_300_000_000) == "0.0 of 3.3 GB")
        #expect(humanPart(0, of: 104_857_600) == "0.0 of 104.9 MB")
        #expect(humanPart(3, of: 900) == "3 of 900 B")
    }
}
