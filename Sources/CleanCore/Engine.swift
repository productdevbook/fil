import AppKit
import Foundation
import ScanCore

/// Moves one item to the Trash. A seam so tests never touch the real Trash.
public protocol Trasher: Sendable {
    /// Returns where the item ended up; nil when it moved but the system did not say where.
    func trash(_ url: URL) throws -> URL?
}

/// The real thing: `FileManager.trashItem` (the user's ~/.Trash).
public struct SystemTrasher: Trasher {
    public init() {}

    public func trash(_ url: URL) throws -> URL? {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }
}

public enum Cleanup {
    public struct Scan: Sendable {
        public let home: String
        public let candidates: [Candidate]
        public let skippedCommands: [String]
        /// Seconds spent in each rule, in run order.
        public let ruleTimes: [(rule: String, seconds: Double)]
    }

    public static func isRealHome(_ home: String) -> Bool {
        realpath(home) == realpath(NSHomeDirectory())
    }

    private static func realpath(_ p: String) -> String {
        guard let r = Darwin.realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }

    /// Starts every external query (simctl, docker, cache locations) concurrently, so they run while the tree
    /// is being loaded or updated. Nothing runs when `home` is not the real home. `environment` replaces the
    /// real tools (tests).
    /// `writesPathCache: false` (a dry run) still reads `tool-paths.json` but never writes it.
    public static func startToolQueries(
        home: String, environment: ToolEnvironment? = nil,
        writesPathCache: Bool = true
    ) -> ToolQueries {
        if let environment { return .start(environment) }
        guard isRealHome(home) else { return .start(nil) }
        var env = ToolEnvironment.system(home: home)
        if !writesPathCache { env.pathCache?.readOnly = true }
        return .start(env)
    }

    /// Former name of `startToolQueries(home:)`; starts all tool queries, not only simctl.
    public static func startSimulatorQuery(home: String) -> ToolQueries { startToolQueries(home: home) }

    /// Former label of `scan(home:tree:tools:)`.
    public static func scan(home: String, tree: DiskTree, simulators: ToolQueries) async -> Scan {
        await scan(home: home, tree: tree, tools: simulators)
    }

    /// The context every rule of one run shares: the tree, the running apps, the tool queries.
    private static func context(home: String, tree: DiskTree, tools: ToolQueries) -> RuleContext {
        let apps = NSWorkspace.shared.runningApplications
        let running = Set(apps.compactMap(\.bundleIdentifier))
        let runningApps = apps.compactMap { app -> RunningApp? in
            guard let id = app.bundleIdentifier else { return nil }
            let file = app.bundleURL?.deletingPathExtension().lastPathComponent
            return RunningApp(bundleId: id, names: [app.localizedName, file].compactMap { $0 })
        }
        let ctx = RuleContext(
            home: tree.rootPath, tree: tree, runningBundleIds: running, isRealHome: isRealHome(home),
            tools: tools, runningApps: runningApps)
        if let why = tools.skippedReason { ctx.noteSkippedCommand(why) }
        return ctx
    }

    /// What `fil rules test` shows for one pack (chapter 11 §7.2).
    public struct PackTest: Sendable {
        public let home: String
        /// The pack's candidates, ordered as `fil list` orders them.
        public let candidates: [Candidate]
        /// Every path a pattern matched that was not listed, with the reason, in match order.
        public let misses: [PackMiss]
    }

    /// Runs the specific built-in rules (up to `project-artifacts`, the rules that claim before any pack) and then
    /// only `pack`, as `scan` would place it; a bundled pack with the same id does not run. Lists only: nothing
    /// is moved (chapter 11 §7.2, D44).
    public static func testPack(_ pack: RulePack, home: String, tree: DiskTree, tools: ToolQueries) async -> PackTest {
        let ctx = context(home: home, tree: tree, tools: tools)
        for rule in Rules.builtin[..<Rules.packSlot] { _ = await rule.candidates(ctx) }
        let result = RulePacks.run(pack, ctx)
        return PackTest(home: ctx.home, candidates: orderForListing(result.candidates), misses: result.misses)
    }

