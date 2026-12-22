import CryptoKit
import Darwin
import Foundation
import ScanCore
import Synchronization

/// One of the files with the same content (chapter 04 §12.10).
public struct DuplicateFile: Sendable, Identifiable {
    /// Why a file is never offered; it always stays.
    public enum Stays: String, Sendable, CaseIterable {
        /// A clone, or partly one: moving it would free less than the threshold.
        case sharesData
        case hardLink
        case inRepository
        case inUse
    }

    /// `duplicates:<path relative to home>`.
    public let id: String
    public let path: String
    /// What moving it frees: less than its size when it shares blocks with a clone, is sparse or compressed.
    public let bytes: Int64
    /// When it was added to its folder, in seconds since 1970 (0 when unknown).
    public let added: Int64
    /// Nil when it may be moved.
    public let stays: Stays?
    /// Its other hard links and its full clones: the same data under another path, not read and not offered.
    public let alsoAt: [String]
    public let stamp: FileStamp
}

/// Files with the same content, in the order in which they are kept: `files[0]` stays unless it is chosen.
public struct DuplicateGroup: Sendable, Identifiable {
    /// `duplicates#<first 12 hex digits of the SHA-256>`.
    public let id: String
    public let size: Int64
    public let sha256: String
    /// Two or more, at least one of which may be moved.
    public let files: [DuplicateFile]
    let home: String
    let minBytes: Int64

    /// The files offered by default: all that may be moved but the first.
    public var offered: [DuplicateFile] { files.dropFirst().filter { $0.stays == nil } }

    /// The Trash candidates for the chosen files (by id). The first file that is not chosen is the kept copy each of
    /// them is checked against right before its move. Nil when no file of the group would stay. A chosen file that
    /// `stays` and an id of another group give no candidate.
    public func candidates(moving ids: Set<String>) -> [Candidate]? {
        guard let kept = files.first(where: { !ids.contains($0.id) }) else { return nil }
        let keptName = String(kept.path.dropFirst(home.count + 1))
        return files.filter { ids.contains($0.id) && $0.stays == nil }.map { f in
            Candidate(
                id: f.id, ruleId: Duplicates.ruleId, path: f.path, bytes: f.bytes, safety: .review,
                note: .duplicate(of: keptName), fileID: f.stamp.id, isFile: true,
                duplicate: DuplicateProof(
                    stamp: f.stamp, keptPath: kept.path, keptStamp: kept.stamp, minBytes: minBytes))
        }
    }
}

/// Live numbers of a compare; safe to read from any thread. Both counts reach their totals when the compare ends.
public final class DuplicateProgress: Sendable {
    private let doneFiles = Atomic<Int>(0), allFiles = Atomic<Int>(0)
    private let doneBytes = Atomic<Int64>(0), allBytes = Atomic<Int64>(0)

    public init() {}

    /// Files that are finished: read to the end, skipped, or found to be different early.
    public var files: Int { doneFiles.load(ordering: .relaxed) }
    public var totalFiles: Int { allFiles.load(ordering: .relaxed) }
    /// Bytes that are read or no longer need to be.
    public var bytes: Int64 { doneBytes.load(ordering: .relaxed) }
    public var totalBytes: Int64 { allBytes.load(ordering: .relaxed) }

