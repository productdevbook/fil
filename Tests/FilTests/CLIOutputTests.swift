import Darwin
import Foundation
import Testing
@testable import fil

/// `list --json` keys, colour switches and the `clean` dry run versus `--yes` text. Only fixture homes are used,
/// with `FIL_SNAPSHOT_DIR` set; `--yes` is run on an info-only item, so nothing reaches the real Trash.
@Suite struct CLIOutputTests {
    let cli = ErrorHandlingTests()
    static let esc = "\u{1b}["

    func makeHome(_ root: String) throws {
        let fm = FileManager.default
        for dir in ["home/Library/Logs/foo", "home/Library/Caches/com.apple.bird", "home/.Trash/x"] {
            try fm.createDirectory(atPath: root + "/" + dir, withIntermediateDirectories: true)
            try Data(count: 2_000_000).write(to: URL(fileURLWithPath: root + "/" + dir + "/f"))
        }
    }

    /// Runs `fil` on a pseudo terminal (`script`), the only way to see the colour-on path from a test.
    func runOnTerminal(_ args: [String], snapshotDir: String, env extra: [String: String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", ErrorHandlingTests.binary.path] + args
        var env = ProcessInfo.processInfo.environment
        env["FIL_SNAPSHOT_DIR"] = snapshotDir
        env["TERM"] = "xterm-256color"
        env.removeValue(forKey: "NO_COLOR")
        env.merge(extra) { _, new in new }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func listJSONHasTheDocumentedKeys() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let r = try cli.run(["list", "--json", "--home", root + "/home"], snapshotDir: root + "/snap")
        #expect(r.status == 0, "\(r.stderr)")
        let top = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        #expect(Set(top.keys) == ["home", "candidates", "groups"])
        #expect(top["home"] as? String == root + "/home")
        let items = try #require(top["candidates"] as? [[String: Any]])
        #expect(items.count >= 3)
        for item in items {
            #expect(
                Set(item.keys) == ["id", "rule", "path", "bytes", "safety", "note", "removal", "group", "pack"],
                "\(item)")
            #expect(item["id"] is String && item["rule"] is String && item["path"] is String)
            #expect(item["bytes"] is NSNumber)
            #expect(["safe", "review", "careful"].contains(item["safety"] as? String ?? ""))
            #expect(item["note"] is String || item["note"] is NSNull)
            #expect(item["removal"] is String)
        }
        let logs = try #require(items.first { $0["id"] as? String == "logs:Library/Logs/foo" })
        #expect(logs["note"] is NSNull)
        #expect(logs["removal"] as? String == "trash")
        let trash = try #require(items.first { $0["id"] as? String == "trash:.Trash" })
        #expect(trash["removal"] as? String == "info only")
        #expect(trash["note"] is String)
        #expect(r.stdout.contains(Self.esc) == false)
    }

