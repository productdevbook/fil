@testable import CleanCore
import Darwin
import Foundation
import ScanCore
import Synchronization
import Testing
import TestSupport

// F-080 (chapter 04 §12.10): files with the same content, and the re-check before one of them moves. Fixtures of a few
// MiB with a threshold of 2 MiB instead of 50; the Trash is a fixture too.

private let mib = 1 << 20
private let minBytes = Int64(2 * mib)

private func random(_ size: Int) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: size)
    arc4random_buf(&b, size)
    return b
}

private func errnoError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private func run(_ tool: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
}

/// Overwrites bytes in place, like a program that edits the file.
private func poke(_ path: String, at offset: Int, _ bytes: [UInt8]) {
    let fd = open(path, O_WRONLY)
    #expect(fd >= 0 && pwrite(fd, bytes, bytes.count, off_t(offset)) == bytes.count)
    close(fd)
}

/// Sets the time the file was added to its folder.
private func setAdded(_ path: String, _ seconds: Int64) {
    var list = attrlist()
    list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    list.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
    var time = timespec(tv_sec: Int(seconds), tv_nsec: 0)
    #expect(setattrlist(path, &list, &time, MemoryLayout<timespec>.size, 0) == 0)
}

/// Maps the file shared; the caller unmaps it.
private func map(_ path: String, _ size: Int, writable: Bool) -> UnsafeMutableRawPointer {
    let fd = open(path, writable ? O_RDWR : O_RDONLY)
    defer { close(fd) }
    let p = mmap(nil, size, writable ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0)!
    #expect(p != MAP_FAILED)
    return p
}

