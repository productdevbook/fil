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
            printSection(
                rule.id, title: rule.title, explanation: rule.explanation, pack: rule.pack, scan.candidates,
                expand: expand)
        }
        for s in scan.skippedCommands { print("\n" + UI.yellow("Skipped: \(s)")) }
        let total = scan.candidates.filter { $0.removal.isInfoOnly == false }.reduce(Int64(0)) { $0 + $1.bytes }
        print("\n" + UI.bold("Total removable  \(human(total))") + UI.dim("  (\(humanDuration(elapsed)))"))
        print(UI.dim("Move items to the Trash with: fil clean <id|rule> --yes"))
        return
    }

    // clean
    let resolution: Cleanup.Resolution
    do { resolution = try Cleanup.resolve(selectors, in: scan.candidates) } catch { fail("\(error)") }
    let chosen = resolution.chosen
    let leftOut = resolution.leftOut
    if json && !yes {
        try printJSON(cleanJSON(home: scan.home, dryRun: true, chosen.map { ($0, nil) }, leftOut: leftOut))
        return
    }
    if !yes {
        print(UI.bold("Would clean") + "  " + UI.tilde(scan.home))
        func wouldRow(_ c: Candidate, indent: String) -> String {
            let target: String
            switch c.removal {
            case .trash: target = "Trash"
            case .command(let argv): target = "would run: " + argv.joined(separator: " ")
            case .none: target = "info only"
            }
            return indent + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + c.id
                + UI.dim("  -> \(target)")
        }
        // Members chosen through a group (its id or its rule) come under one line (chapter 05 §6.2).
        for entry in Cleanup.grouped(chosen) {
            if let g = entry.group, entry.members.count >= 2 {
                let bytes = entry.members.reduce(Int64(0)) { $0 + $1.bytes }
                print("  " + UI.bold(g.title(folders: entry.members.count)) + "  " + human(bytes))
                for c in entry.members { print(wouldRow(c, indent: "    ")) }
            } else {
                for c in entry.members { print(wouldRow(c, indent: "  ")) }
            }
        }
        for c in leftOut where !chosen.contains(where: { $0.id == c.id }) {
            print(
                "  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + c.id
                    + UI.dim("  not selected, name its id to remove"))
        }
        var trashBytes: Int64 = 0, commandBytes: Int64 = 0
        var trashCount = 0, commandCount = 0
        for c in chosen {
            switch c.removal {
            case .trash: trashBytes += c.bytes; trashCount += 1
            case .command: commandBytes += c.bytes; commandCount += 1
            case .none: break
            }
        }
        print("")
        if trashCount > 0 {
            print(
                UI.bold("Would move \(human(trashBytes)) to the Trash") + "; space is freed once the Trash is emptied.")
        }
        if commandCount > 0 {
            print(
                UI.yellow(
                    "Would remove \(human(commandBytes)) permanently with the tools' own commands; this cannot be undone from the Trash."
                ))
        }
        if trashCount == 0 && commandCount == 0 { print("Nothing to clean among the selected items.") }
        print(UI.yellow("Dry run, nothing changed; add --yes to do it."))
        return
    }
    var moved: Int64 = 0
    var removed: Int64 = 0
    var movedCount = 0, removedCount = 0
    var handled = 0
    var failures = 0
    // Ctrl-C: the removal commands run in their own session and no longer get the terminal's SIGINT, so cancel
    // the execute task; that stops the running command (SIGTERM, then SIGKILL).
    // The handler is installed before the task exists, so a Ctrl-C in between is not lost.
    let canceller = TaskCanceller()
    // Source first, then SIG_IGN: a Ctrl-C in the setup gap takes the default action instead of being lost.
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler { canceller.cancel() }
    interrupt.resume()
    signal(SIGINT, SIG_IGN)
    let work = Task { await Cleanup.executeReporting(chosen, home: scan.home) }
    canceller.attach(work)
    let (executed, interrupted) = await work.value
    interrupt.cancel()
    if json {
        // stdout holds only the JSON document; the reason for a non-zero exit goes to stderr.
        try printJSON(cleanJSON(home: scan.home, dryRun: false, executed.map { ($0, $1) }, leftOut: leftOut))
        let failed = executed.filter { if case .failed = $0.1 { true } else { false } }.count
        if interrupted {
            FileHandle.standardError.write(Data("fil: interrupted; the remaining items were not touched\n".utf8))
            exit(130)
        }
        if failed != 0 {
            FileHandle.standardError.write(Data("fil: \(failed) item\(failed == 1 ? "" : "s") failed\n".utf8))
            exit(3)
        }
        return
    }
    // Members chosen together through a group print one summary line, then only their failures (chapter 05 §6.3).
    var chosenPerGroup: [String: Int] = [:]
    var movedPerGroup: [String: Int] = [:]
    for c in chosen { if let g = c.group { chosenPerGroup[g.id, default: 0] += 1 } }
    for (c, outcome) in executed {
        guard let g = c.group else { continue }
        switch outcome {
        case .trashed, .commandRan, .commandShared: movedPerGroup[g.id, default: 0] += 1
        default: break
        }
    }
    var summarized: Set<String> = []
    for (c, outcome) in executed {
        let grouped = c.group.map { (chosenPerGroup[$0.id] ?? 0) >= 2 } ?? false
        let indent = grouped ? "    " : "  "
        if grouped, let g = c.group, summarized.insert(g.id).inserted {
            let k = movedPerGroup[g.id] ?? 0
            let bytes = executed.filter { $0.0.group?.id == g.id }.reduce(Int64(0)) {
                if case .failed = $1.1 { return $0 }
                return $0 + $1.0.bytes
            }
            print(
                "  " + (k > 0 ? UI.green("✓") : UI.red("✗")) + " " + UI.lpad(human(bytes), 9) + "  \(g.label) · "
                    + "\(g.kind.displayName): moved \(k) of \(chosenPerGroup[g.id] ?? 0) folders")
        }
        switch outcome {
        case .trashed(let url):
            moved += c.bytes
            movedCount += 1
            handled += 1
            if !grouped {
                print(
                    "  " + UI.green("✓") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)"
                        + UI.dim("  -> \(url.path)"))
            }
        case .commandRan:
            removed += c.bytes
            removedCount += 1
            handled += 1
            let argv: String
            if case .command(let a) = c.removal { argv = a.joined(separator: " ") } else { argv = "command" }
            print(
                "  " + UI.green("✓") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)"
                    + UI.dim("  ran: \(argv) (permanent)"))
        case .commandShared:
            removed += c.bytes
            removedCount += 1
            handled += 1
            print(
                "  " + UI.green("✓") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)"
                    + UI.dim("  done by the same command"))
        case .nothingToDo:
            print(
                "  " + UI.dim("-") + " " + UI.lpad("", 9) + "  \(c.id)"
                    + UI.dim("  nothing to do\(c.note.map { " (\($0))" } ?? "")"))
        case .failed(let why):
            failures += 1
            print(
                indent + UI.red("✗") + " " + UI.lpad(human(c.bytes), 9) + "  \(c.id)"
                    + UI.red("  failed: \(why.description)"))
        }
    }
    let skippedCareful = leftOut.filter { c in !chosen.contains(where: { $0.id == c.id }) }
    if handled == 0 {
        print(
            chosen.isEmpty
                ? "Nothing was cleaned: no safe or review items matched."
                : "Nothing was cleaned.")
    } else {
        print("")
        if movedCount > 0 {
            print(
                UI.bold("Moved \(human(moved)) to the Trash")
                    + " (\(movedCount) item\(movedCount == 1 ? "" : "s")). Space is freed when you empty the Trash.")
        }
        if removedCount > 0 {
            print(
                UI.bold("Removed \(human(removed)) permanently")
                    + " with the tools' own commands (\(removedCount) item\(removedCount == 1 ? "" : "s")).")
        }
    }
    if !skippedCareful.isEmpty {
        print("Left out \(skippedCareful.count) careful item(s); name a candidate id to remove it:")
        for c in skippedCareful { print("  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  \(c.id)") }
    }
    if interrupted {
        print(UI.yellow("Interrupted; the remaining items were not touched."))
        exit(130)
    }
    if failures != 0 {
        print(UI.red("\(failures) item\(failures == 1 ? "" : "s") failed."))
        exit(3)
    }
}

