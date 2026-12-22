@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-075 (chapter 04 §12.6): `project-artifacts` by ecosystem markers, git-tracked folders out, stale projects
// first. Fixtures only; git is a fake runner except in the one test that makes a real repository inside the
// fixture.

/// Answers every `git` call with `answer(argv)` and records the argv and environment.
final class GitRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[String]] = []
    private var envs: [[String: String?]] = []
    private let answer: @Sendable ([String]) -> CommandResult

    init(_ answer: @escaping @Sendable ([String]) -> CommandResult) { self.answer = answer }

    var calls: [[String]] { lock.withLock { log } }
    var environments: [[String: String?]] { lock.withLock { envs } }

    func run(_ argv: [String], timeout: Duration) async -> CommandResult {
        await run(argv, timeout: timeout, environment: [:])
    }

    func run(_ argv: [String], timeout: Duration, environment: [String: String?]) async -> CommandResult {
        lock.withLock {
            log.append(argv); envs.append(environment)
        }
        return answer(argv)
    }
}

private func environment(_ f: Fixture, runner: any CommandRunner, git: String? = "/fake/bin/git") -> ToolEnvironment {
    ToolEnvironment(
        home: f.root, runner: runner, locate: { $0 == "git" ? git : nil }, timeout: .seconds(3))
}

private func artifacts(_ scan: Cleanup.Scan) -> [Candidate] {
    scan.candidates.filter { $0.ruleId == "project-artifacts" }
}

