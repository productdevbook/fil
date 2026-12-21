# 03 — Incremental updates and snapshots

How a `DiskTree` is saved after a scan, loaded on the next run, and brought up to date by replaying FSEvents
instead of walking the disk again. Covers `Sources/ScanCore/Snapshot.swift`, `Sources/ScanCore/Incremental.swift`
and their callers in `Sources/fil/Scan.swift` (`scan`) and `Sources/fil/Cleanup.swift` (`list`, `clean`).
Byte accounting (`alloc`, `cloneaware`, `shared`, firmlinks, clone families) is defined in
[02 · Size accounting](02-size-accounting.md); this chapter only says how an update keeps it exact.

Status tags: **[Exists]** in the code today (file:line), **[Change]** in the code, changed by this chapter
(reason and issue), **[New]** not in the code.

## 1. The rule

- **[Exists]** An incremental update replays FSEvents since the snapshot's event id; when the history cannot be
  trusted the caller discards the tree and runs a full scan (`Incremental.swift:18-19, 58-59`;
  `Scan.swift:74-91`). After an `UpdateFailure` the tree may be partly updated in place and must not be shown or
  saved.
- **[Exists]** Never present sizes known to be stale or wrong as current. The CLI meets this by construction:
  nothing from a snapshot is printed before `Incremental.update` succeeds; on failure the full scan's result is
  printed instead (`Scan.swift:70-91`). A snapshot that fails validation is never used (section 6).