/// How a candidate goes: `trash`, the command's argv, or `info only`.
func removalText(_ r: Removal) -> String {
    switch r {
    case .trash: return "trash"
    case .command(let argv): return argv.joined(separator: " ")
    case .none: return "info only"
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

/// Prints one rule's section of `fil list`: the header with size, count, rule id and (for a pack) its
/// maintainers, the explanation, then each item and its id. Nothing when the rule has no candidates.
func printSection(
    _ id: String, title: String, explanation: String, pack: RulePack?, _ candidates: [Candidate], expand: Bool
) {
    let items = candidates.filter { $0.ruleId == id }
    guard !items.isEmpty else { return }
    func row(_ c: Candidate) -> String {
        // A pack item shows its entry title unless a note applies (chapter 11 §7.1).
        let note = c.note.map { UI.dim("  (\($0))") } ?? c.pack.map { UI.dim("  \($0.title)") } ?? ""
        return "  " + UI.lpad(human(c.bytes), 9) + "  " + UI.safety(c.safety) + "  " + UI.tilde(c.path) + note
    }
    let total = items.reduce(Int64(0)) { $0 + $1.bytes }
    let entries = Cleanup.grouped(items)
    let folders = entries.contains { $0.group != nil } ? " · \(items.count) folders" : ""
    print(
        "\n" + UI.bold(title) + "  " + UI.bold(human(total))
            + UI.dim(
                "  \(entries.count) item\(entries.count == 1 ? "" : "s")\(folders) · \(id)\(packAttribution(pack))"))
    print(UI.dim("  " + explanation))
    for entry in entries {
        if let g = entry.group {
            let bytes = entry.members.reduce(Int64(0)) { $0 + $1.bytes }
            print(
                "  " + UI.lpad(human(bytes), 9) + "  " + UI.safety(.review) + "  "
                    + g.title(folders: entry.members.count)
                    + UI.dim("  (project untouched \(g.daysSinceChange) days)"))
            print(UI.dim("  " + String(repeating: " ", count: 9) + "  id \(g.id) -> trash"))
            guard expand else { continue }
            for c in entry.members {
                print("  " + row(c))
                print(UI.dim("    " + String(repeating: " ", count: 9) + "  id \(c.id) -> \(removalText(c.removal))"))
            }
        } else if let c = entry.members.first {
            print(row(c))
            print(UI.dim("  " + String(repeating: " ", count: 9) + "  id \(c.id) -> \(removalText(c.removal))"))
        }
    }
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
    scanInterrupt.finish()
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