private func runTool(_ tool: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

private func age(_ path: String, days: Int) {
    let t = Date().timeIntervalSince1970 - Double(days) * 86_400
    var times = [timeval(tv_sec: Int(t), tv_usec: 0), timeval(tv_sec: Int(t), tv_usec: 0)]
    utimes(path, &times)
}

@Suite("project-artifacts by ecosystem")
struct ProjectEcosystemTests {
    /// (marker files of the project folder, artifact folder, extra: a file inside the artifact folder)
    static let positives: [(String, [String], String)] = [
        ("npm", ["package.json"], "node_modules"),
        ("next", ["package.json", "next.config.mjs"], ".next"),
        ("nuxt", ["nuxt.config.ts"], ".nuxt"),
        ("nuxt-output", ["nuxt.config.ts"], ".output"),
        ("svelte", ["svelte.config.js"], ".svelte-kit"),
        ("turbo", ["package.json"], ".turbo"),
        ("parcel", ["package.json"], ".parcel-cache"),
        ("angular", ["angular.json"], ".angular"),
        ("cargo", ["Cargo.toml"], "target"),
        ("maven", ["pom.xml"], "target"),
        ("gradle", ["build.gradle"], "build"),
        ("gradle-kts", ["settings.gradle.kts"], ".gradle"),
        ("flutter", ["pubspec.yaml"], "build"),
        ("dart", ["pubspec.yaml"], ".dart_tool"),
        ("pods", ["Podfile"], "Pods"),
        ("swiftpm", ["Package.swift"], ".build"),
        ("xcode", ["App.xcodeproj/project.pbxproj"], "DerivedData"),
        ("xcode-build", ["App.xcworkspace/contents"], "build"),
        ("pycache", [], "__pycache__"),
    ]

    @Test("each ecosystem row matches with its marker")
    func withMarker() async throws {
        try await Fixture.withAsync("home") { f in
            for (name, markers, folder) in Self.positives {
                for m in markers { try f.mk("\(name)/\(m)", bytes: 10) }
                try f.mk("\(name)/\(folder)/f", bytes: 2 << 20)
            }
            let scan = try await scanCandidates(f)
            let ids = Set(artifacts(scan).map(\.id))
            #expect(ids == Set(Self.positives.map { "project-artifacts:\($0.0)/\($0.2)" }))
            #expect(artifacts(scan).allSatisfy { $0.safety == .review && $0.removal == .trash })
        }
    }

    @Test("without the marker (or with another ecosystem's) nothing matches")
    func withoutMarker() async throws {
        try await Fixture.withAsync("home") { f in
            for (name, _, folder) in Self.positives where folder != "__pycache__" {
                try f.mk("\(name)/other.txt", bytes: 10)
                try f.mk("\(name)/\(folder)/f", bytes: 2 << 20)
            }
            // A marker of another ecosystem does not make `target` or `build` an artifact.
            try f.mk("wrong/package.json", bytes: 10)
            try f.mk("wrong/target/f", bytes: 2 << 20)
            try f.mk("wrong/build/f", bytes: 2 << 20)
            try f.mk("wrong/next/package.json", bytes: 10)
            try f.mk("wrong/next/.next/f", bytes: 2 << 20)  // next.config.* missing
            try f.mk("venv/venv/lib/f", bytes: 2 << 20)  // no pyvenv.cfg inside
            try f.mk("venv/.venv/pyvenv.cfg", bytes: 10)  // with one: matches
            try f.mk("venv/.venv/lib/f", bytes: 2 << 20)
            // `~/.gradle` itself, even with a gradle file in home; Library; inside a match; the Trash.
            try f.mk("build.gradle", bytes: 10)
            try f.mk(".gradle/caches/f", bytes: 2 << 20)
            try f.mk("Library/proj/package.json", bytes: 10)
            try f.mk("Library/proj/node_modules/f", bytes: 2 << 20)
            try f.mk("app/package.json", bytes: 10)
            try f.mk("app/node_modules/dep/package.json", bytes: 10)
            try f.mk("app/node_modules/dep/node_modules/f", bytes: 2 << 20)
            try f.mk(".Trash/p/package.json", bytes: 10)
            try f.mk(".Trash/p/node_modules/f", bytes: 2 << 20)
            let scan = try await scanCandidates(f)
            #expect(
                Set(artifacts(scan).map(\.id)) == [
                    "project-artifacts:app/node_modules", "project-artifacts:venv/.venv",
                ])
        }
    }

    @Test("stalest project first, with the days since its sources changed")
    func staleness() async throws {
        try await Fixture.withAsync("home") { f in
            // Same ecosystem; the stale project's artifact is the smaller one.
            try f.mk("old/package.json", bytes: 10)
            try f.mk("old/src/index.js", bytes: 10)
            try f.mk("old/node_modules/f", bytes: 2 << 20)
            try f.mk("new/package.json", bytes: 10)
            try f.mk("new/node_modules/f", bytes: 6 << 20)
            try f.mk("mid/package.json", bytes: 10)
            try f.mk("mid/node_modules/f", bytes: 4 << 20)
            for p in ["old/package.json", "old/src/index.js", "old"] { age(f.path(p), days: 400) }
            for p in ["mid/package.json", "mid"] { age(f.path(p), days: 30) }
            // The artifact folder and `.git` are newer than the sources and do not count.
            try f.mk("old/.git/HEAD", bytes: 10)
            let scan = try await scanWithTools(f, environment(f, runner: GitRunner { _ in .success("") }))
            let list = artifacts(scan)
            #expect(
                list.map(\.id) == [
                    "project-artifacts:old/node_modules", "project-artifacts:mid/node_modules",
                    "project-artifacts:new/node_modules",
                ])
            #expect(list[0].note?.description == "node_modules, project untouched 400 days")
            #expect(list[1].note?.description == "node_modules, project untouched 30 days")
            #expect(list[2].note?.description == "node_modules, project untouched 0 days")
        }
    }
}

@Suite("project-artifacts and git")
struct ProjectGitTests {
    /// A repository `repo` with two projects; `tracked` is the answer of `git ls-files` (paths relative to repo).
    func fixture(_ f: Fixture) throws {
        try f.mkdir("repo/.git")
        try f.mk("repo/.git/HEAD", bytes: 10)
        try f.mk("repo/a/package.json", bytes: 10)
        try f.mk("repo/a/node_modules/f", bytes: 2 << 20)
        try f.mk("repo/b/package.json", bytes: 10)
        try f.mk("repo/b/node_modules/f", bytes: 3 << 20)
        try f.mk("free/package.json", bytes: 10)  // no repository above
        try f.mk("free/node_modules/f", bytes: 4 << 20)
    }

