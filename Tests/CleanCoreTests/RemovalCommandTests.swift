@testable import CleanCore
import Foundation
import Testing
import TestSupport

// Removal commands run through the CommandRunner with a timeout (chapter 04 §7.3, #14). The "hanging tool" is a
// shell script that writes its pid to a marker file and then sleeps (see RealProcessSupport.swift); the timeout is
// injected so the tests take about a second. Readiness and "the process is gone" come from the marker and the pid,
// never from `pgrep` or a fixed wait, so a starved runner only makes the tests slower, not wrong.

private func command(_ id: String, _ argv: [String], home: String) -> Candidate {
    Candidate(id: id, ruleId: "r", path: home + "/" + id, bytes: 1, safety: .safe, removal: .command(argv: argv))
}

/// A Trasher that cancels the task it runs in right after the `after`-th move (Ctrl-C between two items).
final class CancellingTrasher: Trasher, @unchecked Sendable {
    let inner: FakeTrasher
    let after: Int
    private let lock = NSLock()
    private var count = 0
    init(inner: FakeTrasher, after: Int) { self.inner = inner; self.after = after }

    func trash(_ url: URL) throws -> URL? {
        let r = try inner.trash(url)
        let n = lock.withLock {
            count += 1; return count
        }
        if n == after { withUnsafeCurrentTask { $0?.cancel() } }
        return r
    }
}

@Suite("Removal commands")
struct RemovalCommandTests {
    @Test("a hanging removal command fails as timedOut, is killed, and the next item still runs")
    func hangingCommandTimesOut() async throws {
        try await Fixture.withAsync { f in
            let marker = f.path("pid")
            let hang = command("hang", markerScript(marker), home: f.root)
            let next = command("next", ["/usr/bin/true"], home: f.root)
            let clock = ContinuousClock()
            let start = clock.now
            let results = await Cleanup.execute([hang, next], home: f.root, removalTimeout: .seconds(1))
            let elapsed = clock.now - start
            // Not early, and back long before the child's own 120 s: the runner did not wait for it.
            #expect(elapsed >= .seconds(1))
            #expect(elapsed < .seconds(60))
            guard case .failed(let why) = results[0].1 else { Issue.record("expected a failure"); return }
            #expect(why == .timedOut(seconds: 1))
            #expect(why.description == "timed out after 1 s; the command was stopped")
            guard case .commandRan = results[1].1 else { Issue.record("the next item did not run"); return }
            let pid = try #require(await awaitPid(marker, deadline: .seconds(1)))
            #expect(await processGone(pid), "the hung process \(pid) is still running")
        }
    }

    @Test("a failed removal command reports the tool name and the reason")
    func failureMessage() async throws {
        try await Fixture.withAsync { f in
            let results = await Cleanup.execute([command("bad", ["/usr/bin/false"], home: f.root)], home: f.root)
            guard case .failed(let why) = results[0].1, case .commandFailed(let tool, let reason) = why else {
                Issue.record("expected a failure"); return
            }
            #expect(tool == "false" && !reason.isEmpty)
            #expect(why.description == "false failed: \(reason)")
        }
    }

    /// Blocks its second command until `release` was called.
    private final class GatedRunner: CommandRunner, @unchecked Sendable {
        private let gate: AsyncStream<Void>
        private let open: AsyncStream<Void>.Continuation
        private let lock = NSLock()
        private var seen: [[String: String?]] = []
        init() { (gate, open) = AsyncStream.makeStream(of: Void.self) }

        func release() { open.finish() }
        var environments: [[String: String?]] { lock.withLock { seen } }

        func run(_ argv: [String], timeout: Duration) async -> CommandResult { .success("") }
        func run(_ argv: [String], timeout: Duration, environment: [String: String?]) async -> CommandResult {
            let n = lock.withLock {
                seen.append(environment); return seen.count
            }
            if n == 2 { for await _ in gate {} }
            return .success("")
        }
    }

    @Test("each result is reported when it is known, before the next item ends, in order and once")
    func reportsEachResult() async throws {
        try await Fixture.withAsync { f in
            let items = [
                command("a", ["/fake/tool", "a"], home: f.root), command("b", ["/fake/tool", "b"], home: f.root),
                command("c", ["/fake/tool", "a"], home: f.root),
                Candidate(id: "gone", ruleId: "r", path: f.path("gone"), bytes: 1, safety: .safe),
            ]
            let runner = GatedRunner()
            let (stream, sink) = AsyncStream.makeStream(of: String.self)
            let home = f.root
            let work = Task {
                await Cleanup.executeReporting(
                    items, home: home, trasher: FakeTrasher(trashDir: home + "/t"), runner: runner
                ) { c, outcome in sink.yield("\(c.id) \(outcome)") }
            }
            var arrived = stream.makeAsyncIterator()
            // The second command hangs, and the first result is already here.
            #expect(await arrived.next() == "a commandRan")
            runner.release()
            let (results, stopped) = await work.value
            sink.finish()
            var rest: [String] = []
            while let line = await arrived.next() { rest.append(line) }
            #expect(rest.count == 3 && !stopped)
            #expect(["a commandRan"] + rest == results.map { "\($0.0.id) \($0.1)" })
            #expect(results.map(\.0.id) == ["a", "b", "c", "gone"])
            // A builder chosen by the environment or by `docker buildx use` must not redirect `docker builder prune`.
            #expect(runner.environments.count == 2)
            #expect(runner.environments.allSatisfy { $0["BUILDX_BUILDER"] == .some("default") })
        }
    }

