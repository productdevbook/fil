# Backlog

Every work item, numbered once, grouped by milestone ([08-roadmap.md](08-roadmap.md)). F-N is GitHub issue #N.
Items F-001…F-031 were filed before this design (from an audit); their text is rewritten here to the design.
New items start at F-032 and are numbered in build order. IDs are never reused; withdrawn items stay listed.

Owners: `designer`, `macos-engineer`, `release-engineer`, `scan-tester`, `owner` (the repository owner: GitHub
settings and secrets only a person with admin rights can change).

---

## M1 · Trustworthy numbers

### F-001 · Top-level error handling instead of a crash

- **Area** cli · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 05 §1, §7; 03 §7
- **Acceptance**
  - `fil scan /nonexistent/x` and `fil scan /nonexistent/x --porcelain` print `fil: /nonexistent/x: No such file
    or directory` on stderr and exit 1; no `Fatal error`, no exit 133.
  - An unreadable root (`lstat` fails) and a JSON encoding error each end in one `fil: <message>` line and exit 1.
  - A failing `Snapshot.save` is a warning (`fil: warning: could not save the snapshot (<reason>); the next run
    does a full scan`), normal output, exit 0 (chapter 05 §1.1).
  - `Tests/FilTests` runs the built binary for the cases above and checks stderr and exit status.

### F-011 · Resolve DIR; reject a missing path or a non-directory

- **Area** cli · **Owner** macos-engineer · **Priority** P0 · **Depends on** F-001 · **Chapters** 05 §3.1
- **Acceptance**
  - DIR is resolved with `realpath(3)`; `fil scan /tmp` scans `/private/tmp` and prints the resolved path.
  - `fil scan .` from two different folders uses two different snapshots (key is the resolved absolute path).
  - `fil scan <file>` prints `fil: <arg>: not a directory`, exit 1.
  - Tests for `/tmp`, `.`, a file and a missing path.

### F-004 · Mount and unmount events never add another volume's files

- **Area** scan · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 01 §8; 03 §4.6
- **Acceptance**
  - Mount/Unmount flags are lost-history flags (`historyUntrusted`), and re-read directories check their own
    device (`checkOwnDevice`, `EXDEV` → node removed), as in chapter 03.
  - Scenario: snapshot of a fixture, `hdiutil attach -mountpoint <fixture>/mnt <image>`, incremental scan: files
    and `alloc` equal `fil scan <fixture> --full` and `du -skx`. Same after `hdiutil detach`.
  - The scenario is an automated test and a `scripts/verify.sh` case.

### F-032 · A strict scan never uses a snapshot with uncertain bytes

- **Area** scan · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 03 §8.3
- **Acceptance**
  - After `fil list` leaves `uncertainBytes > 0` in the home snapshot, `fil scan ~` runs a full scan; `-v` shows
    `full scan (snapshot has uncertain bytes)`.
  - A full scan resets `uncertainBytes` to 0.
  - Test with a fixture that produces an unattributed hard link in tolerant mode.

### F-005 · Snapshot records the device-crossing mode

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** — · **Chapters** 03 §6.4, §6.5
- **Acceptance**
  - Snapshot format 6: mode byte bit 1 = cross devices; version 5 files are rejected (full scan, no crash).
  - Loading with the other mode is rejected; test for both directions.
  - The snapshot records the mount points the scan skipped inside the root; every update compares them with
    `getfsstat` and re-reads the parent of any that is gone (finishes #4: after `hdiutil detach`, a non-empty
    folder that was covered is counted). The `mountAndUnmount` test becomes a hard check with a non-empty folder,
    and the `mount: detached` case in `scripts/verify.sh` passes.

### F-033 · One snapshot per root and mode

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-005, F-011 · **Chapters** 03 §6.1
- **Acceptance**
  - The snapshot file name is derived from the resolved root path and the mode byte, so `fil scan X` and
    `fil scan X --private` keep separate snapshots.
  - Alternating the two runs is incremental each time after the first pair (shown in `-v`).
  - Chapter 03 §6.1 is updated with the naming rule before the code ("As built" if it differs).

### F-006 · Directories with invalid UTF-8 names are scanned

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** — · **Chapters** 01 §3.1, §3.4
- **Acceptance**
  - Children are opened by raw name relative to the parent (`openat`), as in chapter 01.
  - Fixture with a directory named with byte `0xFF` holding 10 MB: `fil scan --full` `alloc` equals `du -skx`,
    `unreadable=0`.
  - Hot-path budget unchanged (chapter 01 §12).

### F-007 · Partial directory reads are marked incomplete

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-005 · **Chapters** 01 §3.3, §5.1, §9.1
- **Acceptance**
  - `EINTR` is retried; a `getattrlistbulk` failure mid-directory or a per-entry `ATTR_CMN_ERROR` sets
    `DirNode.incomplete`, stored in the snapshot flags byte.
  - Incomplete directories are counted in `unreadable=` and listed with the unreadable folders.
  - A test-only fault hook in `DirReader` produces one incomplete directory; output and porcelain checked.

### F-034 · A folder that disappears during a scan is not reported as unreadable

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 01 §9.1
- **Acceptance**
  - A directory whose `open` fails with `ENOENT`, `ENOTDIR` or `ELOOP` during a full scan (`isGone`) is dropped, not
    counted in `unreadable=` or the permission warning.
  - Chapter 01 §9.1 is updated first.
  - Test: a directory removed between listing and opening (fault hook) does not appear as unreadable.

### F-015 · Scan stats survive snapshots; `DiskTree.nodes` is read-only outside the engine

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-005 · **Chapters** 01 §9.2, §5.6; 03 §6.5, §9
- **Acceptance**
  - Format 6 stores `ScanStats` and `fullScanStart`; an incremental run shows the skipped line labelled
    `as of full scan at HH:mm` (chapter 03 §9 rule 2).
  - `DiskTree.nodes` stays `public internal(set)`; `Incremental.update` and `Snapshot.save` take a lock-guarded busy
    flag (chapter 01 §5.6, 03 §6.5); the build has no new warnings.

### F-035 · Say why a snapshot was not used

- **Area** scan · **Owner** macos-engineer · **Priority** P3 · **Depends on** F-005 · **Chapters** 03 §6.4
- **Acceptance**
  - `Snapshot.load` returns `Result<DiskTree, Snapshot.LoadFailure>` with the six cases of chapter 03.
  - `fil scan -v` prints `snapshot not used: <case>`; `list`/`clean --timings` add it to the load line.
  - A test per case.

### F-036 · Source comments and help text follow the repository rules

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-037 · **Chapters** README (Decisions)
- **Acceptance**
  - No comment in `Sources/` refers to a product outside this repository (today `Scan.swift:6`,
    `Cleanup.swift:37`).
  - Help text and comments point to `docs/design/02-size-accounting.md` instead of `docs/specs/accounting.md`
    (`main.swift` scan help, `Firmlinks.swift`).
  - The snapshot magic comment matches the on-disk byte order.

### F-037 · `docs/specs` replaced by `docs/design`

- **Area** design · **Owner** designer · **Priority** P2 · **Depends on** — · **Chapters** 02, 04
- **Acceptance**
  - `docs/specs/accounting.md` and `docs/specs/cleanup-rules.md` each contain one line pointing to the chapter
    that supersedes them.
  - `CLAUDE.md` points to `docs/design/` and lists `doctor` among the commands.

### F-047 · FSEvents checks are reliable and say why they fall back

- **Area** scan · **Owner** scan-tester · **Priority** P2 · **Depends on** — · **Chapters** 03 §11
- **Acceptance**
  - Every `scripts/verify.sh` scenario that expects `incremental` prints the `-v` reason when it gets a full scan.
  - `scripts/verify.sh` run 20 times in a row: flake rate per scenario reported; seen once so far: `hardlink: grow
    via link A` (full scan instead of incremental) and the ScanCore test "a folder that becomes readable again is
    walked". Each flaky case gets a cause or an issue for `macos-engineer`.

### F-048 · Sizes on FAT volumes match `du`

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 02 §1.1, §6; 01 §3.2, §5.3
- **Acceptance**
  - A file record without `ATTR_FILE_ALLOCSIZE` counts its data length rounded up to the allocation unit
    (`statfs(root).f_bsize`, once per scan or update); a directory's own allocation (`ATTR_DIR_ALLOCSIZE`, else its
    rounded `ATTR_DIR_DATALENGTH`; root from its `lstat`) is counted in its own node, as in chapter 02 §1.1.
  - On a FAT image made with `hdiutil create -fs MS-DOS` holding a 300 KB file, a 3-byte file and a subfolder,
    `fil scan <mount> --full --top 0 --porcelain` `alloc=` equals `du -skx <mount>` × 1024 (today `alloc=0`, `du`
    320 KB); the same for the subfolder. An automated test builds the image.
  - `scripts/verify.sh` on APFS passes unchanged; the full-scan time stays within the chapter 01 §12 budget.
  - Chapter 02 "As built" lists the file systems checked (FAT32, exFAT at least).

### F-020 · ScanCore regression tests

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-004, F-006, F-007 · **Chapters** 01 §13;
  03 §11
- **Acceptance**
  - `swift test` covers: dataless files and directories (not entered); device crossing (`mountsSkipped`); each
    `UpdateFailure` case reachable in tests (`historyUntrusted`, `historyTimeout`, `barrierTimeout`,
    `volumeChanged`, `rootUnreadable`); snapshot rejection on mode or version; concurrent registry claims;
    non-ASCII and case-only renames in an incremental update.
  - Cases already required by F-004, F-006, F-007 are not duplicated.

---

## M2 · Safe cleaning

### F-002 · Tool-reported cache paths cannot select user folders

- **Area** clean · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 04 §6.7.2, §6.7.3
- **Acceptance**
  - A reported path is accepted only when it is at least two components below home and contains the tool's
    name or a cache marker (chapter 04 §6.7.2); otherwise it is ignored with a `skippedCommands` line.
  - A reported path that is not the tool's default location is `careful` with note `customCacheLocation`.
  - Tests: `PIP_CACHE_DIR=~/Projects`, `HOMEBREW_CACHE=~/Developer` (ignored); `~/x/pip-cache` (careful).

### F-003 · Trash re-check resolves every ancestor and the item's identity