    @Test("a folder with a tracked file is dropped; the query is argv, quiet environment, relative paths")
    func trackedDropped() async throws {
        try await Fixture.withAsync("home") { f in
            try fixture(f)
            let runner = GitRunner { _ in .success("a/node_modules/dep/index.js\0") }
            let scan = try await scanWithTools(f, environment(f, runner: runner))
            #expect(
                Set(artifacts(scan).map(\.id)) == [
                    "project-artifacts:repo/b/node_modules", "project-artifacts:free/node_modules",
                ])
            #expect(runner.calls.count == 1)  // one query for the repository; `free` needs none
            let argv = try #require(runner.calls.first)
            #expect(
                Array(argv.prefix(7)) == ["/fake/bin/git", "-C", f.root + "/repo", "ls-files", "-z", "--cached", "--"])
            #expect(
                Set(argv.dropFirst(7)) == [":(icase,literal)a/node_modules", ":(icase,literal)b/node_modules"])
            let env = try #require(runner.environments.first)
            #expect(env["GIT_OPTIONAL_LOCKS"] == .some("0"))
            for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_LITERAL_PATHSPECS"] {
                #expect(env[key] == .some(nil))
            }
            #expect(scan.skippedCommands.allSatisfy { !$0.contains("git") })
        }
    }

    @Test("git failing or timing out drops that repository's matches, with a line; others stay")
    func failSafe() async throws {
        try await Fixture.withAsync("home") { f in
            try fixture(f)
            let failed = try await scanWithTools(
                f, environment(f, runner: GitRunner { _ in .failed("exit 128: dubious ownership") }))
            #expect(artifacts(failed).map(\.id) == ["project-artifacts:free/node_modules"])
            #expect(
                failed.skippedCommands.contains(
                    "git ls-files in ~/repo: exit 128: dubious ownership; its build folders are not listed"))
            let slow = try await scanWithTools(f, environment(f, runner: GitRunner { _ in .timedOut }))
            #expect(artifacts(slow).map(\.id) == ["project-artifacts:free/node_modules"])
            #expect(slow.skippedCommands.contains { $0.hasPrefix("git ls-files in ~/repo: timed out after 3 s") })
            let missing = try await scanWithTools(f, environment(f, runner: GitRunner { _ in .success("") }, git: nil))
            #expect(artifacts(missing).map(\.id) == ["project-artifacts:free/node_modules"])
            #expect(missing.skippedCommands.contains { $0.hasPrefix("git not found") })
        }
    }

    @Test("a match outside any repository needs no git, with or without it; no tools: repositories not listed")
    func noRepository() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("free/package.json", bytes: 10)
            try f.mk("free/node_modules/f", bytes: 2 << 20)
            let runner = GitRunner { _ in .failed("never") }
            let scan = try await scanWithTools(f, environment(f, runner: runner, git: nil))
            #expect(artifacts(scan).map(\.id) == ["project-artifacts:free/node_modules"])
            #expect(runner.calls.isEmpty)
            #expect(scan.skippedCommands.allSatisfy { !$0.contains("git") })
            // `--home` that is not the real home: no tools, so a repository's matches are not listed.
            try f.mkdir("free/.git")
            let plain = try await scanCandidates(f)
            #expect(artifacts(plain).isEmpty)
        }
    }

    @Test("a .git file (worktree or submodule) makes its folder the repository; many matches are batched")
    func gitFileAndBatches() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("repo/.git", bytes: 10)  // a file
            for i in 0..<250 {
                try f.mk("repo/p\(i)/package.json", bytes: 10)
                try f.mk("repo/p\(i)/node_modules/f", bytes: 2 << 20)
            }
            let runner = GitRunner { _ in .success("") }
            let scan = try await scanWithTools(f, environment(f, runner: runner))
            #expect(artifacts(scan).count == 250)
            #expect(runner.calls.map { $0.count - 7 }.sorted() == [50, 200])
        }
    }

    @Test("a build folder that is itself a repository or a worktree is not listed")
    func ownRepository() async throws {
        try await Fixture.withAsync("home") { f in
            for project in ["repo/site", "repo/plain", "alone"] {
                try f.mk("\(project)/build.gradle", bytes: 10)
                try f.mk("\(project)/build/x", bytes: 2 << 20)
            }
            try f.mkdir("repo/.git")
            try f.mk("repo/site/build/.git", bytes: 20)
            try f.mkdir("alone/build/.git")
            let scan = try await scanWithTools(f, environment(f, runner: GitRunner { _ in .success("") }))
            #expect(scan.candidates.map(\.id) == ["project-artifacts:repo/plain/build"])
        }
    }

    @Test("a real repository: the tracked node_modules is dropped, the ignored one is listed")
    func realGit() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git"),
            runTool("/usr/bin/git", ["--version"]) == 0
        else { return }
        try await Fixture.withAsync("home") { f in
            try f.mk("repo/tracked/package.json", bytes: 10)
            try f.mk("repo/tracked/node_modules/f", bytes: 2 << 20)
            try f.mk("repo/ignored/package.json", bytes: 10)
            try f.mk("repo/ignored/node_modules/f", bytes: 3 << 20)
            try Data("ignored/node_modules\n".utf8).write(to: URL(fileURLWithPath: f.path("repo/.gitignore")))
            let git = ["-C", f.path("repo")]
            #expect(runTool("/usr/bin/git", git + ["init", "-q"]) == 0)
            #expect(
                runTool(
                    "/usr/bin/git",
                    git + ["add", "-f", "tracked/node_modules/f", "tracked/package.json", "ignored/package.json"]) == 0)
            let env = ToolEnvironment(
                home: f.root, runner: SystemCommandRunner(workingDirectory: f.root),
                locate: { $0 == "git" ? "/usr/bin/git" : nil }, timeout: .seconds(10))
            let scan = try await scanWithTools(f, env)
            #expect(artifacts(scan).map(\.id) == ["project-artifacts:repo/ignored/node_modules"])
        }
    }

    @Test("a real repository: a tracked folder stays out after a rename of only the letter case, whatever its name")
    func caseOnlyRename() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git"),
            runTool("/usr/bin/git", ["--version"]) == 0
        else { return }
        try await Fixture.withAsync("home") { f in
            let git = ["-C", f.path("repo")]
            // Plain, pathspec magic taken literally, and letters git does not fold.
            let names = [("src", "Src"), ("b[1]*", "B[1]*"), ("\u{f6}dev", "\u{d6}dev")]
            for (old, _) in names {
                try f.mk("repo/\(old)/build.gradle", bytes: 10)
                try f.mk("repo/\(old)/build/tool.bin", bytes: 3 << 20)
            }
            #expect(runTool("/usr/bin/git", git + ["init", "-q"]) == 0)
            #expect(runTool("/usr/bin/git", git + ["add", "-f", "."]) == 0)
            // Not tracked, and a name the patterns above must not swallow.
            try f.mk("repo/b1x/build.gradle", bytes: 10)
            try f.mk("repo/b1x/build/tool.bin", bytes: 3 << 20)
            let env = ToolEnvironment(
                home: f.root, runner: SystemCommandRunner(workingDirectory: f.root),
                locate: { $0 == "git" ? "/usr/bin/git" : nil }, timeout: .seconds(10))
            #expect(artifacts(try await scanWithTools(f, env)).map(\.id) == ["project-artifacts:repo/b1x/build"])
            for (old, new) in names { try f.rename("repo/\(old)", to: "repo/\(new)") }
            #expect(artifacts(try await scanWithTools(f, env)).map(\.id) == ["project-artifacts:repo/b1x/build"])
        }
    }
}