    @Test("removal commands go through the injected runner with the removal timeout")
    func usesRunner() async throws {
        try await Fixture.withAsync { f in
            let runner = FakeRunner(["/fake/tool prune": .success("")])
            let results = await Cleanup.execute(
                [command("a", ["/fake/tool", "prune"], home: f.root)], home: f.root,
                runner: runner, removalTimeout: .seconds(7))
            guard case .commandRan = results[0].1 else { Issue.record("expected commandRan"); return }
            #expect(runner.calls == ["/fake/tool prune"])
        }
    }

    @Test("cancelling the task stops the running command and the later items")
    func cancellationStopsCommand() async throws {
        try await Fixture.withAsync { f in
            let marker = f.path("pid")
            let hang = command("hang", markerScript(marker), home: f.root)
            let next = command("next", ["/usr/bin/true"], home: f.root)
            let home = f.root
            let work = Task { await Cleanup.execute([hang, next], home: home) }
            let pid = try #require(await awaitPid(marker), "the command did not start")
            work.cancel()
            let results = await work.value
            #expect(results.count == 1)
            guard case .failed = results[0].1 else { Issue.record("expected a failure"); return }
            #expect(await processGone(pid), "the command is still running after cancel")
        }
    }

    @Test("a helper that ignores SIGTERM does not survive the stop")
    func helperIgnoringTermIsKilled() async throws {
        // The leader dies on SIGTERM; the helper keeps running (and keeps the pipes open) unless the group is killed.
        // The marker holds the helper's pid (`$!`), written once the helper is started.
        try await Fixture.withAsync { f in
            let marker = f.path("pid")
            let script =
                "(trap '' TERM; exec /bin/sleep 120) & echo $! > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"; wait"
            let runner = SystemCommandRunner(gracePeriod: .seconds(1))
            // Stopped once the helper exists. Cancelling takes the same path as the timeout (the race is cancelled,
            // the child torn down), without guessing how long a spawn takes; the long timeout is only a backstop.
            let run = Task { await runner.run(["/bin/sh", "-c", script, "sh", marker], timeout: .seconds(120)) }
            let pid = try #require(await awaitPid(marker), "the helper did not start")
            run.cancel()
            #expect(await run.value == .timedOut)
            #expect(await processGone(pid), "the helper survived")
        }
    }

    @Test("Ctrl-C between trash items: nothing after the cancelled item is moved")
    func cancelStopsTrashItems() async throws {
        let f = try Fixture(label: "home"), outside = try Fixture(label: "outside"), trash = try Fixture(label: "trash")
        defer { f.remove(); outside.remove(); trash.remove() }
        try makeHome(f, outside: outside)
        let scan = try await scanCandidates(f)
        let items = scan.candidates.filter {
            if case .trash = $0.removal { return $0.safety != .careful } else { return false }
        }
        #expect(items.count >= 3)
        let three = Array(items.prefix(3))
        let trasher = CancellingTrasher(inner: FakeTrasher(trashDir: trash.path("t")), after: 1)
        let home = scan.home
        let work = Task { await Cleanup.executeReporting(three, home: home, trasher: trasher) }
        let (results, stopped) = await work.value
        #expect(results.count == 1)
        #expect(stopped)
        #expect(trasher.inner.movedItems.count == 1)
        for c in three.dropFirst() { #expect(FileManager.default.fileExists(atPath: c.path), "\(c.id) was moved") }
    }

    @Test("a cancellation after the last item is not 'stopped early'")
    func cancelAfterLastItem() async throws {
        let f = try Fixture(label: "home"), outside = try Fixture(label: "outside"), trash = try Fixture(label: "trash")
        defer { f.remove(); outside.remove(); trash.remove() }
        try makeHome(f, outside: outside)
        let scan = try await scanCandidates(f)
        let one = Array(
            scan.candidates.filter {
                if case .trash = $0.removal { return $0.safety != .careful } else { return false }
            }.prefix(1))
        let trasher = CancellingTrasher(inner: FakeTrasher(trashDir: trash.path("t")), after: 1)
        let home = scan.home
        let work = Task { await Cleanup.executeReporting(one, home: home, trasher: trasher) }
        let (results, stopped) = await work.value
        #expect(results.count == 1)
        #expect(!stopped)
    }

    @Test("a tool that traps SIGTERM and exits with its own status is still a timeout")
    func trappedTermTimesOut() async throws {
        for (status, sleepFor) in [(3, "21.111"), (0, "21.222")] {
            let runner = SystemCommandRunner(gracePeriod: .seconds(1))
            let r = await runner.run(
                ["/bin/sh", "-c", "trap 'exit \(status)' TERM; /bin/sleep \(sleepFor)"],
                timeout: .milliseconds(400))
            #expect(r == .timedOut, "exit \(status) after TERM")
        }
    }

    @Test("a tool that traps SIGTERM and exits with its own status is still an interruption")
    func trappedTermIsInterrupted() async throws {
        for status in [3, 0] {
            try await Fixture.withAsync { f in
                // The marker is written after the trap is set, so the cancel always meets the trap.
                let marker = f.path("pid")
                let item = command(
                    "trap",
                    markerScript(marker, before: "trap 'exit \(status)' TERM", body: "/bin/sleep 120"),
                    home: f.root)
                let home = f.root
                let work = Task { await Cleanup.executeReporting([item], home: home) }
                let pid = try #require(await awaitPid(marker), "the command did not start")
                work.cancel()
                let (results, stopped) = await work.value
                #expect(stopped, "exit \(status) after TERM")
                guard case .failed(let why) = results[0].1 else {
                    Issue.record("exit \(status): expected a failure"); return
                }
                #expect(why == .interrupted)
                #expect(why.description == "interrupted; the command was stopped")
                #expect(await processGone(pid), "the shell is still running")
            }
        }
    }
}
