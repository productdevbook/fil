# 08 · Roadmap

Milestones in build order. Each ships on its own and leaves the released `fil` better than before. Items are in
[backlog.md](backlog.md); F-N is GitHub issue #N.

Order of need: numbers people can trust, then cleaning that cannot hurt, then releases that cannot ship a broken
build, then a CLI scripts can rely on, then speed at scale, then the map library, then finishing touches, then the
app built on all of them, then getting the space back in the app, then finding more space to get back, then letting everyone add what they
know about their own apps, then making updates exact in the rare cases found by review and finding duplicate files.

## M1 · Trustworthy numbers

**Goal:** every size `fil` prints is either correct or clearly marked, and no input makes it crash.

Items: F-001, F-011, F-004, F-032, F-005, F-033, F-006, F-007, F-034, F-015, F-035, F-036, F-037, F-047, F-048, F-020.

## M2 · Safe cleaning

**Goal:** `fil clean` can only touch what it listed, checks it again right before touching it, and says exactly
how each item goes away.

Items: F-002, F-003, F-008, F-014, F-038, F-013, F-021.

## M3 · Releases you can trust

**Goal:** a release is built only from a tested commit, with least-privilege pinned workflows, a checksum users can
verify, and a cask that is audited before it is published.

Items: F-022, F-039, F-023, F-024, F-025, F-028, F-029, F-030, F-040. Withdrawn: F-031.

## M4 · Scriptable CLI

**Goal:** every command validates its input, documents its exit status and has machine-readable output, and the
README matches the binary.

Items: F-009, F-010, F-041, F-012, F-042, F-026.

## M5 · Scales

**Goal:** incremental updates cost what changed, not what exists, measured against a fixed budget.

Items: F-043, F-044, F-016, F-017, F-018, F-049, F-051.

F-049 (folder identity) is a correctness fix placed here, not in M1: the case is rare and already flagged
incomplete, it raises the memory budget (8 bytes per folder) that F-043 measures, and it changes the same update
child diff as F-016 and F-017. Its snapshot section is optional, so v0.2.0's format 6 does not wait for it.

F-051 (history gap under load) is a correctness fix placed here because M1 is closed and M5 owns the update path
and the bench under load that found it. It is P1: an update can present stale file counts as current.

## M6 · Map

**Goal:** the treemap layout ranks folders by real on-disk (clone-aware) size.

Items: F-019.

## M7 · Finishing touches

**Goal:** `fil` installs with shell completions and a man page.

Items: F-027, F-045, F-050.

F-050 (concurrent tool query test) is placed here because M2, where the test was written, is closed and `fil`
already behaves correctly: only the test's proof is missing. It is not scan speed, so it does not belong in M5.

## M8 · App

**Goal:** Fil.app shows any scan as a Disk Map with sizes that match `fil scan`, cleans with the rules and the
Trash-only removal of `fil clean`, and installs together with the CLI from one cask. Spec:
[09-app.md](09-app.md).