    /// Runs every rule in order against the tree of `home`.
    public static func scan(home: String, tree: DiskTree, tools: ToolQueries) async -> Scan {
        let ctx = context(home: home, tree: tree, tools: tools)
        var all: [Candidate] = []
        var times: [(String, Double)] = []
        let clock = ContinuousClock()
        for rule in Rules.all {
            let t = clock.now
            all += await rule.candidates(ctx)
            let (s, a) = (clock.now - t).components
            times.append((rule.id, Double(s) + Double(a) / 1e18))
        }
        ctx.noteSkippedCommands(
            await tools.cachePaths.value.notes + tools.simulators.value.notes
                + tools.docker.value.notes)
        return Scan(
            home: ctx.home, candidates: orderForListing(all),
            skippedCommands: ctx.skippedCommands, ruleTimes: times)
    }

    /// Largest first, except `project-artifacts`, which keep their slots in that order but are filled by the
    /// ranking of chapter 04 §12.6.4: untouched 90 days or more, then 30 to 89, then under 30; largest first
    /// within each; the members of a group right after it.
    static func orderForListing(_ all: [Candidate]) -> [Candidate] {
        var sorted = all.sorted { $0.bytes > $1.bytes }
        let slots = sorted.indices.filter { sorted[$0].ruleId == "project-artifacts" }
        func days(_ c: Candidate) -> Int {
            if let g = c.group { return g.daysSinceChange }
            if case .projectArtifact(_, let d)? = c.note { return d }
            return 0
        }
        func bucket(_ days: Int) -> Int { days >= 90 ? 0 : days >= 30 ? 1 : 2 }
        func before(_ a: Candidate, _ b: Candidate) -> Bool {
            a.bytes != b.bytes ? a.bytes > b.bytes : a.id < b.id
        }
        struct Unit {
            let id: String
            let bucket: Int
            let bytes: Int64
            let members: [Candidate]
        }
        var units: [Unit] = []
        var byGroup: [String: [Candidate]] = [:]
        for i in slots {
            let c = sorted[i]
            if let g = c.group {
                byGroup[g.id, default: []].append(c)
            } else {
                units.append(Unit(id: c.id, bucket: bucket(days(c)), bytes: c.bytes, members: [c]))
            }
        }
        for (id, members) in byGroup {
            units.append(
                Unit(
                    id: id, bucket: bucket(days(members[0])), bytes: members.reduce(0) { $0 + $1.bytes },
                    members: members.sorted(by: before)))
        }
        units.sort { a, b in
            a.bucket != b.bucket ? a.bucket < b.bucket : a.bytes != b.bytes ? a.bytes > b.bytes : a.id < b.id
        }
        for (slot, c) in zip(slots, units.flatMap(\.members)) { sorted[slot] = c }
        return sorted
    }

    /// The candidates in order with each project group's members gathered at the group's first member:
    /// `group` is nil for a candidate on its own. Chapter 04 §12.6.2.
    public static func grouped(_ items: [Candidate]) -> [(group: CandidateGroup?, members: [Candidate])] {
        var membersOf: [String: [Candidate]] = [:]
        for c in items { if let g = c.group { membersOf[g.id, default: []].append(c) } }
        var out: [(group: CandidateGroup?, members: [Candidate])] = []
        var placed: Set<String> = []
        for c in items {
            guard let g = c.group else { out.append((nil, [c])); continue }
            if placed.insert(g.id).inserted { out.append((g, membersOf[g.id] ?? [c])) }
        }
        return out
    }

    public enum Outcome: Sendable {
        case trashed(URL)
        case commandRan
        case commandShared  // same command already ran for another candidate
        case nothingToDo
        case failed(Failure)
    }

