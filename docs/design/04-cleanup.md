# 04 Cleanup

What Fil offers to remove, how big each item is, how safe it is to remove, and how it is removed.
This chapter supersedes `docs/specs/cleanup-rules.md`. Every statement of that spec was checked against
`Sources/CleanCore/*.swift` and `Sources/fil/Cleanup.swift`; where they differed, this chapter follows the code.

Status tags: **[Exists]** is in the code (file:line), **[Change]** is in the code and changes here (reason and
issue), **[New]** does not exist yet.

## 1. Goal and scope

- **[Exists]** Fil tells the user what can be removed, how many bytes each item takes and how safe removal is.
  Every size of an item inside home comes from the scan engine's `DiskTree` (`totalAlloc`, on-disk allocated
  bytes; for a single file the `alloc` of the large-file table); no rule walks the disk again (`Model.swift:280-297`).
- **[Exists]** Items inside home are moved to the Trash (`Engine.swift:325`).
- **[Exists]** Items whose data a tool owns (simulators, simulator runtimes, Go caches, Docker) are removed
  by that tool's own command. These removals are permanent (§7.3).
- **[Exists]** (M10) Rules that find reclaimable data by layout and markers rather than per app, large and old files,
  and the per-user cache folder outside home: §12.
- **[Exists]** (M11) Rule packs, one rule per app or tool: chapter 11.
- **[Exists]** (M12, F-080) The engine that finds large files with the same content, on request: §12.10. `fil dupes`
  (F-104) and a section of the app's Cleanup tab (F-105) use it.

## 2. Module layout

- **[Exists]** Library target `CleanCore` depends on `ScanCore`. The `fil` executable (`list`, `clean`, `dupes`, `rules`)
  and `AppCore` depend on `CleanCore`.
- **[Exists]** `ScanCore` provides `DiskTree.node(at path: String) -> Int?`: absolute path inside `rootPath`
  to directory node id, walking components from the root through per-node child lists that are synced
  lazily under a lock (`DiskTree.swift:1160`).
- **[Exists]** `fil list` and `fil clean` get the tree as `fil scan` does (`loadHome`,
  `Sources/fil/Cleanup.swift:177`): `Snapshot.load`, then `Incremental.update`; a full `Scanner.scan(home)` when
  there is no usable snapshot; then `Snapshot.save` (or `Snapshot.advance` when nothing changed). A dry run writes
  neither the snapshot nor `tool-paths.json`. Hard links are counted tolerantly
  (`ScanOptions(strictHardlinks: false)`).
- **[Exists]** Source files in `Sources/CleanCore`:
  - `Model.swift` (types, `RuleContext`), `Rules.swift` (rule list, exclusions, cache locations), `Engine.swift` (scan,
    order, resolve, execute, re-checks), `Selection.swift` (interactive selection model);
  - `Tools.swift` (tool environment, locator, cache-path discovery, `tool-paths.json`), `Commands.swift` (runner),
    `Simctl.swift`, `Docker.swift`;
  - one file per larger rule: `ProjectArtifacts.swift`, `TaggedCaches.swift`, `AppDataCaches.swift`, `UserCaches.swift`,
    `OldFiles.swift`, `AndroidImages.swift`; shared by them: `LargeFileCandidates.swift`, `OpenPaths.swift`;
  - `Duplicates.swift`, `FileStamp.swift` (§12.10);
  - rule packs (chapter 11): `RulePack.swift`, `RulePacks.swift`, `PackPatterns.swift`, `PackValidator.swift`,
    `PackSchema.swift`, `PackJSON.swift`.

## 3. Model

### 3.1 Safety

**[Exists]** `public enum Safety: String, Sendable, Comparable { case safe, review, careful }`
(`Model.swift:4-8`). Order: `safe < review < careful`. Raw value is the JSON/CLI string.

| Safety | Meaning | Initial selection | Selected by rule id |
|---|---|---|---|
| `safe` | Regenerated automatically, holds no user data. | checked | yes |
| `review` | Rebuildable or re-downloadable, but costs time or bandwidth. | unchecked | yes |
| `careful` | May be the only copy of something (archives, custom cache locations). | unchecked, needs confirmation | no, only by candidate id |

### 3.2 Removal

**[Exists]** `public enum Removal: Sendable, Equatable { case trash, command(argv: [String]), none }`
(`Model.swift:10-14`).

| Removal | What happens | Recoverable |
|---|---|---|
| `trash` | `FileManager.trashItem` on the candidate path, after the re-check of §7.2. | yes, from the Trash |
| `command(argv:)` | `argv` runs without a shell; `argv[0]` is absolute. | **no** |
| `none` | Information only; nothing runs. | n/a |

### 3.3 Candidate

**[Exists]** (`Model.swift:116-168`)

| Field | Type | Meaning |
|---|---|---|
| `id` | `String` | Stable id, see §3.4. |
| `ruleId` | `String` | Id of the rule that produced it. |
| `path` | `String` | Absolute path; for Docker a label (`docker:build-cache`); for a runtime its `path` or, when empty, its identifier. |
| `bytes` | `Int64` | Tree candidates: `DiskTree` `totalAlloc` of the node. Files: `alloc` of the large-file record. External: the tool's figure. Duplicates: what the move frees (§12.10.2). |
| `safety` | `Safety` | §3.1. |
| `note` | `CandidateNote?` | §3.5. |
| `removal` | `Removal` | §3.2. Init default `.trash`. |
| `fileID` | `FileID?` | `{ dev, ino }` from the `lstat` of `make` (for a file: from the scan). Nil for external candidates. A `.trash` candidate without one is never moved (§7.2). |
| `isFile` | `Bool` | One regular file instead of a folder (§12.2). Default false. |
| `group` | `CandidateGroup?` | The project group of a `project-artifacts` folder (§12.6.2), else nil. |
| `pack` | `PackSource?` | The rule pack entry that found it (chapter 11 §7.1), else nil. |
| `duplicate` | `DuplicateProof?` | For a copy of another file: what is re-checked right before the move (§12.10.5). |
| `isActionable` | `Bool` (computed) | False when `removal == .none`. |

`CandidateGroup` (`Model.swift:93`) is `{ id, label, kind: ArtifactKind, root, daysSinceChange }`. A group is a way to
show and select candidates together; it is never a removal target itself: every member keeps its own `path`, `fileID`,
id and Trash re-check, and `group.root` is never moved.

### 3.4 Ids

- **[Exists]** Tree candidates: `"<rule id>:<path relative to home>"`, e.g.
  `xcode-derived:Library/Developer/Xcode/DerivedData/App-abc` (`Model.swift:295`).
- **[Exists]** External candidates: `"<rule id>:<key>"` (`Model.swift:372`):
  - `simulator-runtimes:<platform>-<version>-<build>`, e.g. `simulator-runtimes:tvOS-27.0-24J360`
    (`Simctl.swift:35`). `platform` is the first `-`-separated part of the last `.`-separated part of
    `runtimeIdentifier` (`xrOS` stays `xrOS` in the id; the display name says `visionOS`). Missing
    `version` or `build` becomes `?`.
  - `docker:build-cache`, `docker:dangling-images`.
- **[Exists]** Rule ids and run order: §12.11. File candidates use the same id form (path relative to home); items in
  the per-user cache folder use `C/<path relative to it>` (§12.4).
- **[Exists]** (F-083) Group ids: `project-artifacts:<group root relative to home>#<kind>`, e.g.
  `project-artifacts:work/shop/android#gradle` (`<kind>` from §12.6.1). A group id is a selector (§8.1), not a candidate
  id.
- **[Exists]** (F-080) Duplicates: a file is `duplicates:<path relative to home>`, a group
  `duplicates#<first 12 hex digits of the SHA-256>`.

### 3.5 CandidateNote

**[Exists]** `public enum CandidateNote` (`Model.swift:17-58`). The CLI prints `description`.