    fileprivate func start(files: Int, bytes: Int64) {
        doneFiles.store(0, ordering: .relaxed)
        doneBytes.store(0, ordering: .relaxed)
        allFiles.store(files, ordering: .relaxed)
        allBytes.store(bytes, ordering: .relaxed)
    }
    fileprivate func read(_ bytes: Int64) { doneBytes.wrappingAdd(bytes, ordering: .relaxed) }
    fileprivate func finish(rest: Int64) {
        doneBytes.wrappingAdd(rest, ordering: .relaxed)
        doneFiles.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Large files with the same content (chapter 04 §12.10). Not one of `Rules.all`: it reads file contents, so it runs
/// only when it is asked for. `plan` picks the files from the scan's large-file table by their attributes, `compare`
/// reads them, `DuplicateGroup.candidates(moving:)` gives what `Cleanup.execute` moves.
public enum Duplicates {
    /// The rule id of the candidates. No rule and no pack has it.
    public static let ruleId = "duplicates"
    /// A file whose move would free less is never offered.
    public static let minBytes: Int64 = ScanOptions.defaultLargeFileMin

    /// The files a compare would read.
    public struct Plan: Sendable {
        /// Files of the same size, largest first.
        let groups: [[Entry]]
        let skipped: [Skipped]
        let home: String
        let minBytes: Int64

        public var files: Int { groups.reduce(0) { $0 + $1.count } }
        /// The most that is read.
        public var bytes: Int64 { groups.joined().reduce(0) { $0 + $1.stamp.size } }
    }

    public struct Skipped: Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            /// Written to, replaced or gone since the scan or during the read, or mapped for writing.
            case changed
            /// The system's error number.
            case unreadable(Int32)
            /// Its contents are in the cloud only; Fil never downloads them.
            case cloudOnly
        }
        public let path: String
        public let why: Reason
    }

    public struct Result: Sendable {
        /// The group that frees most first.
        public let groups: [DuplicateGroup]
        /// Files of a size that occurs more than once that could not be compared, by path.
        public let skipped: [Skipped]
        /// Files read to the end, and their bytes.
        public let filesRead: Int
        public let bytesRead: Int64
    }

    /// A file of the plan.
    struct Entry: Sendable {
        let id: String
        let relative: String
        let path: String
        let dir: Int32
        let added: Int64
        let facts: FileFacts
        var stays: DuplicateFile.Stays?
        var alsoAt: [String] = []
        var stamp: FileStamp { facts.stamp }
    }
}

// MARK: - Plan

extension Duplicates {
    /// Folders below which nothing is compared, besides `Rules.excludedSubtrees`: the media folders of Music and TV,
    /// whose libraries refer to the files, and Go's module cache, which no rule lists while it is in use.
    static let excludedFolders = ["music/music/", "music/itunes/", "movies/tv/", "go/pkg/mod/"]

    /// The files worth comparing, from their attributes only. `listed` are the candidates of `Cleanup.scan`: nothing
    /// below a folder that is offered already is looked at. With `onlySizesOf` (file ids) only the files as large as
    /// one of those take part.
    public static func plan(
        tree: DiskTree, home: String, listed: [Candidate],
        isInUse: @Sendable (String) -> Bool = RuleContext.defaultInUse(), onlySizesOf ids: Set<String>? = nil
    ) -> Plan {
        plan(tree: tree, home: home, listed: listed, isInUse: isInUse, onlySizesOf: ids, minBytes: minBytes)
    }

