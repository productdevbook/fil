import CleanCore
import Foundation
import ScanCore

// fil list [--home DIR] [--json] [--expand] [--timings] [--no-color]
// fil clean <candidate-id|rule-id>... [--home DIR] [--yes] [--json] [--timings] [--no-color]
func runCleanup(_ command: String, _ arguments: [String]) async throws {
    var args = CommandLineWords(arguments)
    var givenHome = NSHomeDirectory()
    var json = false
    var yes = false
    var timings = false
    var noColor = false
    var expand = false
    var selectors: [String] = []
    let isList = command == "list"
    while let word = args.next() {
        switch word {
        case .option("--home"): givenHome = args.value(for: "--home")
        case .option("--timings"): timings = true
        case .option("--no-color"): noColor = true
        case .option("--json"): json = true
        case .option("--expand") where isList: expand = true
        case .option("--yes") where !isList: yes = true
        case .option(let a): unknownOption(a, command)
        case .operand(let a) where isList: usageError("unexpected argument '\(a)' for 'fil list'")
        case .operand(let a): selectors.append(a)
        }
    }
    if !isList && selectors.isEmpty { usageError("clean needs at least one candidate id or rule id") }
    if selectors.contains(where: isDuplicatesSelector) { usageError("use 'fil dupes' for duplicates") }

    UI.setup(noColor: noColor)
    let home = try resolveDirectory(givenHome)
    // A dry run writes nothing: no snapshot, no tool-paths.json (chapter 05 §6.2, #13).
    let dryRun = command == "clean" && !yes
    let loaded = try await loadHome(home, timings: timings, writes: !dryRun)
    let (clock, start) = (loaded.clock, loaded.start)
    func phase(_ name: String, _ since: ContinuousClock.Instant, _ extra: String = "") {
        loaded.phase(name, since, extra)
    }
    let t = clock.now
    let scan = await Cleanup.scan(home: home, tree: loaded.tree, simulators: loaded.tools)
    phase("rules total", t)
    if timings {
        for r in scan.ruleTimes {
            FileHandle.standardError.write(
                Data(
                    String(
                        format: "    %@ %.1f ms\n", r.rule.padding(toLength: 24, withPad: " ", startingAt: 0),
                        r.seconds * 1000
                    ).utf8))
        }
    }
    let elapsed = clock.now - start
    phase("total", start)

    if command == "list" {
        if json {
            let groups: [[String: Any]] = Cleanup.grouped(scan.candidates).compactMap { entry in
                guard let g = entry.group else { return nil }
                return [
                    "id": g.id, "rule": "project-artifacts", "label": g.label, "kind": g.kind.rawValue,
                    "root": g.root, "bytes": entry.members.reduce(Int64(0)) { $0 + $1.bytes },
                    "count": entry.members.count, "daysSinceChange": g.daysSinceChange,
                ]
            }
            try printJSON(["home": scan.home, "candidates": scan.candidates.map(candidateJSON), "groups": groups])
            return
        }
        print(UI.bold("Cleanup candidates") + "  " + UI.tilde(scan.home))
        for rule in Rules.all {
            let lines = sectionLines(
                rule.id, title: rule.title, explanation: rule.explanation, pack: rule.pack, scan.candidates,
                expand: expand)
            for line in lines { print(line) }
        }
        for s in scan.skippedCommands { print("\n" + UI.yellow("Skipped: \(s)")) }
        let total = scan.candidates.filter { $0.removal.isInfoOnly == false }.reduce(Int64(0)) { $0 + $1.bytes }
        print("\n" + UI.bold("Total removable  \(human(total))") + UI.dim("  (\(humanDuration(elapsed)))"))
        print(listFooter)
        return
    }

    // clean
    let resolution: Cleanup.Resolution
    do { resolution = try Cleanup.resolve(selectors, in: scan.candidates) } catch { fail("\(error)") }
    try await cleanChosen(resolution.chosen, leftOut: resolution.leftOut, home: scan.home, yes: yes, json: json)
}