| Case | `description` | Used by |
|---|---|---|
| `appRunning` | `app is running` | `app-caches`, rule packs |
| `macOSComponent` | `macOS component` | `app-caches`, `app-data-caches` |
| `emptyTrashInFinder` | `Empty the Trash in Finder` | `trash` |
| `projectArtifact(kind:daysSinceManifest:)` | `<kind>, project untouched <n> days` (days since the project's sources changed, §12.6) | `project-artifacts` |
| `simulatorRuntime(name:)` | `<name>, no simulator uses it` | `simulator-runtimes` |
| `dockerEstimate` | `size reported by Docker; its disk image shrinks later` | `docker` |
| `customCacheLocation(tool:)` | `<tool> keeps its cache in a non-default folder` | `homebrew-cache`, `pkg-caches` |
| `appData(app:)` | `<app>` | `app-data-caches`, `tagged-caches` |
| `installer(daysSinceAdded:)` | `downloaded <n> days ago` | `old-installers` |
| `largeOld(daysUntouched:)` | `untouched about <n> days` | `large-old-files` |
| `androidSystemImage(name:)` | `<name>, no emulator uses it` | `android-system-images` |
| `duplicate(of:)` | `same content as <path relative to home>` | `duplicates` (§12.10) |

### 3.6 Rule and RuleContext

- **[Exists]** `public struct Rule { id, title, explanation, pack: RulePack?; func candidates(_ ctx: RuleContext)
  async -> [Candidate] }` (`Model.swift:170-179`). `explanation` is one sentence a non-developer understands; `pack`
  is nil for a built-in rule. It is `async` because tool answers are awaited.
- **[Exists]** `RuleContext` (`Model.swift:182-375`) holds:
  - `home`: the tree's `rootPath` (not the string passed to `scan`);
  - `tree`, a child index built once from the tree (dead nodes skipped);
  - `runningBundleIds` and `runningApps` (bundle id, localized name, app file name): from
    `NSWorkspace.shared.runningApplications`, read once when the rules start (`Engine.swift:65-78`);
  - `isRealHome`: `realpath(home) == realpath(NSHomeDirectory())` (`Engine.swift:31`);
  - `tools`: the `ToolQueries` started before the tree was loaded (§5.3);
  - `isInUse(_:)`: the in-use check (§12.2), replaceable in tests;
  - `skippedCommands: [String]`, the claims (§4.2), and `homeDev` (`stat(home).st_dev`, falling back to
    `tree.rootDev`).

### 3.7 Scan result

**[Exists]** `Cleanup.Scan { home, candidates, skippedCommands, ruleTimes }` (`Engine.swift:23`, `:100-117`).
`candidates` are sorted by `bytes`, largest first, across all rules, except `project-artifacts`, which keep their slots
but fill them in the ranking of §12.6.4 (`orderForListing`, `Engine.swift:122`). `ruleTimes` is seconds per rule in run
order (`fil list --timings` prints it). `skippedCommands` order: the "not the real home" reason (if any), the lines the
rules add while they run (refused cache locations, caches in use, git), then cache-path notes, simulator notes and
Docker notes.

## 4. Common candidate checks

### 4.1 Tree candidates (`RuleContext.make`)

**[Exists]** (`Model.swift:280-297`) A tree node becomes a candidate only when all hold, in this order:

1. `totalAlloc >= 1 MiB` (`1 << 20` = 1,048,576 bytes).
2. Its path is below home.
3. It is not claimed and has no claimed ancestor (§4.2).
4. Generic rules only: it is not in, and does not hold, an excluded subtree or package (§12.2).
5. Unless `removal == .none`: it is not an ancestor of a claimed candidate (§4.2).
6. `lstat(path)` succeeds, it is a **directory** (`S_IFDIR`; a symlink or a file fails), and `st_dev == homeDev`.
7. Generic rules only: it is not in use (§12.2).

Then the path is claimed and every ancestor below home is recorded as a claimed ancestor.

`DiskTree` holds directories only, so a loose file (e.g. `~/Library/Logs/foo.log`) is never a candidate here. Files come
only from the large-file table (50 MiB or more), through `makeFile` (§12.2).

### 4.2 Claims

- **[Exists]** Rules run in the order of §6. A path claimed by an earlier rule, or any path below it, is not
  reported again (`isClaimed`, `Model.swift:244`). Example: `~/Library/Caches/Homebrew` is reported by
  `homebrew-cache`, not again by `app-caches`.
- **[Exists]** A folder that contains a claimed candidate is not reported as a removable candidate itself
  (`claimedAncestors`, `Model.swift:197,289`). Example: Yarn reports `~/Library/Caches/Yarn/v6`, so
  `~/Library/Caches/Yarn` is not an `app-caches` candidate.
- **[Exists]** The info-only `trash` candidate is exempt from check 5 of §4.1.
- **[Exists]** A match a rule finds but must not offer (tracked by git, in use, declined by a pack check) is claimed
  too, so no later rule offers it instead (§13.2, §13.5; chapter 11 §4.4).

### 4.3 External candidates (`RuleContext.makeExternal`)

**[Exists]** (`Model.swift:366`) `simulator-runtimes` and `docker`: data lives outside the home tree.
Only check: `bytes >= 1 MiB`. No path check, no claim. `bytes` is the tool's own figure.

## 5. Tools

### 5.1 Running a query

**[Exists]** `SystemCommandRunner.run(_ argv:, timeout:, environment:)` (`Commands.swift:31-90`):

- swift-subprocess, absolute `argv[0]`, argv array, never a shell string.
- Child in its own session (`createSession = true`); teardown = SIGKILL to the process group, no grace.
- Working directory: home (so no project-local config is picked up).
- `PATH` = `<dir of argv[0]>:<dir of realpath(argv[0])>:<inherited PATH or /usr/bin:/bin>` (npm, pnpm,
  yarn are `#!/usr/bin/env node` scripts).
- Quiet environment (`Commands.swift:39`), added to the inherited one; `environment` sets or removes further variables:

  | Variable | Value |
  |---|---|
  | `HOMEBREW_NO_AUTO_UPDATE` | `1` |
  | `HOMEBREW_NO_ANALYTICS` | `1` |
  | `NO_UPDATE_NOTIFIER` | `1` |
  | `npm_config_update_notifier` | `false` |
  | `COREPACK_ENABLE_NETWORK` | `0` |
  | `COREPACK_ENABLE_DOWNLOAD_PROMPT` | `0` |
  | `PIP_DISABLE_PIP_VERSION_CHECK` | `1` |
  | `GOTOOLCHAIN` | `local` |

- Output limits: stdout 16 MiB, stderr 1 MiB.
- Timeout: `ToolEnvironment.timeout`, default **3 s** per query (`Tools.swift:30`). A timer task races the
  command; the first to finish wins, cancelling the other kills the child's process group.
- Result `CommandResult`: `.success(stdout)` (exit 0), `.failed(reason)` (non-zero exit, signal or launch
  error; reason = termination status + first stderr line, at most 200 chars), `.timedOut`.
- `CommandRunner` is a protocol; tests inject a fake and never need real tools.

### 5.2 Finding binaries

**[Exists]** `ToolLocator.find` (`Tools.swift:68-103`): first executable match in
`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `~/.cargo/bin`, `~/Library/pnpm`, `~/.docker/bin`,
`~/.orbstack/bin`, `/usr/bin`, `/bin`. `/usr/bin/pip3` and `/usr/bin/git` are stubs that may open the "install command
line tools" dialog; they are used only when the Command Line Tools or Xcode provide the tool
(`developerStubs`, `Tools.swift:78`).

### 5.3 When queries run

- **[Exists]** `Cleanup.startToolQueries(home:environment:writesPathCache:)` (`Engine.swift:45`, `Tools.swift:112-154`)
  starts four tasks concurrently, before the tree is loaded, so they overlap snapshot load and incremental update: cache
  paths, simulators (two queries, concurrent), Docker, and the per-user cache folder (§12.4). It also carries `git`
  (§12.6) and the AVD folders of the environment (§13.6). `writesPathCache: false` (a dry run) reads `tool-paths.json`
  but never writes it. `startSimulatorQuery(home:)` is an older name for the same call.
- **[Exists]** `--home` that is not the real home: no tool runs. `skippedCommands` gets
  `external commands (not the real home)`; cache rules use their default paths resolved against `--home`
  (except Go, §6.7); command-only rules report nothing.

### 5.4 Failure behaviour

**[Exists]** Nothing a tool does fails the scan.

| Situation | Effect | `skippedCommands` line |
|---|---|---|
| Tool not found | default location / no candidates | none |
| Cache query fails, times out, or prints something unparsable | default location | `<tool> <args>: <reason>; using the default location` |
| simctl devices query fails | no simulator candidates at all | `xcrun simctl list devices -j: <reason>` |
| simctl runtime query fails | unavailable simulators kept, no runtimes | `xcrun simctl runtime list -j: <reason>` |
| Docker context cannot be read | no Docker candidates | `docker context inspect --format {{.Endpoints.docker.Host}}: <reason>` |
| Docker engine is not on this Mac (§13.4) | no Docker candidates | `docker: the current engine is not on this Mac (<host>); it is not listed` |
| Docker usage query exits non-zero (daemon not running) | no Docker candidates | none |
| Docker usage query times out | no Docker candidates | `docker -H <socket> system df -v --format json: timed out after 3 s` |
| Docker usage unparsable | no Docker candidates | the same argv, `: unexpected output` |
| git missing, failing or slow | matches inside those repositories are not listed (§12.6) | see §12.6, §12.5 |

`<reason>` for a timeout is `timed out after 3 s`. The tool name is the basename of `argv[0]`. A failing simctl
**runtime** query keeps the unavailable simulators (`Simctl.swift:91`).

## 6. Rules, in run order

**[Exists]** (`Rules.swift:11-158`) Packs run between `project-artifacts` and `tagged-caches` (chapter 11 §6).

| # | id | Title | Safety | Removal |
|---|---|---|---|---|
| 1 | `xcode-derived` | Xcode build data | safe | trash |
| 2 | `xcode-device-support` | Xcode device support files | review | trash |
| 3 | `simulators-unavailable` | Unavailable simulators | safe | command |
| 4 | `simulator-runtimes` | Unused simulator runtimes | review | command |
| 5 | `xcode-archives` | Xcode archives | careful | trash |
| 6 | `android-system-images` (§12.8) | Unused Android system images | review | trash |
| 7 | `homebrew-cache` | Homebrew downloads | safe (careful if custom) | trash |
| 8 | `pkg-caches` | Developer package caches | review (careful if custom) | trash; Go: command |
| 9 | `project-artifacts` (§12.6) | Project build output and dependencies | review | trash |
| 10 | rule packs in id order (chapter 11) | the pack's name | per entry | trash |
| 11 | `tagged-caches` (§12.5) | Folders marked as caches | review | trash |
| 12 | `app-caches` | App caches | safe / review | trash |
| 13 | `app-data-caches` (§12.3) | Caches inside app data | safe / review | trash |
| 14 | `logs` | Logs | safe | trash |
| 15 | `docker` | Docker build cache and dangling images | review | command |
| 16 | `old-installers` (§12.7) | Old installers in Downloads | review | trash |
| 17 | `large-old-files` (§12.7) | Large files you have not touched in a while | review | trash |
| 18 | `trash` | Trash | review | none |

The order matters for claims (§4.2): a rule that knows a tool runs before the rules that find folders by layout.

### 6.1 `xcode-derived`

- **[Exists]** (`Rules.swift:13`) Detection: each child of `~/Library/Developer/Xcode/DerivedData`.
- Safety `safe`. Removal `trash`. Explanation: "Temporary files Xcode creates while building apps; it
  recreates them when needed."

### 6.2 `xcode-device-support`

- **[Exists]** (`Rules.swift:21`) Detection: each child of every child of `~/Library/Developer/Xcode`
  whose name ends with `DeviceSupport` (e.g. `iOS DeviceSupport/<version>`, `watchOS DeviceSupport/<version>`).
- Safety `review` (re-copied from the device on next connection, which is slow). Removal `trash`.

### 6.3 `simulators-unavailable`

- **[Exists]** (`Rules.swift:396-408`, `Simctl.swift:51`) Detection: `xcrun simctl list devices -j`;
  every device with `isAvailable == false` (JSON bool) and a `udid` string. Candidate: the node
  `~/Library/Developer/CoreSimulator/Devices/<UDID>`, checked by §4.1. A UDID without a tree node yields
  nothing.
- Safety `safe`. Removal `command [<xcrun>, "simctl", "delete", <UDID>]`, one per candidate. `<xcrun>` is
  the located binary (normally `/usr/bin/xcrun`).

### 6.4 `simulator-runtimes`

- **[Exists]** (`Rules.swift:410-418`, `Simctl.swift`) Purpose: runtimes (iOS, watchOS, tvOS, visionOS)
  take 3 to 8 GB each and stay after the last simulator using them is deleted.
- Detection: `xcrun simctl runtime list -j` (object keyed by identifier; fields `identifier`,
  `runtimeIdentifier`, `version`, `build`, `sizeBytes`, `deletable`, `state`, `path`) and the device list of
  §6.3 (`devices` keyed by `runtimeIdentifier`). A runtime is a candidate when:
  - no device, available or not, is listed under its `runtimeIdentifier` (a key with an empty list counts as
    unused);
  - `deletable` is not `false` (missing counts as deletable);
  - `runtimeIdentifier` is present and `sizeBytes` is a number > 0.
  `state` is not read. Runtimes are sorted by `runtimeIdentifier`, then `build`.
- Without a parsable device list, no runtime is reported (cannot know which are used).
- Id: §3.4. Path: the runtime's `path`, or its `identifier` when `path` is empty. Note
  `simulatorRuntime(name: "<platform> <version> (<build>)")`, `xrOS` shown as `visionOS`; a device-specific runtime adds
  its variant: `iOS 27.2 (24B91016s, iPhone19-4)` (`Simctl.swift:23-33`, §12.9).
- Size: `sizeBytes` from the JSON (runtimes live in `/System/Library/AssetsV2` or
  `/Library/Developer/CoreSimulator`, outside the tree). §4.3 applies.
- Safety `review` (Xcode downloads it again, several GB). Removal `command [<xcrun>, "simctl", "runtime",
  "delete", <identifier>]`.

### 6.5 `xcode-archives`

- **[Exists]** (`Rules.swift:43`) Detection: each child of `~/Library/Developer/Xcode/Archives` (the
  date folders, e.g. `Archives/2026-10-01`).
- Safety `careful`: an archive may be the only copy needed to symbolicate or re-submit a release.
  Removal `trash`.

### 6.6 `homebrew-cache`

- **[Exists]** (`Rules.swift:58`) Detection: tool-reported location of `brew --cache` (§6.7 table and
  rules), fallback `~/Library/Caches/Homebrew`.
- Safety `safe`; `careful` with note `customCacheLocation(tool: "brew")` when the location is custom (§6.7.3). Removal
  `trash`. Not `brew cleanup`: that also removes old installed versions outside home. No in-use check (D66).

### 6.7 `pkg-caches`

**[Exists]** (`Rules.swift:230-386`, `Tools.swift:188-290`) Purpose: report caches where the tool
actually keeps them (custom `HOMEBREW_CACHE`, `GOMODCACHE`, `npm_config_cache`, ...).

Candidates, in this order: the tool-reported locations of npm (two folders), pnpm, yarn, go, pip3, uv, then the fixed
paths `~/.cargo/registry/cache`, `~/.gradle/caches`, `~/Library/Caches/CocoaPods`. Safety `review`, `careful` when
custom. Removal `trash`, except Go. A cache in use is not offered (§13.5).

#### 6.7.1 Tool table

| Tool name | Query argv | Candidate | Default (relative to home) | Config files (mtime in key) | Env vars (value in key) |
|---|---|---|---|---|---|
| `brew` | `brew --cache` | reported dir | `Library/Caches/Homebrew` | `.homebrew/brew.env` | `HOMEBREW_CACHE`, `XDG_CACHE_HOME` |
| `npm` | `npm config get cache` | `<reported>/_cacache` and `<reported>/_npx` (logs stay) | `.npm` → `.npm/_cacache`, `.npm/_npx` | `.npmrc` | `npm_config_cache`, `NPM_CONFIG_CACHE` |
| `pnpm` | `pnpm store path` | reported dir | `Library/pnpm/store` | `Library/Preferences/pnpm/rc`, `.npmrc` | `PNPM_HOME`, `npm_config_store_dir`, `XDG_DATA_HOME` |
| `yarn` | `yarn cache dir` | reported dir | `Library/Caches/Yarn` | `.yarnrc`, `.yarnrc.yml` | `YARN_CACHE_FOLDER`, `XDG_CACHE_HOME` |
| `go` | `go env GOMODCACHE GOCACHE` | both lines | `go/pkg/mod`, `Library/Caches/go-build` (not used, see 6.7.4) | `Library/Application Support/go/env` | `GOPATH`, `GOMODCACHE`, `GOCACHE`, `GOENV` |
| `pip3` | `pip3 cache dir` | reported dir | `Library/Caches/pip` | `.config/pip/pip.conf`, `Library/Application Support/pip/pip.conf`, `.pip/pip.conf` | `PIP_CACHE_DIR`, `PIP_CONFIG_FILE`, `XDG_CACHE_HOME` |
| `uv` | `uv cache dir` | reported dir | `.cache/uv` | `.config/uv/uv.toml` | `UV_CACHE_DIR`, `XDG_CACHE_HOME` |

The tool name (and `tool-paths.json` key) of pip is `pip3`. Table: `Tools.swift:188-218`.

**[Exists]** (F-083, `Rules.swift:316-321`) `_npx` is npx's cache of packages it downloaded to run once
(`<hash>/node_modules`, `<hash>/package.json`): one candidate for the whole folder, `review`, Trash; npx downloads a
package again when it is run again. The tool-path cache key does not depend on it (same query, same answer). Because
`pkg-caches` runs before `project-artifacts`, the claim (§4.2) keeps `<hash>/node_modules` out of that rule even for a
custom npm cache folder outside the hidden tool homes of §12.6.3.

#### 6.7.2 Parsing and location checks

- **[Exists]** Parse (`Tools.swift:231`): stdout split on newlines, each line trimmed, empty lines
  dropped. Valid only when the number of lines equals the number of defaults (1, Go: 2) and every line starts
  with `/`. Paths are standardized (`URL.standardized`). Anything else (empty, relative, `undefined`) is a
  failure.
- **[Exists]** Duplicate paths within one rule are reported once (`Rules.swift:325`).
- **[Exists]** Shared-location check (`Rules.swift:276-281,388-394`), on `realpath` of both the path and
  home. The location is ignored when it is home, an ancestor of home, or exactly one of:
  `Library`, `Library/Caches`, `Library/Application Support`, `Library/Developer`, `Library/Containers`,
  `Library/Group Containers`, `Library/Mobile Documents`, `Library/CloudStorage`, `Library/Preferences`,
  `Library/Logs`, `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`,
  `Applications`, `.cache`, `.config`, `.local`, `.local/share`, `.local/state`, `.Trash`, `go`, `go/pkg`.
- **[Exists]** Tree lookup (`Model.swift:229`): a path below home is looked up as given; only a path that is not is
  resolved with `realpath` and mapped back below home. A path outside home yields nothing (the tree covers home only).
  Then §4.1 applies.
- **[Exists]** (`verdict`, `Rules.swift:361-386`) The exact-match list only blocks a fixed set;
  `PIP_CACHE_DIR=~/Projects` must not make the whole folder a candidate. So every tool-reported path (live or from
  `tool-paths.json`) is checked after the shared-location check and before the tree lookup. Let `R` be the candidate
  path relative to the resolved home (after `realpath`, after the npm subpath), split into components:
  1. **Depth:** `R` has at least 2 components. `~/Projects` and `~/Developer` fail; `~/.cache/uv` passes.
  2. **Default:** a path equal to or below the tool's default (§6.7.3) is accepted without a marker (so
     `Library/pnpm/store/v10` and `go/pkg/mod` pass), unless a component of the default path is a symlink: then "the
     default" could be any folder, and step 3 applies. `GOMODCACHE=~/go/src` and `~/Developer/store` are refused: a bare
     `go` or `store` component is not a marker.
  3. **Marker:** the last component of `R` matches (when it is only a version, `v<digits>` or digits, the one
     before it counts too; a marker in a higher ancestor such as `~/cache-backup/Projects` does not count),
     case-insensitively, one of:
     - the generic substring `cache` (matches `Caches`, `.cache`, `_cacache`, `cache`);
     - the tool's markers:

       | Tool | Substring markers | Exact-component markers |
       |---|---|---|
       | `brew` | `homebrew` | |
       | `npm` | `npm` | `_cacache`, `_npx` |
       | `pnpm` | `pnpm` | |
       | `yarn` | `yarn` | |
       | `go` | `go-build`, `gomod` | |
       | `pip3` | `pip` | |
       | `uv` | | `uv` |

  A path that fails is ignored and adds the `skippedCommands` line
  `<tool>: reported cache ~/<R> does not look like a cache folder; ignored`. Go's two paths are checked
  separately; if either is refused, neither Go candidate is reported (`go clean` removes the whole directory Go
  names, so a wrong `GOMODCACHE` must never reach a command).
  Why not stricter: real custom locations such as `~/.cache/pip` must keep working; depth and marker block a plain
  project or document folder.

#### 6.7.3 Custom locations are careful

- **[Exists]** (`Rules.swift:369-385`) A tool-reported candidate is **custom** when its resolved path is neither equal
  to nor below the default candidate path of the same tool and line (§6.7.1), or when a component of that default
  is a symlink. Below counts as default because Yarn and pnpm report a versioned subfolder (`Library/Caches/Yarn/v6`,
  `Library/pnpm/store/v10`). A custom candidate gets safety `careful` and note `customCacheLocation(tool:)`, in both
  `homebrew-cache` and `pkg-caches`, for trash and command removals. The fixed Cargo, Gradle and CocoaPods paths are
  never custom. The code cannot tell an env var from a config file; both move the cache and both are treated the same.
- Effect: a rule id (`fil clean pkg-caches`) no longer removes a custom location; it must be named by its
  candidate id, and the dry run lists it as left out (§8).

#### 6.7.4 Go

- **[Exists]** (`Rules.swift:309-311`) The module cache is read-only on disk (0444 files, 0555 dirs), so a
  Trash copy cannot be emptied cleanly. Both Go caches are removed by Go: line 1 (`GOMODCACHE`) by
  `[<go>, "clean", "-modcache"]`, line 2 (`GOCACHE`) by `[<go>, "clean", "-cache"]`. `<go>` is the binary
  located now (`reportedBy["go"]`), which matches the one that answered because the binary's resolved path
  and mtime are part of the cache key.
- Reported only when `go` named them (live or from `tool-paths.json`) and gave exactly 2 paths. With `go`
  missing or failing, or `--home` not the real home, neither is reported, and `~/Library/Caches/go-build` is
  an ordinary `app-caches` folder.

#### 6.7.5 `tool-paths.json`

**[Exists]** (`Tools.swift:295-351`) npm and pip take about 1 s to start, so successful answers are cached.

- File: `tool-paths.json` in the snapshot directory: `$FIL_SNAPSHOT_DIR` if set and non-empty, else
  `~/Library/Caches/com.vucod.Fil/snapshots/`.
- Format: JSON object, tool name → `{ "key": String, "paths": [String] | null, "savedAt": Double }`
  (`savedAt` in seconds since 1970). `paths` are stored as parsed, **without** the npm subpath; the subpath
  is applied on read. `null` = the query failed.
- Key: `|`-joined: `realpath(binary)`, its mtime as `<sec>.<nsec>`, the query argv joined by spaces
  (`npm config get cache`), each config file as `<relative path>=<mtime or ->`, each env var as
  `<NAME>=<value or empty>`.
- Freshness: `0 <= now - savedAt < 7 * 86,400 s` for a success, `< 86,400 s` for a failure. A fresh entry
  with matching key skips the query. A reused failure uses the defaults silently (no `skippedCommands` line).
- A timeout is not stored (the tool may just have been slow). A tool that is not found has its entry
  removed. The file is rewritten (atomically, directory created) only when entries changed.
- The cache only saves time: every path still goes through §6.7.2 and §4.1. A dry run reads it and never writes it
  (`readOnly`).

### 6.8 `project-artifacts`

**[Exists]** (`ProjectArtifacts.swift`) Detection by ecosystem markers from the scan, tracked folders dropped, one line
per project group, projects untouched for longest first: §12.6. Nothing below `~/.Trash` is matched (an excluded
subtree): those projects are counted once by the info-only `trash` candidate. Safety `review`, removal `trash`, note
`projectArtifact` (§3.5).

### 6.9 `app-caches`

- **[Exists]** (`Rules.swift:88`) Detection: each child of `~/Library/Caches` not claimed and not holding a
  claimed candidate (§4.2).
- Safety and note:

  | Folder name | Safety | Note |
  |---|---|---|
  | equals a running app's bundle id | review | `appRunning` |
  | starts with `com.apple.` (e.g. `com.apple.bird`, iCloud) | review | `macOSComponent` |
  | otherwise | safe | none |

  A running Apple app gets `appRunning`. Running apps come from `NSWorkspace` once per scan.
- Old `com.apple.SwiftUI.Drag-*` folders are `safe`: §12.9.
- Removal `trash`. No in-use check (D66).

### 6.10 `logs`

- **[Exists]** (`Rules.swift:112`) Detection: each child directory of `~/Library/Logs`. Safety `safe`.
  Removal `trash`. No in-use check (D66).

### 6.11 `docker`

- **[Exists]** (`Docker.swift`, `Rules.swift:420-432`) Purpose: build cache and dangling images often take
  many GB inside the Docker VM disk image.
- Discovery: `docker` located (§5.2). If at least one engine app is installed at
  `/Applications/OrbStack.app` (`dev.kdrag0n.MacVirt`), `/Applications/Docker.app` (`com.docker.docker`) or
  `/Applications/Rancher Desktop.app` (`io.rancherdesktop.app`) and none of the installed ones is running,
  nothing is queried (connecting to the socket could start the VM). Otherwise Fil asks which engine is current (§13.4)
  and, for one on this Mac, runs `docker -H <socket> system df -v --format json` (`Docker.swift:104`): one JSON object;
  it must contain `Images` or `BuildCache`.
- Sizes are strings like `52.51MB`, `1.396GB (100%)`, `0B`, `512kB`, `1.5GiB`: the text before `(` is
  number + unit; units `b`, `kb`, `mb`, `gb`, `tb`, `pb` are powers of 1000, `kib`, `mib`, `gib`, `tib` powers
  of 1024 (case-insensitive). Flags are `"true"`/`"false"` strings or bools; counts numbers or strings.
- Build cache bytes (what `docker builder prune -f` frees): sum of `Size` over `BuildCache` records with
  `InUse` false, `Shared` false (shared with an image: frees nothing) and `CacheType` present and not
  `internal`/`frontend` (kept without `--all`). Plain `docker system df` "Reclaimable" includes those and
  overstates.
- Dangling image bytes (what `docker image prune -f` frees): sum of `UniqueSize` over `Images` with
  `Repository == "<none>"`, `Tag == "<none>"` and `Containers == 0`. A record with an unparsable flag,
  count or size is skipped.
- Candidates (§4.3): `docker:build-cache` (removal `[<docker>, "-H", <socket>, "builder", "prune", "-f"]`) and
  `docker:dangling-images` (removal `[<docker>, "-H", <socket>, "image", "prune", "-f"]`); the path is the id's key with
  `docker:`. Note `dockerEstimate`. Safety `review`.
- Never volumes, containers, unused-but-tagged images, never `--all`, never an engine on another computer.

### 6.12 `trash`

- **[Exists]** (`Rules.swift:140`) Detection: `~/.Trash`, through §4.1 (so 1 MiB minimum, must be a
  directory on the home volume). Safety `review`. Note `emptyTrashInFinder`. Removal `none`.
- Not counted in "Total removable" (`Sources/fil/Cleanup.swift:79`).

## 7. Execution

**[Exists]** `Cleanup.execute(_ items:, home:, trasher:, runner:, removalTimeout:, userCacheRoot:)` returns one outcome
per item (`Engine.swift:276`). `executeReporting` (`:325`) is the same with two additions: it says whether a
cancellation cut the run short (`stoppedEarly`), and it calls `onResult(candidate, outcome)` once per item, in order, as
soon as the outcome is known and before the next item starts (F-102). Items run one after another in the order given.
One failure never stops the others. The app passes `onResult` (`AppModel.confirmRemoval`); the CLI prints its rows when
the run has ended.

### 7.1 Outcomes

**[Exists]** `Outcome` (`Engine.swift:177`): `trashed(URL)` (where it landed), `commandRan`, `commandShared` (the same
argv already ran for an earlier item), `nothingToDo` (`removal == .none`), `failed(Failure)`. `Failure` (`:187`):

| Case | `description` |
|---|---|
| `pathChanged` | `path changed or is not a plain directory in home; skipped` |
| `movedOtherItem(URL)` | `a different item was moved to the Trash at <path>; put it back` |
| `movedUnverified` | `moved to the Trash, but the system did not say where; check the Trash` |
| `timedOut(seconds:)` | `timed out after <n> s; the command was stopped` |
| `commandFailed(tool:reason:)` | `<tool> failed: <reason>` |
| `interrupted` | `interrupted; the command was stopped` |
| `keptCopyChanged` | `the copy that would stay changed or is gone; skipped` (§12.10.5) |
| `sharesData` | `it now shares its data with another file; moving it frees nothing; skipped` (§12.10.5) |
| `mixedRun` | `duplicates are not removed together with other items; nothing was touched` (§12.10.5) |
| `duplicatesBusy` | `another run is moving duplicates in this home; skipped` (§12.10.5) |
| `system(String)` | the system's own, localized text |

Commands are deduplicated by exact argv: a later item with the same argv gets `commandShared`, or the same `failed`
outcome if the first run failed.

### 7.2 Trash re-check

**[Exists]** Right before `trasher.trash`, for every `.trash` item (`stillSameItem`, `Engine.swift:426`; `withParent`,
`:441`):

1. `fileID` is non-nil and `path` is below home, without `.` or `..` components; else `pathChanged`.
2. `fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)` (home itself may be reached through a symlink);
   `fstat(fd).st_dev` is `homeDev`.
3. For each component of `path` below home except the last:
   `fd = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`. Failure (`ELOOP`,
   `ENOTDIR`, `ENOENT`, ...) → `pathChanged`. Each opened ancestor's `st_dev` must equal `homeDev`.
4. `fstatat(parentFd, last, &st, AT_SYMLINK_NOFOLLOW)`: `S_IFDIR` (for `isFile`: `S_IFREG` with `st_nlink == 1`), and
   `st_dev`, `st_ino` equal `fileID`. Else `pathChanged`.
5. A copy of another file: the checks of §12.10.5. Then `trasher.trash(path)`:
   `FileManager.trashItem(at:resultingItemURL:)`, never `removeItem`, never unlink (`SystemTrasher`). `Trasher` is a
   protocol so tests never touch the real Trash.
6. After the move, `lstat(resultingURL)` (`movedItem`, `:509`): `st_dev`/`st_ino` must equal `fileID` (a rename on the
   same volume keeps the inode; `~/.Trash` is on the home volume). Mismatch → `failed(.movedOtherItem(url))`, so the
   user can put back what was moved by mistake. No resulting URL → `movedUnverified`. A Trash Fil may not read
   (`EPERM`, `EACCES`) cannot be checked, and the move counts as done.

The window between the last check and `trashItem` (path-based API) remains; steps 1-4 shrink it to microseconds
and step 6 detects a swap in it.

- Items in the per-user cache folder `C` have their own root (§12.4).
- Command items get no path re-check: the tool owns the data and checks its own identifiers.

### 7.3 Commands

**[Exists]** Removal commands go through the same `CommandRunner` as queries (§5.1): no shell, working directory home,
the quiet environment (so `go clean` neither reads a project's `go.mod` nor downloads a toolchain) and the `PATH`
prefix. Different from queries:

- `BUILDX_BUILDER=default` for every removal command (`Engine.swift:290`): `docker builder prune` would otherwise prune
  the builder `BUILDX_BUILDER` or `docker buildx use` chose, which may be on another computer.
- Stopping: SIGTERM to the process group, 5 s (`gracePeriod`), then SIGKILL to the group. Queries get SIGKILL at once.
- Timeout **600 s per command** (`removalTimeout`). Why: the slowest real removals are `go clean -modcache` on a large
  module cache (hundreds of thousands of read-only files, a few minutes on APFS), `docker builder prune` of tens of
  GB inside the VM, and `simctl runtime delete` of an 8 GB image (under a minute). 10 minutes is several
  times the slowest seen, so a working command is not cut off, and a hang is bounded. On a timeout: `timedOut`, and the
  next items still run.
- Ctrl-C: the child is in its own session and does not get the terminal's SIGINT. `fil clean` catches SIGINT
  (`Sources/fil/Cleanup.swift:151-160`) and cancels the task; the running command is stopped as above, nothing further
  is touched, the CLI prints what was done so far and exits 130.

## 8. Selection

### 8.1 Command line (`Cleanup.resolve`)

**[Exists]** (`resolve`, `Engine.swift:243`) For each selector, in order; the first step that matches wins:

1. The candidate whose `id` equals it (careful included).
2. The members of the project group whose id equals it (§3.4), in listing order, minus `careful` ones.
3. `<pack id>/<entry id>`: that pack entry's candidates, minus `careful` ones (chapter 11 §7.1).
4. The candidates whose `ruleId` equals it (a pack id is a rule id), minus `careful` ones. A rule whose candidates are
   all careful selects nothing and does not throw.
5. Otherwise throw `NoMatch` ("nothing matches '<selector>'"); the CLI prints it and exits 1.

The `careful` ones of steps 2-4 go to `leftOut`. `chosen` keeps first-seen order without duplicate ids. The info-only
`trash` candidate can be chosen; it yields `nothingToDo`.

### 8.2 Interactive selection model (`CleanupSelection`)

**[Exists]** (`Selection.swift`) UI-free state of a checkbox list. How choices survive a refresh: §13.3.

- `set(_:to:confirmed:)`: unchecking always applies; checking a non-actionable item → `ignored`; checking a
  `careful` item without `confirmed: true` → `needsConfirmation` (nothing changes).
- Group state: `unavailable` (a click could change nothing: only info-only items, or only careful items and none of them
  checked), `off`, `on` (all actionable checked), `mixed`.
- `toggleGroup`: if every actionable non-careful item is checked, clear the whole group (careful too);
  otherwise check all actionable non-careful items. Careful items are never checked in bulk.
- `selected(in:)`, `totalBytes(in:)`: over the given list only.

## 9. CLI

```
fil list  [--home DIR] [--json] [--expand] [--timings] [--no-color]
fil clean <candidate-id|rule-id>... [--home DIR] [--yes] [--json] [--timings] [--no-color]
```

Exact output, JSON schema and usage errors: chapter 05 §5, §6. What matters for cleanup:

- **[Exists]** `--home DIR` makes Fil testable on a fixture: every rule path resolves against it; tools are skipped
  unless it is the real home (§5.3).
- **[Exists]** `fil list`: per rule (in rule order, skipping empty ones) title, total, item count, rule id,
  explanation, then each candidate with its id; a project group is one line, its members only with `--expand`; then one
  `Skipped: <line>` per `skippedCommands` entry; then `Total removable` (excluding info-only) and elapsed time.
- **[Exists]** `fil clean` without `--yes` is a dry run and changes nothing, not even Fil's own files. Rows end
  `-> Trash`, `-> would run: <command>` or `-> info only`. The footer says what goes to the Trash
  and, on its own line, `Would remove <size> permanently with the tools' own commands; this cannot be undone from the
  Trash.` (`dryRunLines`, `Sources/fil/CleanOutput.swift:79`). A command is shown as it would be typed, with quotes where a
  shell needs them (`shownCommand`, `:18`); it runs from its argv, never through a shell.
- **[Exists]** With `--yes` each outcome prints one line (`✓`, `-`, `✗ failed: <reason>`; a command:
  `ran: <command> (permanent)`); the footer has one line for what was moved to the Trash and one for what was removed
  permanently. Careful items a rule id left out are listed afterwards with "name a candidate id to remove it".
- **[Exists]** Exit status: 0; 1 for a selector that matches nothing or an error; 2 for a usage error, `clean` without
  selectors included; 3 when an item failed; 130 when interrupted.
- **[Exists]** (F-104) `fil list` marks a command removal as permanent: `runs: <command> (permanent)`
  (`Sources/fil/CleanOutput.swift:26`); its last line names both `fil clean` forms and does not promise the Trash. Text:
  chapter 05 §5.3.
- **[Exists]** (F-104) `fil dupes` (§12.10): chapter 05 §11.

## 10. What is NOT cleaned

**[Exists]** unless said otherwise.

- Files outside home, except through `simctl` (runtimes) and `docker` (inside its VM), and except the Metal shader
  caches in the per-user cache folder `C` (§12.4). Nothing else below `/private/var/folders`; nothing in
  `/System/Library/AssetsV2` (30.8 GB on the owner's Mac, 16.7 GB of it simulator runtime assets, reached only through
  `simctl runtime delete`) or `/Applications` (24 GB).
- (D22) Virtual machines and emulators, by owner decision: UTM (116 GB on the owner's Mac), Parallels,
  VMware, OrbStack data (25.8 GB; only the `docker` rule prunes inside it), Claude `vm_bundles` (12 GB), Android
  emulators, simulator devices that are still available.
- Loose files, except those of 50 MiB or more in the large-file table, which only the file rules, some pack entries and
  the duplicate finder look at (§12.2).
- Anything under 1 MiB, symlinks, items on another volume than home.
- Docker volumes, containers, tagged images, `--all` prunes, and any engine on another computer (§13.4).
- Old Homebrew versions (`brew cleanup`).
- The Trash itself: no rule empties it ("Empty the Trash in Finder"). The app can ask Finder to (chapter 10 §5).
- A tool cache whose location is home, an ancestor of home, a shared folder, outside home, or does not look like a cache
  (§6.7.2); one that is in use (§13.5); Go caches when `go` did not name them.
- Folders inside a git repository that git tracks, or that git could not be asked about (§12.6, §13.2).
- Out of scope: permanent deletion of user data, Time Machine local snapshots, iOS device backups, scheduled cleaning.

## 11. Tests

**[Exists]** `Tests/CleanCoreTests`, on fixtures; never the real home, Trash or a running app (one opt-in test of
`SystemTrasher` moves a folder of its own):

| File | Covers |
|---|---|
| `CleanCoreTests` | the fixture home's candidates and their sizes against `du -sk`; resolve; execute; the re-check of §7.2 (symlinked ancestor, replaced item, other device, other item in the Trash) |
| `ToolTests`, `PathCacheTests` | parsing, location checks (§6.7.2, §6.7.3), Go all or nothing, caches in use, path cache, locator, timeouts, simctl, Docker and remote engines |
| `RemovalCommandTests` | timeout, failure text, SIGTERM then SIGKILL, cancellation, `onResult` |
| `RuleBranchTests`, `SmallChangesTests` | `app-caches` branches, project manifests, §12.9 |
| `GenericRulesTests`, `LargeFileCandidateTests`, `JoiningNameTests` | §12.2 |
| `AppDataCachesTests`, `UserCachesTests` | §12.3, §12.4 |
| `TaggedCachesTests`, `ProjectArtifactsTests`, `ProjectEcosystemTests`, `ProjectGroupTests` | §12.5, §12.6, §13.1, §13.2 |
| `OldFilesTests`, `AndroidImagesTests` | §12.7, §12.8, §13.6 |
| `DuplicatesTests` | §12.10 |
| `SelectionTests` | §8.2, §13.3 |
| `RulePackTests` | chapter 11 §11 |

`Tests/FilTests` covers the CLI: `CleanOutputTests` (the rows and footers, the permanent wording of `fil list`, quoting),
`DupesTests`, `CleanJSONTests`, `DryRunTests`, `GroupOutputTests`, `InterruptTests`, `CLIOutputTests`
(options, exit statuses), `RulesCLITests`, `CompletionTests`.

The concurrency test of `ToolTests` ("seven hanging tools cost one timeout, not seven") gives every one of the seven
tools a script that hangs far longer than the 1 s timeout. It proves the overlap by the children's start times (first
to last under six timeouts), not by the total time, so a slow runner cannot fail it and serial queries cannot pass it.

## 12. M10 · More space: finding reclaimable data generically

**[Exists]** (M10, F-070–F-079) Goal: find big regenerable data by **layout**, not by one hand-written rule per app.
What was built differently from the plan: §12.15. Evidence from the owner's Mac (home 582 GB, `fil list` 91.7 GB
before M10): Chromium/Electron caches in `~/Library/Application Support` (Service Worker `CacheStorage` 4.3 GB over
101 folders, `Cache` 0.8 GB, `Code Cache` 0.2 GB), Metal shader caches in the per-user cache folder (Blender
`com.apple.gpuarchiver` 29 GB, 21,290 entries), container caches (`com.apple.CoreDevice.CoreDeviceService` 4.5 GB),
unused Android system images (2.3 GB), dragged-file copies in `~/Library/Caches`, and a 12 GB Maestro output folder
that only a generic "large and old" view can reach.

Rules of the whole milestone:

- The scan engine's tree and attributes feed detection (§12.1, chapter 01 §3.2, §5.1). No rule walks the disk with
  `FileManager` or reads a folder's listing again; a rule may `lstat` or read a few small files it names (the
  `CACHEDIR.TAG` and AVD files). Location E of §12.3 is the exception: it scans its own few folders (§12.4).
- **Virtual machines and emulators are left alone, by owner decision (D22).** No rule matches anything inside UTM
  (`~/Library/Containers/com.utmapp.*`), Parallels, VMware, OrbStack or Docker data (the `docker` rule stays the only
  way into Docker), Claude `vm_bundles`, Android emulators (`~/.android/avd`), or simulator devices
  (`~/Library/Developer/CoreSimulator/Devices`, except `simulators-unavailable` as today). The generic rules of this
  section skip these subtrees explicitly (§12.2).
- Every new item goes to the Trash. No new rule runs a command.

### 12.1 What the scan records for cleanup (ScanCore)

- **[Exists]** (F-070, `Sources/ScanCore/DirMarker.swift`) **Folder facts.** While a directory is listed, the reader
  also records, per directory and without any extra syscall:
  - `markers: UInt32`: one bit per known file name seen among the directory's **non-directory** entries, compared on
    the raw name bytes (length first, no `String` made). Bits, in order: `package.json`, `Cargo.toml`,
    `Package.swift`, `Podfile`, `pyvenv.cfg`, `build.gradle`, `build.gradle.kts`, `settings.gradle`,
    `settings.gradle.kts`, `pubspec.yaml`, `pom.xml`, `CACHEDIR.TAG`, `.git` (a file: worktree or submodule),
    `next.config.*`, `nuxt.config.*`, `svelte.config.*`, `angular.json`, `turbo.json` (`*` = any suffix after the
    prefix). The table is `DirMarker` (an `OptionSet`) in ScanCore; CleanCore names them.
  - `newestModified: UInt32`: the newest `ATTR_CMN_MODTIME` (seconds since 1970, clamped) of the directory's own
    non-directory entries; 0 when it has none.
  Engine details in chapter 01 §3.2, §3.4, §5.1; snapshot in chapter 03 §6.5.
- **[Exists]** (F-071) **Large-file table.** `DiskTree.largeFiles: [LargeFile]`: every regular, non-dataless file with
  `alloc >= ScanOptions.largeFileMin` (default 50 MiB; `nil` turns it off): `dir` (node id), `name`, `alloc`,
  `logical`, `fileID`, `cloneID`, `sharesAllBlocks`, `links`, `modified`, `accessed`, `added` (seconds since 1970;
  `ATTR_CMN_MODTIME`, `ATTR_CMN_ACCTIME`, `ATTR_CMN_ADDEDTIME`, all from the same bulk listing). Only these files
  allocate a name. An update that re-reads a directory replaces that directory's records; records of dead nodes are
  dropped by `compact`. Engine details in chapter 01 §5.2; snapshot in chapter 03 §6.5.

### 12.2 Common parts in CleanCore

- **[Exists]** (F-072) **File candidates** (`Candidate.isFile`). `RuleContext.makeFile` (`Model.swift:326`;
  `LargeFileCandidates.swift` takes a `LargeFile`): the path must be below home, not claimed, not in an excluded
  subtree or package, and at least 1 MiB; `lstat` must show a regular file with `st_nlink == 1`, `st_dev == homeDev`
  and the recorded inode; it must not be in use, and no folder above it may be one macOS shows as a single file
  (`Rules.isPackage`: a presentation or document that is a folder). The size is the table's `alloc`. The path is
  claimed. The Trash re-check (§7.2 step 4) expects a regular file. JSON has no key for it (the path says it); the app
  treats both alike.
- **[Exists]** (F-072) **In-use check** (`OpenPaths.swift`). A candidate is in use when a process of this user has its
  working directory, its root directory or an open file at or below the path. The answer comes from one snapshot of
  the processes per rule run; details and limits in §12.15. A candidate in use is **not reported** (it would come back
  at once and the owning app may break). `isInUse` is injected in tests.
- **[Exists]** (F-072, `Rules.swift:171-184,204`) **Excluded subtrees** for the generic rules (`app-data-caches`,
  `tagged-caches`, `project-artifacts`) and for every file candidate, relative to home: `.Trash`, `.android`,
  `.orbstack`, `.docker`, `.lima`, `.colima`, `.vagrant.d`, `Library/Containers/com.utmapp.*` (UTM, its QEMU helper),
  `Library/Group Containers/*.com.utmapp.UTM`, `Library/Group Containers/*.dev.orbstack`,
  `Library/Containers/com.docker.docker`, `Library/Developer/CoreSimulator`,
  `Library/Application Support/Claude/vm_bundles`, `Library/Parallels`, `Parallels`, `Virtual Machines.localized`, and
  any folder whose name ends with `.utm`, `.avd`, `.vmwarevm`, `.pvm`, `.app`, `.photoslibrary`, `.musiclibrary`,
  `.tvlibrary`, `.fcpbundle`, `.imovielibrary`, `.logicx`, `.band`, `.xcarchive`, `.sparsebundle`, `.bundle`,
  `.framework`. The lists are `Rules.excludedSubtrees` and `Rules.excludedPackageSuffixes`; a match anywhere on the
  path excludes the item, and a folder that holds an excluded one is not offered either (`holdsExcluded`,
  `Model.swift:303`). Case-insensitive.
- **[Exists]** (F-072) **Owner label.** `CandidateNote.appData(app:)`: the folder name that tells whose data it is
  (§12.3). Thresholds are per owner, and the CLI and the app show the owner on each row.

### 12.3 `app-data-caches`: caches found by layout

**[Exists]** (`AppDataCaches.swift`; F-073 home, F-074 per-user cache folder) Title "Caches inside app data".
Explanation: "Temporary files that apps and websites keep inside their own data folders; they are made again when
needed." Runs after `app-caches`. One candidate per cache folder; all go to the Trash.

| Location (relative to home unless said) | Cache folders matched | Owner label | Safety |
|---|---|---|---|
| A. A **Chromium data folder** `P` below `Library/Application Support/<X>` (any depth ≤ 6): a folder with at least two child folders among `Code Cache`, `GPUCache`, `Service Worker`, `Local Storage`, `Session Storage`, `IndexedDB`, `blob_storage`, `DawnGraphiteCache`, `DawnWebGPUCache` | children of `P`: `Cache` (only with a child `Cache_Data`), `Code Cache`, `GPUCache`, `ShaderCache`, `GrShaderCache`, `DawnCache`, `DawnGraphiteCache`, `DawnWebGPUCache` | `<X>` (`Google`, `Arc`, `Dia`, `Code`, `Slack`) | safe |
| A'. same `P` | `Service Worker/CacheStorage`, `Service Worker/ScriptCache` | `<X>` | review (offline copies of web apps; sites download them again) |
| B. `Library/Application Support/<X>/**/Crashpad` (depth ≤ 4) with child folders `completed` and `pending` | `completed` (crash reports already handled) | `<X>` | safe |
| C. `Library/Containers/<id>/Data/Library/Caches` | that folder | `<id>` | safe; `com.apple.*` → review + `macOSComponent` |
| D. `Library/Group Containers/<g>/Library/Caches` | that folder | `<g>` | review (the owning app is not known for sure) |
| E. Per-user cache folder `C` (§12.4): `C/<id>/` for each `<id>` | `com.apple.gpuarchiver`, `com.apple.metal`, `com.apple.metalfe` (Metal shader caches) | `<id>` | safe; `com.apple.*` → review + `macOSComponent`; changed in the last 7 days → review |

- Not reported: an item in use (§12.2); any item whose owner's app runs (`ownerRuns`, `AppDataCaches.swift:48`): the
  label is a running bundle id or starts with `r + "."` for one (helpers: `com.google.Chrome.helper`), a group
  container's name ends with one, or the label is a running app's name or a part of its name or bundle id; anything in
  the excluded subtrees.
- Threshold: per owner label, the matched folders together must reach **50 MiB** (D26); then each folder of at least
  1 MiB is a candidate. Small Chromium caches of a dozen Electron apps stay out of the list.
- Note `appData(app: <owner label>)` on every item (with C and E Apple items: `macOSComponent` instead).
- Never touched: anything else in `P` (`Local Storage`, `IndexedDB`, `Session Storage`, `Cookies`, `databases`,
  `File System`, `blob_storage`, `Preferences`, extensions, `Partitions` other than through their own `P`): sign-ins
  and site data; `pending` and `new` crash reports; a container's `Data` outside `Library/Caches`; in `C`, any other
  folder of `<id>`, and the siblings `T` (temporary files of running processes), `X`, `0`; anything else below
  `/private/var/folders`; other users' folders.
- Why these: they are the caches the browsers and Electron rebuild by themselves (Chromium's disk cache, V8 code
  cache, GPU program caches, Crashpad's processed reports), the system's own per-app cache folders, and Metal's
  shader caches. The Blender case (29 GB) is location E, not a rule of its own.
- `~/Library/Caches` stays with `app-caches` (§6.9), which runs first and claims it.

### 12.4 The per-user cache folder `C` (outside home)

**[Exists]** (F-074, `UserCaches.swift`)

- `C` is `confstr(_CS_DARWIN_USER_CACHE_DIR)` (no shell, no `getconf`), `realpath`, trailing `/` dropped. Used only
  when it matches `/private/var/folders/<x>/<y>/C`, is a directory (not a symlink), is owned by `getuid()`, and its
  `st_dev` equals home's. Otherwise location E reports nothing, silently.
- Found and measured by a query that starts with the tool queries (§5.3): `ToolQueries.userCaches`. It lists `C`'s
  children and, for each match of location E, runs `Scanner.scan(path, options: ScanOptions(strictHardlinks:
  false))`; `bytes` is the root's `totalAlloc`, `fileID` from `lstat`. Nothing else below `C` is read. It runs only
  for the real home; `ToolEnvironment.userCacheRoot` (default nil = no query) carries the folder, so tests use a
  fixture and `--home` never reaches the real one.
- Candidate id `app-data-caches:<path relative to C>` prefixed with `C/`, e.g.
  `app-data-caches:C/org.blenderfoundation.blender/com.apple.gpuarchiver`; `path` is the resolved absolute path.
- `execute` and `executeReporting` take `userCacheRoot: String? = Cleanup.userCacheDirectory()`. The re-check root is
  chosen by the path: below home → §7.2; exactly `C/<id>/<one of the three Metal folders>` → `stillSameUserCache`
  (`Engine.swift:482`): `C` is opened without following a symlink, is owned by this user and on home's volume; `<id>`
  is opened with `O_NOFOLLOW` on the same volume; the last component is a folder with the recorded identity; the
  identity is compared again in the Trash after the move. `C` itself and anything else below it → `pathChanged`. The
  item lands in `~/.Trash` (same volume). This is the only place outside home Fil moves anything from.

### 12.5 `tagged-caches`: folders that say they are caches

**[Exists]** (F-076, `TaggedCaches.swift`) Title "Folders marked as caches". Explanation: "Folders whose program
marked them as a cache that can be deleted; the program makes them again." Runs after `project-artifacts` and the rule
packs.

- Detection: every live node outside the excluded subtrees and outside `Library` (whose caches other rules cover)
  with the `CACHEDIR.TAG` marker bit (§12.1) whose file starts with the 43 bytes
  `Signature: 8a477f597d28d172789f06886806bc55` (the Cache Directory Tagging standard; read at rule time, one small
  read per marked folder; a tag that is a symlink is no tag). Top-most only: nothing below a match is examined.
- `~/.gradle/jdks`, `daemon` and `wrapper` carry a tag but are no caches to clear: excluded.
- Inside a git repository (F-102, §13.2): git is asked with the query of §12.6; a match with a tracked file, one git
  could not be asked about, and a folder that is itself a repository are not listed, and stay claimed. The skipped
  lines are those of §12.6 with "cache folders" instead of "build folders".
- Safety `review`, note `appData(app: <folder name of the tagged folder's parent>)`, removal Trash, not reported in
  use. Examples: `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `~/.cache/<tool>` folders.
- Claims: `project-artifacts`, `pkg-caches` and the rule packs run earlier, so a Cargo `target` stays a project artifact
  and `~/.gradle/caches` stays a package cache.

### 12.6 `project-artifacts`: by ecosystem, longest untouched first

**[Exists]** (F-075, F-083, F-102; `ProjectArtifacts.swift`) Markers come from the folder facts (§12.1); no manifest is
looked up on disk.

| Folder | Condition on the parent folder (markers) | Ecosystem |
|---|---|---|
| `node_modules` | `package.json` | npm |
| `.next` | `package.json` and `next.config.*` | Next.js |
| `.nuxt`, `.output` | `nuxt.config.*` | Nuxt |
| `.svelte-kit` | `svelte.config.*` | SvelteKit |
| `.turbo`, `.parcel-cache` | `package.json` | Turborepo, Parcel |
| `.angular` | `angular.json` | Angular |
| `target` | `Cargo.toml`, or `pom.xml` | Cargo, Maven |
| `build`, `.gradle` | `build.gradle(.kts)` or `settings.gradle(.kts)` | Gradle |
| `build`, `.dart_tool` | `pubspec.yaml` | Flutter / Dart |
| `Pods` | `Podfile` | CocoaPods |
| `.build` | `Package.swift` | SwiftPM |
| `.venv`, `venv` | `pyvenv.cfg` inside the folder itself | Python |
| `__pycache__` | none (the name is CPython's) | Python |
| `DerivedData`, `build` | a sibling folder ending `.xcodeproj` or `.xcworkspace` | Xcode |

- Never: inside the excluded subtrees (§12.2: the Trash, VMs, emulators, packages), inside `Library`, in a tool home
  (§12.6.3), below another match (top-most only). A match needs at least 1 MiB; a smaller one still stops the descent.
- **Git-tracked folders are not artifacts.** The repository of a match is the nearest ancestor (or the project folder
  itself) with a child folder `.git` or the `.git` marker bit. For each repository with matches (`gitTrackedMatches`,
  `ProjectArtifacts.swift:231`): `[<git>, "-C", <repo>, "ls-files", "-z", "--cached", "--", <pathspecs>…]`, batches of
  200 paths, at most 4 queries at a time, 3 s each, through `CommandRunner`. Environment: `GIT_OPTIONAL_LOCKS=0`;
  `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE` and the four `GIT_*_PATHSPECS` variables removed. Pathspecs match in
  any letter case (§13.1). A match with any tracked file below it is dropped. A match that is itself a repository, a
  worktree or a submodule is dropped whatever git answers.
- Fail safe: git failing or timing out drops every match of that repository and adds
  `git ls-files in ~/<repo>: <reason>; its build folders are not listed`; git missing drops all matches inside
  repositories with one line, `git not found; build folders inside repositories are not listed`. `git` comes from
  `ToolLocator` (§5.2). Matches outside any repository need no git. `--home` that is not the real home runs no git, so
  matches inside repositories are not listed there, without a line of their own.
- A dropped match stays claimed (§13.2).
- **Staleness.** `daysSinceChange = floor((now - newest) / 86,400)`, where `newest` is the largest `newestModified`
  in the project folder's subtree, leaving out every matched folder's subtree and `.git`; a project folder without files
  uses its own `lstat` time. One reverse pass over the tree computes it for all projects. The note
  `projectArtifact(kind:daysSinceManifest:)` carries this number.
- Order: §12.6.4. Safety `review` for all. Removal Trash.

Why groups, ranking and tool homes (F-083): with detection alone `fil list` found 54.1 GB in 904 items on the owner's
home (825 Gradle `build`, 37 `.gradle`, 30 `node_modules`, 9 `__pycache__`, 3 `.build`); per-module folders of 2–65 MB
flooded the list, and tool environments were listed as projects.

#### 12.6.1 Artifact kinds

**[Exists]** (F-083) `Rules.artifactKind(name:parent:own:siblings:) -> ArtifactKind?` (`ProjectArtifacts.swift:31`;
precedence: for `build`, Gradle before Flutter / Dart before Xcode; for `target`, Cargo before Maven).
`public enum ArtifactKind: String { js, cargo, maven, gradle, dart, cocoapods, swiftpm, python, xcode }`, raw value
used in group ids; display names `JavaScript`, `Cargo`, `Maven`, `Gradle`, `Flutter / Dart`, `CocoaPods`, `SwiftPM`,
`Python`, `Xcode` (not localized: tool names).

| Kind | Folders (rows of the table above) |
|---|---|
| `js` | `node_modules`, `.next`, `.nuxt`, `.output`, `.svelte-kit`, `.turbo`, `.parcel-cache`, `.angular` |
| `cargo` / `maven` | `target` |
| `gradle` | `build`, `.gradle` (Gradle markers) |
| `dart` | `build`, `.dart_tool` (`pubspec.yaml`) |
| `cocoapods` | `Pods` |
| `swiftpm` | `.build` |
| `python` | `.venv`, `venv`, `__pycache__` |
| `xcode` | `DerivedData`, `build` (Xcode sibling) |

The member note does not change: `projectArtifact(kind: <folder name>, …)`.

#### 12.6.2 Project groups

**[Exists]** (F-083, `ProjectArtifacts.swift:120-162`) Candidates of one project and one kind are shown and selected
as one line.

- **Group root** of a candidate, first that applies:
  1. kind `gradle`: the nearest folder, from the project folder (the match's parent) upward, with the
     `settings.gradle` or `settings.gradle.kts` marker bit (§12.1); the search stops at the repository root
     (inclusive) inside a repository, and below home outside one. Gradle's settings file names the build, so every
     module of one build shares it.
  2. the repository root (the folder the git check of §12.6 already found for this match), unless it is home
     itself (a dotfiles repository in `~` groups nothing): a monorepo's workspace packages
     (`packages/*/node_modules`), Python packages (`**/__pycache__`) and other kinds share it.
  3. otherwise the project folder itself (no grouping beyond one project).
  Cargo and SwiftPM put one `target` / `.build` at the workspace root, so they rarely form groups; no rule of their
  own is needed. No `package.json` is read to find npm workspaces (rule 2 covers them inside a repository).
- **Group**: the final candidates (after git, claims, in-use and the 1 MiB minimum) with the same root and kind. At
  least **2** members make a group; a single candidate keeps `group = nil` and shows as today.
- `CandidateGroup` (§3.3): `id` `project-artifacts:<root relative to home>#<kind raw value>` (§3.4; stable while the
  root and kind exist); `root` absolute path; `kind`; `label`: inside a repository the
  repository folder's name, followed by `/<root relative to the repository>` when they differ
  (`shop/android`); outside a repository `<parent folder name>/<root folder name>`, or the root's name when
  its parent is home; `daysSinceChange`: the root's own staleness, from the same reverse pass as the members' (the
  newest file below the root, matched folders and `.git` left out), so one recently edited `settings.gradle.kts` makes
  the whole group recent.
- Group bytes = sum of the members (top-most matches never overlap); count = number of members.
- Display line (CLI and app): `<label> · <Kind> · <n> folders`, size, safety (`review`), note
  `project untouched <n> days` from `daysSinceChange`. Example: `shop/android · Gradle · 40 folders`, 1.8 GB.
- Cleaning a group cleans each member exactly as a single candidate (Trash re-check §7.2 per member, one outcome per
  member). The group root and anything outside the members are never moved. A member that fails does not stop the
  others.
- Selecting: `fil clean <group id>` selects every member (§8.1); a member's own id selects that folder alone. In the
  app the group row's checkbox is `CleanupSelection.state(of: members)` / `toggleGroup(members)` and expanding it
  shows the members with their own checkboxes (§12.12).

#### 12.6.3 Tool homes are not projects

**[Exists]** (F-083, `ProjectArtifacts.swift:20-26`) `project-artifacts` skips (and does not descend into) every
folder whose path relative to home starts with a **hidden component** (`.<name>/…`: `.config`, `.local`, `.cache`,
`.npm`, `.nvm`, `.pyenv`, `.rbenv`, `.cargo`, `.rustup`, `.pub-cache`, `.bun`, `.deno`, `.vscode`, `.cursor`,
`.claude`, `.gradle`, `.m2`, …), or with one of the non-hidden tool homes `go`, `miniconda3`, `miniforge3`,
`mambaforge`, `anaconda3`. These folders hold installed tools and their environments (`~/.config/gcloud/virtenv`, pipx
venvs in `~/.local/pipx`, npm inside `~/.nvm/versions/node/*/lib/node_modules`, editor extensions with their own
`node_modules`), not the user's projects; removing them breaks the tool. The check is on the first component only: a
hidden folder deeper down (`~/work/app/.venv`, `~/work/.experiments/x/node_modules`) is matched as before. The list is
`Rules.toolHomes` (non-hidden names); other rules are not affected (`tagged-caches` still finds `~/.cache/<tool>`,
`pkg-caches` its fixed paths). The npx cache is a `pkg-caches` item (§6.7.1).

#### 12.6.4 Ranking

**[Exists]** (F-083, `orderForListing`, `Engine.swift:122`) The unit is a group or a candidate without a group; its days
are the group's `daysSinceChange` or the candidate's note days.

1. Staleness bucket: **stale** (untouched 90 days or more), then **idle** (30–89 days), then **recent** (under 30).
2. Within a bucket: unit bytes, largest first; ties by id.
3. Members of a group: adjacent, after their group's position, largest first, ties by id.

One sentence for the user (in the chapter and 05, not on each row): "Projects you have not touched for three months
come first, largest first; then those idle for a month; recently changed projects last." `project-artifacts` keep their
slots among all candidates (other rules stay largest first) and fill them in this order.

### 12.7 `large-old-files` and `old-installers`

**[Exists]** (F-077, `OldFiles.swift`) Both read the large-file table (§12.1), so neither sees a file under 50 MiB, and
make file candidates (§12.2). Both are `review` only, never preselected, Trash. Files with a hidden path component and
files below `Library` are left out (`visibleRecords`).

- `old-installers` (runs first): title "Old installers in Downloads", explanation "Disk images, installer packages and
  archives you downloaded a while ago; download them again if you need them." Files below `~/Downloads` (any depth,
  not inside a package) whose name ends (case-insensitive) with `.dmg`, `.pkg`, `.zip` or `.xip`, `added` more than 30
  days ago (D27); a file without an added time is left out. Only the added time counts, not the last use. Note
  `installer(daysSinceAdded:)`, text `downloaded <n> days ago`.
