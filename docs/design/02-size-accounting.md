# 02 Size accounting

How `fil scan` counts bytes so that every allocated block is counted once: the size fields (`alloc`,
`cloneaware`, `shared`, private mode), the boot volume group and firmlinks, and APFS clones. The old
`docs/specs/accounting.md` is a pointer to this chapter.

Sources: `Sources/ScanCore/Firmlinks.swift`, `Sources/ScanCore/Clones.swift`, `DirReader` in
`Sources/ScanCore/Scanner.swift`, `HardlinkRegistry` in `Sources/ScanCore/DiskTree.swift`, the update side in
`Sources/ScanCore/Incremental.swift` and `Sources/ScanCore/FileFacts.swift`, the output in
`Sources/fil/Scan.swift`. The snapshot format is in [03](03-incremental-and-snapshots.md), section 6. The directory
reader, attribute layout and hard-link registry are specified in
[01 Scan engine](01-scan-engine.md).

Status tags: **[Exists]** is in the code today (file reference given); **[Change]** is in the code and changes
as described here (reason and issue given); **[New]** does not exist yet.

## 1. Size fields

### 1.1 Per file

**[Exists]** (`DirReader.parseEntry`, `Scanner.swift:727`). Two allocated sizes are read per file:

- `realAlloc` = `ATTR_FILE_ALLOCSIZE`.
- `alloc` = `ATTR_FILE_ALLOCSIZE`, or `ATTR_CMNEXT_PRIVATESIZE` with `--private` (`ScanOptions.privateSize`).

| File kind | `alloc` / `logical` / `files` | `cloneAware` |
|---|---|---|
| `SF_DATALESS` | 0 / 0 / +1 (`datalessLogical += DATALENGTH`) | 0 |
| hard-linked `VREG`, owning link | `alloc` / `DATALENGTH` / +1 | `realAlloc` |
| hard-linked `VREG`, other link | nothing (`hardlinkDupes += 1`) | nothing |
| full clone (`EF_SHARES_ALL_BLOCKS`, `cloneID != 0`, `VREG`, 1 link) | `alloc` / `DATALENGTH` / +1 | family's `alloc` once per family, in the owning directory (section 4) |
| anything else (incl. partial clones, symlinks) | `alloc` / `DATALENGTH` / +1 | `realAlloc` |