extension Fixture {
    fileprivate func put(_ rel: String, _ bytes: [UInt8]) throws {
        try mkdir((rel as NSString).deletingLastPathComponent)
        let fd = open(path(rel), O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        guard fd >= 0 else { throw errnoError() }
        defer { close(fd) }
        guard write(fd, bytes, bytes.count) == bytes.count, fsync(fd) == 0 else { throw errnoError() }
    }

    fileprivate func clone(_ from: String, _ to: String) throws {
        try mkdir((to as NSString).deletingLastPathComponent)
        guard clonefile(path(from), path(to), 0) == 0 else { throw errnoError() }
    }

    fileprivate func scanTree() throws -> DiskTree {
        var options = ScanOptions(strictHardlinks: false)
        options.largeFileMin = minBytes
        return try Scanner.scan(root, options: options)
    }

    fileprivate func plan(
        _ tree: DiskTree? = nil, listed: [Candidate] = [], only: Set<String>? = nil,
        inUse: @Sendable (String) -> Bool = { _ in false }
    ) throws -> Duplicates.Plan {
        Duplicates.plan(
            tree: try tree ?? scanTree(), home: root, listed: listed, isInUse: inUse, onlySizesOf: only,
            minBytes: minBytes)
    }

    fileprivate func find(_ reading: Duplicates.Reading = .init(bufferBytes: mib)) throws -> Duplicates.Result {
        try Duplicates.compare(plan(), reading)
    }
}

/// `kept | offered… | stays: reason…`, by file name, so a test compares one string.
private func text(_ g: DuplicateGroup) -> String {
    func name(_ f: DuplicateFile) -> String { (f.path as NSString).lastPathComponent }
    let stays = g.files.dropFirst().filter { $0.stays != nil }.map { "\(name($0)):\($0.stays!.rawValue)" }
    return ([name(g.files[0]), "|"] + g.offered.map(name) + (stays.isEmpty ? [] : ["|"] + stays))
        .joined(separator: " ")
}

@Suite("duplicate files: compare")
struct DuplicatesTests {
    @Test("copies are found; a different byte at the start or in the middle is not a copy")
    func copies() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib + 5)
            for name in ["a", "bb", "ccc"] { try f.put("Files/\(name)", a) }
            for (dir, offset) in [("head", 10), ("middle", 2 * mib)] {
                var x = random(4 * mib)
                try f.put("\(dir)/a", x)
                x[offset] ^= 1
                try f.put("\(dir)/b", x)
            }
            let progress = DuplicateProgress()
            let plan = try f.plan()
            #expect(plan.files == 7 && plan.bytes == Int64(3 * (3 * mib + 5) + 4 * 4 * mib))
            let r = try Duplicates.compare(plan, progress: progress)
            #expect(r.groups.map(text) == ["a | bb ccc"] && r.skipped.isEmpty)
            // The pair that differs in its first 64 KiB is not read to the end.
            #expect(r.filesRead == 5 && r.bytesRead == Int64(3 * (3 * mib + 5) + 2 * 4 * mib))
            #expect(progress.files == 7 && progress.totalFiles == 7)
            #expect(progress.bytes == plan.bytes && progress.totalBytes == plan.bytes)
            let g = try #require(r.groups.first)
            #expect(g.size == Int64(a.count) && g.sha256.count == 64)
            #expect(g.id == "duplicates#" + g.sha256.prefix(12))
            #expect(g.files.map(\.id) == ["duplicates:Files/a", "duplicates:Files/bb", "duplicates:Files/ccc"])
        }
    }

    @Test("files whose names start with a joining scalar", arguments: JoiningNameTests.names)
    func joiningNames(_ name: String) async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let x = random(3 * mib)
        try f.put("Downloads/" + name, x)
        try f.put(name, x)
        try f.put("Music/Music/" + name, x)
        // Hidden, and below a folder that is offered already.
        try f.put(".\(name)/a", x)
        try f.put("listed/" + name, x)
        let listed = Candidate(id: "logs:listed", ruleId: "logs", path: f.path("listed"), bytes: 1, safety: .safe)
        let g = try #require(
            try Duplicates.compare(f.plan(listed: [listed]), .init(bufferBytes: mib)).groups.first)
        #expect(g.files.map(\.id) == ["duplicates:" + name, "duplicates:Downloads/" + name])
        // The file directly in home may be the one that moves.
        let chosen = try #require(g.candidates(moving: ["duplicates:" + name]))
        #expect(chosen.first?.note == .duplicate(of: "Downloads/" + name))
        #expect(g.candidates(moving: ["duplicates:Downloads/" + name])?.first?.note == .duplicate(of: name))
        let trash = FakeTrasher(trashDir: trashDir.root)
        let results = await Cleanup.execute(chosen, home: f.root, trasher: trash)
        guard case .trashed? = results.first?.1 else { Issue.record("\(results)"); return }
        #expect(!f.exists(name) && f.exists("Downloads/" + name) && trash.movedItems.count == 1)
    }

    @Test("clones of one file are neither read nor reported; an independent copy of them is offered")
    func clones() throws {
        try Fixture.with("home") { f in
            try f.put("only/a", random(3 * mib))
            try f.clone("only/a", "only/b")
            #expect(try f.plan().files == 0)
            let x = random(4 * mib)
            try f.put("mixed/copy", x)
            try f.put("mixed/original", x)
            try f.clone("mixed/original", "mixed/original2")
            let r = try f.find()
            // The clone pair stays although its names are longer: only the copy frees anything.
            #expect(r.groups.map(text) == ["original | copy"])
            let g = try #require(r.groups.first)
            #expect(g.files[0].stays == .sharesData && g.files[0].alsoAt == [f.path("mixed/original2")])
            #expect(g.files[1].bytes >= Int64(4 * mib))
        }
    }

    @Test("a clone that was partly rewritten with the same bytes is not offered")
    func partialClone() throws {
        try Fixture.with("home") { f in
            let a = random(8 * mib)
            try f.put("a", a)
            try f.clone("a", "b")
            poke(f.path("b"), at: 4 * mib, Array(a[(4 * mib)..<(5 * mib)]))
            sync()
            let facts = try FileFacts.read(path: f.path("b"))
            #expect(!facts.sharesAllBlocks && facts.alloc >= Int64(8 * mib) && facts.frees < minBytes)
            #expect(try f.find().groups.isEmpty)
            // With an independent copy both clones stay and the copy goes.
            try f.put("z", a)
            #expect(try f.find().groups.map(text) == ["a | z | b:sharesData"])
        }
    }

    @Test("hard links are one file; it stays and an independent copy is offered")
    func hardLinks() throws {
        try Fixture.with("home") { f in
            try f.put("only/a", random(3 * mib))
            try f.link("only/a", to: "only/b")
            #expect(try f.plan().files == 0)
            let x = random(4 * mib)
            try f.put("c", x)
            try f.put("linked/x1", x)
            try f.link("linked/x1", to: "linked/x2")
            let r = try f.find()
            #expect(r.groups.map(text) == ["x1 | c"])
            #expect(r.groups[0].files[0].stays == .hardLink)
            #expect(r.groups[0].files[0].alsoAt == [f.path("linked/x2")])
        }
    }

    @Test("sparse and compressed files count what they free")
    func sparseAndCompressed() throws {
        try Fixture.with("home") { f in
            let part = random(3 * mib)
            try f.put("s/dense", part + [UInt8](repeating: 0, count: 17 * mib))
            #expect(FileManager.default.createFile(atPath: f.path("s/sparse"), contents: nil))
            poke(f.path("s/sparse"), at: 0, part)
            #expect(truncate(f.path("s/sparse"), off_t(20 * mib)) == 0)
            var half = random(12 * mib)
            for i in stride(from: 0, to: half.count, by: 2) { half[i] = 0 }
            try f.put("c/plain", half)
            try run("/usr/bin/ditto", ["--hfsCompression", "--noclone", f.path("c/plain"), f.path("c/packed-file")])
            sync()
            let packed = try FileFacts.read(path: f.path("c/packed-file"))
            #expect(packed.flags & UInt32(UF_COMPRESSED) != 0 && packed.alloc < Int64(12 * mib))
            let r = try f.find()
            #expect(Set(r.groups.map(text)) == ["dense | sparse", "plain | packed-file"])
            #expect(r.groups[0].offered[0].bytes >= r.groups[1].offered[0].bytes)
            let offered = Dictionary(uniqueKeysWithValues: r.groups.flatMap(\.offered).map { ($0.id, $0.bytes) })
            #expect(offered["duplicates:c/packed-file"] == packed.alloc)
            let sparse = try #require(offered["duplicates:s/sparse"])
            #expect(sparse >= Int64(3 * mib) && sparse < Int64(20 * mib))
        }
    }

    @Test("which copy stays: immovable, outside Downloads, added first, shorter path, byte order")
    func order() throws {
        try Fixture.with("home") { f in
            let sets: [(files: [String], added: [Int64], stays: String)] = [
                (["Downloads/r1", "Work/repo/r-long-name"], [1, 2], "r-long-name | r1"),
                (["Downloads/d1", "Movies/deep/d-long-name"], [1, 2], "d-long-name | d1"),
                (["Movies/late", "Movies/x/early-name"], [9, 5], "early-name | late"),
                (["Movies/unknown", "Movies/x/known-name"], [0, 5], "known-name | unknown"),
                (["Movies/longer-name", "Movies/short"], [5, 5], "short | longer-name"),
                (["Movies/sB", "Movies/sA"], [5, 5], "sA | sB"),
            ]
            try f.mkdir("Work/repo/.git")
            for (n, s) in sets.enumerated() {
                let x = random((3 + n) * mib)
                for (file, time) in zip(s.files, s.added) {
                    try f.put(file, x)
                    setAdded(f.path(file), time)
                }
            }
            let tree = try f.scanTree()
            #expect(Set(tree.largeFiles.map(\.added)) == [0, 1, 2, 5, 9])
            let plan = try f.plan(tree)
            let one = try Duplicates.compare(plan, light: true), four = try Duplicates.compare(plan)
            #expect(Set(four.groups.map(text)) == Set(sets.map(\.stays)))
            #expect(one.groups.map(\.id) == four.groups.map(\.id))
            #expect(one.groups.map(text) == four.groups.map(text))
        }
    }

    @Test("a file in a git repository, bare ones included, or one a process has open stays")
    func repositoriesAndInUse() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib), b = random(4 * mib), c = random(5 * mib), d = random(6 * mib)
            try f.mkdir("one/.git")
            try f.put("one/assets/a1", a)
            try f.put("two/a2", a)
            // A worktree has a .git file; both copies are in a repository, so nothing is offered.
            try f.put("tree/.git", Array("gitdir: x".utf8))
            try f.put("tree/b1", b)
            try f.put("one/b2", b)
            for sub in ["objects/pack", "refs"] { try f.mkdir("mirror.git/\(sub)") }
            try f.put("mirror.git/objects/pack/c1", c)
            try f.put("c2", c)
            try f.put("open", d)
            try f.put("idle", d)
            let plan = try f.plan(inUse: { $0.hasSuffix("/open") })
            let r = try Duplicates.compare(plan)
            #expect(Set(r.groups.map(text)) == ["a1 | a2", "c1 | c2", "open | idle"])
            let reasons = Dictionary(
                uniqueKeysWithValues: r.groups.map { (text($0), $0.files[0].stays) })
            #expect(reasons["a1 | a2"] == .inRepository && reasons["c1 | c2"] == .inRepository)
            #expect(reasons["open | idle"] == .inUse)
        }
    }

    @Test("excluded places, folders a rule lists, and the threshold")
    func exclusions() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            try f.put("keep", a)
            let out = [
                "Library/x/a", ".hidden/a", "Docs/.a", "Pictures/P.photoslibrary/a", "Music/Music/Media/a",
                "Music/iTunes/a", "Movies/TV/a", "Virtual Machines.localized/a", "Docs/disk.vmdk", "App.app/a",
                "go/pkg/mod/a", "Build/listed/deep/a",
            ]
            for o in out { try f.put(o, a) }
            let listed = Candidate(
                id: "r:l", ruleId: "r", path: f.path("Build/listed"), bytes: 1, safety: .safe)
            #expect(try f.plan(listed: [listed]).files == 0)
            // Without that candidate, or when it is only shown, the folder takes part.
            #expect(try f.plan().files == 2)
            let shown = Candidate(
                id: "r:l", ruleId: "r", path: f.path("Build/listed"), bytes: 1, safety: .safe, removal: .none)
            #expect(try f.plan(listed: [shown]).files == 2)
            // The public call uses 50 MiB.
            #expect(
                Duplicates.plan(tree: try f.scanTree(), home: f.root, listed: [], isInUse: { _ in false }).files == 0)
            #expect(Duplicates.minBytes == 50 << 20)
        }
    }

    @Test("a file of a document package, a project's build output or dependencies, or a tagged cache takes no part")
    func partOfSomething() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            for (marker, file) in [
                ("one/package.json", "one/node_modules/tool/bin"), ("two/package.json", "two/node_modules/tool/bin"),
                ("rust/Cargo.toml", "rust/target/release/bin"), ("mac/App.xcodeproj/project.pbxproj", "mac/build/bin"),
                ("env/venv/pyvenv.cfg", "env/venv/lib/bin"), ("models/CACHEDIR.TAG", "models/deep/bin"),
            ] {
                try f.put(marker, [1])
                try f.put(file, a)
            }
            // The system knows this type of folder; it is not one of the excluded suffixes.
            try f.put("Notes.rtfd/movie", a)
            // None of these folders is listed (they are in use), and still nothing is compared.
            #expect(try f.plan().files == 0)
            try f.put("other/node_modules/bin", a)  // no package.json beside it
            try f.put("build/bin", a)
            #expect(try f.plan().files == 2)
        }
    }

    @Test("only the sizes of the named files are compared")
    func onlySizes() throws {
        try Fixture.with("home") { f in
            for (name, n) in [("a", 3), ("b", 4)] {
                let x = random(n * mib)
                try f.put("\(name)1", x)
                try f.put("\(name)2", x)
            }
            #expect(try f.plan().files == 4)
            #expect(try Duplicates.compare(f.plan(only: ["duplicates:a2"])).groups.map(text) == ["a1 | a2"])
            #expect(try f.plan(only: ["duplicates:nothing"]).files == 0)
        }
    }

    @Test("a file that cannot be read, or is a cloud placeholder, is skipped with the reason and never read")
    func unreadable() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            for n in ["a1", "a2", "denied", "cloud"] { try f.put(n, a) }
            try f.chmod("denied", 0)
            let read = Mutex<Set<String>>([])
            var reading = Duplicates.Reading(bufferBytes: mib)
            reading.flags = { $0.hasSuffix("/cloud") ? $1 | UInt32(SF_DATALESS) : $1 }
            reading.beforeRead = { path, _ in read.withLock { _ = $0.insert((path as NSString).lastPathComponent) } }
            let r = try f.find(reading)
            #expect(r.groups.map(text) == ["a1 | a2"])
            #expect(
                r.skipped == [
                    .init(path: f.path("cloud"), why: .cloudOnly),
                    .init(path: f.path("denied"), why: .unreadable(EACCES)),
                ])
            #expect(read.withLock { $0 } == ["a1", "a2"])
        }
    }

    @Test(
        "a file that changes while it is read is skipped",
        arguments: ["write", "touch back", "truncate", "append", "map"])
    func changesDuringRead(_ how: String) throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            try f.put("a", a)
            try f.put("b", a)
            var reading = Duplicates.Reading(bufferBytes: mib)
            reading.beforeRead = { path, offset in
                guard path.hasSuffix("/b"), offset == Int64(mib) else { return }
                switch how {
                case "write": poke(path, at: 5, [a[5] ^ 1])
                case "touch back":
                    var st = stat()
                    lstat(path, &st)
                    poke(path, at: 5, [a[5] ^ 1])
                    var times = [st.st_atimespec, st.st_mtimespec]
                    utimensat(AT_FDCWD, path, &times, 0)
                case "truncate": truncate(path, off_t(mib))
                case "append": poke(path, at: a.count, [1])
                default:
                    let p = map(path, a.count, writable: true)
                    p.storeBytes(of: a[5] ^ 1, toByteOffset: 5, as: UInt8.self)
                    munmap(p, a.count)
                }
            }
            let r = try f.find(reading)
            #expect(r.groups.isEmpty && r.skipped == [.init(path: f.path("b"), why: .changed)])
        }
    }

    @Test("changed between the scan or the plan and the compare, or mapped for writing: skipped")
    func changedBefore() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            for n in ["a", "b", "c", "d", "e"] { try f.put(n, a) }
            let tree = try f.scanTree()
            try f.remove("c")  // gone
            try f.remove("d")
            try f.put("d", a)  // another file
            let p = map(f.path("e"), a.count, writable: true)
            let plan = try f.plan(tree)
            munmap(p, a.count)
            #expect(plan.files == 2)
            #expect(plan.skipped.map(\.why) == [.changed, .changed, .changed])
            poke(f.path("b"), at: 0, [a[0]])  // the same byte
            let r = try Duplicates.compare(plan)
            #expect(r.groups.isEmpty && r.skipped.map(\.path) == ["b", "c", "d", "e"].map(f.path))
        }
    }

    @Test("a path that became a FIFO neither blocks the compare nor lets the copy move")
    func fifo() async throws {
        try await Fixture.withAsync("home") { f in
            let a = random(3 * mib)
            try f.put("a", a)
            try f.put("b", a)
            var reading = Duplicates.Reading(bufferBytes: mib)
            reading.beforeRead = { path, offset in
                guard path.hasSuffix("/b"), offset == Int64(mib) else { return }
                unlink(path)
                mkfifo(path, 0o644)
            }
            let plan = try f.plan()
            let r = try Duplicates.compare(plan, reading)
            let g = try #require(r.groups.first)  // the open file was read to its end
            let trash = FakeTrasher(trashDir: f.path("T"))
            let items = try #require(g.candidates(moving: ["duplicates:b"]))
            let results = await Cleanup.execute(items, home: f.root, trasher: trash)
            guard case .failed(.pathChanged)? = results.first?.1 else { Issue.record("\(results)"); return }
            #expect(trash.movedItems.isEmpty)
            let again = try Duplicates.compare(plan)
            #expect(again.groups.isEmpty && again.skipped == [.init(path: f.path("b"), why: .changed)])
        }
    }

    @Test("a cancel stops before the next read and gives no result", arguments: [1, 4])
    func cancel(_ readers: Int) throws {
        try Fixture.with("home") { f in
            let a = random(8 * mib)
            for n in ["a", "b", "c", "d", "e"] { try f.put(n, a) }
            let token = CancelToken()
            let after = Atomic<Int>(0)
            var reading = Duplicates.Reading(readers: readers, bufferBytes: mib)
            reading.beforeRead = { _, offset in
                if token.isCancelled { after.wrappingAdd(1, ordering: .relaxed) }
                if offset == Int64(2 * mib) { token.cancel() }
            }
            let plan = try f.plan()
            let progress = DuplicateProgress()
            #expect(throws: CancellationError.self) {
                try Duplicates.compare(plan, reading, progress: progress, cancel: token)
            }
            // Each other reader may be between its check and its read once.
            #expect(after.load(ordering: .relaxed) < readers)
            #expect(progress.bytes < progress.totalBytes)
            // Set before the start: nothing is read at all.
            let none = DuplicateProgress()
            #expect(throws: CancellationError.self) { try Duplicates.compare(plan, progress: none, cancel: token) }
            #expect(none.bytes == 0 && none.files == 0)
        }
    }

    @Test("access times and the process's I/O policies stay as they are")
    func noTraces() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            for n in ["a", "b"] {
                try f.put(n, a)
                var times = [
                    timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000_100, tv_nsec: 0),
                ]
                #expect(utimensat(AT_FDCWD, f.path(n), &times, 0) == 0)
            }
            let kinds = [IOPOL_TYPE_DISK, IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES]
            func policies() -> [Int32] {
                [IOPOL_SCOPE_PROCESS, IOPOL_SCOPE_THREAD].flatMap { s in kinds.map { getiopolicy_np($0, s) } }
            }
            let plan = try f.plan()  // the scan turns downloads off for the process
            let before = policies()
            #expect(try Duplicates.compare(plan).groups.count == 1)
            #expect(policies() == before)
            for n in ["a", "b"] {
                var st = stat()
                #expect(lstat(f.path(n), &st) == 0 && st.st_atimespec.tv_sec == 1_000_000_000)
            }
        }
    }

    @Test("the kept copy is the first one not chosen; one always stays")
    func choosing() throws {
        try Fixture.with("home") { f in
            let a = random(3 * mib)
            try f.mkdir("repo/.git")
            for n in ["repo/r", "a", "bb"] { try f.put(n, a) }
            let g = try #require(try f.find().groups.first)
            #expect(text(g) == "r | a bb")
            let (r, a1, b1) = ("duplicates:repo/r", "duplicates:a", "duplicates:bb")
            let both = try #require(g.candidates(moving: [a1, b1]))
            #expect(both.map(\.id) == [a1, b1])
            #expect(
                both.allSatisfy {
                    $0.ruleId == "duplicates" && $0.safety == .review && $0.isFile && $0.removal == .trash
                        && $0.duplicate?.keptPath == f.path("repo/r") && $0.bytes >= minBytes
                })
            #expect(both[0].note?.description == "same content as repo/r")
            #expect(both[0].withGroup(nil).duplicate == both[0].duplicate)
            #expect(g.candidates(moving: [r, a1, b1]) == nil)
            // Choosing the default kept copy makes the next file the kept one; a file that stays is never moved.
            let other = try #require(g.candidates(moving: [r, a1]))
            #expect(other.map(\.id) == [a1] && other[0].duplicate?.keptPath == f.path("bb"))
            #expect(g.candidates(moving: [])?.isEmpty == true)
        }
    }

    @Test("no rule and no pack has the id")
    func notARule() {
        #expect(!Rules.all.contains { $0.id == Duplicates.ruleId })
        #expect(Rules.reservedPackIds.contains(Duplicates.ruleId))
    }
}