- `large-old-files`: title "Large files you have not touched in a while", explanation "Big files that were not
  changed, added or opened for months. Check each one before you move it." Files of at least 500 MiB anywhere in home
  except the excluded subtrees, packages, `Library` and hidden folders, whose
  `max(modified, added, accessed)` is more than 180 days ago (D28). Skipped: `links > 1` (moving one link frees
  nothing), `sharesAllBlocks` (an APFS clone frees nothing), VM and disk-image extensions `.qcow2`, `.vmdk`, `.vdi`,
  `.vhd`, `.vhdx`, `.utm`, `.hdd`, in use, and anything claimed by an earlier rule. At most the 200 largest that pass
  these checks. Note `largeOld(daysUntouched:)`, text `untouched about <n> days` (approximate: a read leaves no
  file-system event, so the access time may be stale after an incremental update).
- Caveat stated in the chapter, not in the UI: macOS updates the access time lazily (only when it is older than the
  modification time), so a file read often but last changed long ago can look older than it is. That is why the rule
  is `review`, says "untouched", and never "unused".

### 12.8 `android-system-images`

**[Exists]** (F-078, `AndroidImages.swift`) Allowed by the owner as a review item because an image is not part of an
emulator. Title "Unused Android system images". Explanation: "Android versions for emulators that no emulator uses;
Android Studio downloads them again when needed."