    /// Why one item failed. Our own reasons are typed so a client can localize them; system errors keep the
    /// system's (already localized) description.
    public enum Failure: Sendable, Equatable, CustomStringConvertible {
        /// The path is no longer a plain directory inside home on the home volume.
        case pathChanged
        /// After the move, the item in the Trash is not the one that was checked: a different item was moved.
        case movedOtherItem(URL)
        /// The item moved, but the system did not say where, so the move cannot be verified.
        case movedUnverified
        /// A removal command ran longer than allowed and was stopped (SIGTERM, then SIGKILL).
        case timedOut(seconds: Int)
        /// A removal command ran and failed; `reason` is its exit status and first error line, as the tool wrote it.
        case commandFailed(tool: String, reason: String)
        /// The run was cancelled while this item's command was running; the command was stopped.
        case interrupted
        /// A duplicate: the copy that would stay is gone, was replaced or was written to since the compare.
        case keptCopyChanged
        /// A duplicate: it became a clone of another file, so moving it frees nothing.
        case sharesData
        /// A run that held duplicates and other items: nothing of it was touched.
        case mixedRun
        /// A duplicate: another run was moving duplicates in this home for too long; not touched.
        case duplicatesBusy
        /// The system's own, already localized, description.
        case system(String)

        public var description: String {
            switch self {
            case .pathChanged: "path changed or is not a plain directory in home; skipped"
            case .movedOtherItem(let url): "a different item was moved to the Trash at \(url.path); put it back"
            case .movedUnverified: "moved to the Trash, but the system did not say where; check the Trash"
            case .timedOut(let seconds): "timed out after \(seconds) s; the command was stopped"
            case .commandFailed(let tool, let reason): "\(tool) failed: \(reason)"
            case .interrupted: "interrupted; the command was stopped"
            case .keptCopyChanged: "the copy that would stay changed or is gone; skipped"
            case .sharesData: "it now shares its data with another file; moving it frees nothing; skipped"
            case .mixedRun: "duplicates are not removed together with other items; nothing was touched"
            case .duplicatesBusy: "another run is moving duplicates in this home; skipped"
            case .system(let text): text
            }
        }
    }

    public struct Resolution: Sendable {
        /// Candidates to act on, in selector order, without duplicates.
        public let chosen: [Candidate]
        /// Careful candidates of a rule that was named: left out, because they need their own id.
        public let leftOut: [Candidate]
    }

    public struct NoMatch: Error, Equatable, CustomStringConvertible {
        public let selector: String
        public init(selector: String) { self.selector = selector }
        public var description: String { "nothing matches '\(selector)'" }
    }

    /// Turns command-line selectors into candidates. A candidate id selects that candidate (careful ones
    /// included); a project group id selects its members, a rule id (or `<pack>/<entry>`) its safe and review candidates only. Throws `NoMatch` for an unknown selector.
    public static func resolve(_ selectors: [String], in candidates: [Candidate]) throws -> Resolution {
        var chosen: [Candidate] = []
        var leftOut: [Candidate] = []
        for s in selectors {
            var m = candidates.filter { $0.id == s }
            if m.isEmpty {
                let ofGroup = candidates.filter { $0.group?.id == s }
                m = ofGroup.filter { $0.safety != .careful }
                leftOut += ofGroup.filter { $0.safety == .careful }
            }
            // `<pack id>/<entry id>`: that entry's candidates minus careful ones (chapter 11 §7.1).
            if m.isEmpty, !s.contains(":"), candidates.contains(where: { $0.pack?.selector == s }) {
                let ofEntry = candidates.filter { $0.pack?.selector == s }
                m = ofEntry.filter { $0.safety != .careful }
                leftOut += ofEntry.filter { $0.safety == .careful }
                for c in m where !chosen.contains(where: { $0.id == c.id }) { chosen.append(c) }
                continue
            }
            if m.isEmpty, !candidates.contains(where: { $0.group?.id == s }) {
                let ofRule = candidates.filter { $0.ruleId == s }
                m = ofRule.filter { $0.safety != .careful }
                leftOut += ofRule.filter { $0.safety == .careful }
                if ofRule.isEmpty { throw NoMatch(selector: s) }
            }
            for c in m where !chosen.contains(where: { $0.id == c.id }) { chosen.append(c) }
        }
        return Resolution(chosen: chosen, leftOut: leftOut)
    }

