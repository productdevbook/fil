# 03 — Incremental updates and snapshots

How a `DiskTree` is saved after a scan, loaded on the next run, and brought up to date by replaying FSEvents
instead of walking the disk again. Covers `Sources/ScanCore/Snapshot.swift`, `Sources/ScanCore/Incremental.swift`
and their callers in `Sources/fil/Scan.swift` (`scan`) and `Sources/fil/Cleanup.swift` (`list`, `clean`).
Byte accounting (`alloc`, `cloneaware`, `shared`, firmlinks, clone families) is defined in
[02 · Size accounting](02-size-accounting.md); this chapter only says how an update keeps it exact.

Status tags: **[Exists]** in the code today (file:line), **[Change]** in the code, changed by this chapter
(reason and issue), **[New]** not in the code. Everything below without a tag of its own exists.

## 1. The rule

- **[Exists]** An incremental update replays FSEvents since the snapshot's event id; when the history cannot be
  trusted the caller discards the tree and runs a full scan (`Incremental.swift:33`, `UpdateFailure`;
  `Scan.swift:98-125`). After an `UpdateFailure` the tree may be partly updated in place and must not be shown or
  saved. The one exception is `cancelled`: the user asked to stop, so no full scan follows (section 7.3).
- **[Exists]** Never present sizes known to be stale or wrong as current. The CLI meets this by construction:
  nothing from a snapshot is printed before `Incremental.update` succeeds; on failure the full scan's result is
  printed instead. A snapshot that fails validation is never used (section 6).
- **[Exists]** A clearly labelled last-known result is allowed; the CLI prints only last-known **counters** (section 9),
  the app also shows last-known sizes (chapter 09).
- **[Exists]** FSEvents does not report everything. What it leaves out is checked on every update (section 5.8 and 5.9);
  what those checks cannot see is listed in section 5.10.

## 2. End-to-end flow in `fil scan`

**[Exists]** `runScan` (`Scan.swift:83-143`):

| Step | Code | Notes |
|---|---|---|
| 1 | `--full` given? skip to step 5 | |
| 2 | `Snapshot.load(rootPath: path, options:)` (:86) | failure → step 5; `mode` records the reason (section 6) |
| 3 | strict mode and `uncertainBytes > 0` (:94) | step 5: `full scan (snapshot has uncertain bytes)` (section 8.3) |
| 4 | `Incremental.update(cached, options:, cancel:)` (:98) | success → `tree = cached`; `cancelled` → exit 130; other failure → `mode` records the reason |
| 5 | `tree ?? Scanner.scan(path, ...)` | full scan; its errors end the run (chapter 05 §1.1) |
| 6 | `if !(unchanged && Snapshot.advance(scanned)) { saveSnapshot(scanned) }` (:141) | `unchanged` = success with `report.treeChanged == false` |
| 7 | print | header summary is one of three strings (table below) |