- SDK: `~/Library/Android/sdk` only. Images: tree nodes at exactly `system-images/<api>/<tag>/<abi>` whose folder
  has a `source.properties` or `package.xml` file (`lstat`).
- In use: the union of `image.sysdir.<n>` values (any `n`) in `config.ini` of every AVD folder: each child `*.avd` of an
  AVD root or of its `gradle-managed` folder, and each folder an `*.ini` file directly in the root names with `path=`
  or, without it, `path.rel=`. AVD roots: `~/.android/avd` and the folders of the environment (§13.6). Values trimmed,
  trailing `/` dropped; relative to the SDK; an absolute value counts only below the SDK. An image is in use when a
  value equals its path or lies below or above it. These small files are read directly, not through the scan tree; the
  emulator folders themselves are never candidates (D22).
- Fail safe: an AVD folder without a readable `config.ini`, a `config.ini` that names no image inside the SDK, an
  `*.ini` file that is unreadable or names no folder, or an AVD root that cannot be read (the default one too) → no
  image is reported.
- Note `androidSystemImage(name: "<api> <tag> <abi>")`, text `<name>, no emulator uses it`. Safety `review`.
  Removal Trash (not `sdkmanager --uninstall`: no Java, and it can be put back; the SDK manager finds packages by
  their folders). On the owner's Mac: `android-37.0 android-wear-signed arm64-v8a`, 2.3 GB.

