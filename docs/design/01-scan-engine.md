# 01 Scan engine

The full scan: how `fil scan` turns a directory into a `DiskTree`. This chapter covers the directory reader,
the parallel workers, the `DiskTree` layout and its invariants, the hard-link rules, cloud placeholders, the
device boundary, error accounting (`unreadable`, denied, `entryErrors`, `openError`), `ScanStats`, naive mode,
engine timings and the performance budget. Size rules for clones and firmlinks are in
[02 Size accounting](02-size-accounting.md); the FSEvents replay (incremental update) and the snapshot format are in
[03 Incremental and snapshots](03-incremental-and-snapshots.md) and only appear here where the scan engine serves
them.

Sources: `Sources/ScanCore/Scanner.swift`, `Sources/ScanCore/DiskTree.swift`, `Sources/ScanCore/DirMarker.swift`,
`Sources/ScanCore/Timings.swift`, with the CLI side in `Sources/fil/Scan.swift`, `Sources/fil/main.swift` and the access
checks in `Sources/ScanCore/Access.swift`.

Status tags: **[Exists]** is in the code today (file reference given); **[Change]** is in the code and changes
as described here (reason and issue given); **[New]** does not exist yet.

## 1. Goals and hard rules

- **[Exists]** One `getattrlistbulk` loop per directory, parallel workers (default 8). No syscall and no heap
  allocation per file on the hot path; work per directory (one `open`, one `close`, one lock round-trip, one
  `String` per child directory name) is allowed. (`Scanner.swift`, `DirReader.read`)
- **[Exists]** `alloc` of the root equals `du -skx <dir>` x 1024 exactly, for any tree the user can fully read.
  Check: `.build/release/fil scan <dir> --full --top 0` vs `du -skx <dir>`; `scripts/verify.sh` automates it.
- **[Exists]** Hard links count once; `SF_DATALESS` placeholders are never entered or downloaded; the scan never
  crosses into another device.
- **[Exists]** Symlinks are never followed (`O_NOFOLLOW` on open, `FSOPT_NOFOLLOW` on read; a symlink counts as
  a file with its own allocation).

## 2. Flow of a full scan

`Scanner.scan(_ path:, options:, progress:, cancel:)` (`Scanner.swift:42`) **[Exists]**:

| Step | Action | Notes |
|---|---|---|
| 1 | check point 1 (section 4.5) | A token already set: `CancellationError`, nothing is read. |
| 2 | `preventCloudDownloads()` | `setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)`: no access in this process can materialize a dataless file. |
| 3 | `lstat(path)` | Failure throws `POSIXError(errno)` (fallback `.EIO`). `st_dev` becomes `rootDev`, `st_ino` the root's `fileID`. |
| 4 | `eventId = FSEventsGetCurrentEventId()` | Taken **before** walking: anything that changes during the walk is replayed by the next update. |
| 5 | `scanStart = nowNanoseconds()` | `CLOCK_REALTIME`, ns since epoch: the hard-link birth cutoff of the next update. Taken **after** the event id (F-100): a file whose creation will not be replayed must be older than the cutoff, or the next update takes it for a new file when it meets a hard link to it. |
| 6 | Build `DiskTree` | `nodes = [DirNode(parent: -1, name: path, fileID: st_ino)]`, `volumeUUID = FSEventsCopyUUIDForDevice(rootDev)` as string (`""` if none), empty registries, `aliases = options.firmlinks.aliases(for: path)`, `largeFileMin` from the options. |
| 7 | `rescanSubtrees([0], ...)` | The parallel walk (section 4). Failed roots are ignored in a full scan: an unreadable root stays as an empty node. |
| 8 | check point 3 | A token set during the walk: `CancellationError`; the partial tree is released. |
| 9 | `compact()` | Drops the folders that vanished during the walk (section 9.1). Lap `walk` ends here. |
| 10 | watched link folders | `hardlinks.soleHolders()`: the folders that are the only one of the tree with a link to some inode get `linkDirs[id].watched` (chapter 03 §5.8). Lap `link folders`. |
| 11 | `listedUntil = nowNanoseconds()` | When the last folder had been read; the next update uses `scanStart…listedUntil` to find links made meanwhile (section 6.2). |
| 12 | `applyPreferredOriginals(tree)` | Moves each clone family to its original's directory (chapter 02). Lap `originals`. |
| 13 | `computeTotals()` | One reverse pass (section 5.4). Lap `totals`. |

The CLI (`Scan.swift:141`) then saves the snapshot (`Snapshot.save`, which calls `DiskTree.compact`) unless an
incremental update changed nothing, in which case `Snapshot.advance` moves only `eventId` and `scanStart`.

`rescanSubtrees(_ ids:, in:, options:, progress:, cancel:)` (`Scanner.swift:105`) **[Exists]** is shared by the full
scan and the incremental update. It runs one `ParallelScan` over the given existing nodes (whose old descendants must
already be dead), copies the roots' own sizes, facts and flags back, bulk-appends every discovered node with
its parent remapped (`local < rootCount ? ids[local] : base + local - rootCount`), adds the mount points, raw names,
large files and link folders found, merges `ScanStats`, and returns `[id: errno]` for roots whose directory is gone
(`DirOutcome.isGone`).

## 3. Directory reader (`DirReader`)

### 3.1 Open

**[Exists]** `open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` on the absolute path built by
appending `"/" + name` to the parent's path (`"/"` root uses `""` as base). On failure: `opened = false`,
`openError = errno`, `stats.openErrors = 1`, nothing else is read.