    @Test func nonTerminalOutputIsPlain() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        // NO_COLOR empty counts as unset; the pipe alone keeps the output plain.
        let r = try cli.run(["list", "--home", root + "/home"], snapshotDir: root + "/snap", env: ["NO_COLOR": ""])
        #expect(r.status == 0, "\(r.stderr)")
        #expect(r.stdout.contains("Cleanup candidates"))
        #expect(!r.stdout.contains(Self.esc))
    }

    @Test func colourOnATerminalUnlessSwitchedOff() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let args = ["list", "--home", root + "/home"]
        let snap = root + "/snap"
        let colored = try runOnTerminal(args, snapshotDir: snap, env: [:])
        try #require(colored.contains("Cleanup candidates"), "no output through the terminal: \(colored)")
        #expect(colored.contains(Self.esc), "control: a terminal gets colour")
        let noEnv = try runOnTerminal(args, snapshotDir: snap, env: ["NO_COLOR": "1"])
        #expect(noEnv.contains("Cleanup candidates") && !noEnv.contains(Self.esc), "NO_COLOR=1")
        let noFlag = try runOnTerminal(args + ["--no-color"], snapshotDir: snap, env: [:])
        #expect(noFlag.contains("Cleanup candidates") && !noFlag.contains(Self.esc), "--no-color")
        let dumb = try runOnTerminal(args, snapshotDir: snap, env: ["TERM": "dumb"])
        #expect(dumb.contains("Cleanup candidates") && !dumb.contains(Self.esc), "TERM=dumb")
    }

    @Test func dryRunAndYesPrintDifferentText() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let snap = root + "/snap"

        let dry = try cli.run(["clean", "trash", "--home", root + "/home"], snapshotDir: snap)
        #expect(dry.status == 0, "\(dry.stderr)")
        #expect(dry.stdout.contains("Would clean"))
        #expect(dry.stdout.contains("trash:.Trash"))
        #expect(dry.stdout.contains("info only"))
        #expect(dry.stdout.contains("Nothing to clean among the selected items."))
        #expect(dry.stdout.contains("Dry run, nothing changed; add --yes to do it."))

        let yes = try cli.run(["clean", "trash", "--home", root + "/home", "--yes"], snapshotDir: snap)
        #expect(yes.status == 0, "\(yes.stderr)")
        #expect(!yes.stdout.contains("Would clean"))
        #expect(!yes.stdout.contains("Dry run"))
        #expect(yes.stdout.contains("trash:.Trash"))
        #expect(yes.stdout.contains("nothing to do"))
        #expect(yes.stdout.contains("Nothing was cleaned."))
        let after = (try? FileManager.default.contentsOfDirectory(atPath: root + "/home/.Trash/x")) ?? []
        #expect(after == ["f"], "an info-only item is never removed")
    }

    @Test func usageErrorsExitTwo() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = root + "/snap"
        let cases: [([String], String)] = [
            (["list", "--bogus"], "fil: unknown option --bogus for 'fil list'\nRun 'fil help list' for usage.\n"),
            (
                ["clean", "logs", "--bogus"],
                "fil: unknown option --bogus for 'fil clean'\nRun 'fil help clean' for usage.\n"
            ),
            (["scan", "--top"], "fil: --top needs a value\nRun 'fil help scan' for usage.\n"),
            (["scan", "-j"], "fil: -j needs a value\nRun 'fil help scan' for usage.\n"),
            // Each command accepts only its own options (chapter 05 §1.4, #9).
            (["list", "--yes"], "fil: unknown option --yes for 'fil list'\nRun 'fil help list' for usage.\n"),
            (["list", "xyz"], "fil: unexpected argument 'xyz' for 'fil list'\nRun 'fil help list' for usage.\n"),
            (["list", "--home"], "fil: --home needs a value\nRun 'fil help list' for usage.\n"),
            (["clean", "logs", "--home"], "fil: --home needs a value\nRun 'fil help clean' for usage.\n"),
            (
                ["clean", "logs", "--porcelain"],
                "fil: unknown option --porcelain for 'fil clean'\nRun 'fil help clean' for usage.\n"
            ),
            (["scan", "--yes"], "fil: unknown option --yes for 'fil scan'\nRun 'fil help scan' for usage.\n"),
            (["scan", "--home", "x"], "fil: unknown option --home for 'fil scan'\nRun 'fil help scan' for usage.\n"),
            (
                ["scan", "--naive", "--porcelain"],
                "fil: --naive cannot be combined with --porcelain\nRun 'fil help scan' for usage.\n"
            ),
            (["doctor", "--json"], "fil: unknown option --json for 'fil doctor'\nRun 'fil help doctor' for usage.\n"),
        ]
        for (args, message) in cases {
            let r = try cli.run(args, snapshotDir: snap)
            #expect(r.status == 2, "\(args): \(r.status)")
            #expect(r.stdout.isEmpty, "\(args)")
            #expect(r.stderr == message, "\(args): \(r.stderr)")
        }
    }

    @Test func eachCommandAcceptsItsOwnOptions() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try makeHome(root)
        let snap = root + "/snap"
        let list = try cli.run(["list", "--home", root + "/home", "--timings", "--no-color"], snapshotDir: snap)
        #expect(list.status == 0, "\(list.stderr)")
        #expect(list.stderr.contains("rules total"), "\(list.stderr)")
        let clean = try cli.run(["clean", "logs", "--timings", "--home", root + "/home"], snapshotDir: snap)
        #expect(clean.status == 0, "\(clean.stderr)")
        #expect(clean.stdout.contains("Would clean"))
        for command in ["list", "clean"] {
            let help = try cli.run(["help", command], snapshotDir: snap)
            #expect(help.stdout.contains("--timings    phase and rule timings on stderr"), "\(command)")
        }
    }

    @Test func numbersAndDirectoryCountAreValidated() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = root + "/snap"
        let hint = "\nRun 'fil help scan' for usage.\n"
        let jMessage = { (v: String) in "fil: -j needs a whole number from 1 to 64, got '\(v)'" + hint }
        let topMessage = { (v: String) in "fil: --top needs a whole number of 0 or more, got '\(v)'" + hint }
        let cases: [([String], String)] = [
            (["-j", "abc", "--top", "x"], jMessage("abc")),
            (["-j", "0"], jMessage("0")),
            (["-j", "65"], jMessage("65")),
            (["-j", "-1"], jMessage("-1")),
            (["-j", "+4"], jMessage("+4")),
            (["-j", ""], jMessage("")),
            (["-j", "99999999999999999999"], jMessage("99999999999999999999")),
            (["--top", "x"], topMessage("x")),
            (["--top", "-1"], topMessage("-1")),
            (["--top", "1.5"], topMessage("1.5")),
            ([root, root], "fil: more than one directory given" + hint),
        ]
        for (args, message) in cases {
            let r = try cli.run(["scan"] + args + ["--porcelain"], snapshotDir: snap)
            #expect(r.status == 2, "\(args): \(r.status)")
            #expect(r.stdout.isEmpty, "\(args)")
            #expect(r.stderr == message, "\(args): \(r.stderr)")
        }
        // A rejected -j 0 never reaches the scan, so no snapshot is written.
        #expect(!FileManager.default.fileExists(atPath: snap), "-j 0 wrote a snapshot")
        try FileManager.default.createDirectory(atPath: root + "/d", withIntermediateDirectories: true)
        for args in [["-j", "1", "--top", "0"], ["-j", "64", "--top", "015"]] {
            let r = try cli.run(["scan", root + "/d"] + args, snapshotDir: snap)
            #expect(r.status == 0, "\(args): \(r.stderr)")
        }
    }

    @Test func doubleDashEndsOptions() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = root + "/snap"
        let weird = root + "/-weird-dir"
        try FileManager.default.createDirectory(atPath: weird, withIntermediateDirectories: true)
        try Data(count: 10).write(to: URL(fileURLWithPath: weird + "/f"))
        let r = try cli.run(["scan", "--porcelain", "--", "-weird-dir"], snapshotDir: snap, cwd: root)
        #expect(r.status == 0, "\(r.stderr)")
        #expect(r.stdout.contains(" files=1 "), "\(r.stdout)")
        // Without `--` the name is an option; after it, even --help is a directory name.
        let bare = try cli.run(["scan", "-weird-dir"], snapshotDir: snap, cwd: root)
        #expect(bare.status == 2)
        let help = try cli.run(["scan", "--", "--help"], snapshotDir: snap, cwd: root)
        #expect(help.status == 1, "\(help.stdout)")
        #expect(help.stderr == "fil: --help: No such file or directory\n")
        // Options before `--` still count; a selector after it reaches clean as an operand.
        try makeHome(root)
        let clean = try cli.run(["clean", "--home", root + "/home", "--", "-x"], snapshotDir: snap)
        #expect(clean.status == 1, "\(clean.stderr)")
        #expect(clean.stderr == "fil: nothing matches '-x'\n", "\(clean.stderr)")
        let list = try cli.run(["list", "--", "--json"], snapshotDir: snap)
        #expect(list.status == 2)
        #expect(list.stderr.hasPrefix("fil: unexpected argument '--json' for 'fil list'\n"))
    }

    @Test func eachExitStatusIsDistinct() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer {
            chmod(root + "/home/Library/Logs", 0o755)
            try? FileManager.default.removeItem(atPath: root)
        }
        try makeHome(root)
        let snap = root + "/snap"
        let home = ["--home", root + "/home"]
        // 0 success, 1 error (depends on the disk), 2 usage error (depends only on the command line).
        #expect(try cli.run(["clean", "logs"] + home, snapshotDir: snap).status == 0)
        let none = try cli.run(["clean", "no-such-rule"] + home, snapshotDir: snap)
        #expect(none.status == 1)
        #expect(none.stderr == "fil: nothing matches 'no-such-rule'\n")
        let bare = try cli.run(["clean"] + home, snapshotDir: snap)
        #expect(bare.status == 2)
        #expect(
            bare.stderr == "fil: clean needs at least one candidate id or rule id\nRun 'fil help clean' for usage.\n")
        // 3: a --yes run where an item fails. A read-only parent makes the move fail, so nothing reaches the Trash.
        guard getuid() != 0 else { return }  // root ignores the permission bits
        #expect(chmod(root + "/home/Library/Logs", 0o555) == 0)
        let failed = try cli.run(["clean", "logs", "trash", "--yes"] + home, snapshotDir: snap)
        #expect(failed.status == 3, "\(failed.stdout)\(failed.stderr)")
        #expect(failed.stdout.contains("failed: "), "\(failed.stdout)")
        #expect(failed.stdout.hasSuffix("\n1 item failed.\n"), "\(failed.stdout)")
        #expect(FileManager.default.fileExists(atPath: root + "/home/Library/Logs/foo/f"))
    }

    @Test func everyHelpEndsWithItsExitStatus() throws {
        let root = try ErrorHandlingTests.tempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let expected = [
            "scan": "Exit status: 0 success, 1 error (DIR missing or not a directory), 2 usage error, 130 interrupted.",
            "doctor": "Exit status: 0 granted, 1 missing or unknown, 2 usage error.",
            "list": "Exit status: 0 success, 1 error, 2 usage error, 130 interrupted.",
            "clean":
                "Exit status: 0 success, 1 error (nothing matches), 2 usage error, 3 one or more items failed, 130 interrupted.",
            "dupes":
                "Exit status: 0 success, 1 error (nothing matches, or no copy would stay), 2 usage error, 3 one or more items failed,\n130 interrupted.",
            "rules":
                "Exit status: 0 success, 1 lint errors (or a file that cannot be read), 2 usage error, 130 interrupted.",
        ]
        for (command, line) in expected {
            let r = try cli.run([command, "--help"], snapshotDir: root)
            #expect(r.status == 0)
            #expect(r.stdout.hasSuffix("\n\n" + line + "\n"), "\(command): \(r.stdout)")
        }
        let main = try cli.run(["--help"], snapshotDir: root)
        #expect(
            main.stdout.contains(
                "Exit status:\n  0  success\n  1  error (doctor: Full Disk Access missing or unknown; rules lint: errors found)\n"
                    + "  2  usage error\n  3  clean --yes, dupes --yes: one or more items failed\n  130  interrupted (Ctrl-C)\n"
            ))
        #expect(main.stdout.contains("--version, -V"))
    }
}