### 12.9 Small changes

**[Exists]** (F-079)

- `app-caches`: `com.apple.SwiftUI.Drag-<UUID>` folders (44 on the owner's Mac, 1–3 MB each) are copies SwiftUI
  writes for a drag out of an app; the drop target copies the file during the drop, and the folder stays. A folder
  with that name prefix whose own `st_mtime` (`lstat`) is more than 24 hours old is `safe` with no note; a younger one
  stays `review` + `macOSComponent`.
- `simulator-runtimes`: a device-specific runtime (`runtimeIdentifier` `…SimRuntime.iOS-27-2-iPhone19-4`) and the
  release runtime `…iOS-27-2` would read the same, so `displayName` adds the variant, the `-`-joined parts of the last
  identifier component after the all-digit version parts: `iOS 27.2 (24B91016s, iPhone19-4)`. `slug` (the candidate
  id) does not change. No matching by version or build is added (a newer build may be the one Xcode needs).
- Gradle: `~/.gradle/caches` is one `pkg-caches` candidate (`build-cache-1`, `modules-2` and the per-version folders
  with their `transforms`). `~/.gradle/wrapper/dists` and the JDK archives belong to the `gradle-extras` pack (§13.7);
  the installed `jdks` and `daemon` stay out.

### 12.10 Duplicate large files (`duplicates`)

**[Exists]** (F-080, milestone M12: `Duplicates.swift`, `FileStamp.swift`; the re-check in `Engine.swift:464`) Files
of at least 50 MiB with the same content: Fil finds them on request, keeps one copy of each and offers the others for
the Trash. Used by `fil dupes` (F-104; `Sources/fil/Dupes.swift`, chapter 05 §11) and by the app's Cleanup tab (F-105;
`Sources/AppCore/DuplicateFiles.swift`, `Sources/FilApp/DuplicatesView.swift`, chapter 09 §9.6).
Decisions D55–D61 (§13.8). It reads file contents, so it never runs during `fil list`, `fil clean` or a refresh of the
Cleanup tab, and `duplicates` is **not** in `Rules.all`; the id is in `Rules.reservedPackIds`. ScanCore and the
snapshot did not change: the input is the large-file table (§12.1).