- **[Exists]** A clearly labelled last-known result is allowed; the CLI has no such output today (section 9).
- **[New]** Gaps where the rule is broken today: Mount/Unmount (section 4.6, #4), the device-crossing mode not
  stored (section 5.4, #5), strict runs inheriting tolerant uncertainty (section 8.3), and changes numbered before
  the stream starts but not yet in fseventsd's log (section 4.2, #51).

## 2. End-to-end flow in `fil scan`

**[Exists]** `runScan` (`Scan.swift:58-97`):

| Step | Code | Notes |
|---|---|---|
| 1 | `--full` given? skip to step 4 | `Scan.swift:70` |
| 2 | `Snapshot.load(rootPath: path, privateSize:)` | `nil` → step 4, silently (section 6) |
| 3 | `Incremental.update(cached, options:)` | success → `tree = cached`; failure → `mode` records the reason |
| 4 | `tree ?? Scanner.scan(path, ...)` | full scan; its errors are thrown |
| 5 | `if !(unchanged && Snapshot.advance(scanned)) { try Snapshot.save(scanned) }` | `unchanged` = success with `report.events == 0` |
| 6 | print | header summary is one of three strings (table below) |

`path` is the argument after `standardizingPath` (default `NSHomeDirectory()`); it is the snapshot key.

| Outcome | Summary text at the end of line 2 (`Scan.swift:79-80, 61`) | `--porcelain` `mode=` |
|---|---|---|
| update, 0 events | `up to date from snapshot` | `incremental` |
| update, N events | `updated from snapshot, N change(s)` (N = raw event count, not files) | `incremental` |
| no snapshot / rejected / failed / `--full` | `full scan` | `full` |

- **[Exists]** `-v` adds `timing   <ms> [<mode>]`; `mode` is
  `incremental: load X ms, N events in Y ms, apply Z ms (D dirs re-read, S subtrees walked, R removed)` or
  `full scan (incremental not usable: <UpdateFailure.description>)` (`Scan.swift:81-85, 136`).
- **[Exists]** `list` and `clean` run the same steps on the home folder (or `--home DIR`) with
  `ScanOptions(strictHardlinks: false)` (tolerant mode); the failure reason appears only with the hidden
  `--timings` flag, on stderr: `incremental update <ms>  (not usable: <why>; full scan)` (`Cleanup.swift:37-61`).
- **[Exists]** `scan` defaults to strict hard links; `--tolerant-hardlinks` switches to tolerant
  (`Scan.swift:31`).

## 3. `Incremental.update`

**[Exists]** `Incremental.update(_:options:) -> Result<UpdateReport, UpdateFailure>` (`Incremental.swift:60-98`),
in order:

1. `Scanner.preventCloudDownloads()` (no `SF_DATALESS` materialisation).
2. `lstat(tree.rootPath)`; failure → `rootUnreadable(errno:)`.
3. `Scanner.volumeUUID(st.st_dev)` (`FSEventsCopyUUIDForDevice`). If `tree.volumeUUID` is empty or differs →
   `volumeChanged(expected:found:)`. FSEvents ids are per volume, so an id from another volume means nothing.
4. `tree.rootDev = st.st_dev` (device numbers change across reboots; the stored one is only a hint).
5. `options.firmlinks.aliases(for: tree.rootPath) == tree.aliases`, else `firmlinksChanged`.
6. `startWallClock = Scanner.nowNanoseconds()` (CLOCK_REALTIME, ns), taken before the barrier is made.
7. `EventHistory.fetch(root:since: tree.eventId)` (section 4).
8. `applyTracked(events, ...)` (section 5); a returned failure is passed through.
9. `tree.eventId = history.barrierId`, `tree.scanStart = startWallClock`.
10. Tolerant mode only: if the hard-link registry met unattributed links, `report.uncertainBytes` /
    `uncertainPaths` are filled and `tree.uncertainBytes += report.uncertainBytes`.

`UpdateReport` fields (`Incremental.swift:6-16`):

| Field | Meaning |
|---|---|
| `events` | events delivered before the barrier, including ones outside the root |
| `dirsRead` | directories re-read shallowly |
| `subtreesScanned` | directories walked in full (flagged, new, or readable again) |
| `dirsRemoved` | nodes marked dead |
| `historyTime`, `applyTime` | `Duration` |
| `uncertainBytes`, `uncertainPaths` | tolerant mode, section 7.3 |

## 4. FSEvents replay (`EventHistory`)

### 4.1 Stream

**[Exists]** `EventHistory.fetch` (`Incremental.swift:725-850`):

| Parameter | Value |
|---|---|
| paths | `[root, barrierDir]` |
| `sinceWhen` | `tree.eventId` (taken with `FSEventsGetCurrentEventId()` before a full scan starts, `Scanner.swift:34`, or the previous barrier id) |
| latency | `0` |
| create flags | `UseCFTypes \| NoDefer \| WatchRoot` (no `FileEvents`: every event path is a directory) |
| queue | serial `DispatchQueue(label: "Fil.fsevents")` |

### 4.2 Phases and timeouts

**[Exists]** `Phase { history, live, finished }`:

| Phase | Entered when | Events are |
|---|---|---|
| `history` | stream start | appended to `events` |
| `live` | an event with `HistoryDone`; `historyDone` semaphore signalled | appended to `events`, unless it is the barrier |
| `finished` | barrier event in `live`, or any lost-history flag in any phase | ignored (callback returns at once) |

After `HistoryDone`, fseventsd may still hold changes that finished before `fetch` was called but have not been
numbered yet; they arrive as live events, and `FSEventStreamFlushSync` does not wait for them. So the barrier:

1. `barrierDir` = `realpath(mkdtemp(NSTemporaryDirectory() + "Fil-fsevents.XXXXXX"))` (`makeBarrierDir`,
   `Incremental.swift:570-579`); the path is resolved because FSEvents reports `/private/var/...`.
2. Wait up to **30 s** (`historyLimit`) for `historyDone`. Timeout → `historyTimeout(seconds: 30)`.
3. Create `barrierDir + "/barrier"` with `open(O_WRONLY | O_CREAT | O_EXCL, 0o600)`; failure →
   `streamFailed("barrier file: <strerror>")`.
4. Wait up to **2 s** (`barrierLimit`) for `done`. Timeout → `barrierTimeout(seconds: 2)`.
5. The barrier event is a live event whose path (trailing `/` stripped) is in `rootPrefixes(barrierDir)`. The kernel
   queues it after every earlier change and the stream delivers in id order, so when it arrives every earlier change
   under `root` has been delivered. Its id becomes `barrierId`, the tree's next `eventId`.
6. Stop, invalidate and release the stream; `queue.sync {}` drains the callback before `events` is read.
7. `defer`: `unlink(marker)`, `rmdir(barrierDir)`.

Precedence of results: `historyUntrusted` beats any timeout; otherwise the timeout or `streamFailed`; otherwise
success. An untrusted flag in the `history` phase also signals `historyDone`, so `fetch` does not wait 30 s for a
replay that is already worthless.

**[Exists] gap:** the barrier proves only that the live part of the stream is complete: every change numbered
after the stream started reaches it, in id order, before the barrier. A change numbered at or below the stream's
start id reaches the stream only through the history replay, and the replay reads fseventsd's log, which fseventsd
writes some time after it numbers an event. Under heavy load that delay grows, so a change can be numbered before
`FSEventStreamCreate` and still be missing from the log when the replay reads it: it comes neither in the history
nor live. Folders that were never re-read keep their old file counts and the update succeeds, which breaks §1
("never present sizes known to be stale or wrong as current").

Seen once: `scripts/bench.sh` at load average 9–20, one update in 7 missed 36 new empty files made about 4 s before
the update. Sizes and folder counts matched `--full` (empty files add no bytes), file counts did not, and the run
reported `incremental`. Reproduce: bench rounds with `yes >/dev/null` × 2 per core running, `FSEVENTS_WAIT`
in the script shortened or 0, `FIL_TIMINGS=1`; compare the folders that got `benchadd-*` files with the logged `update.event`
paths.

**[Change] (#51)** A pre-marker closes the gap from the other end. In `fetch`, after `makeBarrierDir` and before
`FSEventStreamCreate`:

1. `mkdir(barrierDir + "/pre", 0o700)`, then create `barrierDir + "/pre/marker"` with
   `open(O_WRONLY | O_CREAT | O_EXCL, 0o600)`. Either failing → `streamFailed("pre-marker: <strerror>")`.
2. The pre-marker event is an event, in the history or the live phase, whose path (trailing `/` stripped) is in
   `rootPrefixes(barrierDir + "/pre")`. It is not appended to `events`; `EventHistory` records that it was seen.
3. A barrier-path event is the barrier only in the `live` phase **and** after the pre-marker event was seen. A
   barrier-path event before that (the `mkdir` of `pre` changes `barrierDir` itself) is ignored, not appended.
4. When the barrier wait (step 4 above, 2 s) ends without the pre-marker seen, the result is the new
   `UpdateFailure.historyGap` instead of `barrierTimeout`; `historyUntrusted` still beats it.
5. `defer` also removes `pre/marker` and `pre`, before `barrier` and `barrierDir`.

Why it works: the pre-marker is made after every change the update must see and before the stream starts, so its
id is above theirs. fseventsd writes its log in id order, so if the pre-marker's event arrives (from the log or
live), every lower id is in the log too and the replay delivered it. If it does not arrive, some part of the
history below the stream start is missing, and the update fails into a full scan (`historyGap`, after the 2 s
barrier limit) instead of returning stale counts. The in-order write is an assumption about fseventsd that no
API states; the #51 bench check under load is what holds it to account.

Cost: one `mkdir` and one file per update, no extra wait when nothing is missing (the pre-marker comes before the
barrier). Rejected: a fixed sleep before `FSEventStreamCreate` (the log delay has no bound under load, and every
update would pay it); comparing `FSEventsGetCurrentEventId()` with the last replayed id (it cannot tell a missing
event from an event outside the stream's paths).

### 4.3 Lost-history flags

**[Exists]** `UserDropped | KernelDropped | EventIdsWrapped | RootChanged` (`Incremental.swift:501-503`) →
`historyUntrusted(flags: <names>, path: <event path>)`. `RootChanged` comes from `WatchRoot`: the root (or a
parent) was moved or deleted.

### 4.4 Events kept

**[Exists]** Every other event is kept as `Event(path:, mustScanSubDirs: flags & MustScanSubDirs != 0)`. No other
flag is looked at.

### 4.5 Setup failures

**[Exists]** `streamFailed` reasons: `"barrier directory: <strerror>"`, `"FSEventStreamCreate"`,
`"FSEventStreamStart"`, `"barrier file: <strerror>"`.

### 4.6 Mount and Unmount

- **[Exists]** `Mount` / `Unmount` events are ordinary events. The mount point is re-read, and `DirReader.read`
  never checks the device of the directory it opens (only of its children, `Scanner.swift:366`). After
  `hdiutil attach -mountpoint ~/mnt image.dmg`, an update counts the image's files as `~/mnt`'s own files, and the
  result is presented as current.
- **[Change] (#4)** Check the device of every directory an update opens by path, instead of trusting the event
  flags:
  - `DirReader.Config` gains `checkOwnDevice: Bool` (default `false`). When set, `read` calls `fstat(fd)` after
    `open`; if `st_dev != rootDev && !options.crossDevices` it returns `opened = false`,
    `openError = EXDEV`, `stats.mountsSkipped = 1` (not `openErrors`).
  - `DirOutcome.isGone` also returns true for `EXDEV`, so the node is removed exactly as a full scan leaves a
    mount point out (the parent's `ATTR_CMN_DEVID` check skips it).
  - Set by `Incremental.readDirectories` for every read, and by `ParallelScan` for root items only
    (`item.id < rootIds.count`) when called from `Incremental.apply`. Children are already filtered by their
    parent's `DEVID`. Cost: one `fstat` per re-read directory and per rescanned subtree root, none per file, none
    in a full scan.
  - Unmount needs nothing more: the mount point is not in the tree, the event maps to its parent (section 5.1), the
    parent's re-read now lists it, and it is walked as a new directory.
  - Rejected: adding `Mount | Unmount` to the lost-history set. Simpler, but plugging in any disk under the root
    (`/Volumes/*` for `fil scan /`) would force a full scan of `/` (56 s measured) on the next run.
  - `rootUnreadable(errno: EXDEV)` cannot occur for the root: step 3 of section 3 fails first with
    `volumeChanged`.

## 5. Applying events (`Incremental.apply`)

**[Exists]** `applyTracked` (`Incremental.swift:101-112`) puts the registries in update mode
(`hardlinks.beginUpdate(cutoff: tree.scanStart, strict:)`, `trackDrift()`, `clones.beginUpdate()`) and always
leaves it (`endUpdate`, `takeDrift`, `takeCreated` in `defer`). Tests call it directly with chosen events. `apply`
(`Incremental.swift:116-317`) returns `nil` at once for an empty event list. Steps:

### 5.1 Map events to nodes

- **[Exists]** `prefixes = rootPrefixes(tree.rootPath)` (`Incremental.swift:416-427`): the root as given, its
  `realpath`, and its data-volume twin `"/System/Volumes/Data" + root` only when that twin is outside the tree
  (`FirmlinkTable.isInside(twin, root, orEqual: true)` is false). `"/"` is stored as `""`. For `/` and `/System` the
  twin is a real directory of the tree, and events there keep their own path.
- **[Exists]** `relativeComponents(path, prefixes:, aliases:)` (`Incremental.swift:431-443`): strip trailing `/`;
  rewrite through the aliases (section 7.5); return the components below the first matching prefix, `[]` for the
  root itself, `nil` (event ignored) when outside.
- **[Exists]** Walk the components from node 0 with `tree.child(of:named:)` and stop at the first unknown name.
  The deepest known node gets the event: into `full` if `mustScanSubDirs`, else into `shallow`.
- **[Exists]** Deduplicate: drop a `shallow` id when it or an ancestor is in `full`; drop a `full` id when an
  ancestor is in `full`.
- **[Change] (#17)** `child(of:named:)` (`DiskTree.swift:480-488`) walks the whole sibling list and allocates a
  `String` per component (`String(c)` at `Incremental.swift:134`). A directory with 100 k children and many events
  is O(events × siblings). Change:
  - `child(of:named:)` takes `some StringProtocol` (a `Substring` component) and compares with `==`, no allocation.
  - `ChildLinks` gains `index: [Int32: [String: Int32]]`, built for a parent the first time a lookup in it walks
    more than **32** siblings. `syncLinks` adds appended children to an existing index (last writer wins for a
    name). A hit is valid only if `nodes[hit].parent == id`; otherwise fall back to the linear walk and rebuild that
    parent's index. `compact` clears `index` with `first`/`next`.

### 5.2 Shallow re-read

**[Exists]** A shallow re-read lists one directory again (its files and the names of its child directories), not
its subtree.

- Directories in `shallow`, sorted by id, are read by `readDirectories` (`Incremental.swift:322-352`):
  `min(options.threads, count)` workers (`DispatchQueue.concurrentPerform`), one `DirReader` each,
  `Config(rootDev:, options:, userAccess: true, exclusions: tree.exclusions)`. `userAccess` reports child
  directories the user may not list (`R_OK | X_OK` missing), because a permission change is reported as an event
  on the parent only.
- Workers never mutate the hard-link table: the claim closure calls `hardlinks.vet(...)` and returns `nil`, so
  every multiply-linked file lands in `DirOutcome.deferredLinks`; clone members land in `cloneMembers`.
- Strict mode: `tree.hardlinks.unattributed` after the reads → `unattributedHardLink(paths:)`.

**[Change] (F-070, F-071)** A re-read sets the node's `markers` and `newestModified` from the new listing and
replaces the directory's `largeFiles` records with the listing's; a rescanned subtree gets them as a full scan does.
An update therefore leaves the same facts as a full scan of the same disk (test in chapter 04 §12.13).

Result per re-read id (`Incremental.swift:166-223`):

| Outcome | Action |
|---|---|
| open failed, id 0 | return `rootUnreadable(errno: openError)` |
| open failed, `isGone` (`ENOENT`, `ENOTDIR`, `ELOOP`) | kill the node and its subtree |
| open failed, other errno (`EACCES`, `EPERM`, ...) | own sizes = 0, `unreadable = true`, `stats.openErrors += 1`, subtree killed (kept as an empty node, like a full scan) |
| opened | own `alloc`/`logical`/`files`/`cloneAware` replaced, `unreadable = false`, children diffed |

Child diff, by name (`Set<String>`):

| Child | Action |
|---|---|
| known, not on disk | killed (deleted, or renamed: section 5.4) |
| known, on disk, itself in `shallow` or `full` | left to its own handling |
| known, now denied, was readable | emptied, `unreadable = true`, subtree killed |
| known, now listable, was `unreadable` | walked in full (`readable`) |
| on disk, unknown | appended as `DirNode(parent: id, name:)`, walked in full (`newDirs`) |

**[Change] (#49)** Children are matched by name only, so a folder deleted and recreated under the same name is
taken for the old one. Usually the old folder's own events re-read it; but when the parent's re-read is
incomplete, an unlisted known child is kept after one `lstat` (chapter 01, As built #7), and a recreated folder
keeps the old folder's sizes until its next read. The parent is flagged incomplete, which promises a lower bound;
the kept sizes can be larger than the truth, so the flag does not cover them. Rule:

- `DirNode` stores `fileID` (`ATTR_CMN_FILEID` of the directory, already in every listing record; the root's
  `st_ino` from the `lstat` the scan already makes). `0` means unknown: no check.
- In the child diff, a known child whose stored `fileID` is not 0 and differs from the listed one is a different
  folder: the old node is killed and the name is handled as "on disk, unknown" (appended, walked in full).
- An unlisted known child of an incomplete re-read is compared the same way with the `st_ino` of its existing
  `lstat`; a mismatch kills it and walks the folder as new. No extra syscall.
- Rescans, new folders and mount-point recoveries set `fileID` from the listing that found them.
- Limit: FAT derives file ids from directory-entry positions, so a recreated folder there can get the old id and
  is not detected (as today). APFS never reuses an id within a volume.

### 5.3 Full (recursive) rescan

- **[Exists]** `full` ids are not re-read shallowly: all their children are killed and the id itself becomes a
  rescan target. Targets = `full.sorted() + (newDirs + readable)` that are still alive, walked in one
  `Scanner.rescanSubtrees` pass (`ParallelScan`, `options.threads` workers) that overwrites the targets' own sizes
  and appends their descendants (`Incremental.swift:271-279`; `Scanner.swift:61-85`).
- **[Exists]** Rescan workers claim hard links directly and also `vet` them; strict mode re-checks
  `unattributed` after the pass.
- **[Exists]** A target whose open is `isGone` is marked dead; target 0 gone → `rootUnreadable`.
- **[Exists]** Killing (`Incremental.swift:233-242`) sets `parent = DirNode.dead` (−2) on every node of the subtree,
  marks it `affected`, counts `dirsRemoved`. Dead nodes stay in `nodes` until `compact` (at save).
- **[Exists]** Totals: `tree.updateTotals(changed:, firstNew:)` recomputes only nodes appended since the update
  began and the ancestor chains of `changed` (`DiskTree.swift:359-401`).

### 5.4 Renames

**[Exists]** There is no rename tracking; a rename is a delete plus a create, decided by names in the parent's
re-read:

- Directory renamed inside the root: the parent (and the destination parent, if different) get events → shallow
  re-read → the old name is killed, the new name is new and walked in full. An event on the old path maps to the
  old node, whose re-read is `isGone`. Cost: a full walk of the renamed subtree.
- Moved out of the root: killed. Moved in: walked as new.
- File renamed or moved: both parents re-read; sizes follow from their own listings.
- Case-only rename (`a` → `A`): names differ, so kill + walk.
- Unicode-normalisation-only rename (NFC ↔ NFD): Swift `String ==` treats the forms as equal, so the node keeps the
  old spelling. Harmless: APFS looks names up normalisation-insensitively, so `path(of:)` still opens it.
- **[Change] (#20)** Tests for case-only and non-ASCII renames are missing (section 11).

### 5.5 Forget, re-claim, drift, orphans

- **[Exists]** `affected` = every re-read, rescanned, unreadable-made or killed id. `hardlinks.forget` and
  `clones.forget` drop every record those directories hold; an owner that is dropped leaves its entry ownerless
  (`owner = -1`) while other links remain (`DiskTree.swift:211-230`, `Clones.swift:108-129`).
- **[Exists]** Then the deferred links are claimed in id order, one thread: a directory that becomes the owner adds
  `alloc`, `logical`, `cloneAware` and 1 file. Then deferred clone members are claimed; the owner adds the family's
  bytes to `ownCloneAware` (`Incremental.swift:259-268`). Claims happen only after `forget`, so a link still in the
  same directory is re-claimed rather than treated as a duplicate.
- **[Exists]** Drift (`Incremental.swift:284-289`): a link seen with sizes different from its record, in a
  directory that does not own it, means the file changed while only that directory got an event. The owner's own
  sizes are moved by the difference.
- **[Exists]** Orphans: `hardlinks.resolveOrphans()` gives each ownerless inode to the first other directory that
  still links it (+sizes, +1 file); `clones.resolveOrphans()` gives each ownerless family to the original's
  directory if it still holds a member, else the first other one (+`alloc` to `ownCloneAware`).
- **[Change] (#16)** `forget` and `resolveOrphans` walk the whole table, and `affected` is a `[Bool]` of
  `nodes.count`: an update is O(tree), not O(changes) as `Incremental.swift:114-115` says. Change:
  - Both registries keep `byDir: [Int32: [UInt64]]` (keys where the directory is owner, original or in `others`),
    maintained in `claim`, `adopt`, `preferOriginals`, `forget`, `resolveOrphans`, `remap`. Stale keys are allowed
    and skipped on use.
  - `forget(dirs: Set<Int32>)` replaces `forget(where:)` and touches only `byDir[d]` for `d` in the set; ownerless
    keys go into `orphans: Set<UInt64>`, which `resolveOrphans` walks instead of the table.
  - `affected` becomes `Set<Int32>`.
  - Acceptance: on a tree of ≥ 1 M files, an update after touching one file takes < 50 ms in `apply`
    (`fil scan -v`), and the incremental result still equals `--full`.

### 5.6 Clone originals cloned after the snapshot

**[Exists]** `adoptOriginals` (`Incremental.swift:357-384`). A family first seen in this update through a
non-original member (`CloneRegistry.created`) whose original was already in the tree: the original's directory was
not re-read and counts it as a plain file, so the family would be counted twice. For each such clone id with
`original < 0` and `owner >= 0`:

1. `fsgetpath(fsid of the root, cloneID)` → path (the original's file id equals the clone id).
2. `isSingleLinkClone`: one `getattrlist` (`FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED`); requires `VREG`, link count
   1, file id == clone id, `ATTR_CMNEXT_CLONEID` == clone id and `EF_SHARES_ALL_BLOCKS`.
3. Walk the path to its directory; it must be alive, not `unreadable`, older than the update
   (`id < firstNew`) and not `affected`.
4. `clones.adopt(cid, by: dir)`: that directory becomes owner and original; the previous owner subtracts `alloc`
   from `ownCloneAware` and moves to `others`.

Then `Scanner.applyPreferredOriginals` moves any family whose original's directory is not the owner. Cost: two
syscalls per such family, updates only.

### 5.7 Hard links older than the tree

- **[Exists]** `HardlinkRegistry.vet` (`DiskTree.swift:186-206`): a multiply-linked file with no record whose
  birth time (`fstatat`, `st_birthtimespec`) is before `scanStart` must have been counted earlier as a single-link
  file in a directory we cannot identify (a new link was made to an old file). It is "unattributed".
- **[Exists]** Strict (`scan` default): the update fails with `unattributedHardLink(paths:)`; at most 20 paths are
  kept (`maxUnattributedPaths`).
- **[Exists]** Tolerant (`--tolerant-hardlinks`, `list`, `clean`): the file is counted where met, its `alloc` is
  added once per inode to `DiskTree.uncertainBytes` and `UpdateReport.uncertainBytes`.

### 5.8 Changes FSEvents does not report

**[Change]** (F-100) Each case below was reproduced on 0.7.1: the update says "up to date" with sizes that `--full` and
`du` contradict.

1. **The last of several links is deleted (D62).** macOS sends no event when `unlink` removes the last remaining link of
   a file that once had more than one (content stores such as pnpm's). Deleted bytes then stay counted for good.
   - A folder that ever listed a file with more than one link gets a **multi-link flag**. It is sticky: a re-read keeps
     it when all link counts are back to 1, because that is exactly the silent state. Only a full scan clears it.
   - The tree keeps, for flagged folders only, the folder's own modification time in nanoseconds, taken before the
     listing (`DiskTree.multiLinkDirs`: node id → time).
   - Every update calls `lstat` on the flagged folders after the replay and re-reads those whose time differs. An update
     whose flagged folders are unchanged is still "up to date".
   - Stored in the snapshot (§6.5, tag 10). **Limit:** a file already down to one link when it is first scanned is not
     known to have had more; its deletion stays unseen until something else changes its folder or a full scan runs.
2. **A file that grows while it is open (D63).** Events come when a file is closed. Every update calls `lstat` on each
   large-file record (§6.5, tag 9; about a thousand on the owner's home) and re-reads the folder when size, blocks or
   modification time differ: databases, VM images, downloads. **Limit:** a file under 50 MiB at the last scan that
   grows while it stays open is unseen until it is closed.
3. **A file born while the update waits for its history** and then hard-linked is counted twice in strict mode: its
   event lies before the stored event id, its birth after `scanStart`, so §5.7 takes it for new. The birth cutoff is
   read after the barrier (update) and after `FSEventsGetCurrentEventId()` (full scan), so it is never earlier than the
   stored event id. Cost: now and then one full scan more.
4. **A remaining link or clone.** When a re-read or a removal drops a member of a hard-link entry or a clone family,
   the folders of its remaining holders (`owner`, `original`, `others`) are re-read in one more small pass before the
   claims (§5.5). Today the survivor keeps an old clone total and old large-file flags (`sharesAllBlocks`, `links`),
   and `large-old-files` hides it.
5. **A folder of lone clones cloned as a whole** (`clonefile(2)` on a folder). The members' original no longer exists,
   so `adoptOriginals` (§5.6) finds nothing and the family counts twice in `cloneaware`. A scan records a single file
   whose clone id is not its own file id as a family with one member, so an update meets a known family. If this grows
   the snapshot of the owner's home by more than 5 %, it is not built and chapter 02 §3.4 states the limit instead.
6. **Names that start with a combining character.** Paths are split at `/` and compared by UTF-8 bytes, never by
   `Character` (`/` followed by U+0301 is one `Character`, so today the event is dropped). One helper serves
   `relativeComponents`, `DiskTree.node(at:)`, `Firmlinks.swift` and the `hasPrefix(home + "/")` checks of CleanCore.

Idle cost: the `lstat` calls of 1 and 2 together stay under 50 ms on the owner's home (`fil scan -v`), and the budget of
chapter 01 §12 holds.

### 5.9 The root, unreadable folders and mounts

**[Change]** (F-101)

- **Root replaced.** A rename that puts another folder at the root's path is an event outside the watched path. After
  the `lstat` of §3, `st_ino` must equal the root node's `fileID` (when that is not 0), and again after the replay; else
  `UpdateFailure.rootReplaced` and a full scan.
- **Unreadable folders are tried again.** Granting Full Disk Access sends no event, so a folder once denied stays at 0.
  The tree keeps a list of its live `unreadable` nodes (as `incompleteDirs`); every update tries one
  `open(O_RDONLY | O_DIRECTORY)` on each and walks in full those that open.
- **Mount points alone are not a change.** Parents of recorded mount points are still re-read on every update, but
  count towards `UpdateReport.treeChanged` only when something differs from the node before (own sizes, markers,
  `newestModified`, children, mount records, large-file records) or an event, a mount change or a retry asked for that
  folder too. Today a root with any skipped mount (`fil scan /`) is never "up to date" and rewrites its snapshot on
  every run.

## 6. Snapshot file

### 6.1 Location

**[Change] (F-033)** File name = FNV-1a 64 of the resolved root path (F-011), a NUL byte and the mode byte (format 6),
as lowercase hex, `.bin`. Reason: `--private` and normal scans of the same root today share one file and reject
each other's snapshot, so alternating them always runs a full scan. The text below describes today.

- **[Exists]** `Snapshot.url(for:in:)` (`Snapshot.swift:16-21`): file name = 64-bit FNV-1a of the root path's UTF-8
  bytes (offset basis `0xcbf29ce484222325`, prime `0x100000001b3`), lowercase hex without leading zeros, + `.bin`.
- **[Exists]** Directory (`Snapshot.swift:24-30`): `$FIL_SNAPSHOT_DIR` if set and non-empty (tests), else
  `~/Library/Caches/com.vucod.Fil/snapshots/`, created on save.
- **[Exists]** One file per root string: `/Users/code` and a symlinked spelling of it have separate snapshots. On a
  hash collision the stored `rootPath` does not match, `load` returns `nil` and the full scan overwrites the file.
  `--private` and plain runs of the same root share one file and overwrite each other (the mode byte rejects the
  other one).
- **[Exists]** The same directory also holds the tool-path cache of `CleanCore` (`Tools.swift:229`).

### 6.2 Format version 5 (current)

**[Exists]** Little-endian throughout (`Writer`, `Snapshot.swift:196-236`). A string is `u32` byte length +
UTF-8 bytes, no terminator.

Header:

| Offset | Size | Type | Field | Notes |
|---|---|---|---|---|
| 0 | 4 | u32 | `magic` | `0x4D545A31`; on disk the bytes read `1ZTM` (the comment's `"MTZ1"` is the big-endian reading) |
| 4 | 4 | u32 | `version` | `5` |
| 8 | 1 | u8 | `privateSize` | `0` or `1` |
| 9 | 4 | i32 | `rootDev` | hint only, replaced on update |
| 13 | 8 | u64 | `eventId` | `eventIdOffset = 13`; rewritten by `advance` |
| 21 | 8 | i64 | `scanStart` | ns since 1970 (CLOCK_REALTIME); rewritten by `advance` |
| 29 | 8 | i64 | `uncertainBytes` | |
| 37 | 4+n | string | `volumeUUID` | `CFUUIDCreateString` form, may be empty |
| … | 4+n | string | `rootPath` | |
| … | 4 | u32 | alias count | |
| … | per alias | string, string | `dataPath`, `source` | sorted by `dataPath` |

Body, in order:

| Section | Count | Record layout (offset within record) |
|---|---|---|
| nodes | u32 | `parent` i32 @0 · `flags` u8 @4 (bit 0 = `unreadable`, others 0) · `ownAlloc` i64 @5 · `ownLogical` i64 @13 · `ownFiles` i64 @21 · `ownCloneAware` i64 @29 · name length u32 @37 · name @41. Fixed part 41 bytes. |
| hard links | u32 | `inode` u64 @0 · `owner` i32 @8 · `alloc` i64 @12 · `logical` i64 @20 · `cloneAware` i64 @28 · others count u32 @36 · `others` i32 × n @40. Fixed part 40 bytes. |
| clone families | u32 | `cloneID` u64 @0 · `owner` i32 @8 · `original` i32 @12 (−1 if unknown) · `alloc` i64 @16 · others count u32 @24 · `others` i32 × n @28. Fixed part 28 bytes. |

Per node, stored: the four own sizes, `parent`, `unreadable`, `name` (node 0's name is the root path). Not stored:
totals (recomputed by `computeTotals` on load), dead nodes (`compact` runs first, renumbering ids and remapping
both registries, `Snapshot.swift:62`), child links (rebuilt lazily), `ScanStats` (#15), `crossDevices` (#5),
`strictHardlinks`.

History of the version (`Snapshot.swift:8-13`): 3 added the flags byte; 4 added `uncertainBytes`; 5 added aliases,
`ownCloneAware`, per-link `cloneAware` and the clone-family table. Older versions are not read.

### 6.3 Writing

- **[Exists]** `save` (`Snapshot.swift:60-117`): compact, encode into one `malloc` buffer (initial capacity
  `1024 + nodes × 60 + links × 48 + families × 32`, doubling), `Data.write(options: .atomic)` (temp file + rename).
  A reader never sees a half-written file.
- **[Exists]** `advance` (`Snapshot.swift:39-58`): after an update with 0 events the tree is unchanged, so only
  `eventId` and `scanStart` move: read bytes 0..<13, require bytes 0..<9 to equal this tree's magic, version and
  mode byte, then one 16-byte `pwrite` at offset 13. `false` (missing file, other format) → full `save`. `rootDev`
  is not rewritten (harmless: it is replaced on update).
- **[Exists]** Two processes on one root (e.g. `fil scan ~` and `fil list`): each `save` is atomic, last writer
  wins. An `advance` landing on the other process's newer file writes an older or equal barrier id (nothing
  changed up to its own barrier), so the next update replays a little more; it never skips a change.

### 6.4 Load validation

**[Exists]** `Snapshot.load(rootPath:privateSize:in:)` (`Snapshot.swift:120-192`) maps the file and returns `nil`,
never a partial tree, when any of these holds:

| # | Rejected when | Line |
|---|---|---|
| 1 | file missing or unreadable | 122 |
| 2 | `magic != 0x4D545A31` | 125 |
| 3 | `version != 5` | 125 |
| 4 | mode byte `!= (privateSize ? 1 : 0)` | 126 |
| 5 | stored `rootPath != rootPath` asked for | 132 |
| 6 | alias count `> remaining / 8` | 134 |
| 7 | node count `> remaining / 41` | 139 |
| 8 | a node record is truncated (fixed part or name) | 253-268 |
| 9 | node 0's parent `!= -1`, or node i's parent not in `0..<i` (no dead nodes, parent before child) | 146 |
| 10 | a hard-link `owner` not in `0..<count`, others count `> count`, or an `others` id out of range | 160-162 |
| 11 | no nodes | 165 |
| 12 | family count `> remaining / 24` | 168 |
| 13 | a family `owner` not in `0..<count`, `original` not in `-1..<count`, others count `> remaining / 4`, or an `others` id out of range | 175-179 |
| 14 | any read past the end (`Reader.ok == false`) | throughout |

Not checked: trailing bytes after the family table; `volumeUUID`, `eventId`, `scanStart` (the update checks the
volume; FSEvents judges the id); invalid UTF-8 in names (decoded with U+FFFD, so the directory's path no longer
opens and a later re-read removes it); duplicate or `/`-containing names; an owner repeated in `others`.
`uncertainBytes < 0` is clamped to 0. The count bounds only cap allocations; the family bound uses 24 although a
record's fixed part is 28 bytes (still safe: every read is bounds-checked).

**[New]** A rejected snapshot and a missing one look the same to the user (`full scan`). `load` returns
`Result<DiskTree, Snapshot.LoadFailure>` with cases `missing`, `notSnapshot` (magic), `otherVersion(UInt32)`,
`otherMode`, `otherRoot`, `corrupt`; `scan -v` prints `snapshot not used: <case>` and `list`/`clean --timings`
add it to the `snapshot load` line. `nil`-returning behaviour is otherwise unchanged.

### 6.5 Changes to the format

- **[Change] (#5)** The device-crossing mode is not stored, so a tree scanned with `crossDevices` on and updated
  with it off (or the reverse) is presented as current but wrong. Byte 8 becomes a **mode byte**: bit 0
  `privateSize`, bit 1 `crossDevices`, bits 2-7 zero. `load` takes the `ScanOptions` (or both flags) and rejects a
  mismatch of the whole byte (rule 4). `advance` already compares bytes 0..<9 and keeps working. Header offsets do
  not move.
- **[Change] (#15)** `ScanStats` are not stored, so after an update the denied, mount, dataless and firmlink counts
  are zero or count only what the update itself re-read, and the CLI hides the `skipped` line on incremental runs
  (`Scan.swift:139`). The counters are totals, not per directory, so an update cannot keep them exact (a denied
  directory re-read twice would count twice). Change:
  - Store the last full scan's `ScanStats` as 8 × i64 in the order of `ScanStats.merge` (`openErrors`,
    `entryErrors`, `hardlinkDupes`, `datalessDirs`, `datalessLogical`, `mountsSkipped`, `firmlinksSkipped`,
    `cloneDupes`) followed by `fullScanStart` i64, inserted after `uncertainBytes` (offset 37, 72 bytes;
    `volumeUUID` moves to offset 109). `eventIdOffset` stays 13.
  - An update leaves these stored counters unchanged (`apply` stops adding to `tree.stats`; it keeps its own counts
    in `UpdateReport`).
  - On incremental runs `scan -v` shows the line as last-known:
    `skipped (as of full scan at 12:05)  denied … · errors … · …`, with `denied` replaced by the exact current
    count of live `unreadable` nodes.
- **[Change] (#15)** `DiskTree.nodes` is mutated by `Incremental` without a lock; a reader on another thread during
  an update races. Rule: a tree passed to `Incremental.update` or `Snapshot.save` is owned by that call; a reader
  that must not wait takes `let view = tree.nodes` (copy-on-write, consistent) beforehand. Enforced by a
  `Mutex<Bool>` "busy" flag in `DiskTree`, set by `update`/`save`; a second concurrent call is a
  `preconditionFailure`. `nodes` stays `public internal(set)`.
- **[New]** Version 6 carries both changes (mode byte bit 1, stats block). Version 5 files are rejected (rule 3) and
  rebuilt by one full scan, as with earlier versions.

**As built (#5): format 6.** The header is version 5's with byte 8 as the mode byte; offsets 0–36 do not move
(`eventIdOffset` 13, `advance` compares bytes 0..<9). After the aliases the body is a list of **sections**:

| Field | Type | Notes |
|---|---|---|
| `tag` | u32 | `0` end · `1` nodes · `2` hard links · `3` clone families · `4` mount points |
| `size` | u64 | payload bytes; `≤` bytes left in the file |
| payload | | record layouts as in §6.2, each table starting with its u32 count |

- Mount-points payload: count u32, then per record `parent` i32 (a node id) · `name` string (not empty): a child of
  `parent` that the scan skipped because another volume is mounted on it (`DiskTree.mountPoints`).
- The file ends with tag 0, size 0. Load rules replacing 7–14 of §6.4: each known section exactly once; `nodes`
  before any other (they refer to its ids); all four present; each payload read exactly to its `size`; an unknown tag
  is skipped, unless bit 31 (`mustUnderstand`) is set, which rejects the file. The count bounds stay (hard links now
  bounded too, 40 bytes per record; clone families use 28).
- Room for later changes without a version bump before v0.2.0: #15 adds its `ScanStats` + `fullScanStart` as a new
  optional section (tag 5, 72 bytes) instead of moving `volumeUUID` (the header text above for #15 is superseded); a
  file without it simply has no last-known stats. #33 changes only the file name. A change that older format-6
  readers must not ignore uses a tag with bit 31 set.
- **[Change] (#49)** Section tag `7`, **not** must-understand: folder identities. Payload: count u32 (must equal
  the node count, else `corrupt`), then `fileID` u64 per node in id order. Written when any node has a non-zero
  `fileID`; `compact` runs first, so the order matches the nodes section. A reader that ignores it, or a file
  without it, has `fileID = 0` everywhere and behaves exactly as before #49 (no check until the next read), so no
  number becomes wrong and older format-6 readers may skip it.
- `load(rootPath:options:)` compares the whole mode byte with `privateSize | crossDevices << 1`; the
  `load(rootPath:privateSize:crossDevices:)` form defaults `crossDevices` to false (`list`/`clean` unchanged).
- `advance` also refuses a tree that an update changed (`DiskTree.changedSinceSave`, set when `apply` does any work,
  cleared by `save`): a mount or unmount changes the tree with 0 events, so `report.events == 0` no longer proves the
  tree unchanged.

- **[Change] (F-070, F-071)** Two new sections and two mode bits, no version bump:
  - Mode byte bit 2 = folder facts recorded, bit 3 = large-file table recorded (with `largeFileMin` stored in the
    large-files section). Every scan sets both. A snapshot without them (written before M10) fails rule 4 and is
    rebuilt by one full scan, so facts are never missing from a loaded tree.
  - Section tag `8`, must-understand (bit 31 set): folder facts. Payload: count u32 (equals the node count, else
    `corrupt`), then per node in id order `markers` u32, `newestModified` u32.
  - Section tag `9`, must-understand: large files. Payload: `largeFileMin` i64, count u32, then per record `dir` i32 ·
    `name` string · `alloc` i64 · `logical` i64 · `fileID` u64 · `cloneID` u64 · `flags` u8 (bit 0
    `sharesAllBlocks`) · `links` u32 · `modified` i64 · `accessed` i64 · `added` i64. `dir` must be a live node id,
    else `corrupt`; count bounded like the other tables.
  - Older format-6 readers reject these files (bit 31), which is wanted: they would drop the facts on save.
- **[Change] (F-100)** Mode byte bit 4 = multi-link folders recorded; every scan sets it, so a snapshot written before
  M12 is rebuilt by **one** full scan. Section tag `10`, must-understand: count u32, then per flagged folder `dir` i32 ·
  `modified` i64 (nanoseconds). `dir` must be a live node id and occur once, else `corrupt`; the count is bounded by the
  node count.
- **[Change] (F-101)** `getNodes` rejects a negative own size and keeps running sums with `addingReportingOverflow`;
  hard-link and clone-family sizes are checked the same way. Overflow is `corrupt` (a full scan), never a trap.
- **[Change] (F-101)** `Snapshot.advance` can move the event id of an older file another process has just saved, and the
  changes in between are then never seen. The tree remembers the event id it was loaded or saved with; `advance` reads
  the 8 bytes at `eventIdOffset` and returns false (the caller saves in full) unless they are equal. An exclusive
  `flock` on the snapshot covers the check and the write, and `save`. This replaces "it never skips a change" in §6.3.

## 7. Update failures

### 7.1 Cases

**[Exists]** `UpdateFailure` (`Incremental.swift:20-53`). Every case leads to a full scan in all commands; the
partly updated tree is dropped and never saved.
**[Change]** (F-061) except `cancelled`, which ends the run without a full scan (section 7.3).

| Case | Raised when | `description` |
|---|---|---|
| `rootUnreadable(errno:)` | `lstat(root)` fails; or the root's re-read or rescan cannot open it | `root unreadable (<strerror>)` |
| `volumeChanged(expected:found:)` | stored UUID empty or ≠ the root's current volume UUID | `volume changed (<a> -> <b>)`, empty shown as `unknown` |
| `historyUntrusted(flags:path:)` | a lost-history flag (section 4.3) | `history untrusted (<flags, comma-separated> at <path>)` |
| `historyTimeout(seconds:)` | no `HistoryDone` within 30 s | `history replay timed out after 30 s` |
| `barrierTimeout(seconds:)` | no barrier event within 2 s after creating it | `barrier event timed out after 2 s` |
| `historyGap` (**[New]**, #51) | the barrier wait ended and the pre-marker event never came (section 4.2) | `history gap (pre-marker event not delivered)` |
| `streamFailed(String)` | section 4.5 | `FSEvents stream failed: <why>` |
| `unattributedHardLink(paths:)` | strict mode, section 5.7 | `unattributed hard link: <first 5 paths> (+N more)` |
| `firmlinksChanged` | `aliases(for: root)` ≠ stored aliases | `firmlinks changed` |
| `dataVolumeRoot` (#5) | root lies on the data volume and holds a firmlink target below it (checked first) | `incremental updates are not supported for a data-volume root that holds firmlinked folders` |
| `rootReplaced` (**[New]**, F-101) | the folder at the root's path is not the one that was scanned (section 5.9) | `root folder was replaced` |
| `cancelled` (**[New]**, F-061) | the caller's `CancelToken` was set at a check point (section 7.3) | `cancelled` |

### 7.2 What the user sees

**[Exists]** In every case the progress line (`Scanning`) stays up while the update and then the full scan run;
the result is a full scan's.

| Case | `fil scan` | `fil scan -v` | `--porcelain` | `list` / `clean` |
|---|---|---|---|---|
| any | header ends `· full scan` | `timing … [full scan (incremental not usable: <description>)]` | `mode=full` | nothing; with `--timings`: `(not usable: <description>; full scan)` on stderr |
| `unattributedHardLink` | also `  unattributed hard link: <path>` per path (≤ 20), before the header | same | not printed | cannot happen (tolerant) |
| `rootUnreadable` from `lstat` | the full scan's `lstat` fails too and throws; the error reaches top-level code in `main.swift` uncaught and the process traps | same | same | same |
| `historyTimeout` | as "any", after a 30 s wait | same | same | same |

**[New]** `rootUnreadable` from `lstat`: `runScan` and `runCleanup` catch the full scan's `POSIXError` and call
`fail("fil: cannot read <path>: <strerror>")` (exit 1) instead of trapping.

As built (#1): the message is `fil: <path>: <strerror>` (chapter 05 §1.1), not `fil: cannot read <path>: …`. A root that
`lstat` can read but `open` cannot is not an error: `unreadable=1`, exit 0, as before.

**[New]** `historyTimeout` costs 30 s before a full scan starts. `scan -v` prints
`incremental not usable: history replay timed out after 30 s` (as today); no change to the limit, but section 11
asks for a test.

### 7.3 Cancelled updates

**[New]** (F-061). The token and the scan side are in chapter 01 §4.5; the app and CLI side in chapter 10 §2.

- **Entry.** `Incremental.update(_:options:cancel: CancelToken? = nil)`; `nil` behaves exactly as today. The
  `ScanEngine` seam of the app gains the parameter (chapter 10 §2.5).
- **Check points**, in the order of section 3:
  1. After `tree.acquire` and before step 1: set → `.failure(.cancelled)`; nothing was changed yet, but callers do
     not rely on that.
  2. `EventHistory.fetch` and `run` (`Incremental.swift:816-929`): the waits for `HistoryDone` and for the barrier
     event wait in slices of at most 100 ms and check the token between slices, so the 30 s and 2 s limits still
     hold; the confirming replay loop checks it on every turn. Set → the stream is stopped, invalidated and
     released and its queue drained as on every other exit, the barrier directory removed (the existing `defer`),
     and `fetch` returns `.cancelled`.
  3. After `fetch`, before `applyTracked`.
  4. `readDirectories` (`Incremental.swift:599-636`): a worker checks the token before taking the next index and
     stops taking indices when it is set. Right after `readDirectories` returns, `apply` checks the token and
     returns `.cancelled` **before any outcome is applied**: the outcomes of directories never read are empty
     `DirOutcome()`s and would zero those folders.
  5. `Scanner.rescanSubtrees` in step 4 of `apply` (`Incremental.swift:434`) takes the token (chapter 01 §4.5,
     check point 2); after it returns, `apply` checks and returns `.cancelled` before steps 5–7.
  After check point 5 the update completes normally; a later `cancel()` has no effect on that call.
- **The tree.** After `.cancelled` the tree is partly updated, as after any failure: neither current nor last-known
  (section 9 rule 1). `applyTracked`'s `defer` still ends the registries' update mode, and `update`'s `defer`
  releases the tree. The caller drops it, never saves or advances it, and shows only a copy made before the update.
  The snapshot file on disk is unchanged, so the next load starts from it again.
- **No full scan.** `cancelled` is the one `UpdateFailure` after which callers do not run a full scan: the user
  asked to stop. `fil scan`, `list` and `clean` exit 130 (chapter 05 §1.5); the app shows the last-known copy as
  "stopped" (chapter 10 §2.4).
- **Latency.** At most 100 ms in the FSEvents phase, one directory read per worker in the apply phase.

## 8. Clone, hard-link and firmlink invariants across updates

### 8.1 Hard links

**[Exists]** After every update each multiply-linked inode inside the tree is counted exactly once, in its owner
directory, with its current sizes, as in a full scan: re-read directories forget and re-claim (5.5), changes seen
from a non-owner are applied as drift (5.5), lost owners hand over to a remaining link (5.5), and unknown old links
fail (strict) or are counted as uncertain (tolerant) (5.7). Tests: `IncrementalFSEventsTests.swift` scenarios
`hardlink: *`.

### 8.2 Clones

**[Exists]** Each clone family is counted once in `cloneaware`, preferably in the original's directory: forget and
re-claim (5.5), orphans (5.5), adoption of originals cloned after the snapshot (5.6), `applyPreferredOriginals`.

### 8.3 Strict runs on a tolerant snapshot

**[New]** `list`/`clean` (tolerant) and `fil scan ~` (strict) share the home folder's snapshot. A tolerant update
can leave `uncertainBytes > 0`: some bytes may be counted twice. A later strict `scan` loads that tree and, if its
own update succeeds, prints its sizes as exact: `--porcelain` omits `uncertain=` in strict mode
(`Scan.swift:114`), so a script cannot tell. Change: in strict mode `runScan` does not use a loaded tree whose
`uncertainBytes > 0` (full scan; `-v` mode text `full scan (snapshot has uncertain bytes)`). A full scan resets
`uncertainBytes` to 0 and the next tolerant run starts clean.

### 8.4 Firmlinks

- **[Exists]** `tree.aliases` (the data-volume directories the tree reaches through a firmlink instead,
  `FirmlinkTable.aliases(for:)`) are stored in the snapshot and compared on every update (`firmlinksChanged`).
- **[Exists]** Path rewriting, `[FirmlinkTable.Alias].translate` (`Firmlinks.swift:109-115`): an event path that
  starts with an alias's `dataPath`, followed by end or `/`, becomes `source + rest`; then prefixes are matched.

| Root | Alias / prefix | Event path | Mapped to |
|---|---|---|---|
| `/` | alias `/System/Volumes/Data/Users` → `/Users` | `/System/Volumes/Data/Users/code/x` | `Users/code/x` |
| `/` | none (not an alias) | `/System/Volumes/Data/.Spotlight-V100` | `System/Volumes/Data/.Spotlight-V100` |
| `/Users/code` | twin prefix `/System/Volumes/Data/Users/code` | `/System/Volumes/Data/Users/code/x` | `x` |
| `/private/tmp/t` | `realpath` prefix (same) and twin | `/System/Volumes/Data/private/tmp/t/a` | `a` |

- **[Exists]** Re-reads and rescans use `tree.exclusions` (from the aliases), so an update never walks an alias.

## 9. Last-known results

- **[Exists]** The CLI never prints a last-known result; it prints nothing from a snapshot until the update
  succeeded, then either the updated tree or a fresh full scan.
- **[New]** Rules for any output that shows sizes before or without a successful update (the `skipped` line of
  section 6.5 is the first user):
  1. Last-known values come from the snapshot file or from values copied before `Incremental.update` starts. The
     tree object after an `UpdateFailure` is partly updated and is neither current nor last-known: never show it.
  2. The label is `Results from HH:mm` (24-hour, local time) from the snapshot's `scanStart`; if that is not today,
     `Results from 17 Oct 12:05`. For stats: `as of full scan at HH:mm` from `fullScanStart`.
  3. The label sits on the same line as the values and is not dimmed away under `--no-color`; `--porcelain` never
     prints last-known values.
  4. Once the update or full scan finishes, the current values replace the labelled ones; a failed full scan
     leaves the label in place.

## 10. Costs

- **[Exists]** Load: one mapped read, O(nodes + links + families), then `computeTotals` (one reverse pass).
- **[Exists]** Update: history replay (bounded by 30 s + 2 s), then work in re-read and rescanned directories,
  plus O(tree) in `forget` and `affected` until #16.
- **[Exists]** Save after a change: O(tree) (`compact` + encode + atomic write); after no change: one 16-byte
  `pwrite`.

## 11. Tests

- **[Exists]** `ScanCoreTests.swift:101-133`: round trip; rejection on other `privateSize`, other root, truncated
  file, garbage. `IncrementalFSEventsTests.swift`: incremental equals full scan and `du` for add, delete tree, nested
  new dirs, grow, rename dir, move file, delete 1 of 1000, hard-link scenarios, rapid changes; tolerant mode;
  strict unattributed paths; no changes + `advance`; chained updates; permission revoked/restored; other root.
  `AccountingTests.swift`: clone/firmlink updates and `relativeComponents` with aliases.
- **[Change] (#20)** Add, for this chapter: Mount/Unmount under the root (with the #4 fix, the result equals
  `--full`); each of `historyUntrusted` (inject an event with `KernelDropped` through a test seam on the callback),
  `historyTimeout`/`barrierTimeout` (injectable limits), `volumeChanged`, `rootUnreadable`; snapshot rejection on
  version and mode-byte mismatch (including `crossDevices` after #5); case-only and NFC/NFD renames; invalid UTF-8
  names in a saved snapshot.
- **[Change] (#51)** History gap: a debug-only `HistoryFaults.dropThroughPreMarker` drops, in any phase, every
  event up to and including the pre-marker's (a log that misses everything numbered before the stream started).
  Test: snapshot, add files to an existing folder, update with the fault → `historyGap`; with the pre-marker
  requirement removed locally the same test gets a successful update whose file count differs from `--full`.
  Without the fault, the existing incremental tests still pass.
- **[New]** (F-061) Cancellation (section 7.3), on fixtures: a token set before the call → `.cancelled`; a debug
  `HistoryFaults.cancelOnHistoryWait` (cancels the token when the wait for HistoryDone starts) together with
  `dropHistoryDone` → `.cancelled` in under 2 s (not the 30 s limit), and no `Fil-fsevents.*` folder is left in the
  temporary folder; `cancelAfterDirs` during re-reads (50 changed folders) and during a new 500-folder subtree →
  `.cancelled`; afterwards the snapshot file is byte-for-byte unchanged, and a fresh load plus update of it
  succeeds and equals `--full`.

## As built

- #4 (2026-10-18): two facts the chapter did not know. (1) `getattrlistbulk` returns, for a mount point, the
  `ATTR_CMN_DEVID` of the covered directory, so the §8 check never skipped mount points and even `--full` entered
  them. Listings now flag mount points (mount-status attribute) and take their device from one `lstat` each, as
  `du -x` does; `fil scan / --full` no longer enters `/dev`, `/System/Volumes/VM`, `Preboot`, `/Volumes/*`, autofs,
  NFS or cryptex mounts, so its total drops (correctly) and `mountsSkipped` rises. (2) FSEvents history never holds
  Mount/Unmount events. `checkOwnDevice`/`EXDEV` is built as specified; each update also reads the mount table once
  (`getfsstat`) and rescans tree folders that became mount points. "Unmount needs nothing more" is wrong: a folder
  uncovered by an unmount is not seen until its parent gets an event, and its contents are missing. Fixed with
  snapshot format 6 in #5 (skipped mount points recorded and compared with `getfsstat` on every update).
- #5 (2026-10-18): format 6 as in §6.5 "As built (#5)". Skipped mount points are recorded from listings (children
  with `DIR_MNTSTATUS_MNTPOINT` on another device; other device mismatches are not recorded, so a record is always
  something `getfsstat` lists) and from update reads that end in `EXDEV`. A directory's records are dropped whenever it
  is re-read, rescanned, emptied or removed (like the hard-link `forget`) and re-made by the read; records under dead
  nodes are dropped and `compact` remaps them. `Incremental.mountChanges` reads `getfsstat` once per update and
  returns `mounted` (tree folders now mount points → full rescan, as for #4) and `uncovered` (parents of records not in
  the mount table → shallow re-read, which finds the uncovered folder as a new directory and walks it). If
  `getfsstat` fails, every record's parent is re-read. A tree with records but no event still runs `apply`.
  Checked: `fil scan /private/var/run` records 6 cryptex/system mounts and the next runs re-read nothing; `fil scan /`
  (17 mounts skipped) re-reads no more directories than its events ask for.
- #5 review fixes (2026-10-18): (1) the mount table names a mount point by its firmlink path; for a root given by its
  data-volume path (or the data volume itself) `mountChanges` rewrites such names with
  `FirmlinkTable.dataVolumePath` before matching (chosen over adding prefixes: it also covers a root at
  `/System/Volumes/Data`, where no single prefix maps). (2) A record not found in the table is called gone only if
  `lstat(parent path + name)` no longer shows another device (one syscall per unmatched record). (3)
  `UpdateReport.treeChanged` (a directory was read, walked or removed) decides `up to date from snapshot`,
  `advance` (`changedSinceSave` is set only then) and the `list`/`clean` advance; the change count is
  `events + mountChanges`, and `-v` shows `N mount changes` when non-zero. (4) Idle runs reported 1 event: the
  creation/removal of our barrier directories is reported on the temporary folder, their parent, and replayed by
  the next run. `UpdateReport.events` now counts only events inside the tree (§2's "raw event count" and §3's
  "including ones outside the root" are superseded); `FIL_TIMINGS=1` prints every replayed event path.
- #5 second review (2026-10-18): fseventsd reports changes under a data-volume root by their firmlink path, so
  every event of such a root was dropped (a new file or a replaced root went unseen). `rootPrefixes` now adds the
  firmlink spelling of a root under a firmlink target (`FirmlinkTable.firmlinkPath`, the reverse of
  `dataVolumePath`), for events and the mount table alike. A root at `/System/Volumes/Data` itself has no single
  firmlink spelling: its mount-table names are still rewritten in `mountChanges`, but its events cannot be mapped,
  so `Incremental.update` refuses it first with the new `UpdateFailure.dataVolumeRoot` (added to §7.1). The same
  holds for any data-volume root that holds a firmlink target below it without being inside one
  (`/System/Volumes/Data/usr` holds `usr/local`, `/System/Volumes/Data/System/Library` holds `System/Library/Caches`):
  changes there arrive as `/usr/local/...`. `FirmlinkTable.holdsFirmlinkTargets` decides; such roots always get a
  full scan, never stale sizes shown as current. Roots inside a target (`.../private/tmp/t`) are updated as before.
- #15 (2026-10-18): stats section tag 5 as planned in "As built (#5)": 8 × i64 in `ScanStats.merge` order, then
  `fullScanStart` i64 (72 bytes), written only when the tree has full-scan stats (`DiskTree.fullScanStart != nil`;
  a full scan sets it to its `scanStart`, `load` from the section, nil without one; such a tree saves no section,
  so no counters are made up). `applyTracked` sets `tree.stats` aside, lets the re-reads count into a fresh one and
  hands that to `UpdateReport.stats`, then restores the full scan's; this needs no change in `Scanner.rescanSubtrees`,
  which still merges into `tree.stats`. On incremental runs `scan -v` prints
  `skipped (as of full scan at HH:mm)  denied <live unreadable> · …` (time per §9 rule 2, also `17 Oct 12:05` when
  not today), and no `skipped` lines when the snapshot had no stats. `nodes` stays `public internal(set)` as §6.5 says
  (`private(set)` would need `Scanner.swift` to mutate through `DiskTree` methods); the busy flag is
  `DiskTree.acquire`/`release` over a `Mutex<Bool>`, taken by `Incremental.update` and `Snapshot.save`, not by
  `advance` (it only reads `eventId`/`scanStart` and the mode).
- #15 review fix: `denied` is current, not last-known, so it stays outside the label, and it means the same in both
  modes: unreadable folders of the tree that still exist (`lstat` succeeds; `openErrors` also counted folders deleted
  mid-scan). Full scan: `skipped  denied 1 · errors 0 · …`; update:
  `skipped  denied 1 · as of full scan at 12:05: errors 0 · …`; update without stored stats: `skipped  denied 1`.
- #15 review fix: the stats section may grow without a version bump. A reader requires `size ≥ 72`, reads the 9
  values it knows and skips to the section's end; a shorter section is `corrupt`.
- #33 (2026-10-18): file name as in §6.1 [Change]: FNV-1a 64 over the resolved root path's UTF-8 bytes, then a 0
  byte and the mode byte (§6.5), lowercase hex without leading zeros, `.bin`; `Snapshot.url(for:privateSize:
  crossDevices:in:)` (defaults: plain mode, so `CleanCore`'s use for the directory is unchanged). Each mode has its own
  file; `load` still compares the mode byte (rule 4), which now only rejects a file whose name and contents disagree.
  `save` unlinks the pre-#33 file of the same root (hash of the path alone) so the old snapshot does not stay in the
  cache; it was never readable by the new name. Checked: `fil scan X` / `fil scan X --private` alternating is
  `incremental` from the third run on.
- #35 (2026-10-18): `Snapshot.load` returns `Result<DiskTree, Snapshot.LoadFailure>` with the six cases of §6.4;
  `description` is `missing`, `not a snapshot`, `other version N`, `other mode`, `other root`, `corrupt`. A file too
  short for the version or mode byte, or a must-understand section of a later writer, is `corrupt`. `scan -v` shows
  it in the timing bracket like an update failure: `[full scan (snapshot not used: missing)]` (not with `--full`,
  which never loads); `list`/`clean --timings` print the `snapshot load` line also on failure:
  `snapshot load  0 ms  (not used: <case>; full scan)`.
- #35 review fix: a seventh case. `missing` is only `ENOENT`; a file that exists but cannot be opened, examined or
  mapped is `unreadable(errno:)`, shown as `unreadable (Permission denied)`. The file is mapped with `open` + `mmap`
  instead of `Data(contentsOf:)`, which lost the errno. A file shorter than the 4-byte magic (empty included) is
  `corrupt`, not `notSnapshot`. The pre-#33 file of a root is now unlinked by a `load` that ends in `missing`
  (the first run after the rename, followed by the full scan that writes the new file), not by every `save`; a root
  only ever scanned with `--full` keeps its old file.

- #16 (2026-10-19): §5.5 is built: the registries keep per-directory indexes (chapter 01 As built) and `affected`
  is a `Set<Int32>` (the re-read, rescanned, emptied and removed folders). The `retry` pass over every node (§5.2
  incomplete folders) runs only on the first update after a load or a full scan. After that the folders are kept in
  `DiskTree.incompleteDirs`: those of the previous update plus the ones this update read, filtered by their flags, and
  remapped by `compact`. What stays O(tree) in each `fil scan` update is per process, not per change: decoding the
  snapshot and `computeTotals` (load), the first `syncLinks` after a load, and `compact`, encoding and the atomic
  write (`save`). On the 1 M-file fixture (21 k folders) these are 1.6 + 0.5 + 0.5 ms (load), 0.3 ms (links) and
  1.7 ms (save), about 1% of the update. Profile of one bench update after 1,000 changes (`FIL_TIMINGS=1`, load 4.5):
  history 181 ms, `apply.map` 22 ms (mostly path handling), `apply.reread(481)` 329 ms, everything else under 1 ms. The
  cost is listing the changed folders again: 1,000 changes spread over the tree touch about 480 folders, and most of
  them are 2,000-file folders, so about 40% of the tree's entries are listed again. Directory-level events give no
  cheaper way to do this, and `DirNode` keeps no per-file sizes. So the issue's "5x faster" target is not met on
  this fixture. `scripts/bench.sh`, baseline `f2be7c9` and #16 alternating on one kept fixture, 3 runs each, load
  average 3-11:

  | Metric (median of the runs' medians) | Before | After |
  |---|---|---|
  | Full scan, 0.996 M files | 1.88 s (1.93 / 1.88 / 1.86) | 1.87 s (1.87 / 1.91 / 1.87) |
  | Update after 1,000 changes | 0.46 s (0.54 / 0.46 / 0.40) | 0.41 s (0.37 / 0.41 / 0.41) |
  | Incremental = `--full`, alloc = `du` | 9 of 9 | 9 of 9 |

- #17 (2026-10-19): §5.1 is built with a hash table over child ids instead of `[String: Int32]` (chapter 01 As
  built: NFC and NFD siblings stay apart, lookups allocate nothing). On the 1 M-file bench fixture `apply.map` is
  10-13 ms for about 500 events with or without the index (`FIL_TIMINGS=1`, #16 and #17 alternating): its folders
  hold at most about 940 children, and the time goes to path handling, not to lookups. `scripts/bench.sh --wide` adds
  the §10-style check for this issue: 10,000 events in one folder of 100,000 subfolders take 0.51 s (median; 9.24 s
  before).
- #49 (2026-10-19): §5.2 [Change] and §6.5 tag 7 are built. Child diff: a listed known child whose stored and listed
  `fileID` are both non-zero and differ is killed and its name appended as new (walked in full), also when it is in
  `shallow` or `full` itself (its own re-read then lands on a dead node and is dropped, as for a deleted child). An
  unlisted known child of an incomplete re-read gets its `st_ino` from the `lstat` it already had; a different one
  kills it and appends `DirNode(name:, fileID: st_ino)` to `newDirs`. Readings: (1) a known child with `fileID = 0`
  (a snapshot without tag 7) learns the listed id, so the check starts with the folder's parent's next read; (2) the
  retried incomplete folder's own `lstat` (§5.2 of #7's second review) also compares identities, so a recreated
  folder has its parent read; (3) mount points and firmlink sources have `fileID = 0` (chapter 01 As built #49);
  (4) a node's `fileID` changes only through its parent's listing, never through its own `fstat`, so the root
  keeps its scan-time `st_ino`; (5) a `full` target other than the root gets `fileID = 0` when it is rescanned (it
  may be a recreated folder whose parent had no event), and its parent's next listing sets it, so that listing does
  not walk it again. Known limit: on FAT and exFAT a recreated folder often gets its old id back (msdosfs derives it
  from the first cluster) and is not detected, as before #49; network volumes never update incrementally. Snapshot: section 7 sits after the mount points and before stats, written when any
  node has a non-zero id; `count != nodes` is `corrupt`; a file without it loads with every `fileID = 0`. Tests:
  `FolderIdentityTests` (the incomplete-parent case fails on the old diff).
- #51 (2026-10-19): §4.2 [Change] is built as specified: `pre/marker` before `FSEventStreamCreate`,
  `streamFailed("pre-marker: …")`, `UpdateFailure.historyGap` (`-v`: `full scan (incremental not usable: history gap
  (pre-marker event not delivered))`), and cleanup of `pre/marker` and `pre` before `barrier` and the directory. Facts the
  chapter did not know, from logging every event of the stream: (1) fseventsd delivers the replay out of id order and
  delivers some events twice, once in the history and again live. So a barrier-path event is the barrier only when it
  is live, after the pre-marker, **and numbered above it**: the `mkdir` of `pre` can come again live after the
  pre-marker. (2) `HistoryFaults.dropThroughPreMarker` drops by id, not by arrival: every pre-marker event and every
  event numbered below the first one. Without the requirement, the test's update succeeds with 1 file instead of 6.
  (3) The gap is real outside the bench. In a full `swift test` run (parallel suites plus a release build), one
  replay returned only HistoryDone: no event of the fixture's changes, no pre-marker, then the barrier live. The
  update failed with `historyGap`. Before #51 that run would have shown stale counts as current, and the same
  scenario ("grow existing file") was seen to differ from the full scan. The strict and tolerant scenario tests in
  `IncrementalFSEventsTests` now accept `historyGap` as a correct fallback.
  Where it lives: the barrier directory is `$TMPDIR/Fil-fsevents.XXXXXX` (`/var/folders/…/T`), never under the
  scanned root unless the root holds the temporary folder. It is removed on every return path; a process killed during
  `fetch` leaves it behind, as before #51. `FIL_TIMINGS=1` prints `update.premarker history|live, N confirming
  replays` and `update.failed <why>`. `scripts/bench.sh --rounds N --wait S` runs N update rounds (the three change sets
  repeat) and counts reported fallbacks, with their reason, as allowed.
- #51 review fixes (2026-10-19): (1) A pre-marker that comes only live says nothing about the log. A change numbered
  between `since` and the stream start and not yet logged is missing from the replay, while the pre-marker, numbered
  after the start, still arrives live. So §4.2 step 3 is not enough. The pre-marker must also arrive in the history
  phase of some replay. When the main stream got it only live, `fetch` replays the log again from the same `since`
  (a replay-only stream that ends at HistoryDone, without a barrier). It repeats this every 50 ms until a replay
  delivers the pre-marker from the log, adding that replay's events. If none does within 2 s, the update fails with
  `historyGap`. Debug faults: `HistoryFaults.preMarkerOnlyLive = N` (the first N streams miss everything below the
  pre-marker; the main stream gets it live) and `confirmLimit`. With N = max the update fails with `historyGap`;
  without the confirming replay it succeeds with 1 file instead of 6. With N = 1 the first confirming replay recovers
  the changes, and the update equals the full scan. (2) A live barrier-path event that comes before the pre-marker is
  remembered (highest id). It becomes the barrier as soon as the pre-marker arrives with a lower id, instead of
  being dropped, which gave a false gap after 2 s. Debug fault `holdPreMarker`: without the fix the update times out.
  (3) The pre-marker lives on the volume of `$TMPDIR` (the data volume) and vouches only for fseventsd's log of that
  volume. For a root on another volume (an external disk) it gives no guarantee about that volume's log. Behaviour is
  the same there (pre-marker, confirming replays, barrier), but only the barrier says anything about that volume.
  Measured: 30 rounds with `--wait 0` and `yes` × 28 (load average 56) gave 30 incremental updates equal to
  `--full`, 0 fallbacks, 0 `DIFFERS`. The pre-marker came only live in 22 rounds, and in each of them the first
  confirming replay found it in the log. The baseline binary under the same load also gave 30 of 30 before the fix,
  so on this machine the bench did not reproduce the original miss. Cost: the pre-marker usually comes live even on an
  idle machine (8 of 10 idle updates), so most updates pay one confirming replay. An idle update's history step, 40 runs
  alternating with the baseline: median 12.7 ms before, 21.2 ms after (+8.5 ms).

## Glossary additions

- **event id** — FSEvents id stored in the tree (`DiskTree.eventId`); replay starts after it.
- **barrier event / barrier directory** — the file `barrier` created in `Fil-fsevents.XXXXXX` under the temp folder;
  its event closes the replay and its id becomes the next event id.
- **pre-marker** (#51) — the file `pre/marker` in the barrier directory, made before the stream starts; the
  barrier is accepted only after its event, so a gap in the history log fails the update (`historyGap`).
- **history / live / finished phase** — `EventHistory.Phase`.
- **lost-history flags** — `UserDropped`, `KernelDropped`, `EventIdsWrapped`, `RootChanged`.
- **shallow re-read** — one directory listed again, not its subtree (`shallow`, `UpdateReport.dirsRead`).
- **full rescan / subtree walk** — a directory and everything below walked again (`full`, `newDirs`, `readable`;
  `UpdateReport.subtreesScanned`).
- **kill / dead node** — `parent = DirNode.dead` (−2); dropped by `compact`.
- **affected** — directories whose registry records are forgotten in an update.
- **drift** — size change of a hard-linked file seen from a non-owner directory.
- **orphan** — registry entry whose owner was forgotten while other links or members remain.
- **adopt original** — `CloneRegistry.adopt`, section 5.6.
- **unattributed hard link** — multiply-linked file older than `scanStart` with no record.
- **strict / tolerant hard links** — `ScanOptions.strictHardlinks`.
- **uncertain bytes** — `DiskTree.uncertainBytes`, porcelain `uncertain=`.
- **root prefixes / data-volume twin** — `Incremental.rootPrefixes`.
- **folder identity** — `DirNode.fileID` (**[New]**, #49), snapshot section tag 7.
- **advance** — `Snapshot.advance`, header-only update of event id and scan start.
- **mode byte** — header byte 8 (bit 0 `privateSize`, bit 1 `crossDevices` after #5).
- **last-known result** — sizes shown with a `Results from HH:mm` label, section 9.
- **`Snapshot.LoadFailure`**, **`DirOutcome` `EXDEV` / `checkOwnDevice`**, **`fullScanStart`** — new in this chapter.