/// The second half of `fil clean` and `fil dupes <id>...`: prints what would be done, or does it and prints that
/// (chapter 05 §6.2-6.4). Exits 3 when an item failed and 130 after a Ctrl-C.
func cleanChosen(_ chosen: [Candidate], leftOut: [Candidate], home: String, yes: Bool, json: Bool) async throws {
    if !yes {
        if json {
            try printJSON(cleanJSON(home: home, dryRun: true, chosen.map { ($0, nil) }, leftOut: leftOut))
        } else {
            for line in dryRunLines(chosen, leftOut: leftOut, home: home) { print(line) }
        }
        return
    }
    // Ctrl-C: the removal commands run in their own session and no longer get the terminal's SIGINT, so cancel
    // the execute task; that stops the running command (SIGTERM, then SIGKILL).
    // The handler is installed before the task exists, so a Ctrl-C in between is not lost.
    let canceller = TaskCanceller()
    // Source first, then SIG_IGN: a Ctrl-C in the setup gap takes the default action instead of being lost.
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler { canceller.cancel() }
    interrupt.resume()
    signal(SIGINT, SIG_IGN)
    #if DEBUG
        Sigint.sendTest("sigint-removing")
    #endif
    if Sigint.arrived() { canceller.cancel() }
    let work = Task { await Cleanup.executeReporting(chosen, home: home) }
    canceller.attach(work)
    let (executed, interrupted) = await work.value
    interrupt.cancel()
    let failures = executed.filter { if case .failed = $0.1 { true } else { false } }.count
    let failedText = "\(failures) item\(failures == 1 ? "" : "s") failed"
    if json {
        // stdout holds only the JSON document; the reason for a non-zero exit goes to stderr.
        try printJSON(cleanJSON(home: home, dryRun: false, executed.map { ($0, $1) }, leftOut: leftOut))
        if interrupted {
            FileHandle.standardError.write(Data("fil: interrupted; the remaining items were not touched\n".utf8))
            exit(130)
        }
        if failures != 0 {
            FileHandle.standardError.write(Data("fil: \(failedText)\n".utf8))
            exit(3)
        }
        return
    }
    for line in outcomeLines(executed, chosen: chosen, leftOut: leftOut) { print(line) }
    if interrupted {
        print(UI.yellow("Interrupted; the remaining items were not touched."))
        exit(130)
    }
    if failures != 0 {
        print(UI.red("\(failedText)."))
        exit(3)
    }
}

/// `pack` of a candidate in `--json` output (chapter 11 §7.1): null for a built-in rule.
func packJSON(_ p: PackSource?) -> Any {
    guard let p else { return NSNull() }
    return ["id": p.id, "entry": p.entry, "name": p.name, "kind": p.kind.rawValue, "title": p.title]
}

/// One candidate of `fil list --json` (chapter 05 §5.4). Keys are only ever added.
func candidateJSON(_ c: Candidate) -> [String: Any] {
    [
        "id": c.id, "rule": c.ruleId, "path": c.path, "bytes": c.bytes, "safety": c.safety.rawValue,
        "note": c.note?.description as Any? ?? NSNull(), "removal": removalText(c.removal),
        "group": c.group?.id as Any? ?? NSNull(), "pack": packJSON(c.pack),
    ]
}

/// ` · rule pack by @a, @b` after a pack's rule id on its header line (chapter 11 §7.1).
func packAttribution(_ pack: RulePack?) -> String {
    guard let pack else { return "" }
    return " · rule pack by " + pack.maintainers.map { "@" + $0 }.joined(separator: ", ")
}

/// The home tree loaded as `fil list` loads it: the snapshot updated from FSEvents, else a full scan; the tool
/// queries started while it loads. `writes: false` saves no snapshot and no tool-paths.json (a dry run).
struct LoadedHome {
    let clock: ContinuousClock
    let start: ContinuousClock.Instant
    /// Prints a phase timing on stderr when `--timings` was given.
    let phase: (String, ContinuousClock.Instant, String) -> Void
    let tools: ToolQueries
    let tree: DiskTree
}

func loadHome(_ home: String, timings: Bool, writes: Bool) async throws -> LoadedHome {
    let clock = ContinuousClock()
    let start = clock.now
    let phase: (String, ContinuousClock.Instant, String) -> Void = { name, since, extra in
        if timings {
            FileHandle.standardError.write(
                Data(
                    "  \(name.padding(toLength: 22, withPad: " ", startingAt: 0))\(ms(clock.now - since))\(extra)\n"
                        .utf8))
        }
    }
    // Tolerant hard links (see docs/design/04-cleanup.md): an unknown old hard link is counted and reported as uncertain.
    let options = ScanOptions(strictHardlinks: false)
    // The simctl query runs while the tree loads and updates.
    let tools = Cleanup.startToolQueries(home: home, writesPathCache: writes)
    var tree: DiskTree?
    var unchanged = false
    var t = clock.now
    let scanInterrupt = ScanInterrupt()
    let loaded = Snapshot.load(rootPath: home, privateSize: options.privateSize)
    if case .failure(let why) = loaded { phase("snapshot load", t, "  (not used: \(why); full scan)") }
    if case .success(let cached) = loaded {
        phase("snapshot load", t, "")
        t = clock.now
        switch Incremental.update(cached, options: options, cancel: scanInterrupt.token) {
        case .success(let report):
            tree = cached
            unchanged = !report.treeChanged
            phase(
                "incremental update", t,
                "  (\(report.events) events"
                    + (report.uncertainBytes > 0 ? ", \(report.uncertainBytes) uncertain bytes" : "") + ")")
        case .failure(.cancelled):
            exitInterrupted()
        case .failure(let why):
            phase("incremental update", t, "  (not usable: \(why); full scan)")
        }
    }
    t = clock.now
    let scanned = try tree ?? withPath(home) { try scanOrExit(home, options: options, cancel: scanInterrupt.token) }
    #if DEBUG
        Sigint.sendTest("sigint-loaded")
    #endif
    scanInterrupt.finish()
    // A Ctrl-C after the engine's last check point stops the run too: nothing may be saved or moved after it.
    if scanInterrupt.token.isCancelled { exitInterrupted() }
    if tree == nil { phase("full scan", t, "") }
    t = clock.now
    if writes, !(unchanged && Snapshot.advance(scanned)) { saveSnapshot(scanned) }
    phase("snapshot save", t, unchanged ? "  (advance only)" : "")
    return LoadedHome(clock: clock, start: start, phase: phase, tools: tools, tree: scanned)
}