#### 12.10.1 Types

```swift
/// What must not change between the compare and the move. generation == 0 is never equal to anything.
public struct FileStamp: Sendable, Equatable { id: FileID, size, modifiedSeconds, modifiedNanoseconds, generation }
/// Carried by a candidate; checked right before its move (§12.10.5).
public struct DuplicateProof: Sendable, Equatable { stamp: FileStamp, keptPath, keptStamp: FileStamp, minBytes }

public struct DuplicateFile: Sendable, Identifiable {
    public enum Stays: String { case sharesData, hardLink, inRepository, inUse }
    // id "duplicates:<path relative to home>", path, added, stamp
    public let bytes: Int64          // what moving it frees
    public let stays: Stays?         // nil: may be moved
    public let alsoAt: [String]      // other hard links and full clones, not read
}
public struct DuplicateGroup: Sendable, Identifiable {
    // id "duplicates#<first 12 hex digits of the SHA-256>", size, sha256
    public let files: [DuplicateFile]        // keep order (§12.10.4): files[0] is kept by default
    public var offered: [DuplicateFile]      // all that may be moved but the first
    /// Candidates for the chosen files; nil when no file of the group would stay.
    public func candidates(moving: Set<String>) -> [Candidate]?
}
/// Live numbers of a compare, readable from any thread: files, totalFiles, bytes, totalBytes.
public final class DuplicateProgress: Sendable
public enum Duplicates {
    public static let ruleId = "duplicates", minBytes: Int64    // 50 MiB, ScanOptions.defaultLargeFileMin
    public struct Plan: Sendable { files: Int, bytes: Int64 }   // the most that is read
    public struct Skipped: Sendable { path: String, why: Reason }   // changed, unreadable(Int32), cloudOnly
    public struct Result: Sendable { groups, skipped, filesRead: Int, bytesRead: Int64 }
    public static func plan(tree:home:listed:isInUse:onlySizesOf:) -> Plan
    public static func compare(_:light:progress:cancel:) throws -> Result   // CancellationError
}
```

(Shortened; the source has the full declarations.) `groups` are sorted by the bytes the offered files free, most first.
`filesRead` and `bytesRead` count files read to the end. `candidates(moving:)` ignores ids of files that stay and ids of
other groups. `compare` blocks the calling thread until it ends.

#### 12.10.2 Plan: attributes only, no content is read

1. Input `tree.largeFiles`. Dropped: files outside home, with a hidden component or under `Library` (`visibleRecords`);
   excluded ones (`Rules.isExcluded`, and the virtual-machine suffixes of `OldFiles.swift`); files below `Music/Music`,
   `Music/iTunes`, `Movies/TV` (media outside the library packages) or `go/pkg/mod` (a list of this feature only); files
   below any **folder** of `listed` that is offered for removal.
2. Group by `logical`; keep groups of two or more files. `onlySizesOf` limits the plan to the size groups that hold
   the given file ids.
3. Files that are part of something take no part (`isPartOfSomething`): below a folder macOS shows as a single file, a
   project's build output or dependencies (the table of §12.6, listed or not), or a folder with a `CACHEDIR.TAG`.
   Without its file the first is damaged and the others no longer work.
4. One `getattrlistat` per remaining file, which does not follow symlinks (`FileFacts`): id, size, link count, flags,
   modification time, `ATTR_CMN_GEN_COUNT`, allocated size, private size, clone id, extended flags. A size or inode
   other than the record's, a generation of 0, or a path that is gone: skipped, `changed`. A placeholder: `cloudOnly`.
5. Files with the same inode collapse into one, then files that share all blocks and have the same clone id (a write to
   a clone gives it a new clone id, so equal ids mean equal contents). The others become `alsoAt` and are not read.
6. What moving a file frees (D56): the private size when the file may share or shares blocks, else the allocated size.
   "Shares all blocks" alone is not enough: a clone partly rewritten with the same bytes no longer has the flag and
   still shares almost all its blocks (measured: 65 MiB file, 4 MiB freed). The private size alone is not enough
   either: it is 0 for a compressed file.
7. `stays`, the first that applies: `hardLink` (more than one link), `sharesData` (the move frees less than 50 MiB),
   `inRepository` (an ancestor below home has `.git`, or is a bare repository with `objects` and `refs`; a `.git` at
   home does not count), `inUse` (one process snapshot). Such a file is never offered but may be the kept copy.
8. A group with fewer than two files, or with no file that may be moved, is dropped.

#### 12.10.3 Compare: content

1. Largest files first. Four `Thread`s with quality of service `.utility` and one page-aligned buffer each (64 KiB in
   step 3, 4 MiB in step 4). Each thread sets for itself (`IOPOL_SCOPE_THREAD`, nothing for the process): disk policy
   `IOPOL_UTILITY`; access-time updates off (else a compare would hide the files from `large-old-files`, which uses the
   access time, for 180 days); materialization of cloud files off. When the last cannot be set, the thread reads
   nothing: `unreadable(ENOTSUP)`. `light`: one thread, `.background`, `IOPOL_THROTTLE`.