**[Exists] (#6)** A name that is not valid UTF-8 is still opened (`DirReader.parseEntry`, `Scanner.swift:727`):

- A child directory's name is decoded with `String(validatingCString:)`. When that fails, `DirNode.name` holds the
  display form with U+FFFD and the raw bytes go into the side table `DiskTree.rawNames: [Int32: [UInt8]]` (rare: no
  cost for valid names).
- Every path handed to a syscall is built from bytes: `DiskTree.cPath(of:)` (nil when `path(of:)` is exact) and
  `WorkItem.cPath`. Display paths keep using `path(of:)`.
- `openat(parentFd, rawName, ...)` was considered and rejected: the LIFO queue would have to keep one parent fd
  open per queued directory (fd exhaustion on wide trees).
- Snapshot: section `0x80000006`, written only when there is such a name (chapter 03 §6.2).

### 3.2 Attribute request

**[Exists]** `attrlist` with `bitmapcount = ATTR_BIT_MAP_COUNT` and options
`FSOPT_NOFOLLOW (0x1) | FSOPT_ATTR_CMN_EXTENDED (0x20)`. `FSOPT_PACK_INVAL_ATTRS` is **not** set, so an attribute
the kernel cannot return is omitted from the record and its bit is cleared in `ATTR_CMN_RETURNED_ATTRS`; the
parser checks every bit before reading.

Each record in the buffer is: `u32 length`, then the fields below in this exact order (sys/attr.h bit order,
except that `ERROR` always follows `RETURNED_ATTRS`). All loads are `loadUnaligned`.

| # | Group | Attribute | Bit | Bytes | Type | Requested | Used for |
|---|---|---|---|---|---|---|---|
| 1 | common | `ATTR_CMN_RETURNED_ATTRS` | 0x80000000 | 20 | `attribute_set_t` | always | which fields follow |
| 2 | common | `ATTR_CMN_ERROR` | 0x20000000 | 4 | `u32` | always | non-zero: entry dropped, `entryErrors += 1` |
| 3 | common | `ATTR_CMN_NAME` | 0x00000001 | 8 | `attrreference_t` | always | name = `fieldAddress + attr_dataoffset`, NUL-terminated |
| 4 | common | `ATTR_CMN_DEVID` | 0x00000002 | 4 | `dev_t` | always | device boundary (default `rootDev` if absent) |
| 5 | common | `ATTR_CMN_OBJTYPE` | 0x00000008 | 4 | `fsobj_type_t` | always | `VDIR`, `VREG`, other |
| 6 | common | `ATTR_CMN_MODTIME` | 0x00000400 | 16 | `timespec` | always | files: `newestModified`, `LargeFile.modified` (seconds); child directories: `childTimes` (ns, link folders) |
| 7 | common | `ATTR_CMN_CHGTIME` | 0x00000800 | 16 | `timespec` | only `Config.isReread` | hard links changed while the last run was reading (section 6.2) |
| 8 | common | `ATTR_CMN_ACCTIME` | 0x00001000 | 16 | `timespec` | always | `LargeFile.accessed` |
| 9 | common | `ATTR_CMN_FLAGS` | 0x00040000 | 4 | `u32` | always | `SF_DATALESS` (0x40000000) |
| 10 | common | `ATTR_CMN_USERACCESS` | 0x00200000 | 4 | `u32` | only `Config.isReread` | `R_OK|X_OK` on child dirs (default both if absent) |
| 11 | common | `ATTR_CMN_FILEID` | 0x02000000 | 8 | `u64` | always | hard-link key; clone original test; a child directory's identity (#49) |
| 12 | common | `ATTR_CMN_ADDEDTIME` | 0x10000000 | 16 | `timespec` | always | `LargeFile.added` |
| 13 | directory | `ATTR_DIR_MOUNTSTATUS` | 0x00000004 | 4 | `u32` | always | `DIR_MNTSTATUS_MNTPOINT`: a mount point (section 8) |
| 14 | directory | `ATTR_DIR_ALLOCSIZE` | 0x00000008 | 8 | `off_t` | always | the directory's own allocation (0 on APFS and HFS+) |
| 15 | directory | `ATTR_DIR_DATALENGTH` | 0x00000020 | 8 | `off_t` | always | rounded up to the cluster when `ALLOCSIZE` is absent (FAT) |
| 16 | file | `ATTR_FILE_LINKCOUNT` | 0x00000001 | 4 | `u32` | always | `> 1` means hard-linked (default 1) |
| 17 | file | `ATTR_FILE_ALLOCSIZE` | 0x00000004 | 8 | `off_t` | always | `alloc`, `realAlloc` |
| 18 | file | `ATTR_FILE_DATALENGTH` | 0x00000200 | 8 | `off_t` | always | `logical` |
| 19 | fork (CMNEXT) | `ATTR_CMNEXT_PRIVATESIZE` | 0x00000008 | 8 | `off_t` | only `--private` | replaces `alloc` (not `realAlloc`) |
| 20 | fork (CMNEXT) | `ATTR_CMNEXT_CLONEID` | 0x00000100 | 8 | `u64` | always | clone family key |
| 21 | fork (CMNEXT) | `ATTR_CMNEXT_EXT_FLAGS` | 0x00000200 | 8 | `u64` | always | `EF_SHARES_ALL_BLOCKS` (0x40) |

A directory record holds fields 1–15, a file record 1–12 and 16–21. The buffer is
`DirReader.bufSize = 256 * 1024` bytes, 16-byte aligned, allocated once per worker (`DirReader.init`) and freed
when the worker exits. `CLONEID` and `EXT_FLAGS` are inode fields and cost about 3% (chapter 02);
`PRIVATESIZE` walks extents and costs about 70%, hence opt-in. The three times that every request carries cost no
syscall and no time that the bench could show (As built, F-070 and F-071). An update's re-read asks for two attributes
more than a full scan and must otherwise give the same facts.

**[Exists] (#48)** A FAT (`msdos`) listing returns no `ALLOCSIZE`: sizes are the data length rounded up to the
allocation unit (`Scanner.allocationUnit`, `Scanner.swift:157`; chapter 02 §1.1). exFAT reports it, for files and
folders.

### 3.3 Read loop

**[Exists]** (`DirReader.read`, `Scanner.swift:589`) `while true { count = getattrlistbulk(fd, &al, buf, bufSize, opts) }`:
`count == 0` ends the directory; otherwise each of `count` records is parsed and the pointer advances by its `length`.
Firmlink exclusions for this directory are looked up once (`config.exclusions[path]`, nil when the table is empty).

**[Exists] (#7)** A partial read is never silent:

- `count < 0` with `errno == EINTR`: call again, up to 3 consecutive retries; entries already parsed stay.
- Any other `count < 0`, an `EINTR` after 3 retries, or a non-zero `ATTR_CMN_ERROR`: `entryErrors += 1` and
  `DirOutcome.incomplete = true`. Parsing continues with the next record where possible.
- `DirNode.incomplete` is stored in the flags byte of the snapshot (bit 1; bit 0 is `unreadable`). The folder's own
  sizes are kept (they are a lower bound), and every update reads it again (chapter 03 §5.2).
- The CLI counts incomplete directories in `unreadable=` (no new porcelain field; the count means "folders whose
  size is a lower bound") and lists them in the warning block with the reason "could not be read completely".
- `--verbose` shows `errors <entryErrors>`.

### 3.4 Per-entry decision

**[Exists]** (`DirReader.parseEntry`, `Scanner.swift:727`). Evaluated in this order:

| Condition | Effect |
|---|---|
| `ATTR_CMN_ERROR != 0` | `entryErrors += 1`; entry dropped. |
| `type == VDIR`, `dev != rootDev` (a mount point's `dev` comes from its own `lstat`, section 8), `!options.crossDevices` | `mountsSkipped += 1`; not entered. A mount point is recorded in `mountPoints`, and the cluster of its own folder (FAT; 0 on APFS and HFS+) counts here. |
| `type == VDIR`, `flags & SF_DATALESS` | `datalessDirs += 1`; not entered. |
| `type == VDIR`, name in `exclusions[path]` | `firmlinksSkipped += 1`; not entered (chapter 02). |
| `type == VDIR`, otherwise | Appended to `childDirs`, `childIDs` and `childTimes` (and `childAllocs` when it has an allocation of its own); with `isReread` and access lacking `R_OK` or `X_OK`, its index also to `deniedChildDirs`. A directory is never a file: no sizes. |
| file | Folder facts (below). |
| file, `flags & SF_DATALESS` | `datalessLogical += logical`, `files += 1`; nothing added to `alloc`, `logical` or `cloneAware`. |
| file, `realAlloc >= largeFileMin`, `type == VREG` | Also appended to `largeFiles` (below); it goes on to the next rows. |
| file, `links > 1`, `type == VREG` | Appended to the worker's `LinkBatch` (sections 4.4 and 6): nothing is added to the sums here. |
| file, `EF_SHARES_ALL_BLOCKS`, `cloneID != 0`, `type == VREG` | Appended to `cloneMembers` (`CloneMember(cloneID, alloc: realAlloc, isOriginal: cloneID == fileID, fileID)`); `cloneAware` decided by the `CloneRegistry` (chapter 02). |
| file, otherwise | `cloneAware += realAlloc`. |
| every file counted here | `alloc += alloc` (private size with `--private`), `logical += logical`, `files += 1`. |

"file" means any non-directory object: regular files, symlinks, sockets, FIFOs, devices. Only `VREG` takes part
in hard-link and clone deduplication.

**[Exists] (F-070)** For every non-directory entry that is not dropped (dataless files included: their name and
time are known without downloading), the reader also:

- sets the `DirMarker` bit (`DirMarker.swift`, chapter 04 §12.1) when the name equals a marker name, compared on the
  raw bytes with a switch on the length first (no `String` is made, no allocation);
- keeps `newestModified = max(newestModified, MODTIME.tv_sec)` (clamped to `0…UInt32.max`).

Both go into `DirOutcome` (`markers: UInt32`, `newestModified: UInt32`) and from there into the directory's node.

**[Exists] (F-071)** A regular file (`VREG`, not dataless) with `ATTR_FILE_ALLOCSIZE >= options.largeFileMin` is
appended to `DirOutcome.largeFiles` as a `LargeFile` (name, `alloc`, `logical`, `fileID`, `cloneID`, `sharesAllBlocks`,
`links`, `modified`, `accessed`, `added`; times in seconds). Only these files make a `String`; at 50 MiB they are
hundreds to a few thousand in a home folder. The record is made before the hard-link branch, so a multiply-linked file
is recorded in each directory that lists it (cleanup skips `links > 1`).

**[Exists], limitation** A multiply-linked non-regular object (a hard-linked symlink or FIFO, which APFS
allows) is counted once per link. `du` counts it once. The difference is a few bytes per such object and has
not been seen in practice; no change planned.

### 3.5 `DirOutcome`

**[Exists]** (`Scanner.swift:454`)

| Field | Type | Meaning |
|---|---|---|
| `alloc` | `Int64` | Sum of counted files' `ATTR_FILE_ALLOCSIZE` (or `PRIVATESIZE` with `--private`). |
| `logical` | `Int64` | Sum of `ATTR_FILE_DATALENGTH`. |
| `files` | `Int64` | Files counted here, dataless ones included. |
| `cloneAware` | `Int64` | Clone-aware bytes, without the full clones in `cloneMembers`. |
| `cloneMembers` | `[CloneMember]` | Full-clone files, claimed by the caller in one `CloneRegistry.claim`. |
| `markers`, `newestModified` | `UInt32` | Folder facts (section 3.4). |
| `largeFiles` | `[LargeFile]` | Large-file records; the caller sets `dir`. |
| `childDirs` | `[String]` | Child directories to walk. The next two arrays are parallel to it. |
| `childIDs` | `[UInt64]` | Their file ids; 0 for an entered mount point and a firmlink source. |
| `childTimes` | `[Int64]` | Their modification times (ns), taken before each child is listed (link folders). |
| `childAllocs` | `[(index, alloc)]` | The non-zero allocations of child directories, by index (empty on APFS and HFS+). |
| `rawChildDirs` | `[(index, bytes)]` | Raw names of children that are not valid UTF-8. |
| `deniedChildDirs` | `[Int]` | Indices of the children the user may not list (only with `Config.isReread`). |
| `crossedMounts` | `[Int]` | Indices of the mount points entered: with `crossDevices`, or on the scan's own device (`/System/Volumes/Data`). |
| `mountPoints` | `[String]` | Names of the mount points skipped. |
| `deferredLinks` | `[(inode, alloc, logical, cloneAware)]` | Hard links of an incremental re-read, claimed after `forget`. |
| `selfAlloc`, `selfModified` | `Int64` | The directory's own allocation and modification time from its `fstat`, when the read asked for one. |
| `allocUnit` | `Int64` | Cluster size its files were rounded to; 0 = none. |
| `stats` | `ScanStats` | This directory's counters. |
| `opened`, `openError` | `Bool`, `Int32` | `open` succeeded; errno of the failed `open`, 0 if opened. |
| `incomplete` | `Bool` | The read stopped early or dropped an entry (section 3.3). |
| `isGone` | computed | `!opened && openError in {ENOENT, ENOTDIR, ELOOP, EXDEV}`: no directory of this volume is there any more. |

## 4. Workers (`-j`)

### 4.1 Model

**[Exists]** `ParallelScan` (`Scanner.swift:229`), one per `rescanSubtrees` call.

- `options.threads` `Thread`s, each with `stackSize = 1 MB` and `qualityOfService = options.workerQoS` (default
  `.userInitiated`; the app's light mode uses `.background`, chapter 09). Default `ScanOptions.threads = 8`: measured
  on M-series with APFS, throughput plateaus around 8 (the kernel is the limit beyond that).
- One `NSCondition` (`cond`) guards `nodes`, `queue`, `active`, `finished`, `stats` and `failedRoots`.
- The queue is a LIFO stack of `WorkItem(id: Int32, path: String)`: depth-first order keeps it small. Initial
  items are the roots in reverse order, so root 0 is taken first.
- Worker loop (`workerLoop`, `Scanner.swift:305`): lock; while the queue is empty, exit if `active == 0` (incrementing
  `finished` and broadcasting), otherwise wait; check the cancel token (section 4.5); pop, `active += 1`, unlock; read
  the directory **without the lock**; claim its hard links (one `HardlinkRegistry` lock, only when it has some), then
  its clone members (one `CloneRegistry` lock, only when it has some); update `ScanProgress`; lock; record the outcome
  in `nodes[item.id]`, merge stats, append one `DirNode` and one `WorkItem` per child directory; `active -= 1`;
  `broadcast` if more than one child was queued or the scan is finished, `signal` if exactly one was queued.
- `run()` starts all threads and waits on `cond` until `finished == threads`.
- Local ids: `0..<roots.count` are the roots; nodes found below are appended. `globalId(local)` maps a local id
  to the id it will have in the tree, so registries record final ids during the walk.

### 4.2 Live progress

**[Exists]** `ScanProgress` (`Scanner.swift:8`): three `Atomic<Int64>` (`dirs`, `files`, `bytes`), updated with
`.relaxed` ordering once per directory (`dirs += 1`, `files += out.files`, `bytes += out.cloneAware`, after
clone claims). Readable from any thread. Not updated by the incremental re-read path.

### 4.3 Worker count validation

**[Exists] (#10, F-101)** Zero workers would leave a tree empty without an error, so the count is always 1 to 64:

- `ScanOptions.threads` clamps in `init` and on every set (`DiskTree.swift:90`). Test:
  `ScanCoreTests`, "the thread count stays within 1...64, also when it is set later".
- The CLI refuses anything else with a usage error (exit 2): `-j needs a whole number from 1 to 64, got '<value>'`
  (`Scan.swift:24`).

### 4.4 Lock contention

**[Exists] (#18)** Per directory: one `cond` round-trip, at most one `CloneRegistry` lock and at most one
`HardlinkRegistry` lock, none of them per file. `DirReader` puts every multiply-linked `VREG` into the worker's
`LinkBatch` (`DiskTree.swift:226`); after the read the worker calls
`HardlinkRegistry.claim(_ batch: inout LinkBatch, by:, dirPath:) -> LinkTotals`, which vets (updates only) and claims the
whole batch under one lock and returns what this directory counts. An update that meets a link born before its cutoff
takes a second lock for that directory (section 6.2). The deferred claims of an update's re-reads take one lock for all
of them (chapter 03 §5.2). Measurements: As built.

### 4.5 Cancellation

**[Exists]** (F-061). Why and how the app and the CLI use it: chapter 10 §2.

- **Token.** `public final class CancelToken: Sendable` in `Sources/ScanCore/Scanner.swift`: one
  `Atomic<Bool>`; `public init()`, `public func cancel()` (stores `true`; idempotent; safe from any thread, a signal
  source handler or the main actor included), `public var isCancelled: Bool` (`.relaxed` load: no other memory is
  published through the flag, the outcome is decided only by what a check point reads). Single use: never reset.
- **Entry.** `Scanner.scan(_:options:progress:cancel: CancelToken? = nil)`. `nil` (the default) costs one nil
  check per directory. `rescanSubtrees` and `ParallelScan` take the same token (the
  update passes it through, chapter 03 §7.3).
- **Check points** (and only these):
  1. `Scanner.scan`, before `lstat`: set → throw `CancellationError()` at once.
  2. Worker loop (`Scanner.swift:305`): under `cond`, before popping a `WorkItem`, a worker that reads the token
     set empties `queue` (`removeAll()`). The existing exit rule then ends every worker: directories already being
     read finish and are recorded, nothing new is taken, and the last worker to go idle sees `queue.isEmpty &&
     active == 0`, counts itself finished and broadcasts, so waiting workers wake and exit too. No read is cut
     short; no thread is killed; `run()` returns as it does today. Nodes that were queued but never read stay in
     `nodes` with zero sizes: the tree is now partial.
  3. `Scanner.scan`, after `rescanSubtrees` returns and before `compact`: set → throw `CancellationError()`. The
     partial tree is a local of `scan` and is released; it is never returned.
  After check point 3 the scan completes normally; a `cancel()` that comes later has no effect on that call.
- **Outcome.** All or nothing: a returned `DiskTree` is complete and correct whether or not `cancel()` was called;
  a cancelled call throws `CancellationError` (Swift's, so `catch is CancellationError` works in callers) and
  nothing else. ScanCore never saves a snapshot itself, so nothing is written either way.
- **Latency.** At most one directory read per worker (a directory of 100,000 entries is the worst case seen, well
  under a second) after `cancel()`, plus `compact` is skipped.
- **Threads.** Who may call what: `cancel()` and `isCancelled` from any thread; the scan from one thread at a time
  per tree as before (section 5.6). One token may be passed to several calls in a row (an update, then the full scan
  that follows its failure): once set, each of them ends cancelled at its first check point.
- **Debug fault.** `DirFaults.cancelAfterDirs: Int?` (debug builds only): the worker that reads the Nth directory of a
  walk (its own counter, not `ScanProgress.dirs`) calls `cancel()` on the run's token. Tests use it to stop a walk at a
  known point. With N and `threads` workers, at most N + `threads` directories are read.
- **Budget.** Per directory one relaxed atomic load under the lock already held; section 12 is unchanged.

## 5. `DiskTree`

### 5.1 `DirNode` layout

**[Exists]** (`DiskTree.swift:7`). One record per directory; files are never stored, they roll up into their
directory (large ones also get a `LargeFile` record). `MemoryLayout<DirNode>.stride == 112` bytes (96 before #49, 104
before F-070; asserted by `FolderIdentityTests`); names of up to 15 UTF-8 bytes are stored inline in the
`String`, longer names add one heap allocation.

| Offset | Field | Type | Meaning |
|---|---|---|---|
| 0 | `parent` | `Int32` | Parent id; `-1` for the root; `DirNode.dead == -2` for a removed node. |
| 4 | `unreadable` | `Bool` | Exists but could not be listed; own sizes 0, no children. In the padding after `parent`. |
| 5 | `incomplete` | `Bool` | Listed only in part (#7); sizes are a lower bound. |
| 8 | `name` | `String` | One path component; the root's name is the full root path. |
| 24 | `ownAlloc` | `Int64` | Files directly inside: allocated bytes (private bytes with `--private`). |
| 32 | `ownLogical` | `Int64` | Files directly inside: data length. |
| 40 | `ownFiles` | `Int64` | Files directly inside. |
| 48 | `ownCloneAware` | `Int64` | Files directly inside, clone-aware (chapter 02). |
| 56 | `totalAlloc` | `Int64` | Own + all live descendants. |
| 64 | `totalLogical` | `Int64` | Own + all live descendants. |
| 72 | `totalFiles` | `Int64` | Own + all live descendants. |
| 80 | `totalDirs` | `Int64` | Number of live descendant directories (not counting itself). |
| 88 | `totalCloneAware` | `Int64` | Own + all live descendants. |
| 96 | `fileID` | `UInt64` | Identity (#49): `ATTR_CMN_FILEID` from the listing that found it (root: `st_ino`); 0 = unknown: entered mount points, firmlink sources, and a folder rescanned in full (never the root) until its parent's next listing. |
| 104 | `markers` | `UInt32` | `DirMarker` bits of the files directly inside (F-070). |
| 108 | `newestModified` | `UInt32` | Newest modification time of the files directly inside, seconds since 1970, 0 = no files (F-070). |

The facts are set by every listing of the directory (full scan, shallow re-read, rescan); a node that could not be
listed has 0 in both.

### 5.2 `DiskTree` fields

**[Exists]** (`DiskTree.swift:736`), a `final class`.

| Field | Meaning |
|---|---|
| `rootPath` | Scanned path, as given (standardized by the CLI). |
| `rootDev` | `st_dev` of the root; refreshed by each incremental update (device numbers change across reboots). |
| `privateSize`, `crossDevices` | Scan mode; a snapshot of another mode is never loaded. |
| `nodes` | The flat array. Only appended to, marked dead, or replaced by `compact`. |
| `eventId` | FSEvents id taken before the scan started, or the barrier id of the last update. |
| `volumeUUID` | FSEvents UUID of the root's device. |
| `scanStart` | Birth cutoff (ns) for the next update: the start of the full scan, or the moment the last update's barrier had arrived. |
| `listedUntil` | When the last scan or update had read its last folder (ns; F-100, section 6.2). |
| `stats`, `fullScanStart` | `ScanStats` of the last **full** scan and its start (section 9.2); `fullScanStart` is nil when unknown. |
| `uncertainBytes` | Tolerant-mode hard-link uncertainty (section 6.3); 0 after a full scan. |
| `aliases` | Firmlink aliases (chapter 02); `exclusions` is derived from them. |
| `hardlinks`, `clones` | `HardlinkRegistry`, `CloneRegistry`. |
| `mountPoints` | Mount points skipped inside the root: parent id and name (section 8). |
| `rawNames` | Raw bytes of names that are not UTF-8 (section 3.1). |
| `largeFiles` | `[LargeFile]`, each with `dir` (node id); records of one directory are replaced when it is listed again; `compact` drops records of dead nodes and remaps ids. Empty when `largeFileMin` is nil. |
| `largeFileMin` | The threshold the tree was scanned with; updates keep it. |
| `linkDirs` | `[Int32: LinkFolder]`: folders in which a listing found a multiply-linked file, now or earlier, with their modification time from just before that listing and the `watched` flag (chapter 03 §5.8). |
| `incompleteDirs`, `unreadableDirs` | Live folders with either flag, which every update tries again; nil until an update has made the list. |
| `changedSinceSave`, `savedEventId` | Whether `Snapshot.advance` may be used, and the event id its file must hold (chapter 03 §6.5). |
| `links` | `ChildLinks`: first-child / next-sibling arrays. |

**[Exists]** (F-071) `ScanOptions.largeFileMin: Int64?`, default `50 << 20`. The CLI and the app use the default for
every scan, so snapshots of the same root agree (chapter 03 §6.1).

### 5.3 Invariants

**[Exists]** unless marked.

1. `nodes[0]` is the root: `parent == -1`, `name == rootPath`.
2. For every live node `i > 0`: `0 <= parent < i` (a child's id is always larger than its parent's). The
   snapshot loader rejects a file that breaks this.
3. A dead node has `parent == -2`; every descendant of a dead node is dead. Dead nodes are skipped by totals
   and by child iteration.
4. In a fresh full scan, the children of a directory have consecutive ids (appended in one locked loop). This is
   not guaranteed after an incremental update; nothing may rely on it.
5. `unreadable == true` implies own sizes 0 and no live children.
6. `total* = own* + sum(total* of live children)`; `totalDirs = sum(totalDirs + 1 of live children)`.
7. Each multiply-linked inode in the `HardlinkRegistry` is counted in exactly one live node (its owner); each
   clone family in the `CloneRegistry` in exactly one live node's `ownCloneAware`.
8. Root `totalAlloc == du -skx x 1024` when the scan is not `--private` and the tree has no `unreadable` node,
   no incomplete node, no skipped `SF_DATALESS` directory and no firmlink alias (chapter 02). `du` skips the
   same unreadable directories, so in practice it also holds with them. It holds on FAT and exFAT volumes too, where
   folders have clusters of their own (#48, chapter 02 §1.1).
9. `nodes` is not safe to read while a scan or update mutates it (see 5.6).

### 5.4 Totals

**[Exists]** `computeTotals()`: copy own into total for every node, then one pass over ids in descending order
adding each live node into its parent. O(N), one buffer access. `updateTotals(changed:firstNew:)` recomputes only
appended nodes and the ancestor chains of changed nodes (incremental update).

### 5.5 Child links, lookup, compaction

**[Exists]** `ChildLinks` keeps `first[id]` and `next[id]` (`Int32`, -1 = none), extended by `syncLinks()` for
nodes appended since the last call, under `links.lock`. A dead node stays in its old parent's list and is
skipped because its `parent` no longer matches. `forEachChild(of:)` walks the list, `child(of:named:)` too until it has
passed 32 siblings (below); `node(at:)` resolves a path component by component. `path(of:)` walks parents: O(depth).

`compact()` drops dead nodes with a stable in-place compaction (live order and invariant 2 preserved), builds
`map[old] -> new or -1`, resets `links`, and calls `hardlinks.remap(map)` and `clones.remap(map)`; large files, link
folders, raw names and mount points are renumbered with it. Run by `Scanner.scan` after the walk and by `Snapshot.save`.

**[Exists] (#17)** A lookup that walks more than 32 siblings (`DiskTree.nameIndexThreshold`) builds a `NameIndex` for
that parent (`DiskTree.swift:1010`); later lookups there are O(1). `child(of:named:)` (`DiskTree.swift:1125`) takes
`some StringProtocol`, so a `Substring` component compares without allocating. It prefers the byte-equal child and falls
back to a canonically equal one. `node(at:)` splits its path by bytes (`PathBytes`, chapter 03 §5.4) and uses the same
lookup. Details and measurements: As built, #17.

### 5.6 Concurrent access

**[Exists] (#15)** (`DiskTree.swift:736`, doc comment) A tree passed to `Incremental.update` or `Snapshot.save` is owned
by that call; a reader that must not wait takes `let view = tree.nodes` beforehand (copy-on-write: a consistent copy at
no cost) and labels it as last-known. A `Mutex<Bool>` busy flag in `DiskTree` (`acquire`/`release`), set by `update` and
`save`, turns a second concurrent call into a `preconditionFailure`. A full scan builds its tree privately and publishes
it only when `Scanner.scan` returns.

## 6. Hard links

### 6.1 Full scan

**[Exists]** (`HardlinkRegistry`, `DiskTree.swift:286`). Only regular files with `ATTR_FILE_LINKCOUNT > 1`. The
registry is `[UInt64: Entry]` keyed by `ATTR_CMN_FILEID`, under one `NSLock`.

| `Entry` field | Meaning |
|---|---|
| `owner: Int32` | Directory that counts the inode; -1 while released (incremental) and not re-claimed. |
| `alloc`, `logical` | Sizes counted (`alloc` is the private size with `--private`). |
| `cloneAware` | `ATTR_FILE_ALLOCSIZE` counted in `ownCloneAware`. Hard-linked files are never deduplicated as clones. |
| `others: [Int32]` | Other directories where a link was seen; never contains `owner`. |

`claim(inode, by: dir, ...)`: unknown inode: record with `owner = dir`, return true (count it). Known, owner is
`dir`: return false (a second link in the same directory). Known, owner released: `dir` becomes owner, sizes
replaced, return true. Known, other owner: add `dir` to `others`, record size drift if the sizes differ, return
false. A false result adds 1 to `hardlinkDupes` and the link counts in no size and not in `files`.

Which directory owns an inode in a full scan depends on worker order. Totals at any directory that contains
every link are deterministic; the split between sibling directories is not (unlike clone families, chapter 02).
**[Exists], accepted.**

Inode keys are not qualified by device. **[Exists], limitation:** `ScanOptions.crossDevices` (no CLI flag)
would let inodes of two devices collide; it must stay unexposed until both registries key by `(dev, inode)`.

### 6.2 Incremental update: unknown old links

**[Exists]** A new link created after the snapshot to a file that was single-link at scan time: the file was
counted in its first directory as a plain file and is not in the registry. When an update meets a
multiply-linked file whose inode is unknown, `HardlinkRegistry.vet(_ batch:, dirPath:)` (`DiskTree.swift:506`) costs one
`fstatat(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW)` (only for such entries) and compares `st_birthtimespec` (ns) with
`birthCutoff` (the tree's `scanStart`, set by `beginUpdate`). Born before the cutoff: the file is an
**unattributed hard link**: `unattributed = true`, its `alloc` added once per inode to `unattributedAlloc`, its
path kept (at most `maxUnattributedPaths = 20`). Born after: an ordinary new file. For this to be right the cutoff must
not be earlier than the event id the next update replays from: a full scan takes it after its event id, an update after
its barrier (F-100).

**[Exists]** (F-100) A link made **while** a scan or update was reading can have been listed after the folder of the old
name, which then counts the file as a single-link one, while the registry holds the new name. So a re-read also asks
for the change time: a recorded inode that changed within `scanStart…listedUntil` of the previous run and has more links
than the tree knows is unattributed too (`vetRelinked`, `DiskTree.swift:532`, after all claims). Two limits remain:

- the file's change time moves again after that run ended and before the next update (a write, a `chmod`): the link is
  missed and the file stays counted twice until a full scan;
- a file that got a link **outside** the root in that time costs one full scan that was not needed, when its folder is
  read by the next update.

### 6.3 Strict vs tolerant

| | Strict (default) | Tolerant (`--tolerant-hardlinks`) |
|---|---|---|
| Option | `ScanOptions.strictHardlinks = true` | `false` |
| Unattributed link met | Update fails with `UpdateFailure.unattributedHardLink(paths:)`; the CLI runs a full scan and prints `  unattributed hard link: <path>` per path (human output only). `vet` stops looking after 20 paths. | Counted where met; `unattributedAlloc` added to `DiskTree.uncertainBytes` and to `UpdateReport.uncertainBytes`; `vet` keeps going so every such inode's `alloc` is included. |
| Result | Exact | May count up to `uncertainBytes` twice |
| Porcelain | no `uncertain=` field | `uncertain=<DiskTree.uncertainBytes>` always present |
| Human output | — | yellow line `<size> uncertain (hard links that may be counted twice)` when > 0 |
| Users | `fil scan` | `fil scan --tolerant-hardlinks`; `fil list` / `fil clean` (`Cleanup.swift`) |

**[Exists]** `uncertainBytes` is persisted in the snapshot header, only grows across tolerant updates, and is 0
after a full scan. `UpdateFailure.description` prints the first 5 paths and `(+N more)`.

**[Exists], limitation:** the cutoff compares file birth time (filesystem clock) with `CLOCK_REALTIME` at scan
start; a wall-clock jump backwards between scans can misclassify a file. Accepted.

### 6.4 Registry maintenance cost

**[Exists] (#16)** Both registries keep an index by directory (`RegistryIndex`, `DiskTree.swift:175`), so `forget(_ dirs:)`
touches only the entries of the folders that changed, and ownerless keys go into `orphans: Set<UInt64>`, which
`resolveOrphans` walks instead of the table (chapter 03 §5.5). `remap` is O(table) and runs only in `compact`. Budget:
with `FIL_TIMINGS=1`, lap `apply.forget` stays under 5 ms for a one-file change in a 1 M-file tree with 100 k hard links
(measured: 0.2–0.3 ms, As built).

## 7. Cloud placeholders (`SF_DATALESS`)

**[Exists]**

- The process-wide I/O policy (step 1 of section 2) is set before any scan or update, so no access can trigger a
  File Provider download.
- A directory with `SF_DATALESS` (0x40000000) in `ATTR_CMN_FLAGS` is never entered: `datalessDirs += 1`, no node.
- A file with `SF_DATALESS` counts 1 in `files`, adds its `ATTR_FILE_DATALENGTH` to `datalessLogical`, and adds
  nothing to `alloc`, `logical` or `cloneAware` (it occupies no data blocks; `du` agrees).
- `fil scan --naive` does not set the policy (section 10).

## 8. Device boundary

**[Exists]** `rootDev` is the root's `st_dev`. A child directory whose `ATTR_CMN_DEVID` differs is not entered
(`mountsSkipped += 1`) unless `ScanOptions.crossDevices` (no CLI flag; see 6.1). Files are never mount points, so
only directories are checked. The system and data volumes of the boot volume group report the same device;
firmlinks handle that case (chapter 02). Other APFS volumes (`/System/Volumes/Preboot`, `VM`, `Update`, `xarts`,
`iSCPreboot`, `Hardware`, `/Volumes/*`, cryptex mounts) are skipped by this rule.

**[Exists] (#4)** A directory read on its own and mount points need more than the listing:

- `getattrlistbulk` reports, for a mount point, the device of the folder it covers. A listing therefore asks for
  `ATTR_DIR_MOUNTSTATUS` and takes a mount point's device from one `lstat` (`DirReader.mountedVolume`,
  `Scanner.swift:705`), as `du -x` does. One syscall per mount point, none per file.
- `DirReader.Config.checkOwnDevice`: `read` calls `fstat(fd)` after `open`; on another device it returns
  `opened = false`, `openError = EXDEV`, `stats.mountsSkipped = 1` (not `openErrors`). `isGone` includes `EXDEV`, so the
  update removes the node, which is what a full scan produces. Set for every re-read of an update and for the roots of
  its rescans; false in a full scan (the root defines `rootDev`, every other directory was checked by its parent). Cost:
  one `fstat` per re-read directory and per rescanned subtree root.
- Mount and unmount leave no event in the FSEvents history. A scan records the mount points it skipped
  (`DiskTree.mountPoints`, in the snapshot); every update reads their parent folders again and compares the tree with the
  mount table (`getfsstat`): chapter 03 §5.2 and §5.9.
- Rejected (chapter 03): treating `Mount`/`Unmount` events as lost history; any disk plugged in under the root
  would force a full scan.
  the update equals a full scan again.

## 9. Errors, unreadable and `ScanStats`

### 9.1 Outcomes

**[Exists] (#34)** During a full scan, a directory whose `open` fails with `ENOENT`, `ENOTDIR` or `ELOOP`
(`isGone`) vanished after it was listed: it is dropped, not kept as unreadable, and is counted neither in
`unreadable=` nor in the permission warning. Reason: it is not a permission problem and `fil doctor` cannot fix it.

| Situation | Node | Counters | CLI |
|---|---|---|---|
| `open` fails, `EACCES`/`EPERM` (TCC, POSIX mode, other user) | kept, `unreadable = true`, empty; every update tries it again (F-101) | `openErrors += 1` | counted in `unreadable=`; listed in the warning, classified by `Permissions.classify` as `privacyProtected`, `otherUser` or `noPermission` |
| `open` fails, `ENOENT`/`ENOTDIR`/`ELOOP` (`isGone`) | dead (`parent = DirNode.dead`), also below an update's rescan root; a full scan compacts it away; root of an update read or rescan: removed | `openErrors += 1` | not counted, not listed (`denied` in `-v` still counts it) |
| root `lstat` fails | — | — | `fil scan` exits with the POSIX error |
| root is a symlink or not a directory | root kept, `unreadable` (`ELOOP`/`ENOTDIR`), empty | `openErrors = 1` | never reached from the CLI: `fil scan` resolves DIR first and refuses a path that is not a directory (#11, chapter 05) |
| root `open` fails (full scan) | root kept, `unreadable`, empty | `openErrors = 1` | `unreadable=1` |
| `getattrlistbulk` returns -1 (`EINTR`: up to 3 retries) | kept with what was read, `incomplete = true` | `entryErrors += 1` | counted in `unreadable=`; listed, `(could not be read completely)` |
| per-entry `ATTR_CMN_ERROR` | entry dropped, `incomplete = true` | `entryErrors += 1` | as above |
| invalid UTF-8 directory name | display name with U+FFFD, bytes in `rawNames`, opened by bytes | — | — |
| child dir not listable, seen by an update (`deniedChildDirs`) | emptied, `unreadable = true` | — | counted in `unreadable=` |

A child that is gone because its parent's own path is gone (renamed or removed during the walk; one `lstat` per gone
child) flags the parent `incomplete`.

`denied` in `--verbose` output is the live number of `unreadable` folders that still exist (one `lstat` each,
`Scan.swift:195`), not `stats.openErrors`; `unreadable=` is the number of live nodes with `unreadable` or `incomplete`
(`Permissions.unreadable(in:)`, one `stat` per unreadable node for the owner).

### 9.2 `ScanStats`

**[Exists]** (`DiskTree.swift:125`). Per directory in `DirOutcome.stats`, merged under `cond`; merged into
`DiskTree.stats` by `rescanSubtrees`.

| Field | Type | Counts | `--verbose` label |
|---|---|---|---|
| `openErrors` | `Int` | directories whose `open` failed | — (`denied` is counted live) |
| `entryErrors` | `Int` | `getattrlistbulk` failures + per-entry errors | `errors` |
| `hardlinkDupes` | `Int` | links not counted because another link counts the inode | `hardlinks` |
| `datalessDirs` | `Int` | `SF_DATALESS` directories not entered | `cloud-dirs` |
| `datalessLogical` | `Int64` | logical bytes of `SF_DATALESS` files | `cloud files` |
| `mountsSkipped` | `Int` | child directories on another device | `mounts` |
| `firmlinksSkipped` | `Int` | data-volume directories reached through a firmlink instead | `firmlinked data dirs` |
| `cloneDupes` | `Int` | full-clone files whose family is counted elsewhere | `clone files counted once` |

**[Exists] (#15)** `DiskTree.stats` are the last **full** scan's. The snapshot stores them with `fullScanStart` (section
`stats`, chapter 03 §6.2); an update leaves them unchanged and puts its own counts in `UpdateReport.stats`. After an
update `-v` prints `skipped  denied N · as of full scan at HH:MM: errors … · hardlinks … · …`.

## 10. Naive mode

**[Exists]** `fil scan [DIR] --naive` (`Scan.swift:50`): the baseline "what most cleaner apps do". A
`FileManager.default.enumerator(at:includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isDirectoryKey])`
walk, one `resourceValues` call per entry, errors ignored, summing `totalFileAllocatedSize` of non-directories.
Prints one line, `naive  <size>  <files> files  <ms>`, and returns. No hard-link deduplication, no device
boundary, no firmlink rule, no dataless policy, no snapshot, no `--porcelain`. For benchmarks only; its size is
not comparable to `alloc`.

## 11. Engine timings

**[Exists]** `Timings` (`Timings.swift`): with `FIL_TIMINGS=1` in the environment, `Timings.Lap(scope).lap(name)`
prints `[timing] <scope>.<name> <ms with 1 decimal> ms` to stderr, measuring since the previous lap
(`ContinuousClock`). Scopes in use: `update`, `apply`, `save`, `load`. Disabled cost: one `Bool` check per lap.
The CLI's `-v` timing line is separate (`Scan.swift`) and always available.

**[Exists]** (#44) Laps of the full scan, scope `scan`: `walk` (after `rescanSubtrees` and `compact`), `link folders`,
`originals` (after `applyPreferredOriginals`), `totals` (after `computeTotals`). They attribute regressions in section 12.

## 12. Performance budget

Measured (macOS 27, M-series, APFS) **[Exists]**:

| Tree | Command | Result |
|---|---|---|
| 1.46 M files (`~/work`) | Fil `--full` | ~7 s (7.15 / 7.11 / 7.13 s with clone attributes; 6.86 / 6.93 / 6.90 s before them, +3%) |
| 1.46 M files | `du` | ~40 s |
| 1.46 M files | `FileManager` (naive) | ~42 s |
| `/`, 6.85 M files | `fil scan / --full -j 8` | 56 s |
| 1.5 M files | with `ATTR_CMNEXT_PRIVATESIZE` (`--private`) | +70% |

Budget **[Exists]**, checked by `scan-tester` with `scripts/bench.sh` before any engine change is merged. "Not measured"
marks a line that no recorded run has checked against the current code.

| Item | Budget | State |
|---|---|---|
| `~/work`-class tree, 1.46 M files, `--full -j 8`, median of 3 interleaved runs | <= 7.5 s; > 5% over the previous median needs a stated reason | table above, before M5; **not measured** since |
| `fil scan / --full -j 8` | <= 60 s | 56 s in the table above, before mount points were skipped (#4); **not measured** since |
| Throughput floor | >= 190k files/s on a warm cache tree of >= 1 M files | bench fixture, 0.996 M files: 1.78 s after F-071 (about 560k files/s) |
| Per-file cost | no syscall, lock or heap allocation per file, except `vet` during updates (one `fstatat` per unknown link) and one `String` per large file | code review |
| Per-directory cost | one `open`, one `close`, `getattrlistbulk` calls, one `cond` round-trip, <= 1 `CloneRegistry` lock, <= 1 `HardlinkRegistry` lock; one `fstat` for incremental reads (#4); one relaxed load of the cancel token | code review, `HardlinkBatchTests` |
| Memory | 112 bytes per directory (`DirNode` stride) + names > 15 bytes + registries + large-file records + one `LinkFolder` per folder that held hard links; 256 KB buffer per worker | peak RSS last recorded in #49, at 104 bytes; **not measured** at 112 |
| Idle update, silent checks | the `lstat` calls of watched link folders < 50 ms for a home folder (chapter 03 §5.8) | 1–9 ms on a loaded machine; **not measured** on an idle one |
| `--private` | allowed to exceed the budget (opt-in) | +70% |

## 13. Tests

**[Exists]** in `Tests/ScanCoreTests`:

| Suite (file) | Covers |
|---|---|
| `ScanCoreTests` | sizes match `du -skx`; hard links once; an unreadable folder is empty and counted; symlinks not followed; thread clamp; snapshot format and rejections (chapter 03 §11) |
| `RegressionTests` | dataless files and folders; other devices and `mountsSkipped`; registries under concurrency (many folders claiming one inode or family) |
| `ReadErrorTests` | names that are not UTF-8 (#6), partial reads (#7), folders that vanish (#34) or become readable |
| `FATVolumeTests` | FAT, FAT32 and exFAT equal `du` (#48), also below a mount point |
| `FolderIdentityTests` | `fileID` of every folder, stride 112, recreated folders (#49) |
| `FolderFactsTests`, `LargeFileTests` | F-070 and F-071: marker bits, `newestModified`, records with times, links and clones |
| `HardlinkBatchTests`, `RegistryIndexTests`, `NameIndexTests` | one lock per folder (#18), index by folder (#16), name lookup (#17) |
| `CancellationTests` | section 4.5: a token set before the call reads nothing; `cancelAfterDirs` with 1 and 8 workers reads at most N + workers folders and every worker exits; an unused token changes nothing |
| `AccessTests` | classification of unreadable folders; `workerQoS` changes no size |

`scripts/verify.sh` compares incremental, full scan and `du -skx` on fresh fixtures (chapter 07 §4.1). Update-side tests:
chapter 03 §11.

## As built

- #18 (2026-10-19): built as §4.4 with these readings. (1) `DirReader.read` takes an `inout LinkBatch` instead of
  the claim closure: every multiply-linked `VREG` goes there (inode, sizes, and its name only while an update vets),
  not into the outcome's sizes. The batch belongs to the worker and is emptied with `removeAll(keepingCapacity:)`,
  so once warm it allocates nothing per file. (2) `HardlinkRegistry.claim(_ batch: inout LinkBatch, by:, dirPath:)`
  returns `LinkTotals` (alloc, logical, cloneAware, files, dupes) instead of `[Bool]`: no array per directory. Under
  one lock it applies, per link in listing order, the same vet check and the same claim rule as before, so ownership,
  `others`, drift and the `byDir` index are unchanged. (3) `vet(_ batch:, dirPath:)` (update re-reads) looks the
  batch up under one lock. A link with no record costs its `fstatat` outside the lock. A second acquisition for that
  directory happens only when such a link was born before the cutoff: an unattributed hard link, the fallback path
  (strict fails the update, tolerant counts it as uncertain). (4) The deferred claims of an update (after `forget`)
  take one lock for all re-read directories, not one per link. The single-link `claim` stays for tests only.
  Lock count: `HardlinkRegistry.debugLockCount` (`#if DEBUG`, absent from the release binary: `strings` and `nm`
  find nothing). Tests (`HardlinkBatchTests`): a full scan takes exactly one lock per folder that holds hard links
  (`-j 1` and `-j 8`); an update re-read of 12 link folders takes 12 locks, plus 1 for its one unattributed link;
  hard links over 60 folders scanned 6 times (`-j 1`, `-j 8`) equal `du`. `scripts/bench.sh --links N` builds N/2
  files of three names (250 per folder; 1,205 folders for 200,000 links), runs 5 full scans interleaved with `du`
  and 3 updates that each add a file to 100 link folders. Main (`56cb311`) and #18 alternating, 25 pairs, load
  average 11-15 (other agents running): links fixture full scan 737 ms before, 734 ms after (user CPU 66 ms before,
  49 ms after); 1 M-file fixture 1,874 ms before, 1,862 ms after (-0.6%). The links fixture's full scan is spent in
  the kernel (7-10 s of system time at `-j 8`, 1 s at `-j 1`): `getattrlistbulk` on multiply-linked files dominates,
  and the registry lock was never the bottleneck there.

- #44 (2026-10-19): `Scanner.scan` prints `[timing] scan.walk`, `scan.originals` and `scan.totals` with
  `FIL_TIMINGS=1` (`walk` includes `compact()`). With timings off the `Lap` is never created, so no clock is read;
  laps surround phases only. `--timings` (list/clean) is the CLI's own phase report and independent of
  `FIL_TIMINGS`; chapter 05 does not link them, so they stay separate (a reading). Test:
  `SnapshotCLITests.fullScanPrintsEngineLapsWithFILTimings`.
- #43 (2026-10-19): `scripts/bench.sh` builds a deterministic fixture of 1,000,000 file names under
  `/private/tmp/fil-bench.*` (37 s with `mkdir -p`/`touch`/`cp`/`ln` batched by `xargs`): 40% in wide folders (2,000
  files each), 30% in 16-deep chains, 30% in a three-level tree; one file in eight holds 1-8 KB; 5,000 plain 1-64 KB
  files, 3,000 `cp -c` clones, 2,000 files with two extra hard links each, four sparse files (2-16 GB). It counts
  996,000 files (4,000 names are extra links) and 21,018 folders. It runs `--full -j 8 --top 0 --porcelain` 3x
  interleaved with `du -skx` (alloc must equal du x 1024), then 3 rounds of 1,000 changes (300 deletes, 300 appends,
  400 adds), each followed by an incremental update (must report `mode=incremental` and equal `--full`). Options
  `--files N`, `--keep`, `--reuse DIR`, `--fil PATH`. Baseline: `main` at 7571e5a plus this script, release build,
  Mac15,10 (14 cores, 36 GB), macOS 27.0 (26A428). **The machine was not quiet**: other agents ran simulators and
  builds, the 1-minute load average was 9-15 during the runs (above the limit of 4; 11 minutes of waiting never
  brought it below), so read the times as pessimistic. The two complete runs agree within 3%.

  | Metric | Fresh fixture | Reused fixture |
  |---|---|---|
  | Full scan, median of 3 | 1.86 s (1.86 / 1.87 / 1.81) | 1.88 s (1.90 / 1.88 / 1.88) |
  | Files per second | 535k | 530k |
  | Incremental update after 1,000 changes, median of 3 | 0.42 s (0.71 / 0.42 / 0.34) | 0.32 s (0.47 / 0.32 / 0.28) |
  | Peak RSS (full) | 15 MB | 15 MB |
  | Snapshot | 1,007,507 bytes | 1,007,507 bytes |
  | alloc = du x 1024; incremental = `--full` | all equal | all equal |

  Against section 12: 1.46 M files `--full -j 8` <= 7.5 s: within (1.9 s for 0.996 M files, about 2.8 s scaled; the
  fixture is mostly empty files, so a real tree such as `~/work` stays the better check); throughput >= 190k files/s:
  within (530k); memory (96 bytes per folder + 256 KB per worker): within (15 MB, 21k folders); `fil scan / --full`
  <= 60 s: not measured (the harness stays inside its fixture); per-file and per-directory costs and `--private`: not
  measurable from outside (code review or `FIL_TIMINGS`). The incremental figure has no budget line. Elapsed time
  includes process start and snapshot load and save.
- #17 (2026-10-19): built as §5.5 / chapter 03 §5.1, with one reading. The index is not a `[String: Int32]`. A
  `String` key would merge NFC and NFD siblings into one entry and needs a `String` per lookup. Instead,
  `ChildLinks.names[parent]` is a `NameIndex`: open addressing with linear probing over child ids, keyed by Swift's
  `String` hash of the name. Canonically equivalent spellings share that hash, and a `Substring` hashes like the
  `String` it spells. So one probe sequence finds the byte-equal child (preferred) and the canonically equal one
  (fallback), exactly as the sibling walk did: the newest match wins, and a lookup allocates nothing.
  `child(of:named:)` takes `some StringProtocol`; `node(at:)`, the event mapping, `mountChanges` and `adoptOriginals`
  pass `Substring` components. The index is built the first time a lookup walks more than 32 siblings
  (`DiskTree.nameIndexThreshold`), also when that walk found its name. `syncLinks` inserts appended children into
  existing indexes and rebuilds an index from the live children past 3/4 full. Dead children stay in the table until
  that rebuild and are skipped by their `parent`. A rename is a dead node plus a new one, so names never change in
  place. `compact` drops every index. Raw-byte names (#6) are looked up by their display form, as before. Memory:
  `DirNode` is unchanged (96 bytes). An index costs 12 bytes per slot, 2 to 4 slots per child, only for folders with
  more than 32 children that a lookup walked, and only in updated or looked-up trees (about 3 MB for 100 k children).
  A full scan builds none. `scripts/bench.sh --wide`: one folder of 100,000 subfolders and 10,000 events per update
  (budget < 1 s), baseline `f2be7c9` and #17 alternating, 2 runs of 3 updates each, load average 3-8. Before:
  9.24 s median of the incremental updates (10.21 / 9.22 / 9.20 / 9.27). After: 0.51 s (0.56 / 0.48 / 0.51 / 0.52 /
  0.51), of which `apply.map` takes 55-61 ms for 10,000 events (`FIL_TIMINGS=1`). Three of the 12 updates (2 with the
  baseline, 1 with #17, each the first or last of a run) fell back to a full scan. The porcelain line does not say
  why. Nine more runs with `-v` all stayed incremental; reading: FSEvents under load, unrelated to the lookup.
  Main bench, same alternation, 3 runs each: full scan 1.89 s before, 1.85 s after; update 0.41 s in both.
- #16 (2026-10-19): built as §6.4 with these readings. (1) The index is not a `[Int32: [UInt64]]` but
  `RegistryIndex`: one flat key array grouped by directory id (a counting sort, two passes) plus a small dictionary for
  keys recorded later. A dictionary of arrays cost more to build (6.6 ms for 100 k links) than the whole-table
  `forget` it replaced (5.2 ms). `Snapshot.load` collects the (directory, key) pairs while it decodes the tables; a
  tree scanned in the same process builds its index on its first `forget`, so a full scan never pays for it.
  `claim` and `adopt` add keys; stale and repeated keys are skipped because each entry is checked before it changes.
  `remap` rebuilds the index: it is O(table) and runs only in `compact` (`save`). (2) `forget(_ dirs: Set<Int32>)`
  replaces `forget(where:)`. `orphans: Set<UInt64>` replaces `hasOrphans`, and `resolveOrphans` walks the orphans in
  key order. (3) `CloneRegistry.preferOriginals` (`Scanner.applyPreferredOriginals`) also walked the table on every
  update. Between `beginUpdate` and the new `endUpdate` it now looks only at families whose owner or original changed
  (`touched`); the other families already had their original's directory as owner. A full scan still walks the
  table once. Memory: no change per folder (`DirNode` stays 96 bytes). The index costs 8 bytes per (directory, key)
  pair plus 4 bytes per directory id up to the largest one in the tables, only on loaded or updated trees.
  Measured with `FIL_TIMINGS=1`, 100 k hard-linked inodes (200 + 200 folders) and one new file, the same binary
  alternating: `apply.forget` 3.7 / 6.1 / 6.5 / 27.5 ms before, 0.2 / 0.2 / 0.2 / 0.3 ms after (§6.4 asks for under
  5 ms). On the bench fixture the registries hold 5 k keys and `forget` was already 0.1 ms.
- #48 (2026-10-18): the request carries `ATTR_DIR_ALLOCSIZE` and `ATTR_DIR_DATALENGTH` (after `MOUNTSTATUS` in bit
  order). `DirOutcome.childAllocs` holds the non-zero folder allocations by child index (empty on APFS and HFS+: no
  allocation); `WorkItem.selfAlloc` carries one to the child's read, `DirOutcome.selfAlloc` is the `fstat`
  `st_blocks` x 512 of a scan root, a rescan root or a directory an update re-reads (the device check makes that
  `fstat` already). `DirReader.Config.allocUnit` is `statfs.f_bsize`, read once per scan or update. Details and the
  file systems checked: chapter 02 As built.

- #4 (2026-10-18): two facts the chapter did not know. (1) `getattrlistbulk` returns, for a mount point, the
  `ATTR_CMN_DEVID` of the covered directory, so the §8 check never skipped mount points and even `--full` entered
  them. Listings now flag mount points (mount-status attribute) and take their device from one `lstat` each, as
  `du -x` does; `fil scan / --full` no longer enters `/dev`, `/System/Volumes/VM`, `Preboot`, `/Volumes/*`, autofs,
  NFS or cryptex mounts, so its total drops (correctly) and `mountsSkipped` rises. (2) FSEvents history never holds
  Mount/Unmount events. `checkOwnDevice`/`EXDEV` is built as specified; each update also reads the mount table once
  (`getfsstat`) and rescans tree folders that became mount points. "Unmount needs nothing more" is wrong: a folder
  uncovered by an unmount is not seen until its parent gets an event, and its contents are missing. Fixed with
  snapshot format 6 in #5 (skipped mount points recorded and compared with `getfsstat` on every update).
- #6 (2026-10-18): built as §3.1 (side table, byte paths), not with `openat` as the issue text says. Facts found:
  APFS refuses such a name (`EILSEQ`), HFS+ and FAT escape it on creation (`%FF`), exFAT refuses it, so no local
  volume lets a user make one. A FAT volume written elsewhere can hold a lone UTF-16 surrogate, which macOS lists as
  the bytes `ED A0 80`; but no path opens it (`du` fails too), so it stays an `open` failure. Names that are not
  UTF-8 *and* can be opened come from network volumes (SMB, NFS). `DirOutcome.rawChildDirs` carries the bytes;
  `DiskTree.cPath(of:)` is optional (nil: `path(of:)` is exact, the usual case). Snapshot: section tag
  `0x8000_0006` (must-understand), written only when `rawNames` is not empty, so other format-6 files are unchanged.
  Updates match children by display name; `HardlinkRegistry.vet` and mount-point names still use display paths
  (a raw name there is only missed, never miscounted). Tests: a real listing from a patched FAT image, and a folder
  whose display name differs from its bytes (re-read, rescan and snapshot by bytes).
- #7 (2026-10-18): built as §3.3. `ATTR_CMN_ERROR` is in a record only when that entry failed (its bit is set in
  `RETURNED_ATTRS` then; otherwise the field is absent), as the parser already assumed. Readings: an update re-read
  sets `incomplete` from its outcome and clears it when the folder turns unreadable; the warning header becomes
  `<n> folder(s) could not be read fully; sizes below it are / them are too low.` when any listed folder is
  incomplete (otherwise unchanged), incomplete folders come last with `  (could not be read completely)` and no
  `stat`. Fault hook: `DirFaults` in `ScanOptions`/`DirReader.Config`, compiled only under `DEBUG` (no release cost):
  per path, errno values for successive `getattrlistbulk` calls (0 = real call) and an error record replacing the
  first entry; the debug `fil` binary reads them from `FIL_TEST_FAULTS` for CLI tests.
- #34 (2026-10-18): built as §9.1. Reading: the rule also covers directories below the root of an update's rescan
  (`rescanSubtrees` is shared); the root of a rescan or re-read keeps its old handling (removed by the caller).
  `Scanner.scan` compacts the tree after the walk, so a fresh tree holds no dead node. Fault: `removeBeforeOpen`
  (`remove <path>` in `FIL_TEST_FAULTS`) deletes the folder right before its `open`.
- Review fixes (2026-10-18): (1) `ENOENT` does not prove a raw-named folder gone (a FAT name with a lone surrogate
  lists but never opens): such a folder stays `unreadable` in a full scan, an update re-read and a rescan. A child
  gone because its parent's own path is gone (parent renamed or removed mid-walk; one `lstat` per gone child) marks
  the parent `incomplete`; a child deleted on its own does not. Fault `renameBeforeOpen`. (2) The update diff keys
  children by their bytes (`rawNames` bytes, else UTF-8 of the name), so names whose display forms collide stay
  apart and a rename between two raw names is a removal plus an addition. (3) An incomplete re-read keeps known
  children it did not list (the listing proves nothing about them); only new names are added.
- Second review (2026-10-18): (1) on an incomplete re-read each unlisted known child gets one `lstat` (by bytes for a
  raw name) and is kept only while it is a directory on the tree's volume; a rename seen only as the parent's event
  is no longer counted twice. Reading: `DirNode` stores no inode, so a folder deleted and recreated under the same
  name in between is kept with its old sizes until its next read (#49 adds the identity: §5.1, chapter 03
  §5.2). (2) Every update re-reads each live `incomplete` folder, also with no events (one pass over the node
  flags per update); a flagged folder whose own path is gone has its parent read too. (3) Names identify children by
  UTF-8 bytes: `ChildKey` compares bytes, and `DiskTree.child(of:named:)` prefers a byte-equal name and falls back to a
  canonically equal one, so events and typed paths in another normalization still find their folder.
- #49 (2026-10-19): `DirNode.fileID` (offset 96, `MemoryLayout<DirNode>.stride == 104`) is the `ATTR_CMN_FILEID`
  every listing already returns, kept for each child directory (`DirOutcome.childIDs`, parallel to `childDirs`); the
  root's comes from the `lstat` of `Scanner.scan`. No attribute and no syscall added. Fact: the id of a firmlink in its
  parent's listing (`/Users` in `/`) is the system volume's, while `lstat`/`fstat` give the data-volume folder's inode
  on the same `st_dev`; a mount point is listed with the covered folder's id, also on the same device
  (`/System/Volumes/Data` in `/System/Volumes`). So a folder's identity is only ever taken from its parent's listing,
  never from the `fstat` of its own read, and two kinds of child get none (`fileID = 0`, never compared): mount points
  (`DIR_MNTSTATUS_MNTPOINT`) and firmlink sources (`DirReader.Config.firmlinkNames`, parent path -> names, looked up
  once per directory and only where firmlinks are; their sealed-volume ids may change with a system update). Known
  limit: msdosfs (FAT, exFAT) derives a folder's id from its first cluster, which a recreated folder often gets back,
  so a recreate there may go undetected, as before #49; network volumes never update incrementally. Measured
  (`scripts/bench.sh`, `main` and #49 alternating on one kept fixture, load average 9-20): full scan median of the
  runs' medians 2.44 s before (2.44 / 1.91 / 2.71), 2.24 s after (2.24 / 1.93 / 2.76 / 2.78); update after 1,000
  changes 1.43 s before (0.71 / 1.43 / 1.64), 0.82 s after (0.49 / 1.55 / 0.82 / 1.17), both noise at that load. One
  update of the seven #49 runs missed 36 empty added files (alloc and folders equal, `--full` agreed after), a late
  FSEvents delivery at load 14-20; the rerun passed. Peak RSS of `--full` (scan plus save): 16.6 MB -> 19.0 MB on the
  21,018-folder bench tree, 51.5 MB -> 55.2 MB on 200,401 empty folders, i.e. about 18 bytes per folder at the peak
  (8 in `DirNode`, 8 in the snapshot buffer while it is written).
- F-061 (2026-12-16): built as §4.5; the readings are in chapter 10, As built. The cost of the token was not measured on its
  own; the bench of F-071 below ran on a build that has it.
- F-070, F-071 (2026-12-16): built as §3.2, §3.4 and §5.1. Reading: `largeFileMin` is compared with
  `ATTR_FILE_ALLOCSIZE`, also with `--private`. All three times stayed in the request (04 D24: `ACCTIME` would have gone
  first). Bench fixture after F-071: full scan 1.78 s median for 996k files, 1.72–1.79 s before. No separate figure was
  recorded for F-070, and peak memory at the 112-byte stride was not measured.
- F-100 (0eef935, 132e3af, 305198e, 4794667; tests ca47ca6): the full scan takes its cutoff after the event id, records
  link folders with their time from before the listing, marks the watched ones and stores `listedUntil` (§2).
  `DirReader.Config` has `isReread` instead of `userAccess`: a re-read asks for `CHGTIME` and `USERACCESS`. The update
  side is chapter 03 §5.7 and §5.8. Measured with other work on the machine (load average 17–20), 1 M-file fixture,
  builds alternating, 11 runs, medians: full scan 3.420 s before, 3.409 s after; update after a change 0.098 / 0.093 s;
  update without a change 0.037 / 0.036 s. `bench.sh --links 200000`, 9 runs: full 0.207 / 0.212 s, update 0.506 / 0.416
  s, no change 0.089 / 0.113 s. Marking the watched folders is inside the noise of a full walk over 180,000 link names
  (25 alternating runs: median 138.1 / 135.7 ms).
- F-101 (be0a130, 662f0eb, c22e7e5, 1adcf5e): the thread clamp of §4.3 works on every set; `unreadable` folders are
  tried again by every update (§9.1; chapter 03 §5.9).

## Glossary additions

- `DirNode`: one directory record in `DiskTree.nodes`; dead node: `parent == DirNode.dead` (-2).
- `DirReader`, `DirReader.Config` (`rootDev`, `options`, `isReread`, `exclusions`, `checkOwnDevice`, `allocUnit`,
  `firmlinkNames`, `largeFileMin`), `DirReader.bufSize`.
- `DirOutcome` and its fields (section 3.5); `LinkBatch`, `LinkTotals`.
- `ParallelScan`, `WorkItem`, local id / `globalId`.
- `ScanOptions` (`threads`, `privateSize`, `crossDevices`, `strictHardlinks`, `firmlinks`, `workerQoS`, `largeFileMin`).
- `ScanStats` and its eight fields; `ScanProgress`.
- `ChildLinks` (`first`, `next`), `syncLinks`, `compact`, remap.
- Owner / others (registry entry roles); orphan (entry with `owner == -1`).
- Unattributed hard link; `birthCutoff`; drift (size change seen through a non-owning link); `uncertainBytes`
  (porcelain `uncertain=`); strict / tolerant hard links.
- Denied (folders that exist and cannot be opened); entry error (`entryErrors`); gone (`isGone`).
- Incomplete directory (#7); `DirNode.fileID`, folder identity (#49); allocation unit (#48, chapter 02); `rawNames` (#6).
- Folder facts (`markers`, `newestModified`), large-file record (`LargeFile`).
- Link folder (`LinkFolder`), watched link folder, `listedUntil` (chapter 03 §5.8).
- Naive mode (`--naive`); `FIL_TIMINGS`; `FIL_SNAPSHOT_DIR`.
- Full scan (`--full`).