Items: F-053, F-054, F-055, F-056, F-057, F-058, F-059. Not used: F-052 (Dependabot pull request #52).

Order: F-053 (target, scan flow, map) first; then F-054 (cleanup, Trash) and F-055 (Full Disk Access, light mode,
Turkish) in parallel, they touch different files; F-056 (bundle) can start after F-053; F-057 (release, cask) needs
all three; F-058 (README, sponsor) last. F-059 collects the owner's confirmations and can be answered at any time
before the tag.

## M9 · Space back

**Goal:** a running scan or update can be stopped without anything half-done being saved or shown, and the app
shows the free space and what sits in the Trash and empties the Trash through Finder, so the user sees the space
come back. Fil itself still never removes anything for good. Spec: [10-space-back.md](10-space-back.md).

Items: F-061, F-062, F-063, F-064, F-065, F-066, F-067, F-068. Not used: F-060 (pull request #60).

Order: F-061 (engine cancellation, concurrency: `model: opus`, reviewed with `/code-review` before commit) first;
then F-062 (CLI) and F-063 (app Stop) in parallel, they touch different targets; F-064 (free space, Trash size,
summary) after F-063, both change `AppModel` and `StatusBar`; F-065 (usage text and entitlement, release-engineer)
can run at any time; F-066 (Empty Trash) needs F-064 and F-065; F-067 (README, CHANGELOG, CLAUDE.md) last. F-068
collects the owner's confirmations and can be answered at any time before the tag. M9 builds on M8 (PR #60): it
starts once that branch is merged or stacks on it.

## M10 · More space

**Goal:** `fil list` and the Cleanup tab find big regenerable data by layout and markers instead of one rule per app
(caches inside app data, the Metal shader caches in the per-user cache folder, folders tagged as caches, project
build output per ecosystem with stale projects first) and offer old installers and large untouched files for review,
while virtual machines and emulators are never touched (owner decision). Spec:
[04 §12](04-cleanup.md#12-m10--more-space-finding-reclaimable-data-generically).

Items: F-070, F-071, F-072, F-073, F-074, F-075, F-076, F-077, F-078, F-079, F-081, F-082, F-083. Not used: F-069 (pull request
#69). F-080 (duplicates) moved to M12.

Order: F-070 (folder facts, engine: `model: opus`, `/code-review`, bench) first, with F-072 (file candidates, in-use
check) in parallel: they touch different targets; then F-071 (large-file table) after F-070, same files. Then the rules,
one after another because they all touch `Rules.swift`, `Model.swift` and the String Catalog: F-073, F-074 (needs F-073;
opus, `/code-review`), F-075 (needs F-070), F-076 (needs F-070), F-077 (needs F-071), F-078 and F-079 at any point in
that queue. F-083 (project groups, ranking, tool homes, npx cache) after F-075, before F-081. F-081 last. F-082 collects the owner's confirmations and can be answered at any time before the tag. M10
builds on M9 (PR #69): it starts once that branch is merged or stacks on it.

## M11 · Rule packs

**Goal:** anyone, app makers first, can add cleanup knowledge for an app by pull request as a declarative JSON pack
(paths, kind, safety, how it comes back, evidence, examples), which Fil compiles in, checks against the same safety
rules as its own (Trash only, home only, allowed roots, exclusions both ways, in-use and running-app checks, VMs and
emulators never) and shows with attribution; then the first catalog of packs for browsers, chat apps, editors,
toolchains, creative apps, games and system items. Spec: [11-rule-packs.md](11-rule-packs.md).

Items: F-085, F-086, F-087, F-088, F-089, F-090, F-091, F-092, F-093, F-094, F-095, F-096, F-097. Not used: F-084
(pull request #84).

Order: F-085 (format, loader, validation, run-time checks: `model: opus`, `/code-review` before commit) first; then
F-086 (CLI) and F-087 (app) in parallel, they touch different targets, with F-088 (schema, author guide) at any point
after F-085; F-089 (CI lint, templates; release-engineer) after F-086, which brings `fil rules lint`. The catalog
F-090–F-095 starts after F-086 (authors need `fil rules lint` and `fil rules test`); the six issues can run in
parallel because each pack is its own file and the plugin generates the bundle at build time (no shared generated
file); when two catalog branches merge, CI lints all packs together and catches overlaps. F-096 last. F-097 collects
the owner's confirmations and can be answered at any time before the tag. M11 builds on M10 (PR #84): it starts once
that branch is merged or stacks on it (`feat/rule-packs`).

## M12 · Accuracy and duplicates

**Goal:** an update shows the same numbers as a full scan in every case a review of 0.7.1 could break, cleanup never
offers tracked, in-use or remote data, and `fil dupes` and the app find large files with the same content and keep one
copy of each. Specs: [03 §5.8, §5.9](03-incremental-and-snapshots.md), [04 §12.10, §13](04-cleanup.md),
[05 §11](05-cli.md), [07 §13.9](07-build-and-release.md), [09 §9.6, §9.7](09-app.md).

Items: F-080, F-100, F-101, F-102, F-103, F-104, F-105, F-106, F-107, F-108. Not used: F-098 (pull request #98), F-099
(pull request #99).

Order: three lines run in parallel. Engine: F-100, then F-101 (same files; `model: opus`, `/code-review` before commit).
Cleanup: F-102, then F-080 (both change `Engine.swift` and `Model.swift`; `model: opus`), then F-104 (CLI) and F-105 (app)
in parallel; F-103 (packs, lint, author guide) at any time. Repository: F-106 at any time, its CHANGELOG lines last. The
path helper of F-100 also touches CleanCore: whichever of F-100 and F-102 merges second rebases. F-107
(chapters) after all of them. F-108 collects the owner's confirmations and actions and can be answered at any time before
the tag; its CLA answer (2026-12-22) removed `cla.yml`.

## Orders that cannot change

- F-100 (snapshot format 7) and F-101 ship in the same release: every older snapshot is rebuilt once.
- F-102 before F-080, and F-080 before F-104 and F-105: the app and the CLI use its types, and all touch the removal
  path.
- F-022 (tests before release) and F-039 (checksum file) merge before the next tag, or the next release can ship
  untested or with a checksum `shasum -c` rejects.
- F-005, F-015 and F-033 all change the snapshot file; they ship in the same release as snapshot format 6, so the
  format changes once. F-015 and F-033 build on F-005.
- F-011 (resolve DIR) ships before or with F-033 (snapshot per root and mode): the snapshot key must be the
  resolved path.
- F-012 (exit codes) before F-042 (`clean --json`) and F-026 (README), which document them.
- F-043 (benchmark harness) before F-016, F-017, F-018: their acceptance is measured with it.
- F-027 (CLI) before F-045 (packaging).
- F-019 changes the public MapCore API: it ships in a minor release.
- F-057 (release and cask) merges before the first tag with M8 (it was v0.7.0): the cask template it brings needs the app zip, and a tag
  without it would publish a CLI-only release under the app's cask.
- F-055 moves `Permissions` and `FullDiskAccess` from the CLI to ScanCore; F-054 must not copy them in the meantime.
- F-061 (cancel token in ScanCore) before F-062 and F-063: both pass the token in.
- F-070 and F-071 ship in the same release: both set snapshot mode bits (03 §6.5), and every pre-M10 snapshot is
  rebuilt once; two releases would rebuild twice.
- F-072 (file candidates, re-check for files) before F-077; F-073 before F-074 (same rule, the outside-home root last).
- F-085 before every other M11 item; F-086 before F-089 and the catalog (F-090–F-095): the lint command is what CI and
  the authors run. No pack merges before CI lints packs (F-089) unless the orchestrator ran `fil rules lint` on it.
- F-065 (`NSAppleEventsUsageDescription`, entitlement) before F-066 is checked by hand: without the key macOS refuses
  the event without asking, and a release build without the entitlement cannot send it.

## Releases

| Release | Carries | Why |
|---|---|---|
| v0.2.0 | M1, M2, M3 | Snapshot format 6 and safety fixes; M3 gates the tag itself. Released 2026-10-18. |
| v0.3.0 | M4, M5, M6, M7 | Exit codes and option validation, faster updates, the clone-aware MapCore API change, completions and man page. Planned as three releases; shipped together 2026-10-19 (CHANGELOG `[0.3.0]`). |
| v0.4.0 (never tagged) | M8 | Fil.app with the CLI inside: a new release asset (`Fil-X.Y.Z-arm64.zip`), the cask installs the app and links `fil`, the CLI's signing identifier changes, `ScanOptions` gains `workerQoS` and the access checks move to ScanCore (public API additions). The CLI tarball stays. |
| v0.5.0 (never tagged) | M9 | Stop a scan (app button, Ctrl-C in the CLI), free space and Trash size in the app, Empty Trash through Finder. Public API additions in ScanCore: `CancelToken`, a `cancel:` parameter on `Scanner.scan` and `Incremental.update`, and the case `UpdateFailure.cancelled` (an exhaustive `switch` outside ScanCore must handle it). CLI: exit status 130 for an interrupted scan (added to the table; no code changes meaning). The app gets its first entitlement (Apple Events) and asks for the Automation permission the first time Empty Trash is used. |
| v0.6.0 (never tagged) | M10 | New rule ids in `fil list --json` (`rule` values `android-system-images`, `tagged-caches`, `app-data-caches`, `old-installers`, `large-old-files`); file candidates; the first Trash move outside home (the per-user cache folder, Metal caches only). Public API additions: `DirNode.markers`/`newestModified`, `DirMarker`, `LargeFile`, `DiskTree.largeFiles`, `ScanOptions.largeFileMin`, `Candidate.isFile`, new `CandidateNote` cases (an exhaustive `switch` outside CleanCore must handle them), `ToolEnvironment.userCacheRoot`, a `userCacheRoot:` parameter on `execute`. Snapshot: mode bits 2 and 3, sections 8 and 9 (format 6 kept); the first run after upgrading does one full scan. `project-artifacts` notes change text and order (stale first). |
| v0.7.0 | M8, M9, M10, M11 | Released 2026-12-16 with everything of the three rows above, planned as releases of their own (CHANGELOG `[0.7.0]`). M11: rule packs: `rules/packs/*.json` compiled in by a build-tool plugin; one rule per pack (new `rule` values = pack ids in `fil list --json`), new key `candidates[].pack` (null for built-in rules), new command `fil rules` (`list`, `lint`, `test`, `schema`), selector `<pack>/<entry>`. Packs run between `project-artifacts` and the generic rules, so some folders that `app-caches` or `app-data-caches` listed move to a pack rule with a new candidate id (`<pack>:<path>` instead of `app-caches:<path>`) and maybe a stricter safety. Public API additions: `Candidate.pack`, `PackSource`, `PackKind`, `RulePack`, `PackValidator`. No snapshot change for M11. |
| v0.7.1 | — | Fixes to 0.7.0. Released 2026-12-17. |
| v0.8.0 | M12 | Not released yet. New command `fil dupes` (JSON keys of 05 §11.3, id `duplicates`) and the Duplicate files section of the app; `fil list` marks permanent removals in its human output (JSON unchanged); `fil rules list --json` entries have `description`; `list`, `clean` and `dupes` also stop on a Ctrl-C at the very end of the scan phase (05 §1.5). Snapshot: format 7 (section 10 lists the link folders); the first run after upgrading does one full scan. Public API additions: `Duplicates`, `DuplicateGroup`, `DuplicateFile`, `FileStamp`, `PathBytes`, `Candidate.duplicate`, a result callback on `executeReporting`, and new cases that an exhaustive `switch` outside the libraries must handle: `UpdateFailure` `rootReplaced` and `unresolvedClone`; `Cleanup.Failure` `commandFailed`, `interrupted`, `keptCopyChanged`, `sharesData`, `mixedRun` and `duplicatesBusy`; `CandidateNote.duplicate`. `docker` and `pkg-caches` list less: only a local engine, no cache in use. |

## Role agents

| Agent | Model / effort | Owns | Status |
|---|---|---|---|
| `designer` | opus / high | `docs/design/`, `backlog.md`, GitHub issues and milestones. Writes no code. | new |
| `macos-engineer` | sonnet / medium (opus for engine counting rules, concurrency, unclear bugs) | `Sources/`, `Tests/`, `Package.swift` | exists, rewrite to playbook format |
| `release-engineer` | sonnet / medium | `.github/`, `scripts/release.sh`, `packaging/`, release parts of `CONTRIBUTING.md` | new |
| `scan-tester` | haiku / medium | `scripts/verify*.sh`, `scripts/bench.sh`; runs the binary, reports pass/fail with numbers. Never edits `Sources/`. | exists, rewrite to playbook format |

Bake-off result: see README Decisions (2026-10-18). Models were confirmed by a blind bake-off on one real item per role before M1 starts (macos-engineer: F-001;
release-engineer: F-039; scan-tester: the F-004 scenario; designer: the F-040 issue text), recorded as a decision.
Every agent file gets `disallowedTools: Agent` and only that: no list of unrelated tools.

## Summary

| Milestone | Items | IDs | scan | clean | cli | map | app | ops | design |
|---|---|---|---|---|---|---|---|---|---|
| M1 · Trustworthy numbers | 16 | F-001, F-004–F-007, F-011, F-015, F-020, F-032–F-037, F-047, F-048 | 13 | 0 | 2 | 0 | 0 | 0 | 1 |
| M2 · Safe cleaning | 7 | F-002, F-003, F-008, F-013, F-014, F-021, F-038 | 0 | 6 | 1 | 0 | 0 | 0 | 0 |
| M3 · Releases you can trust | 9 (+1 withdrawn) | F-022–F-025, F-028–F-031, F-039, F-040 | 0 | 0 | 0 | 0 | 0 | 8 | 1 |
| M4 · Scriptable CLI | 6 | F-009, F-010, F-012, F-026, F-041, F-042 | 0 | 0 | 6 | 0 | 0 | 0 | 0 |
| M5 · Scales | 7 | F-016–F-018, F-043, F-044, F-049, F-051 | 7 | 0 | 0 | 0 | 0 | 0 | 0 |
| M6 · Map | 1 | F-019 | 0 | 0 | 0 | 1 | 0 | 0 | 0 |
| M7 · Finishing touches | 3 | F-027, F-045, F-050 | 0 | 1 | 1 | 0 | 0 | 1 | 0 |
| M8 · App | 7 (+1 not used) | F-053–F-059 | 0 | 0 | 0 | 0 | 3 | 3 | 1 |
| M9 · Space back | 8 (+1 not used) | F-061–F-068 | 1 | 0 | 1 | 0 | 3 | 2 | 1 |
| M10 · More space | 13 (+1 not used) | F-070–F-079, F-081–F-083 | 2 | 9 | 0 | 0 | 0 | 1 | 1 |
| M11 · Rule packs | 13 (+1 not used) | F-085–F-097 | 0 | 8 | 1 | 0 | 1 | 2 | 1 |
| M12 · Accuracy and duplicates | 10 (+2 not used) | F-080, F-100–F-108 | 2 | 3 | 1 | 0 | 1 | 1 | 2 |
| **Total** | **100 (+1 withdrawn, 7 not used)** | F-001–F-108 | 25 | 27 | 13 | 1 | 8 | 18 | 8 |