2. Open with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` (a path that became a FIFO must not block), then one
   `fgetattrlist`: a regular file that is no placeholder, whose stamp equals the plan's with a generation other than 0.
   Gone, replaced or not regular is `changed`; a refused download is `cloudOnly`; other errors are `unreadable` with the
   system's number. Then `F_NOCACHE`; no `F_RDAHEAD` (measured: no gain).
3. SHA-256 (CryptoKit) of the first and last 64 KiB; regroup; drop groups that no longer qualify (§12.10.2 step 8).
4. SHA-256 of the whole file. The cancel token is checked before every read. At the end the bytes read equal the size
   and the stamp is unchanged, else the file is skipped as `changed`.
5. Group by digest. A cancelled run throws `CancellationError` and returns nothing.

Measured (12 files of 1.5 GiB): 1, 2, 4 and 8 readers give 1.2, 2.5, 4.0 and 4.0 GB/s; a cancel returns within a few
milliseconds. On the owner's home the plan leaves 29 files in 11 groups, 3.3 GB to read, out of 994 large files.

**Known limits**

- With two separate clone families of equal content none of the members is offered, because moving one member of a
  family frees nothing.
- Resource forks and extended attributes are not compared; only the content is.
- Package types that no installed app declares are unknown to macOS, so a file inside such a folder takes part.
- Whether a file is in use is looked up while planning, not again before the move.
- Duplicate candidates must not be removed in one run with candidates of other rules: a kept copy could lie in a folder
  that the same run moves. `fil dupes` and the app keep them apart (D58, D60).

#### 12.10.4 Which copy stays

D55. Order inside a group; the first file is kept, and every file with `stays` stays as well:

1. files that cannot be moved (`stays != nil`): when the other copy is a clone or a hard link, moving the independent
   copy is the only choice that frees anything;
2. files outside `~/Downloads` before files inside it (a download is usually the older of two copies, so "added first"
   alone would keep it and offer the copy the user filed);
3. earliest `added` (0 counts as latest);
4. shorter path, then byte order, so the result never depends on thread timing.

The user may choose the default kept copy for moving; the kept copy is then the first file not chosen. At least one file
of every group stays: `candidates(moving:)` returns nil otherwise. Copies are `review` file candidates (Trash), never
preselected. Fil does not replace a copy with an APFS clone (D61).

#### 12.10.5 Re-check before the move

**[Exists]** D57. `Candidate.duplicate` holds the candidate's own `FileStamp` and the kept copy's path and
`FileStamp`. In `executeReporting`, after the identity check of §7.2 and right before that item's own move
(`duplicateRefusal`, `Engine.swift:464`); a `duplicates` candidate without a proof, or one that names itself as the
kept copy, is refused:

1. The kept copy: walked from home without following symlinks (as §7.2); a regular file with its content on disk; stamp
   equal, generation not 0. It may have more than one link. Else `failed(.keptCopyChanged)`.
2. The candidate: stamp equal, generation not 0. Else `failed(.pathChanged)`.
3. The candidate still frees at least `minBytes` (50 MiB). Else `failed(.sharesData)`.

The APFS write counter (`ATTR_CMN_GEN_COUNT`) replaces a second hash. Measured on the kept copy:

| Change after the compare | Generation | Move |
|---|---|---|
| Extended attribute written; opened; mapped read-only; cloned | same | allowed |
| One byte changed and the modification time put back to the nanosecond | +1 | refused |
| Rewritten with the same bytes | +1 | refused |
| Mapped shared and writable | 0 | refused |
| Deleted; replaced by an equal file; replaced by a symlink to the candidate | - | refused |
| Candidate cloned or hard-linked meanwhile | same | refused (§7.2 step 4, step 3) |

A volume that does not count writes reports 0 and never gets a duplicate offered. The remaining window is that of §7.2;
the moved file is in the Trash and can be put back.

**[Exists]** (F-104) A run that mixes duplicates with other items touches nothing: every item fails with `mixedRun`. A
`flock` on the home folder is held from the re-check until the copy has moved, so two runs never move the last two copies;
a run that does not get it within 30 s (`lockTimeout`) fails the item with `duplicatesBusy`.

Texts of the failures: §7.1; note `duplicate(of:)`: §3.5. Fil.app has them in English and Turkish.

#### 12.10.6 Tests

**[Exists]** `Tests/CleanCoreTests/DuplicatesTests.swift`: fixtures only, fake `Trasher`; `compare` takes a test seam
called between reads.

| Case | Result |
|---|---|
| three plain copies | one group; the other copies offered |
| same size, one byte different in the middle; different first bytes | no group |
| all files clones of each other; a hard-link pair alone | not read, no group |
| clone pair or hard-link pair plus an independent copy | the pair stays, the independent copy is offered |
| clone partly rewritten, contents equal | not offered (`sharesData`) |
| sparse and dense, compressed and plain | found; the freed bytes are the allocated ones |
| unreadable; written, truncated or mapped for writing during the read; placeholder flag set by the seam | skipped with the reason; the placeholder is never read |
| replaced by a FIFO during the read | the move is refused; a new compare skips it as `changed` |
| each row of the table in §12.10.5 | as stated; when refused, the fake `Trasher` is not called |
| keep order of §12.10.4 with 1 and with 4 readers | the same result |
| `candidates(moving:)` with every file | nil |
| cancel during a read | `CancellationError` before the next read, no result |
| access times of all compared files; `getiopolicy_np` at process and thread scope of the caller | unchanged |
| `Rules.all`; `Rules.reservedPackIds` | no `duplicates`; it is reserved |

### 12.11 Rule order and ids after M10

**[Exists]** `xcode-derived`, `xcode-device-support`, `simulators-unavailable`, `simulator-runtimes`,
`xcode-archives`, `android-system-images`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, every rule pack in id
order (chapter 11 §6), `tagged-caches`, `app-caches`, `app-data-caches`, `logs`, `docker`, `old-installers`,
`large-old-files`, `trash`. The file rules run last but before `trash`, so every folder rule has claimed its paths
first. `duplicates` is in no order: it is not a rule (§12.10).

### 12.12 The app

**[Exists]** The Cleanup tab builds its groups from `Rules.all` (`Sources/AppCore/CleanupList.swift`) and the CLI's
completions from the same list, so a new rule appears in both without code. A new built-in rule or note needs in
`Sources/FilApp`: `rule.<id>.title` and `rule.<id>.explanation` with `tr` in `Localizable.xcstrings` (`CatalogTests`
fails without them), and a case in `CandidateText.text` (`CleanupView.swift`, an exhaustive `switch`). File candidates
and the `C` root go through `Cleanup.executeReporting` like all others.

**[Exists]** (F-083) Project groups in the app:

- AppCore: `CleanupGroup.rows: [CleanupRow]`, built from `items` in their order: `.item(Candidate)` or
  `.project(CandidateGroup, [Candidate])` (members adjacent, §12.6.4). `items`, `bytes` and the rule group's checkbox
  cover every member.
- FilApp: a `.project` row is collapsed by default: checkbox (`state(of: members)`, click → `toggleGroup(members)`),
  `<label> · <Kind> · <n> folders`, size, `project untouched <n> days`. Expanded: one ordinary row per member with its
  own checkbox.
- Confirmation sheet and progress: chapter 09 §9.3, §9.4. `RemovalPlan.items` lists every member.

### 12.13 Tests (fixtures only)

**[Exists]** All in `Tests/CleanCoreTests` and `Tests/ScanCoreTests` (files: §11), on fixtures from
`TestSupport`; never the real home, `~/.Trash`, `/private/var/folders` or an emulator. Fake `Trasher`,
fake `isInUse`, fake `CommandRunner` for git, fixture `userCacheRoot`. The plan of M10:

| Test | Covers | Issue |
|---|---|---|
| a fixture with every marker name (and `next.config.mjs`, a `.git` file, a folder named `package.json`) gets exactly the expected bits; `newestModified` equals the newest file `mtime` set with `utimes`; a full scan and an update after touching a file agree; the snapshot round-trips both | §12.1 | F-070 |
| files of 49 and 51 MiB with `largeFileMin` 50 MiB: one record with name, sizes and the three times set by `utimes`/`setattrlist`; a hard-linked and a cloned large file carry `links` and `sharesAllBlocks`; an update after deleting it drops the record; snapshot round-trip | §12.1 | F-071 |
| `makeFile`: regular file passes; symlink, folder, second hard link, other inode → nil; re-check of a file candidate that was replaced or became a folder → `pathChanged`; fake `isInUse` true → not reported | §12.2 | F-072 |
| an item inside each excluded subtree (`.Trash`, `.android`, `x.utm`, `Foo.app`, `Library/Developer/CoreSimulator`) is never a candidate of a generic rule | §12.2 | F-072 |
| location A: a Chromium folder with `Code Cache`, `GPUCache`, `Cache/Cache_Data`, `Service Worker/CacheStorage`, `Local Storage`, `IndexedDB`: the four caches are candidates with the right safety, `Local Storage` and `IndexedDB` never; a lone `Cache` folder without the Chromium siblings is not | §12.3 | F-073 |
| B, C, D: Crashpad `completed` yes, `pending` no; container `com.example/Data/Library/Caches` safe, `com.apple.x` review; group container review; running bundle id hides C; per-owner total under 50 MiB → nothing | §12.3 | F-073 |
| E with a fixture `C`: `org.example.app/com.apple.gpuarchiver` candidate, `org.example.app/other`, `T/x`, `X/y` never; running `org.example.app` hides `org.example.app.helper/com.apple.metal`; `C` a symlink or owned by someone else → nothing; execute moves a `C` item (fake Trasher), refuses `C` itself, a path outside home and `C`, and an ancestor swapped for a symlink | §12.4 | F-074 |
| CACHEDIR.TAG with the signature → candidate; wrong signature or under `Library` → not; a tagged folder inside another tagged folder → only the top | §12.5 | F-076 |
| each ecosystem row of §12.6 matches with its marker and not without; `~/.gradle` never; staleness: sources touched 400 days ago vs 2 days ago orders the stale project first; a `node_modules` tracked by git (fake runner lists a file below it) is dropped; git failing drops that repository's matches with the skipped line; a match outside any repository needs no git | §12.6 | F-075 |
| `old-installers`: `.dmg` added 40 days ago → candidate; 10 days → not; `.DMG` matches; `.dmg` inside `Foo.app` → not; `large-old-files`: 600 MiB untouched 200 days → candidate; accessed 10 days ago → not; hidden path, `Library`, `.qcow2`, hard link, clone → not; 201 files → 200 | §12.7 | F-077 |
| SDK with two images, one named by an AVD (relative with trailing `/`; absolute below the SDK; `path=` outside `~/.android/avd`; `gradle-managed`) → only the other; AVD without `config.ini` or without `image.sysdir` → nothing | §12.8 | F-078 |
| `SwiftUI.Drag` 2 days old → safe, 1 hour → review; runtime `displayName` with and without a variant; slug unchanged | §12.9 | F-079 |
| Gradle build: a root with `settings.gradle.kts` and `.gradle`, five modules `feature/<x>/impl` each with `build.gradle.kts` and a 2 MiB `build`: one group, id `project-artifacts:<root>#gradle`, 6 members, bytes = sum, label `<parent>/<root>`; member ids equal those of F-075; a second build with its own settings file → a second group | §12.6.2 | F-083 |
| a single match → `group == nil`; a repository (fake git lists nothing) with `node_modules` at its root and in `packages/a`, `packages/b` → one `js` group at the repository root, label the repository's name; the same repository with `android/settings.gradle` and two module `build` folders → a separate `gradle` group labelled `<repo>/android`; a repository rooted at home → no group by rule 2 | §12.6.2 | F-083 |
| `build` next to Gradle, `pubspec.yaml` and an `.xcodeproj` gets kinds `gradle`, `dart`, `xcode`; `target` with `Cargo.toml` and `pom.xml` → `cargo` | §12.6.1 | F-083 |
| group root with a file touched 2 days ago while every module is 400 days old → the group's `daysSinceChange` is 2 and it ranks in the recent bucket | §12.6.2 | F-083 |
| ranking: A 2 MiB 400 days, B 5 GiB 100 days, C 3 GiB 10 days, group D 1 GiB 200 days (3 members) → order B, D, D's members, A, C; other rules stay largest first | §12.6.4 | F-083 |
| `resolve`: the group id selects its members in order; a member id selects one; execute (fake Trasher) moves exactly the members and never the root; a member swapped for a symlink → that one `pathChanged`, the others `trashed` | §8.1, §12.6.2 | F-083 |
| tool homes: `.npm/_npx/abc/node_modules`, `.config/gcloud/virtenv/lib/x/__pycache__`, `.local/pipx/venvs/y/…/__pycache__`, `.nvm/versions/node/v22/lib/node_modules/npm/node_modules`, `.vscode/extensions/e/node_modules`, `go/pkg/mod/m/node_modules`, `miniconda3/lib/__pycache__` → no `project-artifacts` candidate; `work/.exp/app/node_modules` and `work/app/.venv` still are | §12.6.3 | F-083 |
| `pkg-caches`: default `.npm/_npx` with content → one candidate `pkg-caches:.npm/_npx`, review; npm reporting a custom cache folder → `<it>/_npx`; no `_npx` → none; `_cacache` unchanged | §6.7.1 | F-083 |
| CLI golden output (fixture): group line, `--expand` member lines, `--json` `group` keys and `groups` array; `fil clean <group id>` dry run; AppCore: `CleanupGroup.rows` gives a `.project` row, `toggleGroup(members)` checks all members, `RemovalPlan.items` has every member | 05 §5, §6; §12.12 | F-083 |

`CatalogTests` and `CompletionTests` must pass after each item (they check every rule in `Rules.all`).

### 12.14 M10 decisions and open questions

The owner confirms or reverts each in F-082. A reverted decision changes this section first.

- **D22** (owner decision) Virtual machines and emulators are left alone: no Android emulator snapshot rule, no rule for
  available simulator devices, nothing in UTM, Parallels, VMware, OrbStack, Docker data (except the `docker` rule) or
  Claude `vm_bundles`; the generic rules skip those subtrees by name.
- **D23** M10 finds data by layout and markers (Chromium cache layout, container caches, Metal shader caches, the
  CACHEDIR.TAG standard, per-ecosystem project markers), not with one rule per app.
- **D24** The scan records folder facts (marker bits, newest modification time) and a large-file table (≥ 50 MiB) as
  part of every scan, at the cost of three time attributes per entry and 8 bytes per folder, within the budget of
  chapter 01 §12; if the budget is missed, `ATTR_CMN_ACCTIME` is dropped first (`large-old-files` then uses modified
  and added only).
- **D25** A cache in use by any process (its working directory, root or an open file lies in it, §12.15) is not
  reported; a cache inside app data (§12.3) is not reported while its app runs.
- **D26** `app-data-caches` reports an owner's caches only when they reach 50 MiB together; Chromium caches and
  Metal caches are `safe`, Service Worker storage, group containers and Apple items `review`.
- **D27** `old-installers`: `.dmg`, `.pkg`, `.zip`, `.xip` in `~/Downloads` added more than 30 days ago, `review`.
- **D28** `large-old-files`: at least 500 MiB, untouched (changed, added and read) for more than 180 days, outside
  `Library` and hidden folders, at most 200, `review`.
- **D29** A folder tracked by git is never a project artifact; without a working `git`, artifacts inside repositories
  are not listed.
- **D30** The first Trash move outside home is the per-user cache folder `C`, and only `C`.
- **D31** Duplicates (§12.10) read file contents and run only on request. The engine was built in M12 (F-080).
- **D32** The Maestro output folder (12 GB) gets no rule of its own (D23); its big runs are not reachable by
  `large-old-files` (hidden folder) either. Open question 5.

- **D33** (F-083) `project-artifacts` shows one line per project group: a Gradle build (its settings folder), else a
  git repository, else one project; at least two folders. Members are cleaned one by one, never the root.
- **D34** (F-083) Project ranking: untouched 90 days or more, then 30–89, then under 30; within each, largest first.
- **D35** (F-083) Tool homes are not projects: `project-artifacts` skips every top-level hidden folder of home and
  `go`, `miniconda3`, `miniforge3`, `mambaforge`, `anaconda3`. A project kept in such a folder (`~/.dotfiles`) is not
  listed.