- **Area** clean · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 04 §3.3, §7
- **Acceptance**
  - Right before the move, each parent is opened without following symlinks and the item's device and inode
    equal the `FileID` stored at scan time; after the move the result is checked again (`movedOtherItem`).
  - Tests: symlinked ancestor, item replaced by another folder, item on another device: all `pathChanged` or
    `movedOtherItem`, nothing moved.

### F-008 · Command removals are labelled permanent

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** — · **Chapters** 04 §3.2; 05 §6.2, §6.3
- **Acceptance**
  - Dry run prints `would run: <argv>` for command candidates and a separate footer saying these are removed by
    the tool and cannot be restored from the Trash.
  - README Safety model states the exception.

### F-014 · Removal commands time out and run in their own session

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 04 §7
- **Acceptance**
  - Removal commands run with the query runner's session options; after 600 s SIGTERM, 5 s later SIGKILL;
    outcome `Failure.timedOut`.
  - Ctrl-C during `clean --yes` stops the running command.
  - Test with a fake command that hangs (short timeout injected).

### F-038 · `project-artifacts` ignores projects in the Trash

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 04 §6.8
- **Acceptance**
  - No `project-artifacts` candidate lies under `~/.Trash`; chapter 04 §6.8 states it (open question closed).
  - Test with a `node_modules` + `package.json` fixture under the fixture home's `.Trash`.

### F-013 · A dry run writes nothing

- **Area** cli · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 05 §9
- **Acceptance**
  - `fil clean <id>` without `--yes` writes neither the snapshot nor `tool-paths.json` (checked with
    `FIL_SNAPSHOT_DIR` on an empty folder: still empty afterwards).
  - README "touches nothing" stays true.

### F-021 · CLI and CleanCore regression tests

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-002, F-003, F-014 · **Chapters** 04 §7; 05
- **Acceptance**
  - `swift test` covers: `list --json` schema keys; `NO_COLOR`, `--no-color` and non-TTY plain output; dry run vs
    `--yes` output; `app-caches` with a running app; `.venv`, `Pods`, `Package.swift` manifests; a failing
    removal command.
  - Cases already required by F-002, F-003, F-014 are not duplicated.

---

## M3 · Releases you can trust

### F-022 · Release runs the tests first

- **Area** ops · **Owner** release-engineer · **Priority** P0 · **Depends on** — · **Chapters** 07 §12, §13.1
- **Acceptance**
  - `release.yml` has jobs `test`, `build`, `publish`, `tap`; `build` needs `test` (`swift build -c release`,
    `swift test`).
  - A manual `workflow_dispatch` run on `main` shows `test` passing and `publish`/`tap` skipped.
  - `CONTRIBUTING.md` has the "Releasing (maintainer)" checklist of chapter 07 §13.1.

### F-039 · The published checksum file verifies

- **Area** ops · **Owner** release-engineer · **Priority** P1 · **Depends on** — · **Chapters** 07 §6, §11.4
- **Acceptance**
  - The `.sha256` file is one line `<64 hex>  fil-X.Y.Z-arm64.tar.gz` (no absolute path).
  - `shasum -a 256 -c fil-X.Y.Z-arm64.tar.gz.sha256` passes in a folder with both downloads (checked on a
    `workflow_dispatch` artifact).

### F-023 · Pinned actions, least-privilege tokens, Dependabot

- **Area** ops · **Owner** release-engineer · **Priority** P1 · **Depends on** F-022 · **Chapters** 07 §13.2
- **Acceptance**
  - Every `uses:` is a 40-character SHA with the tag as a comment, resolved with `gh api` (never from memory).
  - `ci.yml` `permissions: contents: read`; `release.yml` top-level `permissions: {}`, only `publish` has
    `contents: write`; checkouts use `persist-credentials: false`.
  - `.github/dependabot.yml` for `github-actions` and `swift`.

### F-024 · The cask is rendered, checked and audited before it is pushed

- **Area** ops · **Owner** release-engineer · **Priority** P1 · **Depends on** F-022 · **Chapters** 07 §12, §13.3
- **Acceptance**
  - `packaging/homebrew/fil.rb.in` is the cask template; every substitution is checked with `grep -qxF`.
  - `brew audit --cask --strict --online` and an install of the new cask run before the push.
  - Keys, certificate and `known_hosts` live in `$RUNNER_TEMP` and are removed in an `if: always()` step; GitHub's
    host keys come from `api.github.com/meta`.

### F-025 · Quote every expansion in `scripts/release.sh`

- **Area** ops · **Owner** release-engineer · **Priority** P3 · **Depends on** — · **Chapters** 07 §11.1, §13.4
- **Acceptance**
  - All variable expansions in `scripts/release.sh` are quoted (`set -euo pipefail` is already there).
  - `scripts/verify*.sh` carry a comment saying `-e` is left out on purpose.

### F-028 · Changelog, templates and a format check

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-022 · **Chapters** 07 §13.6
- **Acceptance**
  - `CHANGELOG.md` (Keep a Changelog) with 0.1.0 and 0.1.1; release notes come from it.
  - `.github/ISSUE_TEMPLATE/bug.yml` (asks for `fil --version`, macOS version, `fil doctor --no-open` output),
    `PULL_REQUEST_TEMPLATE.md`, `CODEOWNERS`.
  - `.swift-format` and a `swift format lint --strict` CI step; the one-time reformat commit is listed in
    `.git-blame-ignore-revs`.

### F-029 · CLA check that exists

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-023 · **Chapters** 07 §13.7
- **Acceptance**
  - `.github/workflows/cla.yml` (pinned `contributor-assistant/github-action`) storing signatures on branch
    `cla-signatures`; `CONTRIBUTING.md` and `CLA.md` describe exactly that.

### F-030 · Project-only agent settings; CLAUDE.md current

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** — · **Chapters** 07 §13.8
- **Acceptance**
  - `.claude/settings.json` and `.claude/agents/*.md` contain only project-relevant entries;
    `.claude/settings.local.json` is added to `.gitignore` (it is not ignored today).

### F-040 · Owner actions for M3

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** F-023, F-028,
  F-029 · **Chapters** 07 §14
- **Acceptance**
  - One issue lists each action with the choice made for now and "Confirm or revert": `main` ruleset requiring CI
    (with admin bypass so direct pushes keep working), branch `cla-signatures`, Dependabot enabled, repository
    topics and homepage, the six release secrets still valid.
  - Closed when the owner has done or declined each.

### F-031 · Improvement plan (tracking) — **withdrawn**

- Replaced by the GitHub milestones of this roadmap. Close with a pointer to `docs/design/08-roadmap.md`.

### F-046 · not used

- Number taken by Dependabot pull request #46.

---

## M4 · Scriptable CLI

### F-009 · Each command accepts only its own options

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-001 · **Chapters** 05 §1.4, §5.2, §6.1
- **Acceptance**
  - Unknown or foreign options: `fil: unknown option <opt> for 'fil <command>'`, exit 2 (`fil list --yes`,
    `fil clean --bogus`).
  - `--home` without a value is a usage error, exit 2. `--timings` is listed in help.
  - Parser tests per command.

### F-010 · Numeric options and DIR count are validated

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-009, F-011 · **Chapters** 05 §3.1
- **Acceptance**
  - `-j` and `--top` take integers (`-j` ≥ 1, `--top` ≥ 0); anything else is a usage error, exit 2.
  - A second DIR: `more than one directory given`, exit 2.
  - `fil scan -j 0` never writes a snapshot (today it saves an empty tree).

### F-041 · `--` ends option parsing

- **Area** cli · **Owner** macos-engineer · **Priority** P3 · **Depends on** F-009 · **Chapters** 05 §1.4
- **Acceptance**
  - `fil scan -- -weird-dir` scans a directory named `-weird-dir`; test.

### F-012 · Documented, distinct exit codes

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-001, F-009 · **Chapters** 05 §7
- **Acceptance**
  - 0 success, 1 error, 2 usage error, 3 partial `clean --yes` failure; `fil clean` with no selector is a usage
    error.
  - Each command's help ends with its exit status; tests cover every code.

### F-042 · `fil clean --json`

- **Area** cli · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-009, F-012 · **Chapters** 05 §6.4
- **Acceptance**
  - Output matches the schema of chapter 05 §6.4 (`dryRun`, `items[]` with `outcome`, `argv`, `trashPath`,
    `error`, `leftOut`, `totals`) for a dry run and `--yes`; keys are only ever added.
  - Test decoding both against the schema.

### F-026 · README and help match the binary

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-009, F-010, F-012, F-042 · **Chapters**
  05 §10
- **Acceptance**
  - README lists every option of every command (incl. `--naive`, `--tolerant-hardlinks`, `--home`, `-V`,
    `--timings`) and an "Exit status" section.
  - README says only `alloc` equals `du -skx`, the headline is clone-aware; describes `NO_COLOR` as the code
    behaves; says `--porcelain` fields are only appended.
  - A test fails when an option in `--help` is missing from README.

---

## M5 · Scales

### F-043 · Benchmark harness and performance budget

- **Area** scan · **Owner** scan-tester · **Priority** P0 · **Depends on** — · **Chapters** 01 §12
- **Acceptance**
  - `scripts/bench.sh` builds a fixed generated fixture (≥ 1 M files under `/private/tmp`), runs `--full -j 8`
    3× interleaved and an incremental update after 1,000 changes, and prints medians.
  - Baseline numbers for the current `main` are recorded in chapter 01 "As built".

### F-044 · Timing laps for the full scan

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 01 §11
- **Acceptance**
  - With `FIL_TIMINGS=1`, a full scan prints laps `scan.walk`, `scan.originals`, `scan.totals`.

### F-016 · Incremental update cost follows the changes

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-043 · **Chapters** 01 §6.4; 03 §5.5, §10
- **Acceptance**
  - Registry `forget` touches only affected directories (per-directory index); `affected` is sparse.
  - `scripts/bench.sh`: on the 1 M-file fixture an update after 1,000 changes spends under 1 % of its time in steps
    that are O(N) in the tree (registry `forget` < 1 ms with 100k hard links); the rest is re-reading the changed
    folders and replaying the event history. Full scan within budget. (Was "5× faster": measured, re-reading and
    history replay are ~99 % of an update, so the registry work could not give 5×.)