    /// Moves or removes each candidate; one failure does not stop the others. Removal commands run through
    /// `runner` (default: the system runner in `home`, own session, SIGTERM then SIGKILL after 5 s) and are
    /// stopped after `removalTimeout`. When the calling task is cancelled the running command is stopped, it is
    /// reported as failed ("interrupted") and no further item runs.
    public static func execute(
        _ items: [Candidate], home: String, trasher: any Trasher = SystemTrasher(),
        runner: (any CommandRunner)? = nil,
        removalTimeout: Duration = .seconds(600), userCacheRoot: String? = Cleanup.userCacheDirectory()
    ) async -> [(Candidate, Outcome)] {
        await executeReporting(
            items, home: home, trasher: trasher, runner: runner,
            removalTimeout: removalTimeout, userCacheRoot: userCacheRoot
        ).results
    }

    /// Changes to the environment of the removal commands. `docker builder prune` prunes the builder `BUILDX_BUILDER`
    /// names or, after `docker buildx install`, the one `docker buildx use` chose; either may be on another computer,
    /// even when `-H` names the local engine. `default` is the builder of the engine `-H` names.
    static let removalEnvironment: [String: String?] = ["BUILDX_BUILDER": "default"]

    /// A copy that `Duplicates` found, or one that claims to be.
    private static func isDuplicate(_ c: Candidate) -> Bool { c.duplicate != nil || c.ruleId == Duplicates.ruleId }