`path` is the resolved DIR (#11; default the home folder); it is the snapshot key.

| Outcome | Summary text at the end of line 2 | `--porcelain` `mode=` |
|---|---|---|
| update, tree unchanged | `up to date from snapshot` | `incremental` |
| update, tree changed | `updated from snapshot, N change(s)`; N = events inside the tree + mount changes, not files | `incremental` |
| no snapshot / rejected / failed / `--full` | `full scan` | `full` |

- **[Exists]** An update that only the checks of section 5.8 or 5.9 made necessary has no event, so it reads
  `updated from snapshot, 0 changes`. The sizes are right; the count is of events.
- **[Exists]** `-v` adds `timing   <ms> [<mode>]`; `mode` is
  `incremental: load X ms, N events in Y ms, apply Z ms (D dirs re-read, S subtrees walked, R removed)` (with
  `M mount changes, ` before `apply` when there are any), `full scan (incremental not usable: <UpdateFailure.description>)`
  or `full scan (snapshot not used: <LoadFailure.description>)`.
- **[Exists]** `list` and `clean` run the same steps on the home folder (or `--home DIR`) with
  `ScanOptions(strictHardlinks: false)` (tolerant mode); the failure reason appears only with the hidden
  `--timings` flag, on stderr (chapter 05).
- **[Exists]** `scan` defaults to strict hard links; `--tolerant-hardlinks` switches to tolerant.

## 3. `Incremental.update`

**[Exists]** `Incremental.update(_:options:cancel:) -> Result<UpdateReport, UpdateFailure>` (`Incremental.swift:103`),
in order:

1. Take the tree (`acquire`, chapter 01 §5.6); check point 1 (section 7.3).
2. `options.firmlinks.holdsFirmlinkTargets(root)` → `dataVolumeRoot`.
3. `Scanner.preventCloudDownloads()` (no `SF_DATALESS` materialisation).
4. `lstat(tree.rootPath)`; failure → `rootUnreadable(errno:)`.
5. `Scanner.volumeUUID(st.st_dev)` (`FSEventsCopyUUIDForDevice`). If `tree.volumeUUID` is empty or differs →
   `volumeChanged(expected:found:)`. FSEvents ids are per volume, so an id from another volume means nothing.
6. `tree.rootDev = st.st_dev` (device numbers change across reboots; the stored one is only a hint).
7. `st_ino` against the root node's `fileID`, when that is not 0; different → `rootReplaced` (section 5.9).
8. `options.firmlinks.aliases(for: tree.rootPath) == tree.aliases`, else `firmlinksChanged`.
9. `EventHistory.fetch(root:since: tree.eventId, cancel:)` (section 4).
10. `cutoff = Scanner.nowNanoseconds()`, **after** the barrier (section 5.7).
11. Keep the events inside the tree; check point 3.
12. `applyTracked(events, ...)` (section 5); a returned failure is passed through.
13. `lstat(root)` again: another device or `st_ino` → `rootReplaced`. Folders were read by path.
14. `changedSinceSave = true` when `report.treeChanged`; `tree.eventId = history.barrierId`, `tree.scanStart = cutoff`,
    `tree.listedUntil` = now.
15. If the hard-link registry met unattributed links (tolerant mode only), `report.uncertainBytes` /
    `uncertainPaths` are filled and `tree.uncertainBytes += report.uncertainBytes`.

`UpdateReport` fields (`Incremental.swift:6`):

| Field | Meaning |
|---|---|
| `events` | events inside the tree, delivered before the barrier |
| `dirsRead` | directories re-read shallowly |
| `dirsUnchanged` | of `dirsRead`: read only because they list a skipped mount point or a large file that did not match, or by the last-holder pass (section 5.8), and found as they were |
| `subtreesScanned` | directories walked in full (flagged or new) |
| `dirsRemoved` | nodes marked dead |
| `mountChanges` | volumes found mounted on a folder of the tree, plus recorded mount points found unmounted |
| `historyTime`, `applyTime` | `Duration` |
| `uncertainBytes`, `uncertainPaths` | tolerant mode, section 5.7 |
| `stats` | what this update's reads counted; `DiskTree.stats` stay the last full scan's |
| `treeChanged` | computed: `dirsRead > dirsUnchanged || subtreesScanned > 0 || dirsRemoved > 0`. Decides "up to date", `advance` and whether the snapshot is saved |

## 4. FSEvents replay (`EventHistory`)

### 4.1 Stream

**[Exists]** `EventHistory.fetch` (`Incremental.swift:1092`), `run` (`:1197`):

| Parameter | Value |
|---|---|
| paths | `[root, barrierDir]` |
| `sinceWhen` | `tree.eventId` (taken with `FSEventsGetCurrentEventId()` before a full scan starts, or the previous barrier id) |
| latency | `0` |
| create flags | `UseCFTypes \| NoDefer \| WatchRoot` (no `FileEvents`: every event path is a directory) |
| queue | serial `DispatchQueue(label: "Fil.fsevents")` |

### 4.2 Phases and timeouts

**[Exists]** `Phase { history, live, finished }`:

| Phase | Entered when | Events are |
|---|---|---|
| `history` | stream start | appended to `events` |
| `live` | an event with `HistoryDone`; `historyDone` semaphore signalled | appended to `events`, unless it is the pre-marker or the barrier |
| `finished` | barrier event accepted, or any lost-history flag in any phase | ignored (callback returns at once) |

After `HistoryDone`, fseventsd may still hold changes that finished before `fetch` was called but have not been
numbered yet; they arrive as live events, and `FSEventStreamFlushSync` does not wait for them. And a change numbered
**before** the stream started reaches it only through fseventsd's log, which fseventsd writes some time after it numbers
an event: under load such a change can come neither from the log nor live. The **barrier** closes the first gap, the
**pre-marker** (#51) the second:

1. `barrierDir` = `realpath(mkdtemp(NSTemporaryDirectory() + "Fil-fsevents.XXXXXX"))` (`makeBarrierDir`,
   `Incremental.swift:1395`); the path is resolved because FSEvents reports `/private/var/...`.
2. Before `FSEventStreamCreate`: `mkdir(barrierDir + "/pre", 0o700)` and create `pre/marker` with
   `open(O_WRONLY | O_CREAT | O_EXCL, 0o600)`. Either failing → `streamFailed("pre-marker: <strerror>")`.
3. Start the stream. Wait up to **30 s** (`historyLimit`) for `historyDone`. Timeout → `historyTimeout(seconds: 30)`.
4. Create `barrierDir + "/barrier"` the same way; failure → `streamFailed("barrier file: <strerror>")`.
5. Wait up to **2 s** (`barrierLimit`) for `done`. Timeout → `historyGap` when the pre-marker's event never came, else
   `barrierTimeout(seconds: 2)`.
6. The barrier is a **live** event whose path (trailing `/` stripped) is in `rootPrefixes(barrierDir)` and whose id is
   above the pre-marker's. One that comes before the pre-marker is remembered and accepted once the pre-marker arrives
   with a lower id. The kernel queues it after every earlier change and the stream delivers live events in id order, so
   every earlier change under `root` has been delivered. Its id becomes `barrierId`, the tree's next `eventId`.
7. The pre-marker must also have come **from the log**. If the stream got it only live, `fetch` replays the log again
   from the same `since` (a stream that ends at `HistoryDone`) every 50 ms until a replay delivers the pre-marker;
   only that replay's events are added. None within 2 s → `historyGap`.
8. Stop, invalidate and release the stream; `queue.sync {}` drains the callback before `events` is read. `defer` removes
   `pre/marker`, `pre`, `barrier` and `barrierDir`.

Precedence of results: `cancelled`, then `historyUntrusted`, then a timeout, `historyGap` or `streamFailed`, then
success. An untrusted flag in the `history` phase also signals `historyDone`, so `fetch` does not wait 30 s for a
replay that is already worthless.

Why the pre-marker works: it is made after every change the update must see and before the stream starts, so its id is
above theirs. fseventsd writes its log in id order, so if the log holds the pre-marker, it holds every lower id. That
order is an assumption no API states; the bench check under load (#51, As built) holds it to account.

Limits: the pre-marker lies in `$TMPDIR` and vouches only for the log of that volume. For a root on another volume only
the barrier says something. Cost: one `mkdir` and one file per update, and mostly one confirming replay (about 8.5 ms).
Rejected: a fixed sleep before `FSEventStreamCreate` (the log delay has no bound under load); comparing
`FSEventsGetCurrentEventId()` with the last replayed id (it cannot tell a missing event from one outside the paths).

### 4.3 Lost-history flags

**[Exists]** `UserDropped | KernelDropped | EventIdsWrapped | RootChanged` (`Incremental.swift:1306`) →
`historyUntrusted(flags: <names>, path: <event path>)`. `RootChanged` comes from `WatchRoot`: the root (or a
parent) was moved or deleted.

### 4.4 Events kept

**[Exists]** Every other event is kept as `Event(path:, mustScanSubDirs: flags & MustScanSubDirs != 0)`. No other
flag is looked at.

### 4.5 Setup failures

**[Exists]** `streamFailed` reasons: `"barrier directory: <strerror>"`, `"pre-marker: <strerror>"`,
`"FSEventStreamCreate"`, `"FSEventStreamStart"`, `"barrier file: <strerror>"`.

### 4.6 Mount and Unmount

**[Exists] (#4, #5)** The FSEvents history holds no `Mount` or `Unmount` event (they are only delivered live). So an
update does not look for them:

- `Incremental.mountChanges` (`Incremental.swift:815`) reads the mount table once per update (`getfsstat`) and compares it
  with the tree. A tree folder that is a mount point now is rescanned (and removed, below). The parent of a recorded
  mount point (`DiskTree.mountPoints`) that is no longer in the table is re-read and finds the uncovered folder. If
  `getfsstat` fails, the parent of every record is re-read.
- `DirReader.Config.checkOwnDevice`: every directory an update opens by path gets one `fstat`; on another device the read
  returns `EXDEV`, which is `isGone`: the node is removed, as a full scan leaves a mount point out (chapter 01 §8).
- The parents of recorded mount points are re-read on every update (section 5.9).
- Rejected: `Mount | Unmount` as lost-history flags. Plugging in any disk under the root (`/Volumes/*` for `fil scan /`)
  would force a full scan of `/` on the next run.
- `rootUnreadable(errno: EXDEV)` cannot occur for the root: step 5 of section 3 fails first with `volumeChanged`.

## 5. Applying events (`Incremental.apply`)

**[Exists]** `applyTracked` (`Incremental.swift:190`) puts the registries in update mode
(`hardlinks.beginUpdate(cutoff: tree.scanStart, listedUntil:, strict:)`, `clones.beginUpdate()`) and always
leaves it (`endUpdate`, in `defer`). Tests call it directly with chosen events. It runs `apply`, then the last-holder pass
until it finds nothing (section 5.8), then `watchLinkFolders`. `apply` (`:260`) collects the folders to read: from the
events (5.1), from the checks (5.8, 5.9) and the incomplete folders. When there is none, nothing is read.
`reread` (`:357`) reads them and brings the tree up to date (5.2 to 5.7).

### 5.1 Map events to nodes

- **[Exists]** `prefixes = rootPrefixes(tree.rootPath)` (`Incremental.swift:1008`): the root as given, its
  `realpath`, its data-volume twin `"/System/Volumes/Data" + root` only when that twin is outside the tree, and the
  firmlink spelling of a root given by its data-volume path. `"/"` is stored as `""`. For `/` and `/System` the
  twin is a real directory of the tree, and events there keep their own path.
- **[Exists]** `relativeComponents(path, prefixes:, aliases:)` (`Incremental.swift:1025`): strip trailing `/`;
  rewrite through the aliases (section 8.4); return the components below the first matching prefix, `[]` for the
  root itself, `nil` (event ignored) when outside. Splitting and comparing is by bytes (`PathBytes`, section 5.4).
- **[Exists]** Walk the components from node 0 with `tree.child(of:named:)` and stop at the first unknown name.
  The deepest known node gets the event: into `full` if `mustScanSubDirs`, else into `shallow`.
- **[Exists]** Deduplicate: drop a `shallow` id when it or an ancestor is in `full`; drop a `full` id when an
  ancestor is in `full`.
- **[Exists] (#17)** `child(of:named:)` (`DiskTree.swift:1125`) takes a `Substring` component without allocating and uses a
  `NameIndex` for a parent once a lookup there walked more than 32 siblings (chapter 01 §5.5).

### 5.2 Shallow re-read

**[Exists]** A shallow re-read lists one directory again (its files and the names of its child directories), not
its subtree.

- Directories in `shallow`, sorted by id, are read by `readDirectories` (`Incremental.swift:901`):
  `min(options.threads, count)` workers (`DispatchQueue.concurrentPerform`), one `DirReader` each, with
  `Config.isReread` and `checkOwnDevice`. `isReread` reports child directories the user may not list
  (`R_OK | X_OK` missing), because a permission change is reported as an event on the parent only, and the change time
  of files (section 5.7).
- Workers never change the hard-link table: each calls `hardlinks.vet` once per directory, and every multiply-linked
  file lands in `DirOutcome.deferredLinks`; clone members land in `cloneMembers`.
- Strict mode: `tree.hardlinks.unattributed` after the reads → `unattributedHardLink(paths:)`.
- Folders flagged `incomplete` are read again by every update, also without an event (`DiskTree.incompleteDirs`).

**[Exists] (F-070, F-071)** A re-read sets the node's `markers` and `newestModified` from the new listing and replaces
the directory's `largeFiles` records with the listing's; a rescanned subtree gets them as a full scan does. What a
large-file record promises after an update: name, `fileID`, sizes, `links`, `cloneID`, `sharesAllBlocks` and `modified`
are compared with the file on every update (section 5.8), so they equal a full scan's. `accessed` is only as new as the
folder's last listing: reading a file makes no event, so it is a lower bound.

Result per re-read id:

| Outcome | Action |
|---|---|
| open failed, id 0 | return `rootUnreadable(errno: openError)` |
| open failed, `isGone` (`ENOENT`, `ENOTDIR`, `ELOOP`, `EXDEV`) | kill the node and its subtree (a raw-named folder that its bytes do not open is kept, unreadable) |
| open failed, other errno (`EACCES`, `EPERM`, ...) | own sizes = 0, `unreadable = true`, `stats.openErrors += 1`, subtree killed (kept as an empty node, like a full scan) |
| opened | own `alloc`/`logical`/`files`/`cloneAware`, facts and flags replaced, children diffed |

Child diff, by the bytes of the name (`ChildKey`) and the file id:

| Child | Action |
|---|---|
| known, not on disk | killed (deleted, or renamed: section 5.4); after an **incomplete** read it is kept while one `lstat` still finds the same folder there |
| known, on disk, with another `fileID` (neither is 0) | another folder under the same name: killed, and the name is walked as new (#49) |
| known, on disk, itself in `shallow` or `full` | left to its own handling |
| known, now denied, was readable | emptied, `unreadable = true`, subtree killed |
| on disk, unknown | appended as `DirNode(parent: id, name:, fileID:)`, walked in full (`newDirs`) |

**[Exists] (#49)** `fileID` is `ATTR_CMN_FILEID` from the parent's listing (the root: `st_ino`); 0 means unknown: no check.
Limit: FAT and exFAT derive a folder's id from its first cluster, so a recreated folder there can get the old id and is
not detected. APFS never reuses an id within a volume.

### 5.3 Full (recursive) rescan

- **[Exists]** `full` ids are not re-read shallowly: all their children are killed and the id itself becomes a
  rescan target. Targets = `full.sorted() + newDirs` that are still alive, walked in one
  `Scanner.rescanSubtrees` pass (`ParallelScan`, `options.threads` workers) that overwrites the targets' own sizes
  and appends their descendants.
- **[Exists]** Rescan workers claim hard links directly and also `vet` them; strict mode re-checks
  `unattributed` after the pass.
- **[Exists]** A target whose open is `isGone` is marked dead; target 0 gone → `rootUnreadable`.
- **[Exists]** Killing sets `parent = DirNode.dead` (−2) on every node of the subtree, marks it `affected`, counts
  `dirsRemoved`. Dead nodes stay in `nodes` until `compact` (at save).
- **[Exists]** Totals: `tree.updateTotals(changed:, firstNew:)` recomputes only nodes appended since the update
  began and the ancestor chains of `changed` (`DiskTree.swift:892`).

### 5.4 Renames

**[Exists]** There is no rename tracking; a rename is a delete plus a create, decided by names in the parent's
re-read:

- Directory renamed inside the root: the parent (and the destination parent, if different) get events → shallow
  re-read → the old name is killed, the new name is new and walked in full. An event on the old path maps to the
  old node, whose re-read is `isGone`. Cost: a full walk of the renamed subtree.
- Moved out of the root: killed. Moved in: walked as new.
- File renamed or moved: both parents re-read; sizes follow from their own listings.
- Case-only rename (`a` → `A`): names differ, so kill + walk.
- Unicode-normalisation-only rename (NFC ↔ NFD): names are compared by bytes, so it is a kill and a walk.

**[Exists] (F-100) Paths are bytes.** A `/` followed by a combining mark, a variation selector, a joiner or a skin tone is
one Swift `Character`, so splitting or comparing paths by `Character` misses separators: events in a folder named U+0301
+ `x` were dropped. `PathBytes` (`Sources/ScanCore/PathBytes.swift`) splits at the byte `/` and compares whole components
by bytes; only when that fails and the folder is not ASCII does it compare component by component with canonical
equivalence, so another normalization of a typed path still matches. It serves `relativeComponents`,
`DiskTree.node(at:)`, `Firmlinks.swift` and the path checks of CleanCore.

### 5.5 Forget, re-claim, drift, orphans

- **[Exists]** `affected` = every re-read, rescanned, unreadable-made or killed id. `hardlinks.forget` and
  `clones.forget` drop every record those directories hold; an owner that is dropped leaves its entry ownerless
  (`owner = -1`, in `orphans`) while other links remain. Both touch only the entries of these directories (`RegistryIndex`,
  #16, chapter 01 §6.4).
- **[Exists]** Then the deferred links are claimed in id order, under one lock: a directory that becomes the owner adds
  `alloc`, `logical`, `cloneAware` and 1 file. Then deferred clone members are claimed; the owner adds the family's
  bytes to `ownCloneAware`. Claims happen only after `forget`, so a link still in the
  same directory is re-claimed rather than treated as a duplicate.
- **[Exists]** Drift: a link seen with sizes different from its record, in a
  directory that does not own it, means the file changed while only that directory got an event. The owner's own
  sizes are moved by the difference.
- **[Exists]** Orphans: `hardlinks.resolveOrphans()` gives each ownerless inode to the first other directory that
  still links it (+sizes, +1 file); `clones.resolveOrphans()` gives each ownerless family to the original's
  directory if it still holds a member, else the first other one (+`alloc` to `ownCloneAware`).
- **[Exists] (#16)** `affected` is a `Set<Int32>`, and `forget` and `resolveOrphans` do not walk the tables, so this step
  costs what the change costs. Acceptance and measurements: As built, #16.

### 5.6 Clone originals cloned after the snapshot

**[Exists]** `adoptOriginals` (`Incremental.swift:960`): a family first seen in this update through a non-original member,
whose original was already in the tree. The original's directory was not re-read and counts it as a plain file, so the
family would be counted twice. Rules, the `unresolvedClone` failure and the limits: chapter 02 §3.4. Then
`Scanner.applyPreferredOriginals` moves any family whose original's directory is not the owner.

**[Exists]** `FileFacts` (`Sources/ScanCore/FileFacts.swift`): what one `getattrlist` says about a single file (type,
modification time, file id, links, sizes, clone id, `EF_SHARES_ALL_BLOCKS`, `CLONE_REFCNT`), by path or by file id
(`fsgetpath` first: two syscalls). Used only by updates: adoption, the large-file check and the last-holder pass.

### 5.7 Hard links older than the tree

- **[Exists]** `HardlinkRegistry.vet` (`DiskTree.swift:506`): a multiply-linked file with no record whose
  birth time (`fstatat`, `st_birthtimespec`) is before `scanStart` must have been counted earlier as a single-link
  file in a directory we cannot identify (a new link was made to an old file). It is "unattributed".
- **[Exists]** (F-100) The cutoff is read after the barrier (update) or after `FSEventsGetCurrentEventId()` (full scan), so
  it is never earlier than the stored event id. A file born while an update waits for its history was otherwise taken for
  new later and counted twice. Cost: a file born between the barrier and the cutoff can cost one full scan more.
- **[Exists]** (F-100) `vetRelinked` (`DiskTree.swift:532`), after all claims: a **recorded** inode whose change time lies in
  `scanStart…listedUntil` of the previous run and that has more links than the tree knows is unattributed too. Its new link
  was made while that run was reading (chapter 01 §6.2, with its two limits).
- **[Exists]** Strict (`scan` default): the update fails with `unattributedHardLink(paths:)`; at most 20 paths are
  kept (`maxUnattributedPaths`).
- **[Exists]** Tolerant (`--tolerant-hardlinks`, `list`, `clean`): the file is counted where met, its `alloc` is
  added once per inode to `DiskTree.uncertainBytes` and `UpdateReport.uncertainBytes`.

### 5.8 Changes FSEvents does not report

**[Exists]** (F-100) macOS sends no event, or sends it late, for the changes below. Every update looks for them itself
(`apply`, `Incremental.swift:260`; functions at `:683`–`:748`). On 0.7.1 each of them said "up to date" with sizes that
`--full` and `du` contradicted.

1. **The last of several links is removed (D62).** `unlink` of the last remaining link of a file that once had more than
   one leaves no event (content stores such as pnpm's). The folder's modification time does change.
   - **Link folder** (`DiskTree.linkDirs`, `LinkFolder`, `DiskTree.swift:720`): every folder in which a listing found a
     multiply-linked file, now or earlier, with its modification time in ns from just **before** that listing. The entry
     stays when all link counts are back to 1, because that is the silent state. Only a full scan starts afresh.
   - **Watched**: the folder is, or was, the **only** folder of the tree with a link to some inode. An inode with links in
     several folders needs no watching: every removal but the last is an event. A full scan marks them at its end
     (`soleHolders`), an update after its reads (`watchLinkFolders`, `:231`): the ones it touched and the ones watched
     before, also when such a folder is back under another name (same `fileID`).
   - Every update calls `lstat` once per watched folder (`movedLinkDirs`, `:683`) and re-reads those whose time differs or
     that cannot be examined. Folders that are `unreadable` in the tree are left out: section 5.9 tries them.
2. **A large file that changes while it is open, or whose clone or other link goes away (D63).** Events for a growing
   file come when it is closed; none come when a clone or link elsewhere is removed. Every update compares each
   large-file record with one `getattrlist` (`changedLargeFileDirs`, `:702`; `FileFacts.matches`: file id, sizes,
   `modified`, `links`, `cloneID`, `sharesAllBlocks`) and re-reads the folder of each that differs: databases, disk
   images, downloads.
3. **A file is left with one holder.** When every other folder of the tree has lost its link to an inode, the folder that
   is left got no event, although its file may be gone, or have one link and be a member of a clone family now. The
   **last-holder pass** (`changedLastHolders`, `:719`) looks at such a folder: one `lstat`; if its time is the recorded one,
   two syscalls per file, or one listing when there are more than 16 such files. It is re-read when a file is gone or is a
   single-link full clone; otherwise the record stays, which keeps a later second link attributed. The pass repeats
   until it finds nothing; every round reads folders not yet read by this update.
4. **A folder of lone clones is cloned at once**: `unresolvedClone` and a full scan (chapter 02 §3.4).
5. **A file born while an update waits**, and **links made while a run reads**: section 5.7.

The checks run on up to `options.threads` threads. An update that finds nothing is still "up to date".

Cost, on a home folder of 1.38 M folders, 191,541 of them with hard links, on a loaded machine: the `lstat` calls of the
watched folders 1–9 ms; the comparison of 799 large files 26–200 ms (load average above 250). Checking every link folder
instead of the watched ones took 0.8–8 s, which is why `watched` exists. Budget: the `lstat` calls of an idle update stay
under 50 ms (chapter 01 §12); **not measured** on an idle machine.

### 5.9 The root, unreadable folders and mounts

**[Exists]** (F-101)

- **Root replaced.** A rename that puts another folder at the root's path is an event on the root's parent, which the
  stream does not watch. The `st_ino` of the root must equal the root node's `fileID` (when that is not 0) before the
  history is read and again after the reads; else `UpdateFailure.rootReplaced` and a full scan.
- **Unreadable folders are tried again.** Granting Full Disk Access changes no file and sends no event. Every update calls
  `open` once for each live `unreadable` folder (`DiskTree.unreadableDirs`) and re-reads those that open.
- **Mount points alone are not a change.** The parents of recorded mount points are re-read on every update, because a
  swapped volume or a grown volume root leaves no event there. They, and the folders of points 2 and 3 of section 5.8,
  count towards `treeChanged` only when something in their listing differs (`ListedFacts`: own sizes, flags, facts,
  mount points, large-file records without `accessed`) or something else asked for them too. So `fil scan /` can be "up
  to date" and only advance its snapshot.

### 5.10 What an update does not see

**[Exists]** Known limits. In each case the numbers are right again after `--full`, and mostly after the next event in
the folder.

| Limit | Effect |
|---|---|
| A file that already had one link when its folder was first listed is not known to have had more. This includes a file linked and unlinked between two updates; and every full scan forgets the history. | Its silent removal is not seen. |
| A file down to one link is moved to a folder that is not watched. | The same. |
| A file under 50 MiB at its last listing grows while it is held open. | Seen once it is closed. |
| A clone that is not a large file gets its first extra link outside the root, or a hard-linked one loses such a link. | `cloneaware` keeps the old family total until its folder changes. |
| A clone made by `clonefile(2)` during a run, from a clone whose original is gone (chapter 02 §3.4). | `cloneaware` can count it twice; `alloc` is right. |
| A link made during a run, and the file's change time moves again before the next update (chapter 01 §6.2). | The file can stay counted twice. |
| HFS+ keeps folder times in whole seconds. | A last link removed in the same second as the listing can be missed (reasoned, not tested). |
| FAT and exFAT give a recreated folder its old id; the pre-marker vouches only for the volume of `$TMPDIR` (section 4.2). | No update runs on FAT and exFAT (no volume UUID). On other volumes only the barrier vouches. |

Three cases cost a full scan that was not needed: `unresolvedClone` when the unseen clone is outside the root or
hard-linked; a link made outside the root while a run reads; a file born between barrier and cutoff.

The watched rule rests on an observation: on macOS 27 every removal of a link but the last gave an event. No API
promises it. `SilentChangeTests` and the `hardlink:` scenarios of `scripts/verify.sh` would show a change.

## 6. Snapshot file

### 6.1 Location

- **[Exists]** File name (`Snapshot.url`, `Snapshot.swift:81`): 64-bit FNV-1a (offset basis `0xcbf29ce484222325`, prime
  `0x100000001b3`) over the resolved root path's UTF-8 bytes, a NUL byte and a mode byte with bits 0 and 1 only
  (`privateSize`, `crossDevices`), lowercase hex without leading zeros, + `.bin`. Each root and mode has its own file
  (#33). On a hash collision the stored `rootPath` does not match and the full scan overwrites the file.
- **[Exists]** Directory: `$FIL_SNAPSHOT_DIR` if set and non-empty (tests), else
  `~/Library/Caches/com.vucod.Fil/snapshots/`, created on save.
- **[Exists]** The file name used before #33 is unlinked by a `load` that ends in `missing`.
- **[Exists]** The same directory also holds the tool-path cache of `CleanCore` (chapter 04).

### 6.2 Format version 7 (current)

**[Exists]** Little-endian throughout (`Writer`, `Reader`, `Snapshot.swift`). A string is `u32` byte length +
UTF-8 bytes, no terminator.

Header:

| Offset | Size | Type | Field | Notes |
|---|---|---|---|---|
| 0 | 4 | u32 | `magic` | `0x4D545A31`; on disk the bytes read `1ZTM` |
| 4 | 4 | u32 | `version` | `7` |
| 8 | 1 | u8 | mode byte | bit 0 `privateSize`, bit 1 `crossDevices`, bit 2 folder facts recorded (always), bit 3 large-file table recorded (`largeFileMin` set; the default); others 0 |
| 9 | 4 | i32 | `rootDev` | hint only, replaced on update |
| 13 | 8 | u64 | `eventId` | `eventIdOffset = 13`; rewritten by `advance` |
| 21 | 8 | i64 | `scanStart` | birth cutoff, ns since 1970 (CLOCK_REALTIME); rewritten by `advance` |
| 29 | 8 | i64 | `uncertainBytes` | |
| 37 | 4+n | string | `volumeUUID` | `CFUUIDCreateString` form, may be empty |
| … | 4+n | string | `rootPath` | |
| … | 4 | u32 | alias count | |
| … | per alias | string, string | `dataPath`, `source` | sorted by `dataPath` |

Then **sections**, each `tag` u32 · `size` u64 (payload bytes) · payload, and an end tag 0 with size 0. A tag with bit 31
set (`mustUnderstand`) makes a reader that does not know it reject the file; other unknown tags are skipped. In writing
order:

| Tag | Section | Present | Payload |
|---|---|---|---|
| 1 | nodes | always, first | count u32, then `parent` i32 · `flags` u8 (bit 0 `unreadable`, bit 1 `incomplete`) · `ownAlloc` i64 · `ownLogical` i64 · `ownFiles` i64 · `ownCloneAware` i64 · `name` string. At least 41 bytes. Node 0's name is the root path. |
| 2 | hard links | always | count u32, then `inode` u64 · `owner` i32 · `alloc` i64 · `logical` i64 · `cloneAware` i64 · others count u32 · `others` i32 × n. At least 40 bytes. |
| 3 | clone families | always | count u32, then `cloneID` u64 · `owner` i32 · `original` i32 (−1 if unknown) · `alloc` i64 · others count u32 · `others` i32 × n. At least 28 bytes. |
| 4 | mount points | always | count u32, then `parent` i32 · `name` string (not empty). At least 8 bytes. |
| 7 | folder identities | when any id is not 0 | count u32 (= node count), then `fileID` u64 per node in id order. |
| 0x80000008 | folder facts | always | count u32 (= node count), then `markers` u32 · `newestModified` u32 per node in id order. |
| 0x8000000A | link folders | always (new in 7) | `listedUntil` i64 (ns), count u32, then per link folder `dir` i32 · `modified` i64 (ns) · `flags` u8 (bit 0 `watched`). 13 bytes. |
| 0x80000009 | large files | exactly when mode bit 3 is set | `largeFileMin` i64, count u32, then `dir` i32 · `name` string · `alloc` i64 · `logical` i64 · `fileID` u64 · `cloneID` u64 · `flags` u8 (bit 0 `sharesAllBlocks`) · `links` u32 · `modified` i64 · `accessed` i64 · `added` i64. At least 69 bytes. |
| 5 | stats | when the counters are known | the last full scan's `ScanStats` as 8 × i64 in the order of `ScanStats.merge`, then `fullScanStart` i64. 72 bytes; a longer section is read and the rest skipped. |
| 0x80000006 | raw names | when any name is not UTF-8 | count u32, then `id` i32 · length u32 · bytes. |

Not stored: totals (recomputed by `computeTotals` on load), dead nodes (`compact` runs first and renumbers ids in every
table), child links (rebuilt lazily), `strictHardlinks`.

### 6.3 Writing

- **[Exists]** `save` (`Snapshot.swift:160`): compact, encode into one `malloc` buffer (it doubles when the first estimate
  is too small), `Data.write(options: .atomic)` (temp file + rename). A reader never sees a half-written file. The tree
  then remembers the event id it was saved with (`savedEventId`) and `changedSinceSave` is false.
- **[Exists]** `advance` (`Snapshot.swift:131`): after an update that changed nothing only `eventId` and `scanStart` move,
  with one 16-byte `pwrite` at offset 13. It returns false, and the caller saves in full, when the tree changed since it
  was loaded or saved, when bytes 0..<9 are not this tree's magic, version and mode byte, or when the event id in the file
  is not `savedEventId`. `rootDev` and `listedUntil` are not rewritten: the older `listedUntil` is then below the new
  `scanStart`, so the next update has no previous run to vet against, and none is needed: this one changed nothing.
- **[Exists]** (F-101) Two processes on one root (e.g. `fil scan ~` and `fil list`): each `save` is atomic, last writer
  wins. `advance` moves only a file that still holds the event id its tree was loaded or saved with, so it never moves
  the id of an older tree that another process saved meanwhile. There is no `flock`: `save` replaces the file by rename,
  so the file that `advance` has open and checked is either the current one, or no longer reachable by its name.

### 6.4 Load validation

**[Exists]** `Snapshot.load(rootPath:options:in:)` (`Snapshot.swift:355`) maps the file and returns
`Result<DiskTree, Snapshot.LoadFailure>`, never a partial tree (#35). `scan -v` prints
`full scan (snapshot not used: <case>)`.

| Case | When |
|---|---|
| `missing` | no file (`ENOENT`) |
| `unreadable(errno:)` | the file exists but cannot be opened, examined or mapped |
| `notSnapshot` | other magic |
| `otherVersion(UInt32)` | version is not 7. Older ones are never read: one full scan rebuilds what they lack |
| `otherMode` | the mode byte is not the one asked for, or the table's `largeFileMin` differs |
| `otherRoot` | stored `rootPath` is not the one asked for |
| `corrupt` | any of the rules below fails |

The file is `corrupt` when:

- it ends early anywhere, or a section's payload is not read exactly to its `size` (stats: at least 72 bytes);
- a section occurs twice, comes before `nodes`, is unknown with bit 31 set, or a required one is missing (1, 2, 3, 4,
  0x80000008, 0x8000000A); section 0x80000009 is there without mode bit 3, or the reverse;
- a count needs more bytes than are left (so a damaged count never allocates much), or folder identities or facts have
  another count than the nodes;
- node 0's parent is not -1, or node i's parent is not in `0..<i` (no dead nodes, parent before child); any other node id
  (owner, `others`, `original`, mount parent, large file, link folder, raw name) is out of range;
- a link folder occurs twice; a link folder or a large file has an unknown flag bit;
- a large file's name is empty, `.`, `..` or holds a `/`; a mount point's name is empty; a raw name is empty or is the
  root's;
- a size or file count is negative, or a sum passes `Int64.max / 2` (F-101): `alloc`, `logical`, file count and
  `cloneAware`, each over folders, hard links and clone families together; `alloc` and `logical` of the large files on
  their own; `uncertainBytes`. A damaged size must not trap later, where the engine adds sizes. Side effect: a tree
  whose sparse files have logical sizes of more than 4 EiB together gets a full scan every time.

Not checked: `volumeUUID`, `eventId`, `scanStart` (the update checks the volume; FSEvents judges the id); invalid UTF-8
in display names; duplicate folder names; an owner repeated in `others`; bytes after the end tag. `uncertainBytes < 0`
is read as 0.

### 6.5 Versions and rules for changes

**[Exists]**

| Version | Added | Released in |
|---|---|---|
| 3, 4, 5 | flags byte; `uncertainBytes`; aliases, `ownCloneAware`, per-link `cloneAware`, clone families | before v0.2.0 |
| 6 | mode byte, sections, mount points (#5), raw names (#6), stats (#15), one file per mode (#33), folder identities (#49); later mode bits 2 and 3 with folder facts and large files (F-070, F-071) | v0.2.0; folder identities in v0.3.0; folder facts and large files in v0.7.0 |
| 7 | the required link folder section with `listedUntil` (F-100) | v0.8.0 (planned) |

- Upgrading from any older version costs one full scan per root and mode.
- A new optional section needs no version bump when a reader that skips it shows no wrong number. Data an older reader
  must not drop uses a tag with bit 31; data that every tree must have bumps the version. F-100 was designed as a mode
  bit 4 with a section 10 inside format 6; a version bump says the same with one rule less, so there is no mode bit 4.
- `DirMarker` bits are part of the format: new marker names are appended, never inserted.
- The tree is owned by `Incremental.update` or `Snapshot.save` while either runs (chapter 01 §5.6).

## 7. Update failures

### 7.1 Cases

**[Exists]** `UpdateFailure` (`Incremental.swift:33`). Every case but `cancelled` leads to a full scan in all commands; the
partly updated tree is dropped and never saved.

| Case | Raised when | `description` |
|---|---|---|
| `rootUnreadable(errno:)` | `lstat(root)` fails, before or after the reads; or the root's re-read or rescan cannot open it | `root unreadable (<strerror>)` |
| `volumeChanged(expected:found:)` | stored UUID empty or ≠ the root's current volume UUID | `volume changed (<a> -> <b>)`, empty shown as `unknown` |
| `historyUntrusted(flags:path:)` | a lost-history flag (section 4.3) | `history untrusted (<flags, comma-separated> at <path>)` |
| `historyTimeout(seconds:)` | no `HistoryDone` within 30 s | `history replay timed out after 30 s` |
| `barrierTimeout(seconds:)` | no barrier event within 2 s after creating it | `barrier event timed out after 2 s` |
| `historyGap` (#51) | the pre-marker event never came, or never from the log (section 4.2) | `history gap (pre-marker event not delivered)` |
| `streamFailed(String)` | section 4.5 | `FSEvents stream failed: <why>` |
| `unattributedHardLink(paths:)` | strict mode, section 5.7 | `unattributed hard link: <first 5 paths> (+N more)` |
| `unresolvedClone(paths:)` (F-100) | both modes: a new clone family whose original is gone has a member this update did not see (chapter 02 §3.4) | `clone of a file not seen: <first 5 paths> (+N more)` |
| `firmlinksChanged` | `aliases(for: root)` ≠ stored aliases | `firmlinks changed` |
| `dataVolumeRoot` (#5) | root lies on the data volume and holds a firmlink target below it (checked first) | `incremental updates are not supported for a data-volume root that holds firmlinked folders` |
| `rootReplaced` (F-101) | the folder at the root's path is not the one that was scanned (section 5.9) | `root replaced by another folder` |
| `cancelled` (F-061) | the caller's `CancelToken` was set at a check point (section 7.3) | `cancelled` |

### 7.2 What the user sees

**[Exists]** In every case the progress line (`Scanning`) stays up while the update and then the full scan run;
the result is a full scan's.

| Case | `fil scan` | `fil scan -v` | `--porcelain` | `list` / `clean` |
|---|---|---|---|---|
| any | header ends `· full scan` | `timing … [full scan (incremental not usable: <description>)]` | `mode=full` | nothing; with `--timings`: `(not usable: <description>; full scan)` on stderr |
| `unattributedHardLink` | also `  unattributed hard link: <path>` per path (≤ 20), before the header | same | not printed | cannot happen (tolerant) |
| `rootUnreadable` from `lstat` | the full scan's `lstat` fails too: `fil: <path>: <strerror>`, exit 1 (#1, chapter 05 §1.1) | same | same | same |
| `historyTimeout` | as "any", after a 30 s wait | same | same | same |

A root that `lstat` can read but `open` cannot is not an error: `unreadable=1`, exit 0. `historyTimeout` costs 30 s before
a full scan starts; `scan -v` names it.

### 7.3 Cancelled updates

**[Exists]** (F-061). The token and the scan side are in chapter 01 §4.5; the app and CLI side in chapter 10 §2.

- **Entry.** `Incremental.update(_:options:cancel: CancelToken? = nil)`; `nil` waits without slices. The
  `ScanEngine` seam of the app has the same parameter (chapter 10 §2.5).
- **Check points**, in the order of section 3:
  1. After `tree.acquire` and before step 1: set → `.failure(.cancelled)`; nothing was changed yet, but callers do
     not rely on that.
  2. `EventHistory.fetch` and `run` (`Incremental.swift:1092`, `:1197`, `wait` `:1256`): the waits for `HistoryDone`
     and for the barrier
     event wait in slices of at most 100 ms and check the token between slices, so the 30 s and 2 s limits still
     hold; the confirming replay loop checks it on every turn. Set → the stream is stopped, invalidated and
     released and its queue drained as on every other exit, the barrier directory removed (the existing `defer`),
     and `fetch` returns `.cancelled`.
  3. After `fetch`, before `applyTracked`; and after the checks of section 5.8, which stop taking work when it is set.
  4. `readDirectories` (`Incremental.swift:901`): a worker checks the token before taking the next index and
     stops taking indices when it is set. Right after `readDirectories` returns, `reread` checks the token and
     returns `.cancelled` **before any outcome is applied**: the outcomes of directories never read are empty
     `DirOutcome()`s and would zero those folders. The last-holder pass checks before each round.
  5. `Scanner.rescanSubtrees` in `reread` takes the token (chapter 01 §4.5,
     check point 2); after it returns, `reread` checks and returns `.cancelled`.
  After the last check the update completes normally; a later `cancel()` has no effect on that call.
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

**[Exists]** `list`/`clean` (tolerant) and `fil scan ~` (strict) share the home folder's snapshot. A tolerant update
can leave `uncertainBytes > 0`: some bytes may be counted twice. In strict mode `runScan` therefore does not use a loaded
tree whose `uncertainBytes > 0` (`Scan.swift:94`): full scan, `-v` mode text
`full scan (snapshot has uncertain bytes)`. A full scan resets `uncertainBytes` to 0 and the next tolerant run starts
clean.

### 8.4 Firmlinks

- **[Exists]** `tree.aliases` (the data-volume directories the tree reaches through a firmlink instead,
  `FirmlinkTable.aliases(for:)`) are stored in the snapshot and compared on every update (`firmlinksChanged`).
- **[Exists]** Path rewriting, `[FirmlinkTable.Alias].translate` (`Firmlinks.swift:154`): an event path equal to an
  alias's `dataPath` or below it becomes `source + rest`; then prefixes are matched.

| Root | Alias / prefix | Event path | Mapped to |
|---|---|---|---|
| `/` | alias `/System/Volumes/Data/Users` → `/Users` | `/System/Volumes/Data/Users/code/x` | `Users/code/x` |
| `/` | none (not an alias) | `/System/Volumes/Data/.Spotlight-V100` | `System/Volumes/Data/.Spotlight-V100` |
| `/Users/code` | twin prefix `/System/Volumes/Data/Users/code` | `/System/Volumes/Data/Users/code/x` | `x` |
| `/private/tmp/t` | `realpath` prefix (same) and twin | `/System/Volumes/Data/private/tmp/t/a` | `a` |

- **[Exists]** Re-reads and rescans use `tree.exclusions` (from the aliases), so an update never walks an alias.

## 9. Last-known results

- **[Exists]** The CLI prints no last-known sizes; it prints nothing from a snapshot until the update
  succeeded, then either the updated tree or a fresh full scan. Its only last-known output are the counters of the
  `skipped` lines of `scan -v` (`as of full scan at HH:mm`, chapter 01 §9.2). The app shows last-known sizes with a label
  (chapter 09).
- **[Exists]** Rules for any output that shows sizes before or without a successful update:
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
- **[Exists]** Update: history replay (bounded by 30 s + 2 s + 2 s), the checks of section 5.8 (one `lstat` per watched
  link folder, one `getattrlist` per large file) and 5.9 (one `open` per unreadable folder, one listing per parent of a
  mount point), then work in the re-read and rescanned directories. The first update after a load makes one pass over the
  node flags and builds the child links.
- **[Exists]** Save after a change: O(tree) (`compact` + encode + atomic write); after no change: one 16-byte
  `pwrite`.

## 11. Tests

**[Exists]** in `Tests/ScanCoreTests`:

| Suite (file) | Covers |
|---|---|
| `IncrementalFSEventsTests` | real history: an update equals a full scan and `du` for add, delete tree, nested new folders, grow, renames (also case-only and other normalizations), moves, hard-link and clone scenarios, mounts, names starting with a joining character; tolerant mode; chained updates; revoked and restored permissions; a data-volume root; a file born during the wait; the cutoff of a full scan |
| `SilentChangeTests` | section 5.8: last link removed (also after a reload, a rename, a rescan), large file held open, clone partner deleted, hard-linked clone, links and clones made during a scan or update, folders of lone clones and of originals cloned at once, the link folder section and its damage |
| `RegressionTests` | `rootUnreadable`, `rootReplaced` (before and during the reads), `volumeChanged`, `historyUntrusted`, both timeouts, `historyGap` and the confirming replay; other version and mode byte |
| `ReadErrorTests` | incomplete re-reads and their retry; an unreadable folder that opens again without an event; raw names |
| `FolderIdentityTests` | recreated folders (#49); section 7 |
| `FolderFactsTests`, `LargeFileTests` | sections 8 and 9; an update leaves the same facts as a full scan |
| `ScanCoreTests` | round trip; one file per mode; versions 5 and 6 rejected; unknown sections; stats; each `LoadFailure`; damaged sizes; `advance` on a file another process replaced |
| `PathBytesTests`, `AccountingTests` | paths by bytes; clone and firmlink updates, `relativeComponents` with aliases |
| `CancellationTests` | section 7.3: before the call, during the wait for `HistoryDone` (under 2 s, no barrier folder left), during re-reads and a new subtree |

`scripts/verify.sh` runs 19 scenarios with the release binary (chapter 07 §4.1).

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
- #5 (2026-10-18): format 6, the header and sections of §6.2 without the later ones. Skipped mount points are recorded
  from listings (children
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
- #15 (2026-10-18): stats section tag 5 (§6.2): 8 × i64 in `ScanStats.merge` order, then
  `fullScanStart` i64 (72 bytes), written only when the tree has full-scan stats (`DiskTree.fullScanStart != nil`;
  a full scan sets it to its `scanStart`, `load` from the section, nil without one; such a tree saves no section,
  so no counters are made up). `applyTracked` sets `tree.stats` aside, lets the re-reads count into a fresh one and
  hands that to `UpdateReport.stats`, then restores the full scan's; this needs no change in `Scanner.rescanSubtrees`,
  which still merges into `tree.stats`. On incremental runs `scan -v` prints
  `skipped (as of full scan at HH:mm)  denied <live unreadable> · …` (time per §9 rule 2, also `17 Oct 12:05` when
  not today), and no `skipped` lines when the snapshot had no stats. `nodes` stays `public internal(set)`
  (`private(set)` would need `Scanner.swift` to mutate through `DiskTree` methods); the busy flag is
  `DiskTree.acquire`/`release` over a `Mutex<Bool>`, taken by `Incremental.update` and `Snapshot.save`, not by
  `advance` (it only reads `eventId`/`scanStart` and the mode).
- #15 review fix: `denied` is current, not last-known, so it stays outside the label, and it means the same in both
  modes: unreadable folders of the tree that still exist (`lstat` succeeds; `openErrors` also counted folders deleted
  mid-scan). Full scan: `skipped  denied 1 · errors 0 · …`; update:
  `skipped  denied 1 · as of full scan at 12:05: errors 0 · …`; update without stored stats: `skipped  denied 1`.
- #15 review fix: the stats section may grow without a version bump. A reader requires `size ≥ 72`, reads the 9
  values it knows and skips to the section's end; a shorter section is `corrupt`.
- #33 (2026-10-18): file name as in §6.1: FNV-1a 64 over the resolved root path's UTF-8 bytes, then a 0
  byte and the mode byte (§6.5), lowercase hex without leading zeros, `.bin`; `Snapshot.url(for:privateSize:
  crossDevices:in:)` (defaults: plain mode, so `CleanCore`'s use for the directory is unchanged). Each mode has its own
  file; `load` still compares the mode byte (rule 4), which now only rejects a file whose name and contents disagree.
  `save` unlinks the pre-#33 file of the same root (hash of the path alone) so the old snapshot does not stay in the
  cache; it was never readable by the new name. Checked: `fil scan X` / `fil scan X --private` alternating is
  `incremental` from the third run on.
- #35 (2026-10-18): `Snapshot.load` returns `Result<DiskTree, Snapshot.LoadFailure>` with the cases of §6.4;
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
- #49 (2026-10-19): the identity check of §5.2 and section 7 of §6.2 are built. Child diff: a listed known child whose
  stored and listed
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
  from the first cluster) and is not detected, as before #49; network volumes never update incrementally. Snapshot:
  section 7 sits after the mount points and before stats, written when any
  node has a non-zero id; `count != nodes` is `corrupt`; a file without it loads with every `fileID = 0`. Tests:
  `FolderIdentityTests` (the incomplete-parent case fails on the old diff).
- #51 (2026-10-19): §4.2 is built in two steps. First: `pre/marker` before `FSEventStreamCreate`,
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
  after the start, still arrives live. So the first step was not enough. The pre-marker must also arrive in the history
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
- F-100 (0eef935, 132e3af, 305198e, ca47ca6; review 4794667): §5.7, §5.8 and format 7. What differs from the design: (1)
  only **watched** link folders are checked, not every folder that ever held a link: on a home folder with 191,541 such
  folders the full check took 0.8–8 s. (2) The folders of remaining clone holders are not re-read: what a clone
  partner's removal changes is the large file's record, which the large-file check compares. (3) Lone clones are not
  recorded (about 206,000 records for that home folder); `unresolvedClone` takes their place. (4) A required section in
  format 7 instead of mode bit 4 and an optional tag. The review, with a program that changes files while runs read,
  added `listedUntil` and `vetRelinked`, the folder-time check of the last-holder pass, the listing for more than 16
  files, and left unreadable folders out of the `lstat` calls. Checks: a fuzz test of updates against full scans
  differed 84 times before and 4 times after, each time by a limit of §5.10 (two were traced to its first row). The same
  with changes during the runs (18 seeds of 60 rounds): no wrong total, 3 wrong clone-aware sizes (chapter 02 §3.4).
  Measured on a loaded machine: a project that shares 100,000 files with a store is removed, single runs: `apply` 46–138
  ms before 0eef935, 1,777 ms with it, 117 ms after the review. Scan and update times: chapter 01, As built.
- F-101 (be0a130, 662f0eb, c22e7e5): §5.9, the size rules of §6.4 and the event id check of `advance`. What differs from the
  design: no `flock` (reason in §6.3), and an unreadable folder that opens is re-read, its children walked as new, instead
  of walked as one subtree.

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
- **affected** — directories whose registry records are forgotten in an update; **settled** — all folders an update has
  read, walked or removed so far.
- **drift** — size change of a hard-linked file seen from a non-owner directory.
- **orphan** — registry entry whose owner was forgotten while other links or members remain.
- **adopt original** — `CloneRegistry.adopt`, section 5.6.
- **unattributed hard link** — multiply-linked file older than `scanStart` with no record, or one that got a link while
  the previous run was reading (`vetRelinked`).
- **strict / tolerant hard links** — `ScanOptions.strictHardlinks`.
- **uncertain bytes** — `DiskTree.uncertainBytes`, porcelain `uncertain=`.
- **root prefixes / data-volume twin** — `Incremental.rootPrefixes`.
- **folder identity** — `DirNode.fileID` (#49), snapshot section 7.
- **link folder / watched link folder** — `DiskTree.linkDirs`, `LinkFolder.watched` (F-100), section 5.8.
- **`listedUntil`** — when the last scan or update had read its last folder.
- **last-holder pass** — `changedLastHolders`: a second look at the only folder left with a link to a file.
- **idle folder** — read again without a sign of a change; counts as one only if its `ListedFacts` differ.
- **`FileFacts`**, **`PathBytes`** — sections 5.6 and 5.4.
- **advance** — `Snapshot.advance`, header-only update of event id and scan start.
- **mode byte** — header byte 8 (bits 0–3, section 6.2).
- **last-known result** — sizes shown with a `Results from HH:mm` label, section 9.
- **`Snapshot.LoadFailure`**, **`DirOutcome` `EXDEV` / `checkOwnDevice`**, **`fullScanStart`**.