### F-017 · Child lookup by name is not linear

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-043 · **Chapters** 01 §5.5; 03 §5.1, §10
- **Acceptance**
  - Directories above a child-count threshold get a lazily built name index; lookups allocate no `String`.
  - Bench: 10,000 events in a directory of 100,000 children update in under 1 s.

### F-018 · Hard-link claims are batched per directory

- **Area** scan · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-043 · **Chapters** 01 §4.4, §12
- **Acceptance**
  - At most one `HardlinkRegistry` lock per directory (chapter 01 per-directory budget).
  - Bench on a fixture with 200,000 hard links: full scan time not worse, lock count per directory ≤ 1.

### F-049 · Folders keep their identity across updates

- **Area** scan · **Owner** macos-engineer · **Priority** P3 · **Depends on** F-043 · **Chapters** 03 §5.2, §6.5; 01 §5.1,
  §12, As built (#7)
- **Why M5:** the case needs an incomplete re-read of the parent (an I/O error mid-directory) and a same-named
  folder recreated in the same window, and the parent is already flagged incomplete, so the number is not shown as
  exact. The fix costs 8 bytes per folder (`DirNode` stride 96 → 104), which M5 measures with F-043, and touches
  the update child diff that F-016 and F-017 also change. The snapshot section is optional, so it needs no format
  change in v0.2.0.
- **Acceptance**
  - `DirNode.fileID` holds the directory's `ATTR_CMN_FILEID` (root: `st_ino`); `MemoryLayout<DirNode>.stride == 104`
    and chapter 01 §12 says so.
  - In an update, a known child whose stored non-zero `fileID` differs from its listing, or from the `lstat` of an
    unlisted child after an incomplete re-read, is killed and walked as new (chapter 03 §5.2).
  - Test (`Incremental.applyTracked` with one event on `P`, re-read of `P` made incomplete by the `DirFaults` hook,
    `bulk` `EIO`): after `P/C` is deleted and recreated with other contents, `C`'s total equals `du -skx P/C` × 1024
    and `P` stays incomplete. The same test fails before the change.
  - Snapshot section tag 7 (not must-understand): round trip keeps every `fileID`; a format-6 file without it loads
    with `fileID = 0` and updates as before; a count other than the node count is `corrupt`.
  - `scripts/bench.sh`: full scan and update within the chapter 01 §12 budget.

### F-051 · An update never misses changes fseventsd has not logged yet

- **Area** scan · **Owner** macos-engineer · **Priority** P1 · **Depends on** — · **Chapters** 03 §1, §4.2, §7.1,
  §11
- **Why M5:** M1 is closed, and M5 is the open milestone that owns the update path and the bench under load that
  shows the bug. Seen once in 7 updates at load average 9–20; it breaks the pillar on stale sizes, hence P1.
- **Acceptance**
  - `fetch` makes the pre-marker (`<barrierDir>/pre/marker`) before `FSEventStreamCreate` and accepts the barrier
    only after the pre-marker's event; otherwise it returns `UpdateFailure.historyGap`, described as
    `history gap (pre-marker event not delivered)` (chapter 03 §4.2, §7.1).
  - Test with the debug-only `HistoryFaults.dropThroughPreMarker` (drops every event up to and including the
    pre-marker's): snapshot, add files to an existing folder, update → `historyGap`. With the pre-marker requirement
    removed locally (not committed), the same test fails: the update succeeds and its file count differs from
    `--full`.
  - `swift test --filter ScanCoreTests` passes (no fault: the pre-marker never fails an update).
  - Under load (`yes >/dev/null`, 2 per core) with `FSEVENTS_WAIT=0` in `scripts/bench.sh` (local edit, not
    committed), 10 runs of `scripts/bench.sh --reuse <dir>` give 30 `update N:` lines (each compared with
    `--full`): none says `DIFFERS`. `FELL-BACK` (a reported full scan, `historyGap` in `fil scan -v`) is allowed
    and its count is reported.

---

## M6 · Map

### F-019 · Map layout uses clone-aware sizes

- **Area** map · **Owner** macos-engineer · **Priority** P1 · **Depends on** — · **Chapters** 06 §8
- **Acceptance**
  - `MapSource` has `totalCloneAware`/`ownCloneAware`; `MapSizeMode` (default `.cloneAware`) picks the size;
    `MapLayout.seconds` is removed.
  - Layout tests of chapter 06 §8.4 pass, including a clone family counted once.

---

## M7 · Finishing touches

### F-027 · Shell completions and a man page

- **Area** cli · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-012, F-026 · **Chapters** 05 §8
- **Acceptance**
  - `fil completion zsh|bash|fish` prints a completion script covering every command and option; `man/fil.1`
    exists and `man ./man/fil.1` renders.
  - A test fails when a command or option is missing from the completions.

### F-045 · Completions and man page ship in the tarball and cask

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-027, F-024 · **Chapters** 07 §11.3,
  §13.5
- **Acceptance**
  - The release tarball contains `completions/_fil`, `completions/fil.bash`, `completions/fil.fish` and
    `man/fil.1`; the cask template installs them with `zsh_completion`, `bash_completion`, `fish_completion`,
    `manpage`.
  - A `workflow_dispatch` artifact shows the files; `brew audit` passes.

### F-050 · The concurrent tool query test uses tools that really hang

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 04 §5.1, §5.3, §11
- **Why M7:** M2, where the test was written (#21), is closed. The test passes today and `fil` behaves correctly;
  only the proof is missing, so nothing user-facing waits for it. M5 is about scan speed against the F-043 budget,
  which this test is not part of; M7 holds the remaining polish.
- **Acceptance**
  - `grep -n '"/bin/sleep"' Tests/CleanCoreTests/ToolTests.swift` finds nothing; the test writes a fixture script
    (`exec /bin/sleep 60`, mode 755) that `locate` returns for every tool.
  - The test checks that all seven cache tools have a note ending `timed out after 1 s; using the default
    location`, that elapsed ≥ 1 s, and that elapsed < 3.5 s (half of 7 queries × 1 s in a row).
  - `swift test --filter CleanCoreTests.TimeoutTests` passes five times in a row.
  - With `CacheTools.discover` changed locally to await each query in turn (not committed), the test fails.

---

## M8 · App

Spec: [09-app.md](09-app.md). F-052 is not used (Dependabot pull request #52).

### F-052 · not used

- Number taken by Dependabot pull request #52.

### F-053 · App target, scan flow and Disk Map

- **Area** app · **Owner** macos-engineer · **Priority** P0 · **Depends on** — · **Chapters** 09 §2.1, §3–§7, §16.2
- **Acceptance**
  - `Package.swift` has `defaultLocalization: "en"`, the `AppCore` library target (no product), the `FilApp`
    executable target and product with `resources: [.process("Resources")]`, and `AppCoreTests`, as in 09 §2.1.
    `grep -rn "import SwiftUI\|import AppKit" Sources/AppCore` finds nothing.
  - `swift build -c release` builds `.build/release/FilApp` and `.build/release/Fil_FilApp.bundle`; `swift format lint
    --strict --recursive Sources Tests` passes.
  - `ScanSession` follows 09 §5.1 (load, uncertain-bytes check, update, full scan with `ScanProgress`, `advance` or
    `save`); `TreeView` conforms to `MapSource` with the child index of 09 §7.1; no view reads a `DiskTree`
    (`grep -rn "DiskTree" Sources/FilApp` finds nothing).
  - `swift test --filter AppCoreTests` passes with tests 1–7 of 09 §16.2; test 5 fails if the view shown during the
    full scan is taken from the tree after the failed update.
  - By hand on an ad-hoc `dist/Fil.app` (F-056) or `swift run FilApp`: Home opens; a second launch shows
    "Results from HH:mm · updating…" then current numbers; the Home total equals
    `fil scan ~ --porcelain`'s `cloneaware`; Macintosh HD scans `/`; Choose Folder works; double-click zooms,
    breadcrumb and ⌘↑ zoom out, the list follows the map, the hover bar shows path, size, share and files, the size
    picker switches between `cloneaware` and `alloc`, Reveal in Finder selects the folder.

### F-054 · Cleanup tab and Move to Trash from the map

- **Area** app · **Owner** macos-engineer · **Priority** P0 · **Depends on** F-053 · **Chapters** 09 §8, §9, §16.2
- **Acceptance**
  - Removal in `Sources/AppCore` and `Sources/FilApp` goes only through `Cleanup.execute` or
    `Cleanup.executeReporting`: `grep -rn "removeItem\|trashItem\|recycle\|unlink" Sources/AppCore Sources/FilApp`
    finds nothing.
  - `TrashGuard` refuses exactly the folders of 09 §8.2 with the reasons given there; map candidates use
    `ruleId: "map"` and the node's `fileID`, and `fileID == 0` is refused.
  - The Cleanup tab groups candidates by safety, then by rule; checkboxes use `CleanupSelection`; the confirmation
    sheet lists Trash items and permanent command items separately with the bytes and the permanent warning of
    09 §9.3; Stop cancels the task.
  - After any removal the removed nodes are drawn as removed until the session's update publishes a new view, then
    `Cleanup.scan` runs again (09 §9.5).
  - `swift test --filter AppCoreTests` passes with tests 8–11 of 09 §16.2; none touches the real Trash or home
    (`TestSupport` fixtures and a test `Trasher`).
  - By hand: move a scratch folder under `~/fil-test` to the Trash from the map; it shows "Moved to Trash", then
    disappears from its parent and appears under `~/.Trash`; Move to Trash is disabled with a reason on `~/Library`,
    `~/Library/Caches`, `/Applications` and the shown folder; a `safe` cleanup candidate is cleaned and drops out of
    the list.

### F-055 · Full Disk Access banner, light mode and Turkish

- **Area** app · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-053 · **Chapters** 09 §2.2, §10–§12,
  §16.2, §16.3; 05 §4.3
- **Acceptance**
  - `UnreadableKind`, `Permissions.classify`, `Permissions.unreadable(in:home:)` and `FullDiskAccess` (with
    `settingsURL`) are public in `Sources/ScanCore/Access.swift`; `Sources/fil/Permissions.swift` keeps only
    `warningLines`, `ResponsibleApp` and `doctor`; `fil doctor` and the `fil scan` warning block print the same text
    as before (`swift test --filter FilTests` passes).
  - `ScanOptions.workerQoS` defaults to `.userInitiated` and `ParallelScan` threads use it; the ScanCore test of
    09 §16.3 passes; `scripts/bench.sh` full scan stays within the chapter 01 §12 budget.
  - The banner of 09 §10 shows while `FullDiskAccess.probe()` is `denied`, its button opens the Full Disk Access
    pane, and it goes away after access is granted and Fil is reopened.
  - Light mode sets and restores the process I/O policy around each scan and update (test 12 of 09 §16.2).
  - `Localizable.xcstrings` has a translated `tr` unit for every key (test 13 of 09 §16.2); with
    `-AppleLanguages '(tr)'` the built app shows Turkish menus, tabs, banners and sheets.

### F-056 · App bundle, icon and build script

- **Area** ops · **Owner** release-engineer · **Priority** P0 · **Depends on** F-053 · **Chapters** 09 §13, §14.4
- **Acceptance**
  - `scripts/build-app.sh` assembles `dist/Fil.app` as in 09 §13.1 from `packaging/app/Info.plist.in` and
    `packaging/app/tr.lproj/InfoPlist.strings`; `plutil -lint dist/Fil.app/Contents/Info.plist` passes and
    `CFBundleIdentifier` is `com.productdevbook.fil`.
  - `Fil.icns` is rendered from `branding/fil-icon.svg` with `sips` and `iconutil` (09 §13.3); no generated image is
    committed (`git ls-files | grep -E '\.icns$|iconset'` finds nothing).
  - `dist/Fil.app/Contents/Helpers/fil --version` prints `fil <version of Sources/fil/main.swift>` and
    `CFBundleShortVersionString` is the same version.
  - Without an identity the script signs ad hoc; `codesign --verify --strict dist/Fil.app` passes;
    `dist/Fil.app/Contents/MacOS/Fil -AppleLanguages '(tr)'` starts.
  - `ci.yml` runs the script and the checks of 09 §14.4 on every push; a CI run is green.

### F-057 · The release and the cask ship the app with the CLI

- **Area** ops · **Owner** release-engineer · **Priority** P0 · **Depends on** F-054, F-055, F-056 · **Chapters**
  09 §2.2 (3), §14.1–§14.3; 07 §11, §12
- **Acceptance**
  - `scripts/release.sh` follows 09 §14.1: the CLI signed as `com.productdevbook.fil.cli`, the app signed with the
    hardened runtime and a timestamp, one notarization of the app, the app stapled, `stapler validate` and
    `spctl --assess --type execute` pass, the Gatekeeper wait for the CLI, `fil-X.Y.Z-arm64.tar.gz` and
    `Fil-X.Y.Z-arm64.zip`, each with a `.sha256` that `shasum -c` accepts from `dist/`.
  - `release.yml` builds, publishes and taps as in 09 §14.2; a `workflow_dispatch` run uploads both archives as the
    artifact and publishes nothing; a recovery run with `tap_version` below 0.4.0 fails with the message of 09 §14.2.
  - `packaging/homebrew/fil.rb.in` is the template of 09 §14.3; `brew audit --cask --strict --online` passes and the
    smoke test of 09 §14.2 passes in the `tap` job.
  - Chapter 07 gets an As built entry for these changes.

### F-058 · README, sponsor button and CLAUDE.md for the app

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-057 · **Chapters** 09 §15
- **Acceptance**
  - `README.md` has the changes of 09 §15 (screenshot placeholder comment, `## App`, install and build text, layout,
    sponsor line); `swift test --filter ReadmeParityTests` passes.
  - `.github/FUNDING.yml` is `github: [productdevbook]`.
  - `CLAUDE.md` lists `Sources/AppCore` and `Sources/FilApp` and milestones M1–M8; `CHANGELOG.md` `[Unreleased]`
    mentions the app.

### F-059 · Owner decisions and actions for M8

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** — · **Chapters**
  09 §17, §18
- **Acceptance**
  - One issue lists decisions D1–D12 of 09 §17 and the open questions of 09 §18, each with the choice made for now
    and "Confirm or revert"; owner actions: create the `area:app` label, enable GitHub Sponsors for
    `productdevbook`, add `docs/images/fil-app.png` and replace the README comment with it after the first build,
    hand-check the first v0.4.0 install (`brew install --cask productdevbook/tap/fil`, open Fil.app, `fil --version`).
  - Closed when the owner has confirmed, reverted or done each; a reverted decision changes chapter 09 first.

## M9 · Space back

Spec: [10-space-back.md](10-space-back.md). F-060 is not used (#60 is the M8 pull request).

### F-060 · not used

- Number taken by pull request #60 (M8, Fil.app).

### F-061 · ScanCore: stop a running scan or update (cancel token)

- **Area** scan · **Owner** macos-engineer (opus: concurrency) · **Priority** P0 · **Depends on** — · **Chapters**
  01 §4.5, §12, §13; 03 §7.1, §7.3, §11; 10 §2.2
- **Acceptance**
  - `public final class CancelToken: Sendable` (`cancel()`, `isCancelled`) in ScanCore;
    `Scanner.scan(_:options:progress:cancel:)` and `Incremental.update(_:options:cancel:)` take `CancelToken? = nil`;
    `UpdateFailure.cancelled` with description `cancelled`. Check points exactly those of 01 §4.5 and 03 §7.3; no
    other caller changes behaviour when no token is passed (`swift test` passes unchanged).
  - A cancelled scan throws `CancellationError`; a cancelled update returns `.failure(.cancelled)`; in
    `Incremental.apply` no `DirOutcome` is applied after `readDirectories` returned with the token set (code review
    of the diff checks it).
  - `swift test --filter ScanCoreTests` passes with the tests of 01 §13 and 03 §11 for F-061: token set before the
    call; `cancelAfterDirs` with 1 and 8 workers (`progress.dirs` ≤ N + workers); `cancelOnHistoryWait` with
    `dropHistoryDone` ends in under 2 s and leaves no `Fil-fsevents.*` folder; cancel during re-reads and during a
    subtree walk; the snapshot file is byte-for-byte unchanged afterwards and a fresh update of it equals `--full`.
  - `scripts/bench.sh` (scan-tester): full scan within the 01 §12 budget, no token passed.
  - Reviewed in a fresh context with `/code-review` before commit (CLAUDE.md: concurrency).

### F-062 · `fil`: Ctrl-C stops a scan cleanly, exit status 130

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-061 · **Chapters** 05 §1.5, §2.2,
  §3.2, §6.5, §7; 10 §2.3
- **Acceptance**
  - `fil scan`, `fil list` and the scan phase of `fil clean` handle SIGINT as in 05 §1.5: stderr
    `fil: interrupted; no snapshot was saved`, nothing on stdout, exit 130; a second Ctrl-C ends the process at once.
  - `Tests/FilTests` runs the built binary with `FIL_TEST_FAULTS='sigint-after 20'` on a fixture of at least 500
    folders for `scan`, `scan --porcelain`, `list --json --home <fixture>` and `clean <rule> --home <fixture>`: exit
    130, the stderr line, empty stdout; with no snapshot before, `FIL_SNAPSHOT_DIR` stays empty; with one before, its
    bytes are unchanged.
  - Main help, `scan`, `list` and `clean` help, README "Exit status" and `man/fil.1` list 130 (05 §2.2, §3.2, §6.5);
    `swift test --filter FilTests` passes (`ReadmeParityTests`, `CompletionTests`).
  - By hand: `fil scan / --full`, Ctrl-C after 2 s: prompt back within 1 s, no spinner left on the line, `echo $?`
    prints 130.

### F-063 · App: Stop button for a running scan or update

- **Area** app · **Owner** macos-engineer (opus: concurrency) · **Priority** P0 · **Depends on** F-061 ·
  **Chapters** 10 §2.4, §2.5, §6, §7; 09 §5.4
- **Acceptance**
  - The threading contract of 10 §2.5: one `CancelToken` per job, `AppModel.stop()` cancels without awaiting a
    session, `ScanEngine.update` and `scan` take the token, a cancelled update or scan publishes `.stopped` with the
    views of the table in 10 §2.4 and never runs a full scan or a save afterwards.
  - `swift test --filter AppCoreTests` passes with the F-063 tests of 10 §7 (first scan, update, Rescan, update after
    a removal, Refresh after Stop, light mode restored, `StatusLine` texts, one `SystemEngine` run).
  - `Localizable.xcstrings` has `tr` for every new string (test 13 of 09 §16.2 passes).
  - Reviewed in a fresh context with `/code-review` before commit.
  - By hand on `dist/Fil.app`: Macintosh HD, Stop (and ⌘.) during the scan: "Stopping…", then within 1 s the empty
    state "The scan was stopped. Nothing was saved."; Home with a snapshot, Stop during "updating…": the map stays
    with "Results from HH:mm · stopped" and Move to Trash is disabled; Refresh then works normally.

### F-064 · App: free space, Trash size and what moved to the Trash

- **Area** app · **Owner** macos-engineer · **Priority** P0 · **Depends on** F-063 · **Chapters** 10 §3, §4, §6, §7
- **Acceptance**
  - `VolumeSpace`, `TrashLocations`, `TrashMeasure`/`TrashSize` and `RemovalRun.summary` in AppCore as in 10 §3–§4;
    `grep -nE "FileManager|enumerator" Sources/AppCore/Trash*.swift` finds nothing (ScanCore measures).
  - The status bar shows free space and the Trash item with the texts of 10 §4.3, refreshed at the moments of 10 §3;
    a Trash measurement never starts while a scan or update runs.
  - The run sheet shows the summary of 10 §4.4 when a run is finished.
  - `swift test --filter AppCoreTests` passes with the F-064 tests of 10 §7; no test reads the real home or Trash
    (`grep -rn '\.Trash' Tests/AppCoreTests` shows only fixture paths); `tr` for every new string.
  - By hand: the free space matches Finder's "Get Info" of the volume (same rounding); move a 1 GB scratch folder
    under `~/fil-test` to the Trash: the sheet says "Moved 1 GB to the Trash (1 item). The space comes back when the
    Trash is emptied.", the Trash item grows by 1 GB, the free space does not change.

### F-065 · Bundle: Apple Events usage text and entitlement

- **Area** ops · **Owner** release-engineer · **Priority** P0 · **Depends on** — · **Chapters** 10 §5.4; 09 §13.2,
  §13.5
- **Acceptance**
  - `plutil -extract NSAppleEventsUsageDescription raw dist/Fil.app/Contents/Info.plist` prints the text of 10 §5.4;
    `dist/Fil.app/Contents/Resources/tr.lproj/InfoPlist.strings` has its Turkish translation.
  - `packaging/app/Fil.entitlements` holds only `com.apple.security.automation.apple-events` = true;
    `codesign -d --entitlements - dist/Fil.app` lists it; `codesign -d --entitlements - dist/Fil.app/Contents/Helpers/fil`
    lists none.
  - `scripts/build-app.sh` signs the app with it, ad hoc and with an identity; `codesign --verify --strict
    dist/Fil.app` passes; the CI app step of 09 §14.4 is green.

### F-066 · App: Empty Trash through Finder

- **Area** app · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-064, F-065 · **Chapters** 10 §5, §7
- **Acceptance**
  - The flow of 10 §5.2 (button places, Fil's confirmation, permission check, `fndr`/`empt` event with
    `kAEWaitReply`/`kNoTimeOut` off the main actor, emptying state, measure, refresh and update after the reply) and
    the denied alert of 10 §5.3, behind the `TrashEmptier` seam.
  - `grep -rnE "removeItem|unlink|removefile|rmdir" Sources/AppCore Sources/FilApp` finds nothing.
  - `swift test --filter AppCoreTests` passes with the F-066 tests of 10 §7 (fake `TrashEmptier`); `tr` for every new
    string.
  - By hand on `dist/Fil.app` (after `tccutil reset AppleEvents com.productdevbook.fil`): Empty Trash… shows Fil's
    sheet, then macOS's Automation prompt with Fil's text; Allow: Finder empties, the free space rises while it
    works, the Trash item reads "Trash empty", the map no longer shows the emptied folders. Reset again, Don't Allow:
    the denied alert; Open System Settings opens the Automation pane. As built in chapter 10 records whether Finder's
    reply came after emptying or at once.

### F-067 · README, CHANGELOG and CLAUDE.md for M9

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-062, F-063, F-066 · **Chapters**
  10; 05 §7
- **Acceptance**
  - `README.md` `## App` mentions Stop, free space, the Trash size and Empty Trash through Finder (Fil never removes
    files itself; Finder does, after a confirmation); `## Usage` Ctrl-C and exit status 130; `swift test --filter
    ReadmeParityTests` passes.
  - `CLAUDE.md`: the line "A scan cannot be cancelled …" becomes "A scan or update stops through a `CancelToken`
    (chapter 01 §4.5); a stopped run is never saved or shown as current."; the app rules add "Emptying the Trash is
    Finder's, asked by an Apple Event after a confirmation (10 §5)"; milestones M1–M9; `docs/design/10-space-back.md`
    named with the specs. `grep -n "cannot be cancelled" CLAUDE.md` finds nothing.
  - `CHANGELOG.md` `[Unreleased]` lists the M9 additions.

### F-068 · Owner decisions for M9

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** — · **Chapters**
  10 §9, §10
- **Acceptance**
  - One issue lists decisions D13–D21 of 10 §9 (D16 with its alternative) and the open questions of 10 §10, each
    with the choice made for now and "Confirm or revert".
  - Closed when the owner has confirmed or reverted each; a reverted decision changes chapter 10 first.

## M10 · More space

Spec: [04 §12](04-cleanup.md#12-m10--more-space-finding-reclaimable-data-generically). F-069 is not used (#69 is the
M9 pull request). Owner decision: virtual machines and emulators are left alone (04 D22).

### F-069 · not used

- Number taken by pull request #69 (M9, Space back).

### F-070 · ScanCore: folder facts (marker files, newest modification time)

- **Area** scan · **Owner** macos-engineer (opus: engine, snapshot) · **Priority** P0 · **Depends on** — ·
  **Chapters** 04 §12.1; 01 §3.2, §3.4, §5.1, §12; 03 §5.2, §6.5
- **Acceptance**
  - `DirMarker` (`OptionSet`, the 18 names of 04 §12.1), `DirNode.markers: UInt32` and `newestModified: UInt32`;
    `MemoryLayout<DirNode>.stride == 112`; `ATTR_CMN_MODTIME`, `ATTR_CMN_ACCTIME`, `ATTR_CMN_ADDEDTIME` in the request
    of 01 §3.2 (`ACCTIME`/`ADDEDTIME` parsed and passed on for F-071).
  - Full scan, shallow re-read and rescan set both fields; snapshot mode bit 2 and section tag 8 (must-understand) as
    in 03 §6.5; a pre-M10 snapshot is rejected and rebuilt by one full scan.
  - `swift test --filter ScanCoreTests` passes with the F-070 test of 04 §12.13 (bits, `newestModified` set with
    `utimes`, update equals full scan, snapshot round-trip); sizes unchanged (`scripts/verify.sh` passes).
  - `scripts/bench.sh` (scan-tester): `--full` within the 01 §12 budget; the result and the before/after median go in
    01 "As built". Over budget: drop `ACCTIME` (04 D24) and measure again.
  - Reviewed in a fresh context with `/code-review` before commit (engine hot path).

### F-071 · ScanCore: large-file table

- **Area** scan · **Owner** macos-engineer (opus: engine, snapshot) · **Priority** P1 · **Depends on** F-070 ·
  **Chapters** 04 §12.1; 01 §3.4, §5.2; 03 §5.2, §6.5
- **Acceptance**
  - `LargeFile`, `DiskTree.largeFiles`, `ScanOptions.largeFileMin` (default 50 MiB) as in 01 §5.2; records replaced on
    re-read, dropped and remapped by `compact`; mode bit 3 and section tag 9 as in 03 §6.5.
  - `swift test --filter ScanCoreTests` passes with the F-071 test of 04 §12.13 (49/51 MiB, times, hard link,
    clone, update after delete, round-trip).
  - `scripts/bench.sh`: within budget; peak memory on the bench tree reported in 01 "As built".
  - Reviewed with `/code-review` before commit.

### F-072 · CleanCore: file candidates, in-use check, excluded subtrees

- **Area** clean · **Owner** macos-engineer (opus: removal safety) · **Priority** P0 · **Depends on** — ·
  **Chapters** 04 §12.2, §7.2
- **Acceptance**
  - `Candidate.isFile`, `RuleContext.makeFile`, the file branch of the re-check (§7.2 step 4: `S_IFREG`,
    `st_nlink == 1`), `RuleContext.isInUse` (`proc_listpidspath`, seam), `Rules.excludedSubtrees` and
    `excludedPackageSuffixes`, `CandidateNote.appData(app:)` with its `CandidateText` case and `tr` string.
  - `swift test` passes with the F-072 tests of 04 §12.13; no existing rule's candidates change (the existing
    CleanCore tests pass unchanged).
  - Reviewed with `/code-review` before commit (changes the Trash re-check).

### F-073 · CleanCore: `app-data-caches` in the home folder (Chromium, containers, Crashpad)

- **Area** clean · **Owner** macos-engineer · **Priority** P0 · **Depends on** F-072 · **Chapters** 04 §12.3
- **Acceptance**
  - Rule `app-data-caches` after `app-caches` with locations A–D of 04 §12.3, per-owner 50 MiB threshold, in-use and
    running checks, safety per row; `rule.app-data-caches.title`/`.explanation` with `tr`.
  - `swift test` passes with the A–D tests of 04 §12.13 (`CatalogTests`, `CompletionTests` included).
  - By hand on the owner's Mac (orchestrator):
    `fil list --json | jq '[.candidates[] | select(.rule=="app-data-caches")] | length'` is > 0; no listed path contains
    `Local Storage`, `IndexedDB`, `Cookies` or `com.utmapp.UTM`; a browser that is running has no item.

### F-074 · CleanCore: `app-data-caches` in the per-user cache folder (Metal shader caches)

- **Area** clean · **Owner** macos-engineer (opus: first Trash move outside home) · **Priority** P1 · **Depends on**
  F-073 · **Chapters** 04 §12.3 (E), §12.4, §7.2
- **Acceptance**
  - `Cleanup.userCacheDirectory()`, `ToolEnvironment.userCacheRoot`, `ToolQueries.userCaches` (measures with
    `Scanner.scan`), location E, ids `app-data-caches:C/<…>`, the second re-check root in `execute`/`executeReporting`.
  - `swift test` passes with the E tests of 04 §12.13; `grep -rn "var/folders" Tests` shows only fixture paths.
  - By hand (orchestrator): with Blender not running, `fil list` shows
    `C/org.blenderfoundation.blender/com.apple.gpuarchiver` (about 29 GB) as `safe`; `fil clean <its id> --yes` moves
    it to `~/.Trash`; Blender starts and renders afterwards.
  - Reviewed with `/code-review` before commit.

### F-075 · CleanCore: `project-artifacts` by ecosystem, git-tracked folders out, stale projects first

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-070, F-072 · **Chapters** 04 §12.6
- **Acceptance**
  - The ecosystem table of 04 §12.6 from `DirMarker` bits (no `lstat` of manifests), excluded subtrees, the git query
    (batches, environment, timeout, fail-safe line), `daysSinceChange` in one reverse pass, stalest-first order in
    `Cleanup.scan`; the note text `<kind>, project untouched <n> days` in CLI and `CandidateText` (`tr`).
  - `swift test` passes with the F-075 tests of 04 §12.13 (fake runner for git).
  - `fil list --timings` on the owner's home: `project-artifacts` under 2 s (git queries included).

### F-076 · CleanCore: `tagged-caches` (CACHEDIR.TAG)

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-070, F-072 · **Chapters** 04 §12.5
- **Acceptance**
  - Rule `tagged-caches` after `project-artifacts`: marker bit, 43-byte signature read, top-most, outside `Library`
    and excluded subtrees, in-use skip, `review`; catalog strings with `tr`.
  - `swift test` passes with the F-076 tests of 04 §12.13.

### F-077 · CleanCore: `old-installers` and `large-old-files`

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-071, F-072 · **Chapters** 04 §12.7
- **Acceptance**
  - Both rules from `tree.largeFiles` with file candidates, the filters and limits of 04 §12.7, notes
    `installer(daysSinceAdded:)` and `largeOld(daysUntouched:)` with `CandidateText` cases and `tr`; both `review`.
  - `swift test` passes with the F-077 tests of 04 §12.13; `CleanupSelection` never preselects them (review).
  - By hand: `fil clean large-old-files` (dry run) lists only files, none under `~/Library`, a hidden folder or a VM.

### F-078 · CleanCore: `android-system-images`

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 04 §12.8
- **Acceptance**
  - Rule after `xcode-archives` as in 04 §12.8 (image detection, `image.sysdir.<n>` from every AVD config, fail-safe),
    note `androidSystemImage(name:)` with `CandidateText` and `tr`; nothing inside `~/.android` is ever a candidate.
  - `swift test` passes with the F-078 tests of 04 §12.13.
  - By hand: `fil list` on the owner's Mac shows `system-images/android-37.0/android-wear-signed/arm64-v8a` and not
    `google_apis_playstore` (used by 8 AVDs).

### F-079 · CleanCore: old SwiftUI drag copies are safe; device-specific runtime names

- **Area** clean · **Owner** macos-engineer · **Priority** P3 · **Depends on** — · **Chapters** 04 §12.9
- **Acceptance**
  - `app-caches`: `com.apple.SwiftUI.Drag-*` older than 24 h → `safe`, no note; `SimRuntime.displayName` with the
    variant; `slug` unchanged.
  - `swift test` passes with the F-079 tests of 04 §12.13.

F-080 (duplicate large files) moved to M12, below; it keeps its number.

### F-081 · README, CHANGELOG and CLAUDE.md for M10

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-073–F-078 · **Chapters** 04 §12
- **Acceptance**
  - `README.md` "Safety model" and `## App`: the new rules in one line each (caches inside app data, folders marked as
    caches, old installers, large and old files, unused Android system images); the per-user cache folder is the only
    place outside home Fil moves items from; virtual machines and emulators are never touched.
    `swift test --filter ReadmeParityTests` passes.
  - `CLAUDE.md`: milestones M1–M10; "Deleting user files means moving them to the Trash" unchanged.
  - `CHANGELOG.md` `[Unreleased]` lists the M10 additions and the one-time full scan (snapshot mode bits).

### F-082 · Owner decisions for M10

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** — · **Chapters**
  04 §12.14
- **Acceptance**
  - One issue lists D22–D36 and the open questions of 04 §12.14, each with the choice made for now and "Confirm or
    revert"; it says that virtual machines and emulators are excluded by owner decision.
  - Closed when the owner has confirmed or reverted each; a reverted decision changes 04 §12 first.

### F-083 · CleanCore: project groups, size-and-staleness ranking, tool homes out of `project-artifacts`

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-075 · **Chapters** 04 §3.3, §3.4,
  §6.7.1, §8.1, §12.6.1–§12.6.4, §12.12, §12.13, §12.15; 05 §5.2–§5.4, §6.1–§6.4; 09 §9.2
- Why: on the owner's home `fil list` shows 904 `project-artifacts` items (825 per-module Gradle `build` folders of
  2–65 MB), 1–3 MB items first, npx's cache and `~/.config` tool environments as projects.
- **Acceptance**
  - `ArtifactKind` from `Rules.artifactKind`; `Candidate.group: CandidateGroup?`; groups by root (Gradle settings
    folder, else repository unless it is home, else the project) and kind, at least 2 members; group id
    `project-artifacts:<root>#<kind>`; member ids unchanged; `daysSinceChange` of the root from the same reverse pass.
  - Ranking of 04 §12.6.4 in `Cleanup.orderForListing` (buckets 90 / 30 days, then bytes, members adjacent).
  - Tool homes (top-level hidden folders, `Rules.toolHomes`) never give a `project-artifacts` candidate; the
    `~/.gradle` special case is gone; `pkg-caches` reports `<npm cache>/_npx` as one `review` item.
  - `Cleanup.resolve` accepts group ids; `fil list` prints one line per group, `--expand` the members; `--json` adds
    `candidates[].group` and `groups`; `clean` prints one line per group; app: `CleanupGroup.rows`, a collapsed
    group row with tri-state checkbox, `%@ · %@ · %lld folders` in the String Catalog with `tr`.
  - `swift test` passes, with the F-083 tests of 04 §12.13; `CatalogTests` and `CompletionTests` pass.
  - On the owner's home (orchestrator), with `fil list --json > /tmp/l.json`:
    `jq --arg h "$HOME/." '[.candidates[]|select(.rule=="project-artifacts" and (.path|startswith($h)))]|length' /tmp/l.json`
    prints `0`; `jq '[.candidates[]|select(.id=="pkg-caches:.npm/_npx")]|length' /tmp/l.json` prints `1`;
    `fil list --no-color | grep -c 'id project-artifacts:'` is under 60;
    `jq '(.candidates|map(select(.rule=="project-artifacts"))|.[0]) as $c | if $c.group then (.groups[]|select(.id==$c.group).bytes) else $c.bytes end >= 104857600' /tmp/l.json`
    prints `true`; `fil clean <a group id>` (dry run) lists all its members, and after `--yes` the group root still
    exists (`test -d`).

---

## M11 · Rule packs

Spec: [11-rule-packs.md](11-rule-packs.md). Not used: F-084 (pull request #84).

### F-085 · CleanCore: rule pack format, loader, validation and run-time checks

- **Area** clean · **Owner** macos-engineer (`model: opus`, `/code-review` before commit: it decides what may be moved
  to the Trash) · **Priority** P0 · **Depends on** — (M10 merged or stacked) · **Chapters** 11 §2–§6, §8, §11
- **Acceptance**
  - `RulePack`, `PackEntry`, `PackKind` (12 kinds, floors of 11 §2.6), `PackSource`; `Candidate.pack: PackSource?`
    (init default nil); `PackValidator` with every error and warning of 11 §8.2 (examples checked on a temporary
    fixture), each finding with its JSON path.
  - Patterns of 11 §3 on the scan tree only; `Rules.packExcludedSubtrees`, denied names, `Rules.builtinClaims`;
    exclusions both ways at lint and run time, git check by tree, checks of 11 §4.4 in that order; `keepNewest`.
  - Build-tool plugin `RulePacksPlugin` + `RulePackEmbed` (or the fallback of 11 §5.2, recorded in "As built");
    `RulePacks.bundled`; `Rules.all` in the order of 11 §6; a pack is one `Rule` with its id.
  - `rules/packs/discord.json` (the example of 11 §2.2, verified) is the first bundled pack.
  - `swift test` passes with the `RulePackTests` of 11 §11 (`CatalogTests`, `CompletionTests` included).
  - `swift build -c release && .build/release/fil list --home <fixture> --json | jq '[.candidates[]|select(.rule=="discord")]|length'`
    on a fixture with Discord's layout prints `2` (after F-086 adds the JSON key, also `.pack.id == "discord"`).
  - On the owner's home (orchestrator): `fil list --timings` with and without packs differ by under 50 ms.

### F-086 · CLI: `fil rules list|lint|test|schema`, pack attribution in `list` and `clean`

- **Area** cli · **Owner** macos-engineer · **Priority** P0 · **Depends on** F-085 · **Chapters** 11 §7; 05 §5, §6,
  §8
- **Acceptance**
  - `fil rules list [--long] [--json]`, `fil rules lint <file>...` (exit 0/1/2, line format of 11 §7.2),
    `fil rules test <file> [--home DIR] [--json]` (candidates and not-listed reasons, never moves anything),
    `fil rules schema` (bytes equal `rules/rule-pack.schema.json`).
  - `fil list` header line `… <pack id> · rule pack by @<maintainers>`, entry title as the note; `--json` adds
    `candidates[].pack` (`null` for built-in rules); `fil clean <pack>/<entry>` selects that entry.
  - Help text, zsh/bash/fish completions and the man page list `rules` and its subcommands.
  - `swift test` passes with the CLI cases of 11 §11;
    `.build/release/fil rules lint rules/packs/*.json; echo $?` prints `0`;
    `.build/release/fil list --json | jq '[.candidates[]|select(has("pack")|not)]|length'` prints `0`.

### F-087 · App: rule pack groups with attribution, kind labels in English and Turkish

- **Area** app · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085 · **Chapters** 11 §10; 09 §9, §12
- **Acceptance**
  - Pack groups show the pack name, the caption `Rule pack by %@` (tr `%@ tarafından kural paketi`) and the localized
    summary; rows show the localized entry title and the kind label; hover help "Rule by <pack>".
  - `pack.kind.<kind>` for all 12 kinds with `tr` in `Localizable.xcstrings`; `CatalogTests` changed as in 11 §10.
  - `swift test` passes; `scripts/build-app.sh` builds; by hand (orchestrator): with the app in Turkish, the Discord
    group shows Turkish text.

### F-088 · Contributor kit: JSON Schema, `rules/README.md`, CONTRIBUTING section

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085 · **Chapters** 11 §9.1, §9.3,
  §9.6
- **Acceptance**
  - `rules/rule-pack.schema.json` (draft 2020-12, `additionalProperties: false`); a test checks its enums against the
    Swift enums; `discord.json` points to it with `$schema`.
  - `rules/README.md` covers the points of 11 §9.1 with the example, the kinds table and the never-accepted list (D49).
  - `CONTRIBUTING.md` section "Rule packs" (11 §9.6); `grep -c 'rules/README.md' CONTRIBUTING.md README.md` finds it in
    both.

### F-089 · CI lint job, rule pack PR template, request issue template

- **Area** ops · **Owner** release-engineer · **Priority** P1 · **Depends on** F-086 · **Chapters** 11 §9.2, §9.4
- **Acceptance**
  - `.github/workflows/ci.yml` runs `.build/release/fil rules lint rules/packs/*.json` after the release build;
    a pull request with a pack that fails lint fails CI (checked once with a throw-away branch).
  - `.github/PULL_REQUEST_TEMPLATE/rule-pack.md` with the points of 11 §9.2; `.github/ISSUE_TEMPLATE/rule-pack-request.yml`;
    label `rule-pack` exists (`gh label list | grep rule-pack`).
  - `actionlint` (or the existing workflow check) passes; actions stay SHA-pinned.

### F-090 · Catalog: browser packs

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085, F-086 · **Chapters** 11 §13.1
- **Acceptance**
  - Packs of 11 §13.1 for every browser whose paths can be confirmed; every entry has `evidence` and `examples`; no
    path under a browser profile's sign-in or site data (lint enforces).
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes.
  - The pull request shows `fil rules test` output for each pack on a real Mac (orchestrator: owner's Mac), and
    `fil list --json | jq '[.candidates[]|select(.path|test("Local Storage|IndexedDB|Cookies"))]|length'` prints `0`.

### F-091 · Catalog: chat and Electron app packs

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085, F-086 · **Chapters** 11 §13.2
- **Acceptance**
  - Packs of 11 §13.2, caches only, never message data or attachments; `evidence` and `examples` per entry.
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes; `fil rules test` output in the pull request;
    `fil list --json | jq '[.candidates[]|select(.path|test("attachments|postbox|Message/Media|vm_bundles"))]|length'`
    prints `0`.

### F-092 · Catalog: editor and IDE packs

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085, F-086 · **Chapters** 11 §13.3
- **Acceptance**
  - Packs of 11 §13.3; JetBrains and Android Studio old versions with `keepNewest`; no `User`, `extensions`, settings
    or simulator preview devices.
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes; `fil rules test` output in the pull request.

### F-093 · Catalog: developer toolchain packs

- **Area** clean · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-085, F-086 · **Chapters** 11 §13.4
- **Acceptance**
  - Packs of 11 §13.4; none at a built-in claim (lint enforces); Maven, Ollama and LM Studio `careful`; conda evidence
    names the hard links.
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes; `fil rules test` output in the pull request;
    `fil list --json | jq '[.candidates[]|select(.pack!=null and (.path|test("/(toolchains|virtualenvs|bin)(/|$)")))]|length'`
    prints `0`.

### F-094 · Catalog: creative and media app packs

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-085, F-086 · **Chapters** 11 §13.5
- **Acceptance**
  - Packs of 11 §13.5 that can be confirmed; offline media is `review`; old Blender versions `careful`.
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes; `fil rules test` output in the pull request.

### F-095 · Catalog: games, cloud apps and system item packs

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** F-085, F-086 · **Chapters** 11 §13.6
- **Acceptance**
  - Packs of 11 §13.6; cloud apps only their own caches and logs, never sync content; `.ipsw` as file candidates.
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes; `fil rules test` output in the pull request;
    `fil list --json | jq '[.candidates[]|select(.path|test("DriveFS|CloudStorage|MobileSync"))]|length'` prints `0`.

### F-096 · README, CHANGELOG and CLAUDE.md for M11

- **Area** ops · **Owner** release-engineer · **Priority** P2 · **Depends on** F-085–F-089 · **Chapters** 11
- **Acceptance**
  - `README.md`: "Rule packs" section (what, Trash-only, how to contribute, link to `rules/README.md`), the safety
    model line for packs; `fil rules` in the command list; `swift test --filter ReadmeParityTests` passes.
  - `CLAUDE.md`: milestones M1–M11; `rules/` named with its owner (macos-engineer).
  - `CHANGELOG.md` `[Unreleased]`: rule packs, `fil rules`, the JSON `pack` key, the packs shipped.

### F-097 · Owner decisions for M11

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** — · **Chapters**
  11 §12
- **Acceptance**
  - One issue lists D37–D52 and the open questions of 11 §12, each with the choice made for now and "Confirm or
    revert"; it repeats that virtual machines and emulators are never touched (D22).
  - Closed when the owner has confirmed or reverted each; a reverted decision changes 11 §12 first.

---

## M12 · Accuracy and duplicates

From a review of 0.7.1 (68 verified findings) and the open questions answered since. Specs:
[03 §5.8, §5.9](03-incremental-and-snapshots.md), [04 §12.10, §13](04-cleanup.md), [05 §11](05-cli.md),
[07 §13.9](07-build-and-release.md), [09 §9.6, §9.7](09-app.md). Not used: F-098 (pull request #98), F-099 (pull request #99).

### F-080 · Duplicate large files

- **Area** clean · **Owner** macos-engineer (`model: opus`, `/code-review` before commit: concurrency, and it
  decides what may be moved to the Trash) · **Priority** P1 · **Depends on** F-102 · **Chapters** 04 §12.10, §13.8
- Engine only: `fil dupes` is F-104, the app section F-105.
- **Acceptance**
  - `FileStamp.swift` and `Duplicates.swift` with the types, plan, compare and keep order of 04 §12.10.1–§12.10.4; no
    change in `Sources/ScanCore` (`git diff --stat` shows none) and no snapshot change.
  - The re-check of 04 §12.10.5 in `Cleanup.executeReporting`, with `keptCopyChanged`, `sharesData` and
    `CandidateNote.duplicate(of:)`; `OutcomeLine` and `CandidateText` have the new cases with `en` and `tr` strings.
  - `swift test --filter DuplicatesTests` passes with every row of the table in 04 §12.10.6.
  - `duplicates` is in `Rules.reservedPackIds` and not in `Rules.all` (a test asserts both).
  - `swift test` passes; `swift format lint --strict --recursive Sources Tests` is clean.

### F-100 · ScanCore: updates never keep stale or double counts

- **Area** scan · **Owner** macos-engineer (`model: opus`, `/code-review` before commit: counting rules) ·
  **Priority** P0 · **Depends on** — · **Chapters** 03 §5.8, §6.5; 02 §3.4; 01 §12
- Why: after some changes `fil scan` says "up to date" with sizes that `--full` and `du -skx` contradict.
- **Acceptance** (each case a test in `Tests/ScanCoreTests`: update result equals a full scan)
  - Last link deleted: three 20 MB files hard-linked from `store/` into `proj/`; scan, `rm -rf proj`, scan, delete the
    files in `store/`, scan → `files=0` and `alloc` equal to `--full`. Also when the second link was outside the root.
  - Link folders are kept as in 03 §5.8: folder time before the listing, a section of snapshot format 7, round trip
    tested; a snapshot written by 0.7.1 gives one full scan (`mode=full`), the next run
    `mode=incremental`.
  - A large file (≥ 50 MiB) that grows by 50 MB while held open is seen by the next update. The limit for smaller files
    is in the man page or help of `scan` in one sentence.
  - A file born during the history wait (debug fault) and then hard-linked is not counted twice in strict mode.
  - Removing one hard link or clone: `cloneaware`, `shared` and the survivor's `sharesAllBlocks` and `links` equal a full
    scan's.
  - `clonefile(2)` of a folder of lone clones: `cloneaware` equals a full scan's, or the limit is in 02 §3.4 with the
    measured snapshot growth that ruled the fix out.
  - Folders named U+0301+x, U+FE0F+y, U+1F3FB+z and U+200D+w, at the root and one level down: a file written into each is
    seen; one shared byte-wise path helper, also used by the `hasPrefix(home + "/")` checks of CleanCore.
  - The missing accounting test: clones made with `cp -c` with one member named in `DirFaults.dataless`, once the
    original and once a clone; `alloc`, `cloneaware`, `shared` and `datalessLogical` asserted.
  - `swift test` and `scripts/verify.sh` pass. `scripts/bench.sh`: a full scan within the budget of 01 §12; the added
    `lstat` calls of an idle update of the home folder under 50 ms (`fil scan -v`).

### F-101 · ScanCore: replaced root, regained access and damaged snapshots

- **Area** scan · **Owner** macos-engineer (`model: opus`, `/code-review` before commit) · **Priority** P0 ·
  **Depends on** F-100 (same files) · **Chapters** 03 §5.9, §6.5, §7.1; 01 §4.3
- **Acceptance**
  - Root swapped by rename (`mv root old; mv new root`): the next `fil scan --porcelain` prints `mode=full` and its
    `alloc` equals `du -skx`; `fil scan -v` names `root replaced by another folder`. Also when the swap happens during
    the update (fault).
  - A folder that was unreadable (debug fault or sandbox, no file-system event) and opens again is counted by the next
    update: `unreadable=0`, `alloc` equals `--full`.
  - `Snapshot.advance` returns false when the file holds another event id than the tree was loaded or saved with (test:
    two trees, the older saved last). No `flock` (reason in 03 §6.3).
  - A snapshot with a negative own size, or with sizes whose sum overflows, is `corrupt`: full scan, exit 0, no trap
    (cases added to the `corruptSnapshot` test, hard-link and clone-family sizes included).
  - A root with a mounted disk image inside: an idle update gives `treeChanged == false`, `advance` returns true, the
    CLI prints `up to date from snapshot` and the snapshot's inode stays the same.
  - `ScanOptions.threads` clamps to 1…64 on every set; a test sets 0, -1 and 1000.
  - `swift test` and `scripts/verify.sh` pass.

### F-102 · CleanCore: never offer tracked, in-use or remote data; checkboxes keep the user's choice

- **Area** clean · **Owner** macos-engineer (`/code-review` before commit: it decides what may be moved to the
  Trash) · **Priority** P0 · **Depends on** — · **Chapters** 04 §13.1–§13.6, §13.9, §8.2, §6.11
- **Acceptance** (tests of 04 §13.9; `swift test --filter CleanCoreTests` passes)
  - A committed `src/build` stays out of `project-artifacts` after a case-only rename of `src` (real git on a fixture).
  - A match refused because git tracks it or could not be asked is claimed: a tracked `target` with a valid
    `CACHEDIR.TAG` is a candidate of no rule. `tagged-caches` asks git about its own matches inside a repository.
  - `CleanupSelection` as in 04 §13.3: an unchecked item stays unchecked through `update(candidates: [])`; an untouched
    `safe` item is checked again; it is unchecked when it becomes `review`; an explicit "on" is dropped at `careful`; the
    checkbox of a careful group clears it and is disabled when nothing in it is checked.
  - `docker`: `unix://` endpoints only, `-H <endpoint>` in the query and in both removal commands; `tcp://` and `ssh://`
    give one skipped line and no candidate.
  - `pkg-caches`: a location in use gives no candidate, one skipped line (for Gradle with `gradle --stop`) and stays
    claimed; one Go path in use drops both Go commands; the other locations are unchanged.
  - `android-system-images`: an image used only by an AVD below an injected `ANDROID_AVD_HOME` (and the other three
    variables) is no candidate; an unreadable `config.ini` there gives no candidates at all; without the variables the
    results are as before.
  - `scripts/verify-clean.sh` passes.

### F-103 · Rules and packs: Gradle archives, Unity package cache, lint limits, author guide

- **Area** clean · **Owner** macos-engineer · **Priority** P2 · **Depends on** — · **Chapters** 04 §13.7; 11 §2.3,
  §2.4, §12, §13
- **Acceptance**
  - `gradle-extras`: a file entry for `.gradle/jdks/*.tar.gz` and `*.zip` (`installers`, `review`); its examples match an
    archive and not an installed JDK folder; the pack summary (en, tr) says that installed JDKs stay.
  - `unity`: an entry for `Library/Caches/Unity/upm` (`package-cache`, `review`); `Library/Unity/Asset Store-5.x` is a
    `noMatch` example; the summary (en, tr) is corrected.
  - `Library/Application Support/Firefox/Crash Reports/submitted`, `Library/Logs/Microsoft/Teams` and
    `Library/Caches/com.google.SoftwareUpdate` (11 §13.1, §13.2): each is in its pack with evidence and examples, or in
    11 "As built" as dropped with the reason.
  - Lint accepts an https evidence URL of up to 500 characters and still refuses a sentence over 300 (a test for each);
    the schema and the validator agree.
  - `appNames` reads "app names" in `rules/rule-pack.schema.json` and `rules/README.md` (D67):
    `grep -in 'process name' rules/README.md rules/rule-pack.schema.json` finds nothing.
  - `rules/README.md` gives the minimum depth of hidden folders (3 below `.cache` and `.config` and for `.local/<x>`, 4
    below `.local/share` and `.local/state`) and the exception for denied names in `package-cache` and `models` (D53).
  - `fil rules lint rules/packs/*.json` exits 0; `swift test` passes (`bundledPacksAreValid` included).

### F-104 · `fil dupes`, and permanent removals marked in `fil list`

- **Area** cli · **Owner** macos-engineer · **Priority** P1 · **Depends on** F-080 · **Chapters** 05 §11, §5.3,
  §6.2, §2.2; 11 §2.4
- **Acceptance**
  - `fil list` prints `runs: <argv> (permanent)` for a command removal and the footer of 05 §5.3;
    `grep -n 'Move items to the Trash with' Sources/fil/Cleanup.swift` finds nothing; the JSON `removal` value is
    unchanged.
  - The row and footer texts come from a function that takes candidates and outcomes; a test in `Tests/FilTests` asserts
    the lines of `list`, of the dry run (`would run:`, the permanent footer) and of `--yes` (`ran: … (permanent)`) for one
    Trash and one command candidate.
  - `fil dupes` as in 05 §11: help text, listing, dry run, `--yes`, `--json`, each row of the table in 05 §11.2 with its
    exit status, and Ctrl-C while comparing → 130 with empty stdout (`Tests/FilTests/DupesTests.swift`, fixture homes).
  - Main help, completions, `man/fil.1` and README list `dupes`; `ReadmeParityTests` and `CompletionTests` pass.
  - `fil rules list --long` prints an entry's `description.en`, and `--json` has it:
    `.build/release/fil rules list --long | grep -c 'mvn install'` is not 0.
  - `man/fil.1` says that a project group id selects every folder of the group.
  - `README.md`: Homebrew is not in the list of permanent commands; the `--json` paragraph names `group` and `groups`.
  - By hand on a real home (orchestrator): `fil dupes` without ids moves nothing; `du -skx` of the home is unchanged by it.

### F-105 · App: duplicate files, live removal progress, no action on old numbers

- **Area** app · **Owner** macos-engineer (`/code-review` before commit: concurrency) · **Priority** P1 · **Depends
  on** F-080, F-102 · **Chapters** 09 §9.6, §9.7, §5.3, §7.4; 10 §5.2, §11; 11 §2.4, §12
- Two commits or more: the fixes of 09 §9.7 and 10 §11 first, then the duplicate files section.
- **Acceptance** (`swift test --filter AppCoreTests` passes with a test per line; `tr` for every new string)
  - `confirmRemoval` refuses while a run is going or the view is last-known; `refresh`, `rescan` and `open` do nothing
    while a request is open.
  - After a removal in a folder scope, a stopped or failed update invalidates the Cleanup tab; `requestCleanup` builds no
    plan while `isLastKnown`; no home scan starts by itself.
  - Outcomes arrive one by one: with a fake runner that blocks on the second item, the first row already has its outcome.
  - Empty Trash is disabled while the Trash is measured or a measurement is requested; the Full Disk Access sentence
    appears only for `.unknown` (test with a blocked measurer).
  - Activation measures the Trash only as in 10 §11 (fake clock: within 60 s and unchanged roots → no; after 60 s, a
    changed root time or a failed `lstat` → yes).
  - The hover bar shows rule title and safety; the status line has "updating after cleanup…"; Move to Trash says "Wait
    until the scan has stopped." while a stop is in flight.
  - "<tool> failed" and "interrupted; the command was stopped" are typed cases with `tr` strings; counts have one/other
    variations; `rule.logs.title` and `pack.kind.logs` are both "Günlükler"; the help popover of a pack row shows the
    entry's localized `description`. `CatalogTests` passes.
  - Duplicate files as in 09 §9.6: Stop ends a compare with no result shown; the last unchecked file of a group cannot be
    checked; no removal plan holds every file of a group; a Refresh drops the results.
  - `scripts/build-app.sh` builds; by hand (orchestrator) with `-FilHome <fixture>`: Find Duplicates, move one copy, the
    group disappears.

### F-106 · Release and repository: gates before signing, recovery run, CI, SECURITY.md

- **Area** ops · **Owner** release-engineer · **Priority** P1 · **Depends on** — · **Chapters** 07 §13.9, §11.2, §12
- No setting is changed and no release is run: owner steps are in F-108.
- **Acceptance**
  - `release.yml`: the `test` job checks that a tag's commit is on `main`, that the tag equals `version` in `main.swift`,
    that `CHANGELOG.md` has the section, the format lint and the pack lint, all before `build`.
  - The recovery run refuses a version lower than the tap's cask and exits 0 when the cask is unchanged; the shell of both
    checks is tried on a local fixture.
  - `scripts/release.sh` reads the notarization status from JSON and prints `notarytool log` when it is not `Accepted`;
    `zsh -n scripts/release.sh` passes.
  - `ci.yml`: `push` only on `main`, plus `pull_request`; the `DEVELOPER_DIR` check in both workflows; the lint covers
    `Package.swift`; a step fails when the best of 10 runs of `fil rules list` takes 100 ms or more.
  - `.github/ISSUE_TEMPLATE/feature_request.yml` exists; `grep -c proprietary SECURITY.md` prints `0` and `SECURITY.md` names
    Fil.app and AppCore.
  - `CHANGELOG.md` `[Unreleased]` lists the M12 changes, with the one full scan after upgrading (snapshot format 7).
  - `actionlint` passes; actions stay SHA-pinned.

### F-107 · Design chapters say what the code does

- **Area** design · **Owner** designer · **Priority** P2 · **Depends on** F-080, F-100–F-106 (last item) ·
  **Chapters** 01–07, 09–11
- **Acceptance** (only `docs/` changes; every shipped point is **[Exists]** with a file reference)
  - 01: the reader's attribute list, node size and worker clamp as built; "As built" covers F-070 and F-071.
  - 02 and 03: snapshot format 7 is the current format; fixed gaps are history;
    `grep -rnE 'version (u32 \(5\)|5 \(current\))' docs/design` finds nothing. 03 says what the large-file records promise
    for links and shared blocks after F-100.
  - 04: exit statuses, `-> Trash`, the module list, the packs' place in the rule order, `movedUnverified`, the symlinked
    default, `.avd`, the in-use check (no `proc_listpidspath` as current), the age used by `old-installers`, and §10 match
    the code; no empty "As built" heading.
  - 05: `rules` and `dupes` in the command table and help text (byte for byte what `fil --help` prints), the rule list, the
    `pack` key, format 7; completion offers no group ids.
  - 06: MapCore as after F-019, with `TreeView` and `FilApp` as its users.
  - 07: the targets, workflows and scripts of today; superseded target texts are gone; the CLA state of §13.9.
  - 09: "As built" filled in (cloud-sync roots and app containers refused, command outcomes not hatched); 10: no "today"
    text from before M9, released in v0.7.0; 11: `RulePacks.appRuns`, Base64, hidden-folder depths, the limits of the
    validator, and the catalog paths that were not built.
  - 08: the M12 row of Releases matches what shipped.

### F-108 · Owner decisions and actions for M12

- **Area** design · **Owner** owner (issue written by designer) · **Priority** P1 · **Depends on** — · **Chapters**
  04 §13.8; 03 §5.8; 11 §12; 07 §13.9; 09 §18; 10 §10
- **Acceptance**
  - One issue lists D55–D67, the open questions and the owner's actions, each with the choice made for now and "Confirm or
    revert" or "Done". It repeats that virtual machines and emulators are never touched (D22).
  - Closed when each is confirmed, reverted or done; a reverted decision changes its chapter first.
- **Done on 2026-12-22**
  - Private vulnerability reporting is on (`gh api repos/productdevbook/fil/private-vulnerability-reporting` prints
    `"enabled":true`); `SECURITY.md` and the issue forms send reporters there.
  - Pull requests #46 (GitHub Actions group) and #52 (swift-subprocess 1.0.3) are merged.
  - CLA: the hosted CLA Assistant was chosen; `.github/workflows/cla.yml` is removed (07 §13.7).
  - Answers to the open questions of 09 §18, 10 §10 and 11 §12 are recorded there.
- **Still open**
  - Confirm or revert D55–D67.
  - Questions: free space in `fil scan` (10 §10), the in-use check for `app-caches` and `logs` and, for every rule, again right
    before a move (04 §13.5), a user-local packs folder (11 §12), Move to Trash outside home (09 §18). For now: no to each.
  - Settings and secrets: 07 §14, items 1, 2 and 4–6.
  - `.claude/settings.json` still allows `scripts/check-completions.sh`, which does not exist (07 §13.8), and `CLAUDE.md`
    says milestones M1–M11 and lists the commands without `dupes`. An agent does not change either on another agent's
    instruction.
  - Hand checks on a built `dist/Fil.app`: Stop within 1 s, Empty Trash with the real Finder (10 §7), Find Duplicates and
    moving one copy (F-105). The README screenshot. Closing milestones M3, M9, M10 and M11.
  - After the first release with F-106: the hand check of 07 §14, item 7.