    /// Takes the lock (`flock` on the home folder, nothing is written) that every run, also of another process, holds
    /// from the check of a kept copy until its duplicate has moved. Without it two runs that keep each other's file
    /// could both pass the check and move the last two copies. Closing the descriptor releases it. Nil when the calling
    /// task is cancelled or the lock is not free within `wait`.
    private static func lockDuplicates(home: String, wait: Duration) async -> Int32? {
        let fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let deadline = ContinuousClock.now + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline,
                (try? await Task.sleep(for: .milliseconds(10))) != nil
            else {
                close(fd)
                return nil
            }
        }
        // The lock may become free right when the task is cancelled.
        if Task.isCancelled {
            close(fd)
            return nil
        }
        return fd
    }

    /// `execute`, also telling whether a cancellation cut it short: an item was left untouched or a running
    /// command was stopped. A cancellation after the last item finished is not "stopped early".
    /// `onResult` is called once per item, in order, as soon as its outcome is known and before the next item starts;
    /// it runs on the task that calls this function, so it should only hand the outcome over.
    /// Duplicates run only by themselves: when `items` holds them and anything else, every item fails and nothing is
    /// touched. A duplicate waits up to `lockTimeout` for another run that moves duplicates in the same home.
    public static func executeReporting(
        _ items: [Candidate], home: String, trasher: any Trasher = SystemTrasher(),
        runner: (any CommandRunner)? = nil,
        removalTimeout: Duration = .seconds(600), userCacheRoot: String? = Cleanup.userCacheDirectory(),
        lockTimeout: Duration = .seconds(30),
        onResult: (@Sendable (Candidate, Outcome) -> Void)? = nil
    )
        async -> (results: [(Candidate, Outcome)], stoppedEarly: Bool)
    {
        var stoppedEarly = false
        let runner = runner ?? SystemCommandRunner(workingDirectory: home, gracePeriod: .seconds(5))
        var results: [(Candidate, Outcome)] = []
        func report(_ c: Candidate, _ outcome: Outcome) {
            results.append((c, outcome))
            onResult?(c, outcome)
        }
        // The folder that holds a kept copy could follow the moved copy into the Trash in the same run.
        let copies = items.filter(isDuplicate).count
        if copies > 0 && copies < items.count {
            for c in items { report(c, .failed(.mixedRun)) }
            return (results, false)
        }
        var ran: [[String]: Outcome] = [:]
        let homeDev: dev_t = {
            var st = stat(); return stat(home, &st) == 0 ? st.st_dev : 0
        }()
        items: for c in items {
            // Ctrl-C: nothing more is touched, whatever the kind of the item.
            if Task.isCancelled { stoppedEarly = true; break }
            switch c.removal {
            case .none:
                report(c, .nothingToDo)
            case .command(let argv):
                if let prev = ran[argv] {
                    report(c, prev.isFailure ? prev : .commandShared)
                    continue
                }
                let outcome: Outcome
                switch await runner.run(argv, timeout: removalTimeout, environment: removalEnvironment) {
                case .success: outcome = .commandRan
                case .failed(let why):
                    // A failure while the task is cancelled is the Ctrl-C stop, not the tool's own failure.
                    if Task.isCancelled { stoppedEarly = true }
                    outcome = .failed(
                        .commandFailed(tool: ((argv.first ?? "") as NSString).lastPathComponent, reason: why))
                case .timedOut:
                    if Task.isCancelled {
                        stoppedEarly = true
                        outcome = .failed(.interrupted)
                    } else {
                        outcome = .failed(.timedOut(seconds: Int(removalTimeout.components.seconds)))
                    }
                }
                report(c, outcome)
                ran[argv] = outcome
            case .trash:
                // Re-check right before moving (chapter 04 §7.2). A window remains between the last check and
                // `trashItem`, which takes a path; the check after the move (§7.2 step 6) detects a swap there.
                // The root is chosen by the path: home, or the per-user cache folder `C` for its Metal caches only
                // (§12.4); anything else, `C` itself included, is refused.
                guard let id = c.fileID,
                    stillSameItem(path: c.path, home: home, homeDev: homeDev, id: id, isFile: c.isFile)
                        || stillSameUserCache(
                            path: c.path, root: userCacheRoot, homeDev: homeDev, id: id, isFile: c.isFile)
                else {
                    report(c, .failed(.pathChanged))
                    continue
                }
                var lock: Int32 = -1
                defer { if lock >= 0 { close(lock) } }
                if isDuplicate(c) {
                    guard let held = await lockDuplicates(home: home, wait: lockTimeout) else {
                        // Cancelled while waiting: untouched, like the items after it.
                        if Task.isCancelled { stoppedEarly = true; break items }
                        report(c, .failed(.duplicatesBusy))
                        continue
                    }
                    lock = held
                    if let why = duplicateRefusal(c, home: home, homeDev: homeDev) {
                        report(c, .failed(why))
                        continue
                    }
                }
                do {
                    if let url = try trasher.trash(URL(fileURLWithPath: c.path)) {
                        report(c, movedItem(at: url, is: id) ? .trashed(url) : .failed(.movedOtherItem(url)))
                    } else {
                        report(c, .failed(.movedUnverified))
                    }
                } catch {
                    report(c, .failed(.system(error.localizedDescription)))
                }
            }
        }
        return (results, stoppedEarly)
    }
}

extension Cleanup {
    /// Opens home, then every ancestor of `path` below it without following symlinks, and compares the last
    /// component's identity with `id`. A file candidate must be a regular file with one link. All descriptors are closed before it returns.
    static func stillSameItem(
        path: String, home: String, homeDev: dev_t, id: FileID, isFile: Bool = false
    ) -> Bool {
        guard id.dev == homeDev else { return false }
        return withParent(of: path, home: home, homeDev: homeDev) { fd, last in
            var st = stat()
            guard fstatat(fd, last, &st, AT_SYMLINK_NOFOLLOW) == 0,
                (st.st_mode & S_IFMT) == (isFile ? S_IFREG : S_IFDIR), !isFile || st.st_nlink == 1
            else { return false }
            return st.st_dev == id.dev && st.st_ino == id.ino
        } ?? false
    }