/// Prints `object` the way every `--json` output is printed: pretty, keys sorted, one trailing newline
/// (chapter 05 §5.4).
func printJSON(_ object: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

/// The `clean --json` document (chapter 05 §6.4). `items` pairs each chosen candidate with its outcome; a nil
/// outcome is a dry run. Keys are only ever added, never removed or retyped.
func cleanJSON(home: String, dryRun: Bool, _ items: [(Candidate, Cleanup.Outcome?)], leftOut: [Candidate])
    -> [String: Any]
{
    var trashBytes: Int64 = 0, commandBytes: Int64 = 0
    var handled = 0, failed = 0
    let rows: [[String: Any]] = items.map { c, outcome in
        var argv: Any = NSNull()
        var trashPath: Any = NSNull()
        var error: Any = NSNull()
        let removal: String
        switch c.removal {
        case .trash: removal = "trash"
        case .command(let a): removal = a.joined(separator: " "); argv = a
        case .none: removal = "info only"
        }
        let name: String
        switch outcome {
        case nil:
            switch c.removal {
            case .trash: name = "planned"; trashBytes += c.bytes; handled += 1
            case .command: name = "planned"; commandBytes += c.bytes; handled += 1
            case .none: name = "info-only"
            }
        case .trashed(let url)?:
            name = "trashed"; trashPath = url.path; trashBytes += c.bytes; handled += 1
        case .commandRan?: name = "ran"; commandBytes += c.bytes; handled += 1
        case .commandShared?: name = "shared"; commandBytes += c.bytes; handled += 1
        case .nothingToDo?: name = "nothing"
        case .failed(let why)?: name = "failed"; error = why.description; failed += 1
        }
        return [
            "id": c.id, "rule": c.ruleId, "path": c.path, "bytes": c.bytes, "safety": c.safety.rawValue,
            "removal": removal, "argv": argv, "outcome": name, "trashPath": trashPath, "error": error,
            "group": c.group?.id as Any? ?? NSNull(), "pack": packJSON(c.pack),
        ]
    }
    // Careful items of a named rule that were not chosen, each once.
    var seen = Set(items.map { $0.0.id })
    let left: [[String: Any]] = leftOut.compactMap { c in
        guard seen.insert(c.id).inserted else { return nil }
        return ["id": c.id, "rule": c.ruleId, "path": c.path, "bytes": c.bytes, "safety": c.safety.rawValue]
    }
    return [
        "dryRun": dryRun, "home": home, "items": rows, "leftOut": left,
        "totals": ["trashBytes": trashBytes, "commandBytes": commandBytes, "handled": handled, "failed": failed],
    ]
}

extension Removal {
    var isInfoOnly: Bool { if case .none = self { return true } else { return false } }
}

/// Cancels a task that may not exist yet when the signal arrives.
private final class TaskCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<(results: [(Candidate, Cleanup.Outcome)], stoppedEarly: Bool), Never>?
    private var requested = false

    func attach(_ t: Task<(results: [(Candidate, Cleanup.Outcome)], stoppedEarly: Bool), Never>) {
        let now = lock.withLock { () -> Bool in
            task = t; return requested
        }
        if now { t.cancel() }
    }

    func cancel() {
        let t = lock.withLock { () -> Task<(results: [(Candidate, Cleanup.Outcome)], stoppedEarly: Bool), Never>? in
            requested = true
            return task
        }
        t?.cancel()
    }
}