    static func plan(
        tree: DiskTree, home: String, listed: [Candidate], isInUse: @Sendable (String) -> Bool,
        onlySizesOf ids: Set<String>? = nil, minBytes: Int64
    ) -> Plan {
        let offered = Set(listed.filter { !$0.isFile && $0.isActionable }.map(\.path))
        func id(_ relative: String) -> String { ruleId + ":" + relative }
        let records = Rules.visibleRecords(tree, home: home).filter { f, relative in
            let name = relative.lowercased()
            return f.logical > 0 && !Rules.isExcluded(relative: relative)
                && !Rules.vmSuffixes.contains { name.hasSuffix($0) }
                && !excludedFolders.contains { name.hasPrefix($0) }
                && !isBelow(offered, home + "/" + relative, home: home)
        }
        var bySize = Dictionary(grouping: records) { $0.file.logical }.filter { $0.value.count > 1 }
        if let ids { bySize = bySize.filter { $0.value.contains { ids.contains(id($0.relative)) } } }

        var skipped: [Skipped] = []
        var groups: [[Entry]] = []
        let homeNode = tree.node(at: home) ?? 0
        var places: [Int: Bool] = [:]
        for size in bySize.keys.sorted(by: >) {
            var entries: [Entry] = []
            for (f, relative) in bySize[size]! {
                guard !isPartOfSomething(Int(f.dir), tree, home: homeNode, memo: &places) else { continue }
                let path = home + "/" + relative
                let facts: FileFacts
                do throws(FileFacts.ReadError) {
                    facts = try FileFacts.read(path: path)
                } catch {
                    skipped.append(Skipped(path: path, why: reason(error)))
                    continue
                }
                guard !facts.isDataless else {
                    skipped.append(Skipped(path: path, why: .cloudOnly))
                    continue
                }
                guard facts.stamp.generation != 0, facts.stamp.size == size,
                    facts.stamp.id == FileID(dev: tree.rootDev, ino: f.fileID)
                else {
                    skipped.append(Skipped(path: path, why: .changed))
                    continue
                }
                entries.append(
                    Entry(id: id(relative), relative: relative, path: path, dir: f.dir, added: f.added, facts: facts))
            }
            let merged = mergeSameData(entries)
            if merged.count > 1 { groups.append(merged) }
        }

        if !groups.isEmpty {
            let repositories = repositoryFolders(tree)
            for g in groups.indices {
                for i in groups[g].indices {
                    let e = groups[g][i]
                    if e.facts.links > 1 {
                        groups[g][i].stays = .hardLink
                    } else if e.facts.frees < minBytes {
                        groups[g][i].stays = .sharesData
                    } else if isInside(repositories, Int(e.dir), tree, home: homeNode) {
                        groups[g][i].stays = .inRepository
                    } else if isInUse(e.path) {
                        groups[g][i].stays = .inUse
                    }
                }
            }
        }
        return Plan(groups: groups.filter(isWorthReading), skipped: skipped, home: home, minBytes: minBytes)
    }

    private static func isWorthReading(_ group: [Entry]) -> Bool {
        group.count > 1 && group.contains { $0.stays == nil }
    }

    private static func isBelow(_ folders: Set<String>, _ path: String, home: String) -> Bool {
        var p = path[...]
        while let slash = p.lastIndex(of: "/"), slash > p.startIndex {
            p = p[..<slash]
            guard p.utf8.count > home.utf8.count else { return false }
            if folders.contains(String(p)) { return true }
        }
        return false
    }

    /// Whether a folder is, or lies below home in, a package (a presentation can be a folder that holds its movies), the
    /// build output or dependencies of a project, or a tagged cache. Without its file the first is damaged and the others
    /// no longer work, and a copy in the last two goes when they are cleaned. They are not in `listed` while in use.
    private static func isPartOfSomething(
        _ node: Int, _ tree: DiskTree, home: Int, memo: inout [Int: Bool]
    ) -> Bool {
        guard node != home, node > 0 else { return false }
        if let known = memo[node] { return known }
        let parent = Int(tree.nodes[node].parent)
        let own = DirMarker(rawValue: tree.nodes[node].markers)
        let found =
            isPartOfSomething(parent, tree, home: home, memo: &memo) || own.contains(.cachedirTag)
            || Rules.artifactKind(
                name: tree.nodes[node].name, parent: DirMarker(rawValue: tree.nodes[parent].markers), own: own,
                siblings: { tree.nodes.filter { !$0.isDead && $0.parent == parent }.map(\.name) }) != nil
            || Rules.isPackage(tree.path(of: node))
        memo[node] = found
        return found
    }

    /// One entry per data: the hard links of a file, and the full clones with an equal clone id (writing to a clone
    /// gives it a new one), become `alsoAt` of the first. Neither would free anything.
    private static func mergeSameData(_ entries: [Entry]) -> [Entry] {
        var out: [Entry] = []
        var byInode: [UInt64: Int] = [:], byClone: [UInt64: Int] = [:]
        for e in entries.sorted(by: keptBefore) {
            let clone = e.facts.sharesAllBlocks && e.facts.cloneID != 0 ? e.facts.cloneID : nil
            if let known = byInode[UInt64(e.stamp.id.ino)] ?? clone.flatMap({ byClone[$0] }) {
                out[known].alsoAt.append(e.path)
                continue
            }
            byInode[UInt64(e.stamp.id.ino)] = out.count
            if let clone { byClone[clone] = out.count }
            out.append(e)
        }
        return out
    }