    /// Opens home, then every ancestor of `path` below it without following symlinks, all on the home volume, and
    /// calls `body` with the parent folder's descriptor and the last component. Nil when a step fails.
    private static func withParent<T>(
        of path: String, home: String, homeDev: dev_t, _ body: (Int32, String) -> T?
    ) -> T? {
        guard let below = PathBytes.relative(path, to: home) else { return nil }
        let components = PathBytes.components(below).map(String.init)
        guard let last = components.last, !components.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        var fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_dev == homeDev else { return nil }
        for component in components.dropLast() {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return nil }
            close(fd)
            fd = next
            guard fstat(fd, &st) == 0, st.st_dev == homeDev else { return nil }
        }
        return body(fd, last)
    }

    /// Why a copy may not be moved now (chapter 04 §12.10); nil when it may. Nothing is read again: the stamps prove
    /// that both files still hold the contents that were compared. The kept copy may have more than one link.
    static func duplicateRefusal(_ c: Candidate, home: String, homeDev: dev_t) -> Failure? {
        func facts(_ path: String) -> FileFacts? {
            withParent(of: path, home: home, homeDev: homeDev) { fd, last in
                guard let f = try? FileFacts.read(path: last, in: fd), !f.isDataless else { return nil }
                return f
            }
        }
        guard let proof = c.duplicate, proof.keptStamp.id != proof.stamp.id, let kept = facts(proof.keptPath),
            kept.stamp.proves(proof.keptStamp)
        else { return .keptCopyChanged }
        guard let own = facts(c.path), own.stamp.proves(proof.stamp) else { return .pathChanged }
        return own.frees >= proof.minBytes ? nil : .sharesData
    }

    /// The re-check of §7.2 from the per-user cache folder `C` (chapter 04 §12.4): `path` is exactly
    /// `root/<id>/<Metal cache>`, a folder; `root` is opened without following a symlink, owned by this user, on
    /// the home volume; `<id>` is opened with `O_NOFOLLOW` on the same volume; the last component has the
    /// recorded identity. Nothing else below `root` passes.
    static func stillSameUserCache(
        path: String, root: String?, homeDev: dev_t, id: FileID, isFile: Bool, uid: uid_t = getuid()
    ) -> Bool {
        guard let root, root.hasPrefix("/"), !root.hasSuffix("/"), !isFile,
            let below = PathBytes.relative(path, to: root), id.dev == homeDev
        else { return false }
        let components = PathBytes.components(below, omittingEmpty: false).map(String.init)
        guard components.count == 2, let owner = components.first, let last = components.last,
            !owner.isEmpty, owner != ".", owner != "..", UserCaches.metalCaches.contains(last)
        else { return false }
        let rootFd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFd >= 0 else { return false }
        defer { close(rootFd) }
        var st = stat()
        guard fstat(rootFd, &st) == 0, st.st_dev == homeDev, st.st_uid == uid else { return false }
        let ownerFd = openat(rootFd, owner, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard ownerFd >= 0 else { return false }
        defer { close(ownerFd) }
        guard fstat(ownerFd, &st) == 0, st.st_dev == homeDev,
            fstatat(ownerFd, last, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFDIR
        else { return false }
        return st.st_dev == id.dev && st.st_ino == id.ino
    }

    /// After the move: the item at `url` has the identity that was checked. A rename on one volume keeps the
    /// inode. When the system does not let us look (no access to the Trash folder), the move cannot be
    /// verified and is accepted.
    static func movedItem(at url: URL, is id: FileID) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return errno == EPERM || errno == EACCES }
        return st.st_dev == id.dev && st.st_ino == id.ino
    }
}

extension Cleanup.Outcome {
    var isFailure: Bool { if case .failed = self { return true } else { return false } }
}