@Suite("duplicate files: the check before the move")
struct DuplicateRecheckTests {
    enum Change: String, CaseIterable, Sendable {
        case nothing, keptAttribute, keptOpened, keptMappedReadOnly, keptCloned
        case keptByte, keptSameBytes, keptMapped, keptDeleted, keptReplaced, keptSymlink, keptFolderSymlink, keptFIFO
        case copyByte, copySameBytes, copyReplaced, copyLinked, copyCloned

        var refusal: Cleanup.Failure? {
            switch self {
            case .nothing, .keptAttribute, .keptOpened, .keptMappedReadOnly, .keptCloned: nil
            case .keptByte, .keptSameBytes, .keptMapped, .keptDeleted, .keptReplaced, .keptSymlink,
                .keptFolderSymlink, .keptFIFO:
                .keptCopyChanged
            case .copyByte, .copySameBytes, .copyReplaced, .copyLinked: .pathChanged
            case .copyCloned: .sharesData
            }
        }
    }

    @Test("a change after the compare", arguments: Change.allCases)
    func change(_ change: Change) async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let content = random(3 * mib)
        try f.put("k/kept", content)
        try f.put("longer/copy", content)
        let g = try #require(try f.find().groups.first)
        #expect(text(g) == "kept | copy")
        let items = try #require(g.candidates(moving: ["duplicates:longer/copy"]))
        let kept = f.path("k/kept"), copy = f.path("longer/copy")
        var mapped: UnsafeMutableRawPointer?
        var opened: Int32 = -1
        switch change {
        case .nothing: break
        case .keptAttribute: #expect(setxattr(kept, "com.example.used", "x", 1, 0, 0) == 0)
        case .keptOpened: opened = open(kept, O_RDWR)
        case .keptMappedReadOnly: mapped = map(kept, content.count, writable: false)
        case .keptCloned: try f.clone("k/kept", "k/other")
        case .keptByte:
            var st = stat()
            #expect(lstat(kept, &st) == 0)
            poke(kept, at: 2 * mib, [content[2 * mib] ^ 1])
            var times = [st.st_atimespec, st.st_mtimespec]
            #expect(utimensat(AT_FDCWD, kept, &times, 0) == 0)
            var after = stat()
            #expect(lstat(kept, &after) == 0 && after.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec)
        case .keptSameBytes: poke(kept, at: 0, Array(content[..<4096]))
        case .keptMapped: mapped = map(kept, content.count, writable: true)
        case .keptDeleted: try f.remove("k/kept")
        case .keptReplaced:
            try f.put("k/new", content)
            try f.rename("k/new", to: "k/kept")
        case .keptSymlink:
            try f.remove("k/kept")
            try f.symlink(copy, at: "k/kept")
        case .keptFolderSymlink:
            try f.move("k", to: "moved")
            try f.symlink(f.path("moved"), at: "k")
        case .keptFIFO:
            try f.remove("k/kept")
            #expect(mkfifo(kept, 0o644) == 0)
        case .copyByte: poke(copy, at: 2 * mib, [content[2 * mib] ^ 1])
        case .copySameBytes: poke(copy, at: 0, Array(content[..<4096]))
        case .copyReplaced:
            try f.put("longer/new", content)
            try f.rename("longer/new", to: "longer/copy")
        case .copyLinked: try f.link("longer/copy", to: "longer/second")
        case .copyCloned: try f.clone("longer/copy", "longer/second")
        }
        defer {
            if let mapped { munmap(mapped, content.count) }
            if opened >= 0 { close(opened) }
        }
        let trash = FakeTrasher(trashDir: trashDir.root)
        let results = await Cleanup.execute(items, home: f.root, trasher: trash)
        #expect(results.count == 1)
        switch (results.first?.1, change.refusal) {
        case (.trashed?, nil): #expect(trash.movedItems.count == 1 && !f.exists("longer/copy"))
        case (.failed(let why)?, let expected?):
            #expect(why == expected)
            #expect(trash.movedItems.isEmpty && f.exists("longer/copy"))
        default: Issue.record("\(change): \(results)")
        }
    }

    @Test("every copy is checked right before its own move: two plans that keep each other's file move only one")
    func eachOther() async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let content = random(3 * mib)
        for n in ["a", "bb"] { try f.put(n, content) }
        let g = try #require(try f.find().groups.first)
        let items = try ["duplicates:a", "duplicates:bb"].flatMap { try #require(g.candidates(moving: [$0])) }
        let results = await Cleanup.execute(
            items, home: f.root, trasher: FakeTrasher(trashDir: trashDir.root))
        guard results.count == 2, case .trashed = results[0].1, case .failed(.keptCopyChanged) = results[1].1 else {
            Issue.record("\(results)")
            return
        }
        #expect(!f.exists("a") && f.exists("bb"))
    }

    /// Calls `before` when an item is about to move: its checks are done.
    private struct PausingTrasher: Trasher {
        let inner: FakeTrasher
        let before: @Sendable () -> Void
        func trash(_ url: URL) throws -> URL? {
            before()
            return try inner.trash(url)
        }
    }

    @Test("two runs at the same time that keep each other's file move only one, and a cancel ends the wait")
    func eachOtherAtTheSameTime() async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let home = f.root
        let content = random(3 * mib)
        for n in ["a", "bb"] { try f.put(n, content) }
        let g = try #require(try f.find().groups.first)
        let first = try #require(g.candidates(moving: ["duplicates:a"]))
        let second = try #require(g.candidates(moving: ["duplicates:bb"]))
        let trash = FakeTrasher(trashDir: trashDir.root)
        typealias Report = (results: [(Candidate, Cleanup.Outcome)], stoppedEarly: Bool)
        let others = Mutex<[Task<Report, Never>]>([])
        // The other runs start after the first one has checked that `bb` stays, and get time to move it.
        let pausing = PausingTrasher(inner: trash) {
            let done = DispatchSemaphore(value: 0)
            let waiting = Task.detached {
                let r = await Cleanup.executeReporting(second, home: home, trasher: trash)
                done.signal()
                return r
            }
            let cancelled = Task.detached { await Cleanup.executeReporting(second, home: home, trasher: trash) }
            others.withLock { $0 = [waiting, cancelled] }
            _ = done.wait(timeout: .now() + 1)
            cancelled.cancel()
        }
        let results = await Cleanup.execute(first, home: home, trasher: pausing)
        guard case .trashed? = results.first?.1 else { Issue.record("\(results)"); return }
        let tasks = others.withLock { $0 }
        try #require(tasks.count == 2)
        let waited = await tasks[0].value, stopped = await tasks[1].value
        guard case .failed(.keptCopyChanged)? = waited.results.first?.1 else { Issue.record("\(waited)"); return }
        #expect(!waited.stoppedEarly && stopped.stoppedEarly && stopped.results.isEmpty)
        #expect(!f.exists("a") && f.exists("bb") && trash.movedItems.count == 1)
    }

    @Test("a copy fails, untouched, when another run keeps the lock too long")
    func busyLock() async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let content = random(3 * mib)
        for n in ["a", "bb"] { try f.put(n, content) }
        let copy = try #require(try f.find().groups.first?.candidates(moving: ["duplicates:bb"]))
        let trash = FakeTrasher(trashDir: trashDir.root)
        // What another run holds: `flock` counts per open file, also inside one process.
        let fd = open(f.root, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let busy = await Cleanup.executeReporting(
            copy, home: f.root, trasher: trash, lockTimeout: .milliseconds(50))
        guard case .failed(.duplicatesBusy)? = busy.results.first?.1 else { Issue.record("\(busy)"); return }
        #expect(!busy.stoppedEarly && f.exists("bb") && trash.movedItems.isEmpty)
        try #require(flock(fd, LOCK_UN) == 0)
        let free = await Cleanup.execute(copy, home: f.root, trasher: trash)
        guard case .trashed? = free.first?.1 else { Issue.record("\(free)"); return }
    }

    @Test("a run that holds duplicates and anything else touches nothing, whatever the order")
    func mixedRun() async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        let x = random(3 * mib)
        try f.put("Files/a", x)
        try f.put("kept/a", x)
        let g = try #require(try f.find().groups.first)
        let copy = try #require(g.candidates(moving: ["duplicates:Files/a"]))
        try #require(copy.count == 1)
        // The folder of the kept copy: moved after the copy, it would take the last one along.
        var st = stat()
        #expect(stat(f.path("kept"), &st) == 0)
        let folder = Candidate(
            id: "logs:kept", ruleId: "logs", path: f.path("kept"), bytes: 1, safety: .safe,
            fileID: FileID(dev: st.st_dev, ino: st.st_ino))
        let trash = FakeTrasher(trashDir: trashDir.root)
        for items in [copy + [folder], [folder] + copy] {
            let seen = Mutex<[String]>([])
            let r = await Cleanup.executeReporting(items, home: f.root, trasher: trash) { c, _ in
                seen.withLock { $0.append(c.id) }
            }
            #expect(!r.stoppedEarly && r.results.map(\.0.id) == items.map(\.id))
            #expect(seen.withLock { $0 } == items.map(\.id))
            for (_, outcome) in r.results {
                guard case .failed(.mixedRun) = outcome else { Issue.record("\(outcome)"); continue }
            }
        }
        #expect(trash.movedItems.isEmpty && f.exists("Files/a") && f.exists("kept/a"))
        // Each on its own is allowed.
        for items in [copy, [folder]] {
            let r = await Cleanup.execute(items, home: f.root, trasher: trash)
            guard case .trashed? = r.first?.1 else { Issue.record("\(r)"); continue }
        }
    }

    @Test("a duplicate without a proof, or one that names itself as the kept copy, is never moved")
    func noProof() async throws {
        let f = try Fixture(label: "home"), trashDir = try Fixture(label: "trash")
        defer { f.remove(); trashDir.remove() }
        try f.put("a", random(3 * mib))
        let stamp = try FileFacts.read(path: f.path("a")).stamp
        let own = DuplicateProof(stamp: stamp, keptPath: f.path("a"), keptStamp: stamp, minBytes: minBytes)
        let trash = FakeTrasher(trashDir: trashDir.root)
        for proof in [nil, own] {
            let c = Candidate(
                id: "duplicates:a", ruleId: Duplicates.ruleId, path: f.path("a"), bytes: 1, safety: .review,
                fileID: stamp.id, isFile: true, duplicate: proof)
            let results = await Cleanup.execute([c], home: f.root, trasher: trash)
            guard case .failed(.keptCopyChanged)? = results.first?.1 else { Issue.record("\(results)"); return }
        }
        #expect(trash.movedItems.isEmpty && f.exists("a"))
    }
}