**[Exists] (#48)** A FAT (msdos) volume omits `ATTR_FILE_ALLOCSIZE` for files and `ATTR_DIR_ALLOCSIZE` for directories
(its `validattr` claims them all the same), and `du` counts the clusters of every directory, which APFS reports as 0.
Rule (`Scanner.allocationUnit`, `Scanner.swift:157`):

- The **allocation unit** is `statfs(root).f_bsize` when `f_fstypename` is `msdos`, else 0 (no rounding). Read once per
  scan and once per update, never per file or directory; with `crossDevices` once more per entered volume.
- A file record without `ALLOCSIZE` in `RETURNED_ATTRS`: `alloc` = `realAlloc` = `DATALENGTH` rounded up to the
  allocation unit (0 stays 0). With `--private` and no `PRIVATESIZE`, `alloc` keeps that value.
- A directory's own allocation is counted in its own node's `ownAlloc` and `ownCloneAware`, as `du` counts it in
  the directory itself: `ATTR_DIR_ALLOCSIZE` from the parent's listing (requested always; APFS returns 0), or
  `ATTR_DIR_DATALENGTH` rounded up when `ALLOCSIZE` is absent. The scan root and a re-read directory use the `fstat`
  their read makes (`st_blocks × 512`). A skipped mount point's own cluster counts in the folder that lists it.
- Exact on FAT and exFAT, which have no sparse, compressed or cloned files: every file holds whole clusters.
  `logical` is unchanged.
- **Known limit:** another file system that omits `ALLOCSIZE` (a macFUSE or FSKit volume) counts its data length
  unrounded; with sparse or compressed files it is not exact against `du`, and nothing marks the result.

### 1.2 Tree fields and output

**[Exists]** (`Scan.swift:155-168`). `r` is the root `DirNode`.

| Porcelain field | Formula | Meaning |
|---|---|---|
| `mode=` | `incremental` or `full` | how the tree was obtained |
| `alloc=` | `r.totalAlloc` | Sum of `ATTR_FILE_ALLOCSIZE` with hard links counted once: what `du -skx` reports (x 1024). Unchanged by clone accounting. With `--private` it is the sum of `ATTR_CMNEXT_PRIVATESIZE`, as before. |
| `logical=` | `r.totalLogical` | Sum of data lengths (dataless files excluded). |
| `files=` | `r.totalFiles` | Files counted (dataless included, extra hard links excluded). |
| `dirs=` | `r.totalDirs + 1` | Directories including the root. |
| `uncertain=` | `DiskTree.uncertainBytes` | Only with `--tolerant-hardlinks` (chapter 01, 6.3). |
| `cloneaware=` | `r.totalCloneAware` | Real usage: like `alloc`, but each APFS full-clone family counted once. Always from `ATTR_FILE_ALLOCSIZE`, also with `--private`. Shown as "on disk" and used to rank the tree. |
| `shared=` | `r.totalAlloc - r.totalCloneAware` | Bytes `du` counts again for every extra clone. Not printed with `--private`. |
| `unreadable=` | live nodes with `unreadable` or `incomplete` | Folders that could not be read, or not completely. |

Field order on the line is exactly the order of this table; `uncertain=` and `shared=` are present or absent
depending on flags, so parsers must key on field names, not positions. Porcelain fields are only ever appended
(new ones go after `unreadable=`), so existing parsers keep working.

Human output: the headline is `cloneaware` with the label `on disk`, or `alloc` with the label `private` under
`--private`; directories are ranked by the same size. When `shared > 0` a line reads
`<shared> shared by clones, counted once (du without clone dedupe: <alloc>)`.

### 1.3 Identities

**[Exists]**, must hold for every tree (tested in `AccountingTests.swift`):

- Without `--private`: `0 <= cloneaware <= alloc`, so `shared >= 0`.
- `alloc` (without `--private`) `== du -skx x 1024` under the conditions of chapter 01, invariant 8.
- With `--private`, `alloc` holds private bytes and `cloneaware` still holds clone-aware `ATTR_FILE_ALLOCSIZE`
  bytes; no ordering between them is guaranteed, which is why `shared` is not printed.
- A hard-linked file contributes the same `realAlloc` to `cloneaware` as it would without clones: hard-link rules
  take precedence over clone rules (rule 4 below).

## 2. Volume group and firmlinks

### 2.1 Problem

**[Exists]** On macOS the boot volume is a group: a sealed system volume mounted at `/` and a data volume mounted
at `/System/Volumes/Data` (the **data root**). Both report the same `st_dev`, so the "never cross devices" rule
does not separate them. Firmlinks (listed in `/usr/share/firmlinks`, e.g. `/Users` -> `Users`) make data-volume
directories appear on the system volume; the same directory (same inode) is reachable as `/Users/code` and as
`/System/Volumes/Data/Users/code`. A scan of `/` used to walk both and count the data volume twice.

### 2.2 Rule

**[Exists]** When a scan covers both a firmlink's source and its data-volume directory, it descends only through
the firmlink. Formally, for root `R` and each firmlink `(source, target)`, the directory `dataRoot/target` is not
entered when `source` is `R` or inside `R`, and `dataRoot/target` is strictly inside `R`
(`FirmlinkTable.aliases(for:)`, `Firmlinks.swift:79`). Each such skipped directory is an **alias**.

Consequences:

- Paths stay user-friendly: `/Users/code`, `/private/var/...`, `/Applications`.
- `/System/Volumes/Data` still shows what is only reachable there (`.Spotlight-V100`, `MobileSoftwareUpdate`,
  `mnt`, `sw`, data parts of `/System` and `/usr` that are not firmlinked, ...), so nothing is lost.
- A scan of a subtree that does not contain a firmlink source (`~/work`, `/Users`, `/System/Volumes/Data`) skips
  nothing and still matches `du -skx`.
- The table is read from `/usr/share/firmlinks` (only when `/System/Volumes/Data` is a mount point), never
  hardcoded; tests inject their own (`ScanOptions.firmlinks`).
- The skipped directories (aliases) are stored in the snapshot. FSEvents may report changes under the data
  volume path; the update rewrites them to the firmlink path. If the system's table no longer gives the same
  aliases, the update fails with `firmlinksChanged` and a full scan runs.
- A scan of `/` with aliases does **not** equal `du -skx /` (which walks both views); it equals `du` minus the
  aliased directories.

Other APFS volumes of the container (`/System/Volumes/Preboot`, `VM`, `Update`, `xarts`, `iSCPreboot`,
`Hardware`, `/Volumes/*`, cryptex mounts) have their own device and are not entered. `fil scan /` therefore
covers exactly the system and data volumes; its total is comparable to `df` "used" of `/` plus
`/System/Volumes/Data`, minus what the user cannot read (TCC-protected and root-only directories, counted in
"denied"), minus APFS metadata and snapshots.

### 2.3 `FirmlinkTable`

**[Exists]** (`Firmlinks.swift`)

| Type / member | Definition |
|---|---|
| `FirmlinkTable.Link` | `source`: absolute path on the system volume (`"/Users"`); `target`: path relative to the data root (`"Users"`). |
| `FirmlinkTable.Alias` | `dataPath`: where the data volume shows it, not descended into (`"/System/Volumes/Data/Users"`); `source`: the firmlink it is scanned through (`"/Users"`). `Equatable`. |
| `dataRoot` | Mount point of the data volume, `""` when there is no volume group. |
| `FirmlinkTable.empty` | `dataRoot: ""`, no links: `aliases(for:)` is always empty. |
| `FirmlinkTable.system` | `load()` of the running system, evaluated once per process. |
| `load(file: "/usr/share/firmlinks", dataRoot: "/System/Volumes/Data")` | `statfs(dataRoot)`; empty unless it succeeds **and** `f_mntonname == dataRoot`, and the file reads as UTF-8; then `parse`. |
| `parse(_ text:, dataRoot:)` | One link per line: absolute source, tab(s), target. Lines split on newlines; fields split on `"\t"` with empty fields dropped; exactly 2 fields required. Source: trailing slashes trimmed (`normalize`), must start with `/` and not be `/`. Target: leading and trailing `/` trimmed, must be non-empty. Invalid lines are skipped silently. `dataRoot` normalized. |
| `aliases(for root:)` | Empty if `dataRoot` is empty. Otherwise, for each link, `dataPath = dataRoot + "/" + target`; kept when `isInside(source, root, orEqual: true)` and `isInside(dataPath, root, orEqual: false)`. Sorted by `dataPath`. `root` normalized. |
| `isInside(path, root, orEqual:)` | `path == root` returns `orEqual`; otherwise true when `root == "/"` or `PathBytes.isInside(path, root)` (whole components, by bytes: chapter 03 §5.4). |
| `normalize(p)` | Drops trailing `/` while longer than 1 character. |
| `dataVolumePath(_:)`, `firmlinkPath(_:)` | The two spellings of a path under a firmlink; nil when it is under none. |
| `holdsFirmlinkTargets(_:)` | A data-volume root that holds a firmlink target below it: never updated incrementally (`dataVolumeRoot`, chapter 03 §7.1). |

Examples, with the system table:

| Root | Aliases |
|---|---|
| `/` | every firmlink, e.g. `/System/Volumes/Data/Users` (via `/Users`), `/System/Volumes/Data/Applications`, `/System/Volumes/Data/private/var` ... |
| `/System` | those whose source is under `/System` and whose data path is under `/System`; `/System/Volumes/Data` itself is never an alias |
| `/Users`, `~`, `~/work`, `/System/Volumes/Data` | none |

### 2.4 Exclusions and event paths

**[Exists]**

- `[FirmlinkTable.Alias].exclusions`: `parentPath -> Set<childName>` built by splitting
  each `dataPath` at its last `/` (parent `/` when the slash is first). `DiskTree` stores it as `exclusions`;
  `DirReader` looks up `exclusions[path]` once per directory and skips a child directory whose name is in the set
  (`firmlinksSkipped += 1`). Cost when there are no aliases: one `isEmpty` check per directory.
- `translate(_ path:)` (`Firmlinks.swift:154`): the first alias whose `dataPath` equals `path` or is a folder above it
  rewrites it to `source + remainder`; otherwise unchanged.
- `Incremental.rootPrefixes(root)` (`Incremental.swift:1008`): the prefixes under which an event belongs to the
  tree: `root`, `realpath(root)`, the data-volume twin `"/System/Volumes/Data" + root` (just
  `/System/Volumes/Data` for `/`) only when that twin is not inside the tree itself (for `/` or `/System` it is
  a real directory of the tree, whose events keep their own path), and the firmlink spelling of a root given by its
  data-volume path. `/` is stored as `""`.
- `Incremental.relativeComponents(path, prefixes:, aliases:)` (`Incremental.swift:1025`): trims trailing `/`, applies
  `translate` when there
  are aliases, then returns the components below the first matching prefix (`[]` for the root, nil when
  outside).
- `Incremental.update` compares `options.firmlinks.aliases(for: tree.rootPath)` with `tree.aliases` before
  replaying; any difference: `UpdateFailure.firmlinksChanged`.

## 3. APFS clones

### 3.1 Problem and attributes

**[Exists]** `cp -c`, Finder copies and many apps (Chrome's code-sign clones, Xcode, simulators) create clones
that share blocks. `ATTR_FILE_ALLOCSIZE` reports every clone's full size, so `du` (and `alloc`) can exceed the
disk.

Attributes read in the same `getattrlistbulk` call, per file (requires `FSOPT_ATTR_CMN_EXTENDED`):

- `ATTR_CMNEXT_EXT_FLAGS`: `EF_SHARES_ALL_BLOCKS` (0x40; full clone: every block shared with another file) and
  `EF_MAY_SHARE_BLOCKS` (0x1; may share some blocks).
- `ATTR_CMNEXT_CLONEID`: identifies the data stream; all full clones of one file have the same id, and the
  original's file id equals it.

Both are inode fields. `ATTR_CMNEXT_PRIVATESIZE` (bytes freed if the file were deleted) walks the extents and made
a full scan of a 1.5 M-file tree 70% slower, so it is not requested by default (only with `--private`).
`ATTR_CMNEXT_CLONE_REFCNT` (how many files share the data stream) is not in the bulk request. Updates read it for single
files (`FileFacts`, section 3.4).

### 3.2 Rules for the clone-aware size

**[Exists]**

1. A file without `EF_SHARES_ALL_BLOCKS`: its allocated size (same as `alloc`).
2. A full clone (`EF_SHARES_ALL_BLOCKS`, single link): its family (clone id) is counted once, with the member's
   allocated size, in the directory that owns the family (`CloneRegistry`, the same model as `HardlinkRegistry`).
   The directory holding the original (file id == clone id) is preferred as owner, so the attribution does not
   depend on the order workers read directories; without the original in the tree the first claimant owns it.
   An original that has been cloned is itself a full clone and a member of its family.
3. A partial clone (`EF_MAY_SHARE_BLOCKS` without `EF_SHARES_ALL_BLOCKS`, e.g. a clone modified after copying):
   counted in full. Which file it shares blocks with cannot be learned from bulk attributes, so this is the
   conservative choice: it never under-reports, and over-reports by at most the shared part. Measured: 51 MB
   over 2,363 partial clones in a 105 GB tree.
4. A hard-linked file (link count > 1) is counted once by the hard-link rules with its full size and is not
   deduplicated as a clone (rare; documented limitation).

The dedupe costs one registry lock per directory that contains full clones, not per file.

All members of a family are assumed to have the same `ATTR_FILE_ALLOCSIZE`; the family's counted size is the
`alloc` of the member that created or last re-claimed the entry.

A **lone clone**, the only member of its family that is left, has a clone id that is not its own file id and no
`EF_SHARES_ALL_BLOCKS`: rule 1 counts it as a plain file, and nothing records it.

### 3.3 `CloneMember` and `CloneRegistry`

**[Exists]** (`Clones.swift`)

`CloneMember`: `cloneID: UInt64`, `alloc: Int64` (always `realAlloc`), `isOriginal: Bool` (`cloneID == fileID`),
`fileID: UInt64` (how an update finds the member again). Collected per directory in `DirOutcome.cloneMembers`.

`CloneRegistry`: `[UInt64: Entry]` keyed by clone id, under one `NSLock`, with an index by directory (`RegistryIndex`,
chapter 01 §6.4) and a set of ownerless families (`orphans`).

| `Entry` field | Meaning |
|---|---|
| `owner: Int32` | Directory whose `ownCloneAware` includes the family; -1 while released and not re-claimed. |
| `original: Int32` | Directory holding the original file; -1 if not seen. |
| `alloc: Int64` | Size counted for the family. |
| `others: [Int32]` | Other directories where a member was seen; never contains `owner`; may repeat a directory for families with more than 64 entries. |

Operations:

| Method | Behaviour |
|---|---|
| `claim(_ members:, by dir:) -> (bytes, dupes)` | One lock for the whole directory. Per member: unknown id: new entry, `owner = dir`, `original = isOriginal ? dir : -1`, counts `alloc`; during an update a non-original creation is recorded in `created`, and later members of that family raise its `claimed` count. Known id: if `isOriginal`, `original = dir`. Owner is `dir`: nothing (a second member here). Owner released: `dir` becomes owner, `alloc` replaced, `dir` removed from `others`, counts. Other owner: append `dir` to `others` unless it is already the last element, or (only while `others.count <= 64`) anywhere in it. Returns bytes now owned by `dir` and `members.count - owned`, which the caller adds to `cloneDupes`. |
| `preferOriginals() -> [(from, to, alloc)]` | For each entry with `original >= 0`, `owner >= 0`, `owner != original`: owner becomes `original`, old owner goes to `others`. The caller (`Scanner.applyPreferredOriginals`) moves `alloc` from `ownCloneAware[from]` to `ownCloneAware[to]`. Runs after every full scan (whole table) and every update (only the families in `touched`), before totals. |
| `forget(_ dirs: Set<Int32>)` | For the families these directories hold (by the index, not the table): releases owner (-1) and `original` (-1), removes them from `others`; deletes entries with no owner and no `others`, puts the other ownerless ones into `orphans`, and notes the id in `forgotten` during an update. |
| `resolveOrphans() -> [(dir, alloc)]` | Each entry in `orphans` goes to `original` if it is in `others`, else `others.first`; removed from `others`. No candidate: entry deleted. The caller adds `alloc` to the new owner's `ownCloneAware`. |
| `beginUpdate()` / `endUpdate()` | Start / stop recording `created`, `forgotten` and `touched`. |
| `takeCreated() -> [(cloneID, Created)]` | The families that a non-original member created since the last call, in id order. `Created`: `member` (its file id), `claimed` (members this update has seen), `wasRecorded` (the tree had a record that this update dropped). |
| `adopt(_ cloneID:, by dir:) -> (previous, alloc)?` | Sets `original = dir`; if `dir` is not already owner, makes it owner, moves the previous owner (if any) to `others`, returns it so the caller subtracts `alloc` from its `ownCloneAware`. |
| `entry(_:)` | Locked read of one entry. |
| `remap(_ map:)` | After `DiskTree.compact`: renumber `owner`, `original`, `others`; drop entries whose owner is gone. |

### 3.4 Incremental updates

**[Exists]** Incremental updates keep the clone-aware size exact, apart from the limits below:

- Re-read directories drop their members (`forget`) and claim them again afterwards, like hard links.
- An orphaned family moves to another directory that still holds a member (the original's first)
  (`resolveOrphans`).
- **Adoption** (`Incremental.adoptOriginals`, `Incremental.swift:960`). A family is new to the tree although its original
  was already there: the original was cloned after the snapshot, and its directory, not re-read, counts it as a plain
  file. The original is found with `FileFacts.read(fileID: cloneID)` (`fsgetpath` and one `getattrlist`: two syscalls per
  such family, only in updates) and must be a regular file with one link, that clone id and `EF_SHARES_ALL_BLOCKS`. Its
  directory must be in the tree (aliases applied), live, not `unreadable` and not read by this update. That directory
  becomes owner, the previous owner stops counting the family, and a large-file record of the original learns that it
  shares all its blocks now.
- **Unseen member** (F-100). A family is new and its original is gone, or is no longer a file of that family that shares
  all its blocks: a lone clone was cloned. When `CLONE_REFCNT` of the member says that more files share the data than
  this update has claimed, and the family had no record before, a lone clone is still counted as a plain file in a
  folder that got no event, and nothing names that folder. The update fails with `unresolvedClone(paths:)` and a full
  scan follows. It happens once per new family, for example when a folder of lone clones is cloned as a whole with
  `clonefile(2)`. Recording every lone clone instead would find the folder, at the cost of about 206,000 more records in
  the snapshot of one home folder: rejected.
- The **last-holder pass** and the large-file check (chapter 03 §5.8) read a folder again when its file lost a clone or a
  link elsewhere.
- `preferOriginals` runs again at the end of each update.

**Known limits:**

- `unresolvedClone` can ask for a full scan that was not needed: the unseen clone may be outside the root, or a
  hard-linked file (rule 4), which never joins a family.
- A clone that gets its first extra link **outside** the root, or a hard-linked clone that loses such a link, keeps its old
  clone total until its folder changes, unless it is a large file. A full scan counts a hard-linked clone on its own (rule 4).
- A clone made with `clonefile(2)` while a scan or update is reading, from a clone whose original is gone, can stay counted
  twice in `cloneaware` until a full scan; `alloc` is right. This is the reading of 3 wrong clone-aware sizes in 1,080
  rounds of a fuzz test that changes files during scans (18 seeds of 60 rounds, no wrong `alloc`); they were not traced one
  by one.

Clone claims take one registry lock per directory; hard-link claims do too (chapter 01 §4.4).

### 3.5 Snapshot

**[Exists]** Per directory `ownCloneAware`, the clone families with owner, original and other directories, and the firmlink
aliases are stored (format 7, chapter 03 §6.2).

## 4. Who owns what: summary

| Thing | Registry | Key | Owner choice in a full scan | Preferred owner |
|---|---|---|---|---|
| Hard-linked inode | `HardlinkRegistry` | file id | first directory to claim (worker order) | none |
| Clone family | `CloneRegistry` | clone id | first directory to claim, then moved by `preferOriginals` | directory of the original |
| Firmlinked directory | `FirmlinkTable.aliases(for:)` | path | always the firmlink source path | — |

## 5. Measurements (macOS 27, M-series, 2026-10-18)

**[Exists]**

- `fil scan / --full -j 8`: before 2.4 TB, 13.0 M files, 1m48s; after 578.1 GB on disk (alloc 1.2 TB,
  621.0 GB shared by clones), 6.85 M files, 56 s. `df`: `/` 13.7 GB + Data 690.6 GB = 704.3 GB used; the rest is
  in 795 directories the user cannot read (`~/Pictures`, `~/.Trash`, `~/Library` containers, `/private/var/db`,
  Spotlight) and APFS metadata.
- Chrome `code_sign_clone` folder: 581.8 GB before; 1.5 GB scanned alone; 0 B inside a scan of `/`, where its
  families belong to `/Applications/Google Chrome.app`.
- `~/work` (1.46 M files) `--full`, 3 runs interleaved: before 6.86/6.93/6.90 s, after 7.15/7.11/7.13 s (+3%);
  alloc still equals `du -skx` x 1024.
- Partial clones: 51 MB over-reported over 2,363 partial clones in a 105 GB tree.
- `ATTR_CMNEXT_PRIVATESIZE`: a full scan of a 1.5 M-file tree 70% slower.

## 6. Tests

**[Exists]** `Tests/ScanCoreTests/AccountingTests.swift`: a full-clone family counted once with `alloc` still
equal to `du`; clones without the original; a modified (partial) clone counted in full; a hard-linked clone
counted once as a hard link; `--private` keeps private bytes in `alloc` and still reports clone-aware size; a dataless
member of a family, once the original and once a clone; clone
families survive a snapshot round trip and updates; original adoption, including not adopting into an
unreadable directory; ownership moving to the original and back; a re-read directory reclaiming its own family;
firmlink table parsing; alias selection; data-volume event translation; `/` and `/System` prefixes; a scan with
an injected table counting a firmlinked directory once; `firmlinksChanged` on a different table; the system table
covering `/Users`.

**[Exists]** `FATVolumeTests`: full scans of FAT12, FAT16, FAT32 and exFAT images equal `du` for the volume and its
folders, also after changes and, for FAT32, mounted inside an APFS folder. An update is refused there (`volumeChanged`:
no volume UUID). `RegressionTests`: a family claimed by many directories at once is counted once.
`SilentChangeTests`: a clone left alone, a hard-linked clone that loses its other link, a clone made during a scan, and
folders of lone clones and of originals cloned at once. `scripts/verify.sh`: four clone scenarios.

## As built

- #48 (2026-10-18): checked on macOS 27 with `hdiutil create -fs` images (all FSKit mounts): FAT12, FAT16, FAT32
  (64 MB, 512-byte clusters; the default `MS-DOS` at 20 MB gives FAT16 with 2048), exFAT (4096), plus HFS+ and APFS
  for no change. `fil scan <mount> --full` equals `du -sx` x 512 for the volume and every folder on all of them, with
  nested folders, empty files, files of one cluster, just under and just over, and a folder holding hundreds of
  files (several clusters). Rule per file system:
  - FAT (`msdos`): no `ATTR_FILE_ALLOCSIZE`, no `ATTR_DIR_ALLOCSIZE`; files count `DATALENGTH` rounded up to
    `statfs.f_bsize` (the cluster size: 512 to 2048 here), folders `ATTR_DIR_DATALENGTH` rounded up. The root is the
    `fstat` of the read (`st_blocks` x 512): 16 KB on the 20 MB image, one cluster on FAT32.
  - exFAT: files already report `ALLOCSIZE`; folders report `ATTR_DIR_ALLOCSIZE` (4096) and were not counted before, so
    exFAT was short by one cluster per folder (`du` 320 KB, `fil` 308 KB).
  - APFS, HFS+: nothing changes; folders report 0 (HFS+ does not return the directory attributes at all).
  `statfs.f_bsize` is the cluster size, not `st_blksize` or `statvfs.f_bsize` (both 1 MB, the I/O size). The record
  decides (`RETURNED_ATTRS` has no `ALLOCSIZE`), a bit test of the field already parsed; only the unit is a syscall,
  once per scan or update.
  Review fixes (#48): (1) the unit is rounded to only where `f_fstypename` is `msdos`; every other file system without
  `ALLOCSIZE` (a macFUSE or FSKit NTFS or ext4 volume) counts its data length unrounded. **Known limit:** such a volume
  with sparse or compressed files is not exact against `du` (`st_blocks`), and nothing marks the result as approximate
  (`uncertainBytes` is for hard links only). (2) With `--cross-devices`, a mount point is listed with the covered
  folder's attributes: its read takes one `fstat` and one `fstatfs`, so the volume has its own unit and its root's own
  space, and the unit passes down to its subtree. An update's re-read takes the same `fstat` also with
  `--cross-devices` (it had none, so a re-read folder lost its own space). Without `--cross-devices`, `du -x` counts a skipped
  mount point's own blocks (the volume root's `st_blocks`, a cluster on FAT, 0 on APFS and HFS+): the listing's mount
  check already does one `lstat` of it, and the listing folder counts that; an update re-reads the parent of a newly
  mounted volume. (3) Test `du` calls set
  `BLOCKSIZE=512`.
  `du -k` rounds a total up to 1 KB, so on 512-byte clusters `du -skx` x 1024 can exceed the exact sum by 512; compare
  with `du -sx` x 512. FAT and exFAT have no FSEvents volume UUID, so an update is refused (`volumeChanged`) and `fil`
  scans in full: the result equals `du` (the `selfAlloc` of an update's re-read is only exercised through
  `DirReader`). Timing, `~/Library --full` warm, interleaved on a busy machine: unchanged within noise (median 6.6 s
  before, 6.5 s after).
- F-100 (0eef935, 4794667, tests ca47ca6): §3.4 as above. The design first asked for a record of every lone clone if the
  snapshot grew by no more than 5 %; `unresolvedClone` was built instead, which costs a full scan once per new family and
  no space. `isSingleLinkClone` became `FileFacts`, which also serves the large-file check and the last-holder pass.

## Glossary additions

- `realAlloc`: `ATTR_FILE_ALLOCSIZE` of a file, independent of `--private`.
- `logical` (porcelain `logical=`), `files=`, `dirs=`, `mode=`.
- Full clone (`EF_SHARES_ALL_BLOCKS`), partial clone (`EF_MAY_SHARE_BLOCKS` only), lone clone (the last member of its
  family), clone id, original (file id == clone id).
- `CloneMember`; `CloneRegistry.Entry` fields `owner`, `original`, `alloc`, `others`.
- `preferOriginals` / `applyPreferredOriginals`; adoption (`adopt`, `adoptOriginals`); `FileFacts`; `created` families
  (`CloneRegistry.Created`); `unresolvedClone`.
- `cloneDupes`, `firmlinksSkipped` (also in chapter 01).
- Volume group; data volume; `FirmlinkTable`, `FirmlinkTable.Link` (`source`, `target`), `FirmlinkTable.Alias`
  (`dataPath`, `source`); exclusions; `translate`; `rootPrefixes`; `relativeComponents`.
- Allocation unit (#48): `statfs(root).f_bsize` on `msdos` volumes, used when a listing omits `ALLOCSIZE`.