    /// Which of two copies stays: one that cannot be moved, one outside `~/Downloads`, the one added first, the one
    /// with the shorter path, then byte order. Never depends on the order in which the files were read.
    private static func keptBefore(_ a: Entry, _ b: Entry) -> Bool {
        if (a.stays != nil) != (b.stays != nil) { return a.stays != nil }
        let inDownloads = (a.relative.hasPrefix("Downloads/"), b.relative.hasPrefix("Downloads/"))
        if inDownloads.0 != inDownloads.1 { return inDownloads.1 }
        let added = (a.added > 0 ? a.added : .max, b.added > 0 ? b.added : .max)
        if added.0 != added.1 { return added.0 < added.1 }
        let length = (a.relative.utf8.count, b.relative.utf8.count)
        if length.0 != length.1 { return length.0 < length.1 }
        return a.relative.utf8.lexicographicallyPrecedes(b.relative.utf8)
    }

    /// The folders that are a git repository: with a `.git` folder or file, or bare (`objects` and `refs`).
    private static func repositoryFolders(_ tree: DiskTree) -> Set<Int> {
        var found: Set<Int> = [], objects: Set<Int32> = [], refs: Set<Int32> = []
        for i in tree.nodes.indices where !tree.nodes[i].isDead {
            if DirMarker(rawValue: tree.nodes[i].markers).contains(.gitFile) { found.insert(i) }
            let name = tree.nodes[i].name, parent = tree.nodes[i].parent
            switch name.utf8.count {
            case 4 where parent >= 0 && name.lowercased() == ".git": found.insert(Int(parent))
            case 4 where name == "refs": refs.insert(parent)
            case 7 where name == "objects": objects.insert(parent)
            default: break
            }
        }
        for parent in objects.intersection(refs) where parent >= 0 { found.insert(Int(parent)) }
        return found
    }

    /// Whether `node` or an ancestor below home is one of `folders` (as for rule packs, home itself does not count).
    private static func isInside(_ folders: Set<Int>, _ node: Int, _ tree: DiskTree, home: Int) -> Bool {
        var n = node
        while n != home, n > 0 {
            if folders.contains(n) { return true }
            n = Int(tree.nodes[n].parent)
        }
        return false
    }

    private static func reason(_ error: FileFacts.ReadError) -> Skipped.Reason {
        switch error {
        case .notRegular: .changed
        case .errno(let code): reason(code)
        }
    }

    private static func reason(_ code: Int32) -> Skipped.Reason {
        switch code {
        // Gone, or something else took the path.
        case ENOENT, ENOTDIR, ELOOP, ENXIO: .changed
        // A placeholder whose download this thread's policy forbids.
        case EDEADLK: .cloudOnly
        default: .unreadable(code)
        }
    }
}

// MARK: - Compare

extension Duplicates {
    /// How the files are read. The two hooks are for tests.
    struct Reading: Sendable {
        var readers = 4
        var bufferBytes = 4 << 20
        var background = false
        /// Called before each read of the whole file with the path and the offset.
        var beforeRead: (@Sendable (String, Int64) -> Void)?
        /// Replaces the file flags seen after the open.
        var flags: (@Sendable (String, UInt32) -> UInt32)?
    }

    /// Reads the files of the plan and groups those with equal contents: first the first and last 64 KiB, then the
    /// whole of what still matches, as SHA-256. A file that changes meanwhile is skipped. `light` reads with one
    /// background thread. Blocks its thread until done, so do not call it on the main thread or in a Swift task.
    /// Throws `CancellationError`, and gives no result, when `cancel` is set before the end; it is checked before
    /// every read.
    public static func compare(
        _ plan: Plan, light: Bool = false, progress: DuplicateProgress? = nil, cancel: CancelToken? = nil
    ) throws -> Result {
        var reading = light ? Reading(readers: 1, background: true) : Reading()
        #if DEBUG
            // For tests of the `fil` binary: the `FIL_TEST_FAULTS` line `sigint-comparing` sends SIGINT before each read
            // of a whole file and waits (at most 10 s) until the handler has cancelled the run.
            let faults = ProcessInfo.processInfo.environment["FIL_TEST_FAULTS"] ?? ""
            if faults.split(separator: "\n").contains("sigint-comparing") {
                let sent = Atomic<Bool>(false)
                reading.beforeRead = { _, _ in
                    if !sent.exchange(true, ordering: .relaxed) { kill(getpid(), SIGINT) }
                    let deadline = ContinuousClock.now + .seconds(10)
                    while cancel?.isCancelled == false, ContinuousClock.now < deadline { usleep(1_000) }
                }
            }
        #endif
        return try compare(plan, reading, progress: progress, cancel: cancel)
    }