- **D36** (F-083) npx's cache (`<npm cache>/_npx`) is one `pkg-caches` item, `review`.

Open questions, with the answers of 2026-12-22 (measured on the owner's Mac; open ones are in F-108):

1. AVD and SDK folders outside the defaults (`ANDROID_AVD_HOME`, `ANDROID_HOME`): **AVD folders yes** (F-102, §13.6),
   because an image used only by an AVD elsewhere was offered as unused. A moved SDK is not listed, which is safe.
2. Should `pkg-caches` skip `~/.gradle/caches` while a Gradle daemon runs? **Yes**, by the in-use check for the whole
   rule (F-102, §13.5).
3. A sub-heading per owner app inside `app-data-caches`? **No**: rule packs now group the big apps; the owner stays on
   each row.
4. `~/.gradle/wrapper/dists` and `~/.gradle/jdks`: both in the `gradle-extras` pack, of `jdks` only the leftover
   archives (F-103, §13.7).
5. Hidden tool output folders such as `~/.maestro/tests`: **no rule** (D32 stays). Maestro deletes runs older than 14
   days itself, and no other tool with such a folder is known. The Disk Map shows it.
6. (F-083) Should the stale bucket hide units under 10 MB behind "and <n> small projects" in the CLI? **No**: every
   unit is listed, small ones last within their bucket; hidden rows would hide ids that `fil clean` accepts.

### 12.15 As built (F-072–F-079, F-083)

From the commits `e8afdee`, `11d9ea2` (F-072), `ada8207` (F-073), `a7a4139` (F-074), `7782285` (F-075), `5010c32`
(F-076), `3298acc` (F-077), `ec106a9` (F-078), `3aee22c` (F-079), `50aa582`, `68ac691`, `5897add` (F-083):

- **In-use check** (F-072, `OpenPaths.swift`). Not `proc_listpidspath`, as first planned: it matches the exact path
  only, so a folder with an open file or a working directory below it counted as free. Once per rule run, every
  process of this user is read: current directory, root directory and open vnode descriptors, into a sorted,
  deduplicated list of real paths. A candidate is in use when one of them is its real path or lies below it (`/`
  boundary). Mapped files (dylibs, memory-mapped databases) are **not** read: walking every process's regions cost
  about 6 s on the owner's Mac, and an app that maps a file also keeps its directory or other files open. Fil's own
  process, processes of other users and processes that may not be read are skipped; an unreadable process list counts
  everything as in use.
- **Excluded subtrees** (F-072): a generic folder candidate that contains an excluded package or subtree is dropped
  (checked on the scan tree); subtree patterns match case-insensitively.
- **`app-data-caches` A–E** (F-073): grouped per owner with the 50 MiB threshold; an owner whose app runs is skipped,
  matched by bundle id, helper id, group-container suffix or app name.
- **Location E** (F-074, `UserCaches.swift`, `AppDataCaches.swift`). Each cache is measured with `Scanner.scan`; its
  newest file change is kept, and a cache changed in the last **7 days** is `review`, not `safe` (it may belong to an
  app running under another id). Running apps are found by executable path: for every process `proc_pidpath`, then
  the `CFBundleIdentifier` of each `.app` folder on that path and of each helper app directly in the outermost app's
  `Contents/Frameworks` (catches Electron helpers such as `com.<vendor>.Electron.helper`). `execute` takes `C` as a
  second re-check root and moves only those three folder names. Nothing else under `/var/folders` is read.
- **`project-artifacts`** (F-075, F-083, F-102): as in §12.6. A repository at home, or a group root equal to home,
  forms no group. `fil clean` prints group lines only when at least 2 members are chosen. Shell completion offers rule
  ids and `<pack>/<entry>` selectors, not group ids.
- **`old-installers`** (F-077): its age is the added time alone. `large-old-files` uses max(modified, added, accessed);
  its limit of 200 is applied after the claim check, so claimed files do not use up places.
- **npm** (F-083): a custom npm cache makes `_npx` `careful` too.

## 13. M12 · Safer cleaning

**[Exists]** (F-102, F-103) Each point was reproduced on 0.7.1 and fixed for M12.

### 13.1 Git-tracked folders after a case-only rename (F-102)

After `mv src Src` the index of a repository on a case-insensitive volume keeps `src`, so `git ls-files -- Src/build`
prints nothing and a tracked build folder was offered. The query passes each path as `:(icase,literal)<path>`
(`gitPathspecs`, `ProjectArtifacts.swift:211`). Git folds ASCII letters only, so a path with other letters is passed
as `:(icase,glob)` with `*` for each run of them, once for the path and once with `/**`. The answers are compared with
`PackPattern.foldKey` on both sides, so the wider pattern cannot drop another folder.

### 13.2 Refused matches stay refused (F-102)

A `project-artifacts` match dropped because git tracks it, because git could not be asked, or because it is itself a
repository or worktree, is **claimed** (§4.2), as `RulePacks.run` does with declined matches: no later rule offers it.
Before, `tagged-caches` offered a tracked Cargo `target`. `tagged-caches` also asks git about each of its own matches
inside a repository, with the same query and the same failure behaviour (§12.5).

### 13.3 The user's choices in the checkbox list (F-102, D64)

`CleanupSelection` (`Selection.swift`) stores the user's explicit choices apart from the selection, by candidate id,
with the safety the item had when it was last seen. They are kept when an id disappears (a stopped refresh empties the
list). `update(candidates:)` computes the selection of the present, actionable items: the user's choice when there is
one, else checked when `safe`.

- An item the user unchecked stays unchecked after Refresh, Stop, Refresh; an untouched `safe` item is checked again.
- An item without a user choice that becomes `review` (its app started) is unchecked.
- An explicit "on" is dropped when the item becomes `careful`: it needs a new confirmation.
- A group checkbox is an explicit choice for each member it changes.
- `toggleGroup` on a group with only careful items clears those that are checked. With none checked, the group state is
  `unavailable` and the checkbox is disabled (careful items are never checked in bulk).
- `forgetChoice(_:)` drops the choice of an item that was cleaned (`AppModel.finishRemoval`): what appears there later
  is new data.

### 13.4 `docker` only on this Mac (F-102, D65)

The Docker client follows its current context and `DOCKER_HOST`, so it could measure and prune a remote server. Before
the query of §6.11 Fil runs `docker context inspect --format {{.Endpoints.docker.Host}}` (it also reports
`DOCKER_HOST`) (`Docker.swift:97-137`). Anything but a `unix:///` socket gives no candidate and one skipped line,
`docker: the current engine is not on this Mac (<host>); it is not listed`. The query and both removal commands name
the socket with `-H`, so a later context switch cannot redirect them; `BUILDX_BUILDER=default` does the same for the
builder (§7.3). Limit: a unix socket that forwards to another computer counts as local.

### 13.5 Package caches in use (F-102, D66)

The in-use check applies to every `pkg-caches` location of at least 1 MiB (`Rules.swift:230-264`). A location in use
gives no candidate, stays claimed, and adds one skipped line, so a cache of many GB does not vanish silently:

- `~/<path> is in use and not listed`;
- Gradle: `~/.gradle/caches is in use and not listed; gradle --stop ends idle daemons`;
- Go: `~/<path> is in use; the Go caches are not listed`. `go clean` is offered for neither when one of the two is in
  use.

The check runs when the rules run, not again before the removal. `homebrew-cache`, `app-caches` and `logs` have no
in-use check; whether they get one is an owner question (F-108).

### 13.6 AVDs outside the default folder (F-102)

`android-system-images` (§12.8) also reads the AVD folders of `$ANDROID_AVD_HOME`, `$ANDROID_USER_HOME/avd`,
`$ANDROID_EMULATOR_HOME/avd` and `$ANDROID_SDK_HOME/.android/avd` when Fil inherits these variables
(`AndroidImages.swift:45`); only for the real home, injected in tests. This only removes candidates; a named folder
that is missing, relative or unreadable means no candidates, and no AVD folder becomes a candidate (D22). Limit:
Fil.app starts from launchd and does not see variables set in a shell.

### 13.7 Archives of Gradle's downloaded JDKs (F-103)

Gradle leaves the downloaded `.tar.gz` or `.zip` next to the JDK it unpacked in `~/.gradle/jdks` and uses it again
only when that folder is gone. The entry `gradle-extras/jdk-archives` (`rules/packs/gradle-extras.json`) offers
`.gradle/jdks/*.tar.gz` and `.gradle/jdks/*.zip` (kind `installers`, `review`, files of 50 MiB or more, at least one
day old). The installed JDK folders stay out: they come back only when the build names a download repository. The pack
summary says so in both languages.

### 13.8 Decisions of M12

The owner confirms or reverts each in F-108. Engine decisions D62 and D63: chapter 03 §5.8; D67: chapter 11 §12.

- **D55** (F-080) Kept copy of a duplicate: one that cannot be moved, else outside `~/Downloads`, else added first, else
  the shortest path. The user can choose another.
- **D56** (F-080) Freed bytes of a duplicate come from the private size, not from "shares all blocks"; a copy that would
  free less than 50 MiB is never offered.
- **D57** (F-080) Right before the move both files must have the identity and APFS write counter recorded around the
  hash; no second hash.
- **D58** (F-104) Its own command: `fil dupes` lists, `fil dupes <id>... --yes` cleans in the process that compared. Not
  a rule of `fil list` or `fil clean`.
- **D59** (F-080) It looks at visible folders of home outside `Library`, not at excluded ones and not below a folder
  another rule lists. Files in a git repository stay, but may be the kept copy.
- **D60** (F-105) In the app: a section at the end of the Cleanup tab, started by a button, with its own progress and
  its own confirmation.
- **D61** (F-080) A copy is never replaced by an APFS clone: Fil would create files in user folders, the inode would
  change under hard links and aliases, and nothing is freed before the Trash is emptied either.
- **D64** (F-102) The user's checkbox choices are remembered apart from the automatic ones (§13.3).
- **D65** (F-102) `docker` works only with an engine on this Mac (§13.4).
- **D66** (F-102) The in-use check covers `pkg-caches` (§13.5), not yet `app-caches` and `logs`.

### 13.9 Tests

**[Exists]** Fixtures only (§12.13). Real git: a committed `src/build`, then a case-only rename of `src` → no candidate
(`ProjectEcosystemTests`); a tracked `target` with `CACHEDIR.TAG` → no candidate of any rule (`TaggedCachesTests`).
Selection: each bullet of §13.3, through `update(candidates: [])` too (`SelectionTests`). Docker with a fake runner:
`unix://` → `-H` in every argv; a remote host → no candidate, one skipped line, no `system df` call; `pkg-caches` with a
fake `isInUse`: the cases of §13.5 (`ToolTests`). AVD: an image used only through an injected folder → no candidate; an
unreadable or missing one → none at all (`AndroidImagesTests`).

## As built

M10: §12.15. M12:

- **F-102 (e797789, 361164a, 8ba62c0, a520991, 0c8cc1b, a31e4ca).** §13.1–§13.6 and `onResult` (§7). Then: build folders
  that are a git worktree (d8676aa), always the builder of the local Docker engine (12a4993).
- **F-103 (a0c8161, 668895d).** The two pack entries of §13.7 and chapter 11 §13.
- **F-080 (1d8b639, 95c23e9).** The engine of §12.10. Added to the design while building: files inside document
  packages, build folders, tagged caches and Go's module cache take no part; bare repositories count; a duplicate
  without a proof is refused.
- **F-104 (4d04b30, be98f35, 5049564, 4031bf0, b554641, bb159c4).** `fil dupes`, the permanent wording of `fil list`. In
  CleanCore: a lock so that two runs never move the last two copies (`duplicatesBusy`), and a run that mixes duplicates with
  other items is refused (`mixedRun`), §12.10.5. Commands are quoted where they are shown.
- **F-105 (9a7c5fc, d3fcb61, cc27e97, 8507dd7).** The app's duplicates section, live progress through `onResult`, the strings
  of the new failures: chapter 09 As built.

## Glossary additions

- `Safety`: `safe`, `review`, `careful`.
- `Removal`: `trash`, `command(argv:)`, `none`.
- Candidate id: `<rule id>:<path relative to home>`; external: `simulator-runtimes:<platform>-<version>-<build>`,
  `docker:build-cache`, `docker:dangling-images`.
- Rule ids: §12.11; not in `Rules.all`: `duplicates`.
- M10: folder facts (`DirMarker` bits, `newestModified`), large-file table (`LargeFile`, `largeFileMin`), file
  candidate (`isFile`), in-use check (`isInUse`, `OpenPaths`), excluded subtrees, owner label, Chromium data folder,
  per-user cache folder `C` (`userCacheRoot`), CACHEDIR.TAG signature, staleness (`daysSinceChange`).
- F-083: `ArtifactKind`, project group (`CandidateGroup`: `id`, `label`, `kind`, `root`, `daysSinceChange`), group
  root, group id `project-artifacts:<root relative to home>#<kind>`, staleness buckets (stale, idle, recent), tool
  homes (`Rules.toolHomes`), `CleanupRow` (AppCore).
- F-080: `DuplicateFile`, `DuplicateGroup`, `DuplicateProgress`, `DuplicateProof`, `FileStamp`, kept copy, freed bytes.
- `CandidateNote` cases: §3.5.
- `skippedCommands`: one line per tool that was skipped, failed or timed out.
- Claim, claimed ancestor: §4.2.
- Tree candidate / external candidate: §4.1 / §4.3.
- Tool names (cache key): `brew`, `npm`, `pnpm`, `yarn`, `go`, `pip3`, `uv`.
- `tool-paths.json`: the tool-path cache, §6.7.5.
- Custom cache location: §6.7.3.
- `FileID` (`dev`, `ino`) on `Candidate`.
- `Outcome`: `trashed`, `commandRan`, `commandShared`, `nothingToDo`, `failed`; `Failure`: §7.1.
- Query timeout 3 s; removal timeout 600 s with 5 s grace.
- `CleanupSelection`, `GroupSelectionState` (`on`, `off`, `mixed`, `unavailable`).