    static func compare(
        _ plan: Plan, _ reading: Reading, progress: DuplicateProgress? = nil, cancel: CancelToken? = nil
    ) throws -> Result {
        let cancel = cancel ?? CancelToken()
        let progress = progress ?? DuplicateProgress()
        progress.start(files: plan.files, bytes: plan.bytes)
        var skipped = plan.skipped

        let ends = try split(plan.groups, reading, whole: false, progress, cancel, &skipped)
        let alike = ends.map(\.files).filter(isWorthReading)
        let read = try split(alike, reading, whole: true, progress, cancel, &skipped)

        var groups: [DuplicateGroup] = []
        for (digest, files) in read where isWorthReading(files) {
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            groups.append(
                DuplicateGroup(
                    id: "\(ruleId)#\(hex.prefix(12))", size: files[0].stamp.size, sha256: hex,
                    files: files.sorted(by: keptBefore).map { e in
                        DuplicateFile(
                            id: e.id, path: e.path, bytes: e.facts.frees, added: e.added, stays: e.stays,
                            alsoAt: e.alsoAt, stamp: e.stamp)
                    }, home: plan.home, minBytes: plan.minBytes))
        }
        func bytes(_ g: DuplicateGroup) -> Int64 { g.offered.reduce(0) { $0 + $1.bytes } }
        groups.sort { bytes($0) != bytes($1) ? bytes($0) > bytes($1) : $0.sha256 < $1.sha256 }
        return Result(
            groups: groups, skipped: skipped.sorted { $0.path < $1.path },
            filesRead: read.reduce(0) { $0 + $1.files.count },
            bytesRead: read.reduce(0) { $0 + $1.files.reduce(0) { $0 + $1.stamp.size } })
    }

    private enum Outcome: Sendable {
        case digest(SHA256.Digest)
        case skipped(Skipped.Reason)
        case cancelled
    }

    /// What the reader threads share.
    private final class Work: Sendable {
        let next = Atomic<Int>(0)
        let outcomes: Mutex<[Outcome?]>
        init(count: Int) { outcomes = Mutex(Array(repeating: nil, count: count)) }
    }

    /// Splits each group by the digest of its files: of their ends, or of their whole contents.
    private static func split(
        _ groups: [[Entry]], _ reading: Reading, whole: Bool, _ progress: DuplicateProgress, _ cancel: CancelToken,
        _ skipped: inout [Skipped]
    ) throws -> [(digest: SHA256.Digest, files: [Entry])] {
        let files = groups.flatMap { $0 }
        let work = Work(count: files.count)
        read(count: files.count, reading, bufferBytes: whole ? reading.bufferBytes : endBytes, work, cancel) {
            i, buffer in
            var done: Int64 = 0
            let outcome = digest(files[i], whole: whole, buffer, reading, cancel) { n in
                guard whole else { return }
                done += n
                progress.read(n)
            }
            if whole { progress.finish(rest: files[i].stamp.size - done) }
            return outcome
        }
        if cancel.isCancelled { throw CancellationError() }

        let outcomes = work.outcomes.withLock { $0 }
        var out: [(digest: SHA256.Digest, files: [Entry])] = []
        var start = 0
        for group in groups {
            var slots: [SHA256.Digest: Int] = [:]
            let first = out.count
            for (i, e) in group.enumerated() {
                switch outcomes[start + i] {
                case .digest(let d):
                    if let slot = slots[d] {
                        out[slot].files.append(e)
                    } else {
                        slots[d] = out.count
                        out.append((d, [e]))
                    }
                case .skipped(let why):
                    skipped.append(Skipped(path: e.path, why: why))
                    if !whole { progress.finish(rest: e.stamp.size) }
                // No reader could turn downloads off.
                case .cancelled, nil:
                    skipped.append(Skipped(path: e.path, why: .unreadable(ENOTSUP)))
                    progress.finish(rest: e.stamp.size)
                }
            }
            if !whole {
                for (_, rest) in out[first...] where !isWorthReading(rest) {
                    for e in rest { progress.finish(rest: e.stamp.size) }
                }
            }
            start += group.count
        }
        return out
    }

    /// Runs `body` for every index on the reader threads and waits for them. Each thread sets its own I/O policy, so
    /// nothing changes for the rest of the process: low disk priority, no access-time updates (`large-old-files` uses
    /// that time) and no download of cloud files.
    private static func read(
        count: Int, _ reading: Reading, bufferBytes: Int, _ work: Work, _ cancel: CancelToken,
        _ body: @escaping @Sendable (Int, UnsafeMutableRawBufferPointer) -> Outcome
    ) {
        let group = DispatchGroup()
        for _ in 0..<min(reading.readers, count) {
            group.enter()
            let thread = Thread {
                defer { group.leave() }
                _ = setiopolicy_np(
                    IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, reading.background ? IOPOL_THROTTLE : IOPOL_UTILITY)
                _ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF)
                guard
                    setiopolicy_np(
                        IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                        IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
                else { return }
                let buffer = UnsafeMutableRawBufferPointer.allocate(
                    byteCount: bufferBytes, alignment: Int(getpagesize()))
                defer { buffer.deallocate() }
                while !cancel.isCancelled {
                    let i = work.next.wrappingAdd(1, ordering: .relaxed).oldValue
                    guard i < count else { return }
                    let outcome = body(i, buffer)
                    work.outcomes.withLock { $0[i] = outcome }
                }
            }
            thread.qualityOfService = reading.background ? .background : .utility
            thread.start()
        }
        group.wait()
    }

    /// Bytes read at each end of a file before the whole of it.
    private static let endBytes = 64 << 10

    /// Hashes a file, or its two ends, through one descriptor. The file must have the stamp of the plan before the
    /// first read and after the last one.
    private static func digest(
        _ e: Entry, whole: Bool, _ buffer: UnsafeMutableRawBufferPointer, _ reading: Reading, _ cancel: CancelToken,
        onRead: (Int64) -> Void
    ) -> Outcome {
        // O_NONBLOCK: a FIFO that took the path must not block the open.
        let fd = open(e.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .skipped(reason(errno)) }
        defer { close(fd) }
        func refusal() -> Skipped.Reason? {
            do throws(FileFacts.ReadError) {
                let now = try FileFacts.read(fd: fd)
                let flags = reading.flags?(e.path, now.flags) ?? now.flags
                if flags & UInt32(SF_DATALESS) != 0 { return .cloudOnly }
                return now.stamp.proves(e.stamp) ? nil : .changed
            } catch {
                return reason(error)
            }
        }
        if let why = refusal() { return .skipped(why) }
        _ = fcntl(fd, F_NOCACHE, 1)

        var hash = SHA256()
        let size = e.stamp.size, end = Int64(endBytes)
        for range in whole ? [0..<size] : [0..<min(end, size), max(0, size - end)..<size] {
            var offset = range.lowerBound
            while offset < range.upperBound {
                if cancel.isCancelled { return .cancelled }
                if whole { reading.beforeRead?(e.path, offset) }
                let n = pread(fd, buffer.baseAddress!, Int(min(Int64(buffer.count), range.upperBound - offset)), offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return .skipped(reason(errno))
                }
                if n == 0 { return .skipped(.changed) }  // truncated
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
                offset += Int64(n)
                onRead(Int64(n))
            }
        }
        if let why = refusal() { return .skipped(why) }
        return .digest(hash.finalize())
    }
}
