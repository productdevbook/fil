# 04 Cleanup

What Fil offers to remove, how big each item is, how safe it is to remove, and how it is removed.
This chapter supersedes `docs/specs/cleanup-rules.md`. Every statement of that spec was checked against
`Sources/CleanCore/*.swift` and `Sources/fil/Cleanup.swift`; where they differed, this chapter follows the
code and says so ("Spec said ...").

Status tags: **[Exists]** is in the code (file:line), **[Change]** is in the code and changes here (reason and
issue), **[New]** does not exist yet.

## 1. Goal and scope

- **[Exists]** Fil tells the user what can be removed, how many bytes each item takes and how safe removal is.
  Every size of an item inside home comes from the scan engine's `DiskTree` (`totalAlloc`, on-disk allocated
  bytes); no rule walks the disk again (`Model.swift:140`).
- **[Exists]** Items inside home are moved to the Trash (`Engine.swift:153-165`).
- **[Exists]** Items whose data a tool owns (simulators, simulator runtimes, Go caches, Docker) are removed
  by that tool's own command. These removals are permanent (see §7.3 and #8).
- **[New]** (M10) Rules that find reclaimable data by layout and markers rather than per app, large and old files,
  and the per-user cache folder outside home: §12.

## 2. Module layout

- **[Exists]** Library target `CleanCore` depends on `ScanCore`. The `fil` executable (`list`, `clean`)
  depends on `CleanCore` (`Sources/fil/Cleanup.swift`).
- **[Exists]** `ScanCore` provides `DiskTree.node(at path: String) -> Int?`: absolute path inside `rootPath`
  to directory node id, walking components from the root through per-node child lists that are synced
  lazily under a lock (`DiskTree.swift:491`). Spec said "a child-name lookup built once on first use".
- **[Exists]** `fil list` and `fil clean` get the tree as `fil scan` does: `Snapshot.load`, then
  `Incremental.update`; a full `Scanner.scan(home)` when there is no usable snapshot; then `Snapshot.save`
  (or `Snapshot.advance` when no events arrived). Hard links are counted tolerantly
  (`ScanOptions(strictHardlinks: false)`) (`Cleanup.swift:38-62`).
- **[Exists]** Source files: `Model.swift` (types, `RuleContext`), `Rules.swift` (the rules),
  `Engine.swift` (scan, resolve, execute), `Selection.swift` (interactive selection model), `Tools.swift`
  (tool environment, locator, cache-path discovery, `tool-paths.json`), `Commands.swift` (runners),
  `Simctl.swift`, `Docker.swift`.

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

**[Exists]** (`Model.swift:41-66`)

| Field | Type | Meaning |
|---|---|---|
| `id` | `String` | Stable id, see §3.4. |
| `ruleId` | `String` | Id of the rule that produced it. |
| `path` | `String` | Absolute path; for Docker a label (`docker:build-cache`); for a runtime its `path` or, when empty, its identifier. |
| `bytes` | `Int64` | Tree candidates: `DiskTree` `totalAlloc` of the node. External: the tool's figure. |
| `safety` | `Safety` | §3.1. |
| `note` | `CandidateNote?` | §3.5. Spec said `String?`. |
| `removal` | `Removal` | §3.2. Init default `.trash`. |
| `isActionable` | `Bool` (computed) | False when `removal == .none`. |

**[Change]** (#3) New stored field `fileID: FileID?` with `public struct FileID: Sendable, Equatable { let dev:
dev_t; let ino: ino_t }`, filled by `RuleContext.make` from the `lstat` it already performs
(`Model.swift:144-145`). Nil for external candidates (`makeExternal`). Init parameter `fileID: FileID? = nil`.
Used by the trash re-check (§7.2).

**[New]** (F-083) New stored field `group: CandidateGroup?` (init default `nil`): the project group a
`project-artifacts` folder belongs to (§12.6.2). `public struct CandidateGroup: Sendable, Hashable { id: String;
label: String; kind: ArtifactKind; root: String; daysSinceChange: Int }`. A group is a way to show and select
candidates together; it is never a removal target itself: every member keeps its own `path`, `fileID`, id and Trash
re-check, and `group.root` is never moved.

### 3.4 Ids

- **[Exists]** Tree candidates: `"<rule id>:<path relative to home>"`, e.g.
  `xcode-derived:Library/Developer/Xcode/DerivedData/App-abc` (`Model.swift:149`).
- **[Exists]** External candidates: `"<rule id>:<key>"` (`Model.swift:158`):
  - `simulator-runtimes:<platform>-<version>-<build>`, e.g. `simulator-runtimes:tvOS-27.0-24J360`
    (`Simctl.swift:26`). `platform` is the first `-`-separated part of the last `.`-separated part of
    `runtimeIdentifier` (`xrOS` stays `xrOS` in the id; the display name says `visionOS`). Missing
    `version` or `build` becomes `?`.
  - `docker:build-cache`, `docker:dangling-images`.
- **[Exists]** Rule ids, in run order: `xcode-derived`, `xcode-device-support`, `simulators-unavailable`,
  `simulator-runtimes`, `xcode-archives`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, `app-caches`,
  `logs`, `docker`, `trash` (`Rules.swift:6-79`).
- **[Change]** (M10) New rule ids `android-system-images`, `tagged-caches`, `app-data-caches`, `old-installers`,
  `large-old-files`; run order in §12.11. File candidates use the same id form (path relative to home); items in the
  per-user cache folder use `C/<path relative to it>` (§12.4).
- **[New]** (F-083) Group ids: `project-artifacts:<group root relative to home>#<kind>`, e.g.
  `project-artifacts:work/sayfa/sayfa-depo-main/android#gradle` (`<kind>` from §12.6.1). A group id is a selector
  (§8.1), not a candidate id; member ids do not change.

### 3.5 CandidateNote

**[Exists]** `public enum CandidateNote` (`Model.swift:17-39`). The CLI prints `description`.

| Case | `description` | Used by |
|---|---|---|
| `appRunning` | `app is running` | `app-caches` |
| `macOSComponent` | `macOS component` | `app-caches` |
| `emptyTrashInFinder` | `Empty the Trash in Finder` | `trash` |
| `projectArtifact(kind:daysSinceManifest:)` | `<kind>, project untouched <n> days` (days since the project's sources changed, §12.6; `Model.swift:38`) | `project-artifacts` |
| `simulatorRuntime(name:)` | `<name>, no simulator uses it` | `simulator-runtimes` |
| `dockerEstimate` | `size reported by Docker; its disk image shrinks later` | `docker` |
| **[Change]** (#2) `customCacheLocation(tool:)` | `<tool> keeps its cache in a non-default folder` | `homebrew-cache`, `pkg-caches` |
| **[New]** (F-072) `appData(app:)` | `<app>` | `app-data-caches`, `tagged-caches` |
| **[New]** (F-077) `installer(daysSinceAdded:)` | `downloaded <n> days ago` | `old-installers` |
| **[New]** (F-077) `largeOld(daysUntouched:)` | `untouched about <n> days` | `large-old-files` |
| **[New]** (F-078) `androidSystemImage(name:)` | `<name>, no emulator uses it` | `android-system-images` |

Spec said the project note is "untouched 143 days" and the Docker note "the Docker disk image shrinks later". Before
F-075 the project note was `<kind>, manifest untouched <n> days` (days since the sibling manifest changed).

### 3.6 Rule and RuleContext

- **[Exists]** `public struct Rule { id, title, explanation; func candidates(_ ctx: RuleContext) async ->
  [Candidate] }` (`Model.swift:68-75`). `explanation` is one sentence a non-developer understands. Spec said
  `candidates` is synchronous; it is `async` because tool answers are awaited.
- **[Exists]** `RuleContext` (`Model.swift:78-161`) holds:
  - `home`: the tree's `rootPath` (not the string passed to `scan`) (`Engine.swift:60`);
  - `tree`, a child index built once from the tree (dead nodes skipped);
  - `runningBundleIds`: bundle ids of `NSWorkspace.shared.runningApplications`, read once when the scan of
    rules starts (`Engine.swift:59`);
  - `isRealHome`: `realpath(home) == realpath(NSHomeDirectory())` (`Engine.swift:31-33`);
  - `tools`: the `ToolQueries` started before the tree was loaded (§5.3);
  - `skippedCommands: [String]`, the claim sets (§4.2), and `homeDev` (`stat(home).st_dev`, falling back to
    `tree.rootDev`).

### 3.7 Scan result

**[Exists]** `Cleanup.Scan { home, candidates, skippedCommands, ruleTimes }` (`Engine.swift:23-29`).
`candidates` are sorted by `bytes`, largest first, across all rules. `ruleTimes` is seconds per rule in run
order (`fil list --timings` prints it). `skippedCommands` order: the "not the real home" reason (if any),
then cache-path notes (sorted), simulator notes, Docker notes (`Engine.swift:62-73`).

## 4. Common candidate checks

### 4.1 Tree candidates (`RuleContext.make`)

**[Exists]** (`Model.swift:137-151`) A tree node becomes a candidate only when all hold, in this order:

1. `totalAlloc >= 1 MiB` (`1 << 20` = 1,048,576 bytes). Spec said "1 MB".
2. Its path starts with `home + "/"`.
3. It is not claimed and has no claimed ancestor (§4.2).
4. Unless `removal == .none`: it is not an ancestor of a claimed candidate (§4.2).
5. `lstat(path)` succeeds, it is a **directory** (`S_IFDIR`; a symlink or a file fails), and `st_dev ==
   homeDev`. Spec said "exist, not be a symlink"; the code requires a plain directory.

Then the path is claimed and every ancestor below home is added to `claimedAncestors`.

Because `DiskTree` holds directories only, a loose file (e.g. `~/Library/Logs/foo.log`) is never a candidate.

### 4.2 Claims

- **[Exists]** Rules run in the order of §3.4. A path claimed by an earlier rule, or any path below it, is not
  reported again (`isClaimed`, `Model.swift:126-134`). Example: `~/Library/Caches/Homebrew` is reported by
  `homebrew-cache`, not again by `app-caches`.
- **[Exists]** A folder that contains a claimed candidate is not reported as a removable candidate itself
  (`claimedAncestors`, `Model.swift:89,143`). Example: Yarn reports `~/Library/Caches/Yarn/v6`, so
  `~/Library/Caches/Yarn` is not an `app-caches` candidate.
- **[Exists]** The info-only `trash` candidate is exempt from rule 4.1.4 (`Model.swift:142-143`).

### 4.3 External candidates (`RuleContext.makeExternal`)

**[Exists]** (`Model.swift:155-160`) `simulator-runtimes` and `docker`: data lives outside the home tree.
Only check: `bytes >= 1 MiB`. No path check, no claim. `bytes` is the tool's own figure.

## 5. Tools

### 5.1 Running a query

**[Exists]** `SystemCommandRunner.run(_ argv:, timeout:)` (`Commands.swift:22-82`):

- swift-subprocess, absolute `argv[0]`, argv array, never a shell string.
- Child in its own session (`createSession = true`); teardown = SIGKILL to the process group, no grace.
- Working directory: home (so no project-local config is picked up).
- `PATH` = `<dir of argv[0]>:<dir of realpath(argv[0])>:<inherited PATH or /usr/bin:/bin>` (npm, pnpm,
  yarn are `#!/usr/bin/env node` scripts).
- Quiet environment (`Commands.swift:27-31`), added to the inherited one:

  | Variable | Value |
  |---|---|
  | `HOMEBREW_NO_AUTO_UPDATE` | `1` |
  | `HOMEBREW_NO_ANALYTICS` | `1` (spec did not list it) |
  | `NO_UPDATE_NOTIFIER` | `1` |
  | `npm_config_update_notifier` | `false` |
  | `COREPACK_ENABLE_NETWORK` | `0` |
  | `COREPACK_ENABLE_DOWNLOAD_PROMPT` | `0` |
  | `PIP_DISABLE_PIP_VERSION_CHECK` | `1` |
  | `GOTOOLCHAIN` | `local` |

- Output limits: stdout 16 MiB, stderr 1 MiB.
- Timeout: `ToolEnvironment.timeout`, default **3 s** per query (`Tools.swift:20`). A timer task races the
  command; the first to finish wins, cancelling the other kills the child's process group.
- Result `CommandResult`: `.success(stdout)` (exit 0), `.failed(reason)` (non-zero exit, signal or launch
  error; reason = termination status + first stderr line, at most 200 chars), `.timedOut`.
- `CommandRunner` is a protocol; tests inject a fake and never need real tools.

### 5.2 Finding binaries

**[Exists]** `ToolLocator.find` (`Tools.swift:51-75`): first executable match in
`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `~/.cargo/bin`, `~/Library/pnpm`, `~/.docker/bin`,
`~/.orbstack/bin`, `/usr/bin`, `/bin`. `/usr/bin/pip3` is a stub that may open the "install command line
tools" dialog; it is used only when `/Library/Developer/CommandLineTools/usr/bin/pip3` or
`/Applications/Xcode.app/Contents/Developer/usr/bin/pip3` is executable.

### 5.3 When queries run

- **[Exists]** `Cleanup.startToolQueries(home:)` starts three tasks concurrently, before the tree is loaded,
  so they overlap snapshot load and incremental update: cache paths, simulators (two queries, concurrent),
  Docker (`Engine.swift:44-47`, `Tools.swift:92-97`). The CLI calls it through the older name
  `startSimulatorQuery(home:)` (`Cleanup.swift:40`, `Engine.swift:50`).
- **[Exists]** `--home` that is not the real home: no tool runs. `skippedCommands` gets
  `external commands (not the real home)`; cache rules use their default paths resolved against `--home`
  (except Go, §6.7); command-only rules report nothing (`Tools.swift:93`).

### 5.4 Failure behaviour

**[Exists]** Nothing a tool does fails the scan.

| Situation | Effect | `skippedCommands` line |
|---|---|---|
| Tool not found | default location / no candidates | none |
| Cache query fails, times out, or prints something unparsable | default location | `<tool> <args>: <reason>; using the default location` |
| simctl devices query fails | no simulator candidates at all | `xcrun simctl list devices -j: <reason>` |
| simctl runtime query fails | unavailable simulators kept, no runtimes | `xcrun simctl runtime list -j: <reason>` |
| Docker non-zero exit (daemon not running) | no Docker candidates | none |
| Docker timeout | no Docker candidates | `docker system df -v --format json: timed out after 3 s` |
| Docker unparsable output | no Docker candidates | `docker system df -v --format json: unexpected output` |

`<reason>` for a timeout is `timed out after 3 s`. The tool name is the basename of `argv[0]`. Spec's
example `...; using ~/.npm` is wrong: the code says `using the default location`. Spec said a failing simctl
query yields no candidates; a failing **runtime** query keeps the unavailable simulators (`Simctl.swift:75-96`).

## 6. Rules, in run order

| # | id | Title | Safety | Removal |
|---|---|---|---|---|
| 1 | `xcode-derived` | Xcode build data | safe | trash |
| 2 | `xcode-device-support` | Xcode device support files | review | trash |
| 3 | `simulators-unavailable` | Unavailable simulators | safe | command |
| 4 | `simulator-runtimes` | Unused simulator runtimes | review | command |
| 5 | `xcode-archives` | Xcode archives | careful | trash |
| 6 | `homebrew-cache` | Homebrew downloads | safe (careful if custom, #2) | trash |
| 7 | `pkg-caches` | Developer package caches | review (careful if custom, #2) | trash; Go: command |
| 8 | `project-artifacts` | Project build output and dependencies | review | trash |
| 9 | `app-caches` | App caches | safe / review | trash |
| 10 | `logs` | Logs | safe | trash |
| 11 | `docker` | Docker build cache and dangling images | review | command |
| 12 | `trash` | Trash | review | none |

**[New]** (M10) Added rules, all removal `trash`: `android-system-images` (review, §12.8), `tagged-caches` (review,
§12.5), `app-data-caches` (safe / review, §12.3), `old-installers` (review, §12.7), `large-old-files` (review,
§12.7). Full order in §12.11.

**[Exists]** Spec listed `xcode-archives` before `simulator-runtimes`; the code runs runtimes first
(`Rules.swift:24-33`). The order only matters for claims, and runtimes claim nothing.

### 6.1 `xcode-derived`

- **[Exists]** (`Rules.swift:7-12`) Detection: each child of `~/Library/Developer/Xcode/DerivedData`.
- Safety `safe`. Removal `trash`. Explanation: "Temporary files Xcode creates while building apps; it
  recreates them when needed."

### 6.2 `xcode-device-support`

- **[Exists]** (`Rules.swift:13-19`) Detection: each child of every child of `~/Library/Developer/Xcode`
  whose name ends with `DeviceSupport` (e.g. `iOS DeviceSupport/<version>`, `watchOS DeviceSupport/<version>`).
- Safety `review` (re-copied from the device on next connection, which is slow). Removal `trash`.

### 6.3 `simulators-unavailable`

- **[Exists]** (`Rules.swift:158-168`, `Simctl.swift:42-54`) Detection: `xcrun simctl list devices -j`;
  every device with `isAvailable == false` (JSON bool) and a `udid` string. Candidate: the node
  `~/Library/Developer/CoreSimulator/Devices/<UDID>`, checked by §4.1. A UDID without a tree node yields
  nothing.
- Safety `safe`. Removal `command [<xcrun>, "simctl", "delete", <UDID>]`, one per candidate. `<xcrun>` is
  the located binary (normally `/usr/bin/xcrun`).

### 6.4 `simulator-runtimes`

- **[Exists]** (`Rules.swift:170-177`, `Simctl.swift`) Purpose: runtimes (iOS, watchOS, tvOS, visionOS)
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
  `simulatorRuntime(name: "<platform> <version> (<build>)")`, `xrOS` shown as `visionOS`.
- Size: `sizeBytes` from the JSON (runtimes live in `/System/Library/AssetsV2` or
  `/Library/Developer/CoreSimulator`, outside the tree). §4.3 applies.
- Safety `review` (Xcode downloads it again, several GB). Removal `command [<xcrun>, "simctl", "runtime",
  "delete", <identifier>]`.

### 6.5 `xcode-archives`

- **[Exists]** (`Rules.swift:28-33`) Detection: each child of `~/Library/Developer/Xcode/Archives` (the
  date folders, e.g. `Archives/2026-10-01`).
- Safety `careful`: an archive may be the only copy needed to symbolicate or re-submit a release.
  Removal `trash`.

### 6.6 `homebrew-cache`

- **[Exists]** (`Rules.swift:34-39`) Detection: tool-reported location of `brew --cache` (§6.7 table and
  rules), fallback `~/Library/Caches/Homebrew`.
- Safety `safe`. Removal `trash`. Not `brew cleanup`: that also removes old installed versions outside home.
- **[Change]** (#2) Safety `careful` with note `customCacheLocation(tool: "brew")` when the location is
  custom (§6.7.3).

### 6.7 `pkg-caches`

**[Exists]** (`Rules.swift:40-50,130-156`, `Tools.swift:135-218`) Purpose: report caches where the tool
actually keeps them (custom `HOMEBREW_CACHE`, `GOMODCACHE`, `npm_config_cache`, ...).

Candidates, in this order: the tool-reported locations of npm, pnpm, yarn, go, pip3, uv, then the fixed paths
`~/.cargo/registry/cache`, `~/.gradle/caches`, `~/Library/Caches/CocoaPods`. Safety `review`. Removal
`trash`, except Go.

#### 6.7.1 Tool table

| Tool name | Query argv | Candidate | Default (relative to home) | Config files (mtime in key) | Env vars (value in key) |
|---|---|---|---|---|---|
| `brew` | `brew --cache` | reported dir | `Library/Caches/Homebrew` | `.homebrew/brew.env` | `HOMEBREW_CACHE`, `XDG_CACHE_HOME` |
| `npm` | `npm config get cache` | `<reported>/_cacache` (logs and `_npx` stay) | `.npm` → `.npm/_cacache` | `.npmrc` | `npm_config_cache`, `NPM_CONFIG_CACHE` |
| `pnpm` | `pnpm store path` | reported dir | `Library/pnpm/store` | `Library/Preferences/pnpm/rc`, `.npmrc` | `PNPM_HOME`, `npm_config_store_dir`, `XDG_DATA_HOME` |
| `yarn` | `yarn cache dir` | reported dir | `Library/Caches/Yarn` | `.yarnrc`, `.yarnrc.yml` | `YARN_CACHE_FOLDER`, `XDG_CACHE_HOME` |
| `go` | `go env GOMODCACHE GOCACHE` | both lines | `go/pkg/mod`, `Library/Caches/go-build` (not used, see 6.7.4) | `Library/Application Support/go/env` | `GOPATH`, `GOMODCACHE`, `GOCACHE`, `GOENV` |
| `pip3` | `pip3 cache dir` | reported dir | `Library/Caches/pip` | `.config/pip/pip.conf`, `Library/Application Support/pip/pip.conf`, `.pip/pip.conf` | `PIP_CACHE_DIR`, `PIP_CONFIG_FILE`, `XDG_CACHE_HOME` |
| `uv` | `uv cache dir` | reported dir | `.cache/uv` | `.config/uv/uv.toml` | `UV_CACHE_DIR`, `XDG_CACHE_HOME` |

Spec named pip `pip` in places; the tool name (and `tool-paths.json` key) is `pip3`.

**[Change]** (F-083) npm gives a second candidate: `<reported>/_npx` (default `.npm/_npx`), npx's cache of packages
it downloaded to run once (`<hash>/node_modules`, `<hash>/package.json`). One candidate for the whole folder, safety
`review`, Trash; npx downloads a package again when it is run again. `_npx` joins npm's `exactMarkers`, so the
location check of §6.7.2 accepts it. The tool-path cache key does not change (same query, same answer). Because
`pkg-caches` runs before `project-artifacts`, the claim (§4.2) keeps `<hash>/node_modules` out of that rule even for a
custom npm cache folder outside the hidden tool homes of §12.6.3. Seen on the owner's Mac: `~/.npm/_npx/*/node_modules`
listed as projects.

#### 6.7.2 Parsing and location checks

- **[Exists]** Parse (`Tools.swift:168-173`): stdout split on newlines, each line trimmed, empty lines
  dropped. Valid only when the number of lines equals the number of defaults (1, Go: 2) and every line starts
  with `/`. Paths are standardized (`URL.standardized`). Anything else (empty, relative, `undefined`) is a
  failure. Spec did not mention the exact line count.
- **[Exists]** Duplicate paths within one rule are reported once (`Rules.swift:134,145`).
- **[Exists]** Shared-location check (`Rules.swift:123-128,152-156`), on `realpath` of both the path and
  home. The location is ignored when it is home, an ancestor of home, or exactly one of:
  `Library`, `Library/Caches`, `Library/Application Support`, `Library/Developer`, `Library/Containers`,
  `Library/Group Containers`, `Library/Mobile Documents`, `Library/CloudStorage`, `Library/Preferences`,
  `Library/Logs`, `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`,
  `Applications`, `.cache`, `.config`, `.local`, `.local/share`, `.local/state`, `.Trash`, `go`, `go/pkg`.
  Spec listed six of these followed by "...".
- **[Exists]** Tree lookup (`Model.swift:111-116`): a path that starts with `home + "/"` is looked up as
  given; only a path that does not is resolved with `realpath` and mapped back below home. A path outside home
  yields nothing (the tree covers home only). Then §4.1 applies. Spec said "matched as reported and, if
  needed, after resolving symlinks"; the code resolves only when the text is not under home.
- **[Change]** (#2) The exact-match list only blocks a fixed set; `PIP_CACHE_DIR=~/Projects` or
  `HOMEBREW_CACHE=~/Developer` passes and the whole folder becomes a candidate. New rule, applied in
  `cacheLocations` to every tool-reported candidate path (live or from `tool-paths.json`), after the
  shared-location check and before the tree lookup. Let `R` be the candidate path relative to the resolved
  home (after `realpath`, after the npm `_cacache` subpath), split into components:
  0. **Default:** a path equal to or below the tool's resolved default (§6.7.3) is accepted as is, without 1 and 2
     (so `Library/pnpm/store/v10` and `go/pkg/mod` pass). `GOMODCACHE=~/go/src` and `~/Developer/store` are
     refused: a bare `go` or `store` component is not a marker.
  1. **Depth:** `R` has at least 2 components. `~/Projects` and `~/Developer` fail; `~/.cache/uv` passes.
  2. **Marker:** the last component of `R` matches (when it is only a version, `v<digits>` or digits, the one
     before it counts too; a marker in a higher ancestor such as `~/cache-backup/Projects` does not count), case-insensitively, one of:
     - the generic substring `cache` (matches `Caches`, `.cache`, `_cacache`, `cache`);
     - the tool's markers:

       | Tool | Substring markers | Exact-component markers |
       |---|---|---|
       | `brew` | `homebrew` | |
       | `npm` | `npm` | `_cacache` |
       | `pnpm` | `pnpm` | |
       | `yarn` | `yarn` | |
       | `go` | `go-build`, `gomod` | |
       | `pip3` | `pip` | |
       | `uv` | | `uv` |

  A path that fails 1 or 2 is ignored and adds the `skippedCommands` line
  `<tool>: reported cache ~/<R> does not look like a cache folder; ignored`. Go's two paths are checked
  separately; if either fails, neither Go candidate is reported (`go clean` removes the whole directory Go
  names, so a wrong `GOMODCACHE` must never reach a command). The default paths of §6.7.1 all pass.
  Why not stricter: real custom locations such as `~/.cache/pip` or `/Volumes/...` (ignored anyway as
  outside home) must keep working; depth + marker blocks a plain project or document folder.

#### 6.7.3 Custom locations are careful

- **[Change]** (#2) A tool-reported candidate is **custom** when its resolved path is neither equal to nor
  below the resolved default candidate path of the same tool and line (§6.7.1). Below counts as default
  because Yarn and pnpm report a versioned subfolder (`Library/Caches/Yarn/v6`, `Library/pnpm/store/v10`).
  A custom candidate gets safety `careful` and note `customCacheLocation(tool:)`, in both `homebrew-cache`
  and `pkg-caches`, for trash and command removals. The fixed Cargo, Gradle and CocoaPods paths and default
  fallbacks are never custom. The code cannot tell an env var from a config file; both move the cache and
  both are treated the same.
- Effect: a rule id (`fil clean pkg-caches`) no longer removes a custom location; it must be named by its
  candidate id, and the dry run lists it as left out (§8).

#### 6.7.4 Go

- **[Exists]** (`Rules.swift:139-141`) The module cache is read-only on disk (0444 files, 0555 dirs), so a
  Trash copy cannot be emptied cleanly. Both Go caches are removed by Go: line 1 (`GOMODCACHE`) by
  `[<go>, "clean", "-modcache"]`, line 2 (`GOCACHE`) by `[<go>, "clean", "-cache"]`. `<go>` is the binary
  located now (`reportedBy["go"]`), which matches the one that answered because the binary's resolved path
  and mtime are part of the cache key.
- Reported only when `go` named them (live or from `tool-paths.json`) and gave exactly 2 paths. With `go`
  missing or failing, or `--home` not the real home, neither is reported, and `~/Library/Caches/go-build` is
  an ordinary `app-caches` folder.

#### 6.7.5 `tool-paths.json`

**[Exists]** (`Tools.swift:220-271`) npm and pip take about 1 s to start, so successful answers are cached.

- File: `tool-paths.json` in the snapshot directory: `$FIL_SNAPSHOT_DIR` if set and non-empty, else
  `~/Library/Caches/com.vucod.Fil/snapshots/`.
- Format: JSON object, tool name → `{ "key": String, "paths": [String] | null, "savedAt": Double }`
  (`savedAt` in seconds since 1970). `paths` are stored as parsed, **without** the npm subpath; the subpath
  is applied on read. `null` = the query failed.
- Key: `|`-joined: `realpath(binary)`, its mtime as `<sec>.<nsec>`, the query argv joined by spaces
  (`npm config get cache`), each config file as `<relative path>=<mtime or ->`, each env var as
  `<NAME>=<value or empty>`. Spec did not list the argv part.
- Freshness: `0 <= now - savedAt < 7 * 86,400 s` for a success, `< 86,400 s` for a failure. A fresh entry
  with matching key skips the query. A reused failure uses the defaults silently (no `skippedCommands` line).
- A timeout is not stored (the tool may just have been slow). A tool that is not found has its entry
  removed. The file is rewritten (atomically, directory created) only when entries changed.
- The cache only saves time: every path still goes through §6.7.2 and §4.1.

### 6.8 `project-artifacts`

**[Change] (F-075)** Detection by ecosystem markers from the scan, git-tracked folders dropped, stalest projects
first: §12.6.

**[Change] (F-038)** Matches under `~/.Trash` are skipped: those projects are already in the Trash and are
reported once by the info-only `trash` candidate. Closes the open question in "As built".

**[Exists]** (F-075, `ProjectArtifacts.swift`) The table below and the manifest `lstat` are gone; detection, the git
check, staleness and order are as in §12.6. The note is `<kind>, project untouched <n> days`, where `<n>` is days
since the newest change of the project's own files (matched folders and `.git` left out; `lstat` of the project folder
when it holds no files), not since the manifest changed. **[Change] (F-083)** project groups, ranking and tool homes:
§12.6.2–§12.6.4.

Before F-075:

- (`Rules.swift:85-114`) Detection: every live tree node in id order (a parent before its
  children), anywhere under home, named:

  | Directory | Required manifest | Where |
  |---|---|---|
  | `node_modules` | `package.json` | sibling |
  | `target` | `Cargo.toml` | sibling |
  | `.build` | `Package.swift` | sibling |
  | `Pods` | `Podfile` | sibling |
  | `.venv` | `pyvenv.cfg` | inside |
  | `venv` | `pyvenv.cfg` | inside |

  The manifest must pass `lstat`. Top-most match only: once a directory matches (even if §4.1 then rejects
  it, e.g. under 1 MiB or already claimed), nothing below it is examined.
- Note `projectArtifact(kind: <dir name>, daysSinceManifest: max(0, floor((now - manifest mtime) / 86,400)))`.
- Safety `review`. Removal `trash`.

### 6.9 `app-caches`

- **[Exists]** (`Rules.swift:55-64`) Detection: each child of `~/Library/Caches` not claimed and not holding a
  claimed candidate (§4.2).
- Safety and note:

  | Folder name | Safety | Note |
  |---|---|---|
  | equals a running app's bundle id | review | `appRunning` |
  | starts with `com.apple.` (e.g. `com.apple.bird`, iCloud) | review | `macOSComponent` |
  | otherwise | safe | none |

  A running Apple app gets `appRunning`. Running apps come from `NSWorkspace` once per scan.
- **[Change]** (F-079) Old `com.apple.SwiftUI.Drag-*` folders are `safe`: §12.9.
- Removal `trash`.

### 6.10 `logs`

- **[Exists]** (`Rules.swift:65-68`) Detection: each child directory of `~/Library/Logs`. Safety `safe`.
  Removal `trash`.

### 6.11 `docker`

- **[Exists]** (`Docker.swift`, `Rules.swift:179-189`) Purpose: build cache and dangling images often take
  many GB inside the Docker VM disk image.
- Discovery: `docker` located (§5.2). If at least one engine app is installed at
  `/Applications/OrbStack.app` (`dev.kdrag0n.MacVirt`), `/Applications/Docker.app` (`com.docker.docker`) or
  `/Applications/Rancher Desktop.app` (`io.rancherdesktop.app`) and none of the installed ones is running,
  nothing is queried (connecting to the socket could start the VM). Otherwise
  `docker system df -v --format json`: one JSON object; it must contain `Images` or `BuildCache`.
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
- Candidates (§4.3): `docker:build-cache` (path `docker:build-cache`, removal
  `[<docker>, "builder", "prune", "-f"]`) and `docker:dangling-images` (path `docker:dangling-images`,
  removal `[<docker>, "image", "prune", "-f"]`). Note `dockerEstimate`. Safety `review`.
- Never volumes, containers, unused-but-tagged images, never `--all`.
- **[Change]** (F-102) Only an engine on this Mac: §13.4.

### 6.12 `trash`

- **[Exists]** (`Rules.swift:73-78`) Detection: `~/.Trash`, through §4.1 (so 1 MiB minimum, must be a
  directory on the home volume). Safety `review` (spec said "—"). Note `emptyTrashInFinder`. Removal `none`.
- Not counted in "Total removable" (`Cleanup.swift:103`).

## 7. Execution

`Cleanup.execute(_ items:, home:, trasher:) async -> [(Candidate, Outcome)]` (`Engine.swift:133-169`).
Items run one after another in the order given. One failure never stops the others.

### 7.1 Outcomes

**[Exists]** `Outcome`: `trashed(URL)` (where it landed), `commandRan`, `commandShared` (the same argv
already ran for an earlier item), `nothingToDo` (`removal == .none`), `failed(Failure)`. `Failure`:
`pathChanged` ("path changed or is not a plain directory in home; skipped"), `system(String)`.

- **[Exists]** Commands are deduplicated by exact argv: a later item with the same argv gets `commandShared`,
  or the same `failed` outcome if the first run failed.
- **[Change]** (#14) New `Failure.timedOut(seconds: Int)`, description
  `timed out after <n> s; the command was stopped`.
- **[Change]** (#3) New `Failure.movedOtherItem(URL)`, description
  `a different item was moved to the Trash at <path>; put it back`.

### 7.2 Trash re-check

- **[Exists]** Right before `trasher.trash` (`Engine.swift:153-160`): `path` starts with `home + "/"`,
  `lstat(path)` is a directory, and its `st_dev` equals `stat(home).st_dev`. Otherwise `failed(.pathChanged)`.
  The move is `FileManager.trashItem(at:resultingItemURL:)`, never `removeItem`, never unlink
  (`SystemTrasher`). `Trasher` is a protocol so tests never touch the real Trash.
- **[Change]** (#3) Only the last component is checked; a symlinked ancestor (e.g. `~/Library/Logs` → elsewhere)
  or an ancestor swapped between scan and move is not caught. Replacement, for every `.trash` item:
  1. `fileID` is non-nil and `path` starts with `home + "/"`; else `pathChanged`.
  2. `fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)` (home itself may be reached through a symlink);
     `fstat(fd).st_dev` is `homeDev`.
  3. For each component of `path` below home except the last:
     `fd = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`. Failure (`ELOOP`,
     `ENOTDIR`, `ENOENT`, ...) → `pathChanged`. Each opened ancestor's `st_dev` must equal `homeDev`.
  4. `fstatat(parentFd, last, &st, AT_SYMLINK_NOFOLLOW)`: must be `S_IFDIR`, `st.st_dev == fileID.dev ==
     homeDev`, `st.st_ino == fileID.ino`. Else `pathChanged`.
  5. Close all descriptors, then `trasher.trash(path)`.
  6. After the move, `lstat(resultingURL)`: `st_dev`/`st_ino` must equal `fileID` (a rename on the same
     volume keeps the inode; `~/.Trash` is on the home volume). Mismatch → `failed(.movedOtherItem(url))`,
     so the user can put back what was moved by mistake.
  The window between step 4 and `trashItem` (path-based API) remains; steps 1-4 shrink it to microseconds
  and step 6 detects it.
- Command items get no path re-check: the tool owns the data and checks its own identifiers.
- **[Change]** (F-072) File candidates: step 4 requires `S_IFREG` and `st_nlink == 1` (§12.2).
- **[Change]** (F-074) A second root, the per-user cache folder `C`, for its items only (§12.4).

### 7.3 Commands

- **[Exists]** `Commands.output(argv, workingDirectory: home)` (`Commands.swift:93-108`): swift-subprocess,
  no shell, working directory home, the quiet environment of §5.1 (so `go clean` neither reads a project's
  `go.mod` nor downloads a toolchain), stdout 16 MiB / stderr 1 MiB. Non-zero exit →
  `failed(.system("<basename> failed: <status> <stderr>"))`. Unlike queries: no `PATH` prefix, no session,
  no timeout.
- **[Change]** (#14) A hung `docker` or `simctl` blocks `fil clean --yes` forever, and Ctrl-C may leave the
  child running. Removal commands go through the same `CommandRunner` as queries:
  - `execute` gains `runner: any CommandRunner = SystemCommandRunner(workingDirectory: home,
    gracePeriod: .seconds(5))` and `removalTimeout: Duration = .seconds(600)`.
  - Same platform options as queries: own session (`createSession = true`), quiet environment and `PATH`
    prefix. Teardown for removals: SIGTERM to the process group, wait 5 s (`gracePeriod`), then SIGKILL to the
    group. Queries keep `gracePeriod = .zero` (immediate SIGKILL).
  - Timeout **600 s per command**. Why: the slowest real removals are `go clean -modcache` on a large module
    cache (hundreds of thousands of read-only files, a few minutes on APFS), `docker builder prune` of tens of
    GB inside the VM, and `simctl runtime delete` of an 8 GB image (under a minute). 10 minutes is several
    times the slowest seen, so a working command is never cut off, and a hang is bounded. `.timedOut` →
    `failed(.timedOut(seconds: 600))`; the next items still run.
  - Ctrl-C: the child is in its own session and no longer gets the terminal's SIGINT. `fil clean` installs a
    SIGINT handler (`DispatchSource.makeSignalSource`) that cancels the execute task; cancellation runs the
    teardown above; the CLI then prints what was done so far and exits 130.
  - `.failed(reason)` → `failed(.system("<basename> failed: <reason>"))`.

## 8. Selection

### 8.1 Command line (`Cleanup.resolve`)

**[Exists]** (`Engine.swift:114-130`) For each selector, in order:

1. Candidates whose `id` equals it (careful included). **[New]** (F-083) If none: the members of the project
   group whose id equals it (§3.4), in listing order, minus `careful` ones (none today: all are `review`), which go
   to `leftOut`.
2. If none: the rule's candidates whose `ruleId` equals it, minus `careful` ones, which go to `leftOut`. A
   rule whose candidates are all careful selects nothing and does not throw.
3. If neither matched: throw `NoMatch` ("nothing matches '<selector>'"); the CLI prints it and exits 1.

`chosen` keeps first-seen order without duplicate ids. The info-only `trash` candidate can be chosen; it
yields `nothingToDo`.

### 8.2 Interactive selection model (`CleanupSelection`)

**[Change]** (F-102) `update` and `toggleGroup` change as in §13.3.

**[Exists]** (`Selection.swift`) UI-free state of a checkbox list:

- `update(candidates:)`: keeps choices of ids still present, drops vanished ids, checks a candidate only the
  first time it is seen and only if `safe` and actionable. A candidate that vanished and came back counts as
  new.
- `set(_:to:confirmed:)`: unchecking always applies; checking a non-actionable item → `ignored`; checking a
  `careful` item without `confirmed: true` → `needsConfirmation` (nothing changes).
- Group state: `unavailable` (no actionable items), `off`, `on` (all actionable checked), `mixed`.
- `toggleGroup`: if every actionable non-careful item is checked, clear the whole group (careful too);
  otherwise check all actionable non-careful items. Careful items are never checked in bulk.
- `selected(in:)`, `totalBytes(in:)`: over the given list only.

## 9. CLI

```
fil list  [--home DIR] [--json] [--timings] [--no-color]
fil clean <candidate-id|rule-id>... [--home DIR] [--yes] [--timings] [--no-color]
```

- **[Exists]** `--home DIR` (standardized) makes Fil testable on a fixture: every rule path resolves against
  it; tools are skipped unless it is the real home (§5.3). Unknown options exit 2 with the help text.
- **[Exists]** `fil list`: per rule (in rule order, skipping empty ones) title, total, item count, rule id,
  explanation, then each candidate (size, safety, `~` path, note) with `id <id> -> <removal>`; then one
  `Skipped: <line>` per `skippedCommands` entry; then `Total removable` (excluding info-only) and elapsed time.
  `--json`: `{ "home", "candidates": [{ "id", "rule", "path", "bytes", "safety", "note" (string or null),
  "removal" ("trash", "info only", or argv joined by spaces) }] }`, sorted keys.
- **[Change]** (F-083) A project group (§12.6.2) prints as one line and members only with `--expand`; JSON gains
  `candidates[].group` and a top-level `groups` array. Chapter 05 §5.3, §5.4, §6.
- **[Exists]** `fil clean` without `--yes` is a dry run and changes nothing. With `--yes` each outcome prints
  one line (`✓`, `-`, `✗ failed: <reason>`); careful items a rule id left out are listed afterwards with
  "name a candidate id to remove it"; exit 2 if any item failed. `clean` without selectors exits 1.
- **[Change]** (#8) Command removals are permanent, but the dry run says "Would move to the Trash"
  (`Cleanup.swift:116`) and the summary "Space is freed when you empty the Trash" (`:158`). New wording:
  - Dry-run header: `Would clean  <~home>`.
  - Per item target: trash → `-> move to the Trash`; command → `-> would run: <argv>`; none →
    `-> info only`. `<argv>` is the arguments joined by single spaces, `argv[0]` in full; an argument
    containing a space or any of `'"\$`;&|<>()*?[]#~` is wrapped in single quotes (display only; never run
    through a shell).
  - Left-out careful items: unchanged (`not selected, name its id to remove`).
  - Footer, each line only when non-zero:
    `Would move <X> to the Trash; space is freed when the Trash is emptied.`
    `Would permanently remove <Y> by running <n> command(s); this cannot be undone from the Trash.`
    then `Dry run, nothing changed; add --yes to do it.`
  - After `--yes`: `Moved <X> to the Trash in <n> item(s). Space is freed when you empty the Trash.` and
    `Removed <Y> permanently in <m> item(s) by running the tools' own commands.` (each only when non-zero).
    `commandShared` items count toward `<Y>`.
  - `fil list` row and footer: chapter 05 §5.3 has the exact text (`runs: <argv> (permanent)`); still open in 0.7.1,
    built with F-104.
  - README "Safety model": replace "Fil never deletes files" with: items inside your home folder are moved
    to the Trash; the rules `simulators-unavailable`, `simulator-runtimes`, Go caches in `pkg-caches` and
    `docker` run the tool's own removal command, which is not recoverable from the Trash; the dry run shows
    `would run: <argv>` for those.

## 10. What is NOT cleaned

- **[Exists]** Files outside home, except through `simctl` (runtimes) and `docker` (inside its VM).
- **[Change]** (F-074) and except the Metal shader caches in the per-user cache folder `C` (§12.4). Nothing else
  below `/private/var/folders`; nothing in `/System/Library/AssetsV2` (30.8 GB on the owner's Mac, 16.7 GB of it
  simulator runtime assets, reached only through `simctl runtime delete`) or `/Applications` (24 GB).
- **[New]** (M10, D22) Virtual machines and emulators, by owner decision: UTM (116 GB on the owner's Mac), Parallels,
  VMware, OrbStack data (25.8 GB; only the `docker` rule prunes inside it), Claude `vm_bundles` (12 GB), Android
  emulators, simulator devices that are still available. Also `~/Documents` and every hidden folder for
  `large-old-files`.
- **[Exists]** Loose files: only directories are candidates (§4.1).
- **[Exists]** Anything under 1 MiB, symlinks, items on another volume than home.
- **[Exists]** Docker volumes, containers, tagged images, `--all` prunes.
- **[Exists]** Old Homebrew versions (`brew cleanup`), npm logs and `_npx`.
- **[Exists]** The Trash itself: shown, never emptied ("Empty the Trash in Finder").
- **[Exists]** A tool cache whose location is home, an ancestor of home, a shared folder (§6.7.2), outside
  home, or (with #2) fails depth/marker.
- **[Exists]** Go caches when `go` did not name them.
- **[Exists]** Out of scope: permanent deletion of user data, Time Machine local snapshots, iOS backups,
  large or old files in Downloads, scheduled cleaning.
- **[Exists]** Known gap, no issue yet: `project-artifacts` scans all of home including `~/.Trash`, so a
  `node_modules` already in the Trash (with its `package.json`) is reported again as a removable candidate.
  Open question: skip the `.Trash` subtree in that rule.

## 11. Tests

**[Exists]** `Tests/CleanCoreTests/CleanCoreTests.swift` (fixture home, sizes vs `du -sk × 1024`, resolve,
execute, last-component re-check at `:256-276`), `ToolTests.swift` (parse, fallback, path cache, locator,
timeouts, concurrency, simctl, Docker), `SelectionTests.swift`.

**[Change]** (#21) Add:

| Test | File | Covers |
|---|---|---|
| env-overridden cache path (`PIP_CACHE_DIR=~/Projects`) is ignored with a note; `~/.cache/pip` custom is `careful` with `customCacheLocation`; Yarn `v6` below default stays `review` | `ToolTests.swift` | #2, §6.7.2-3 |
| a bad `GOMODCACHE` drops both Go candidates | `ToolTests.swift` | #2 |
| trash re-check: symlinked ancestor; directory replaced (same path, new inode); `fileID.dev` mismatch; `fileID` nil | `CleanCoreTests.swift` | #3, §7.2 |
| a removal command that fails, and one that hangs (fake runner, `removalTimeout: .seconds(1)`), the next item still runs | `CleanCoreTests.swift` | #14, §7.3 |
| `app-caches` with a running bundle id → `review` + `appRunning` | `CleanCoreTests.swift` | §6.9 |
| `.venv`/`venv` (`pyvenv.cfg` inside), `Pods` (`Podfile`), `.build` (`Package.swift`) | `CleanCoreTests.swift` | §6.8 |
| `clean` dry run vs `--yes` output, incl. `would run:` and both footers | `Tests/FilTests` | #8, §9 |
| `list --json` schema | `Tests/FilTests` | §9 |
| argument parsing and exit codes; `NO_COLOR` / `--no-color` / non-TTY output | `Tests/FilTests` | CLI (#21) |

**[Change]** (#50) The concurrency test ("queries run concurrently: three hanging tools cost one timeout, not
three", `ToolTests.swift:445-460`) never runs a hanging tool. It locates every tool at `/bin/sleep`, so each query
is `/bin/sleep --cache` and the like, which exits at once with a usage error: the test takes about 30 ms locally
and would pass with the queries run one after another. On CI the process launches alone took 1.77 s against the
old 1.5 s bound; commit `8687439` widened it to 2.5 s with a 1 s timeout to unblock v0.2.0. Reason for the change:
the test must prove §5.3's claim that hanging tools cost one timeout, not one each.

- The fake tool is a script the test writes into the fixture (`#!/bin/sh` then `exec /bin/sleep 60`, mode 755)
  and `locate` returns for every tool name. It ignores its arguments and sleeps far longer than the timeout; the
  process-group SIGKILL of §5.1 ends it.
- `CacheTools.discover` runs all seven cache queries (`brew`, `npm`, `pnpm`, `yarn`, `go`, `pip3`, `uv`) with
  timeout `T` = 1 s. Run one after another they take at least 7 × `T`.
- Checks: every one of the seven tools has a note ending `timed out after 1 s; using the default location`;
  elapsed ≥ `T` (the tools really hung); elapsed < 3.5 s (half the serial minimum, so a slow runner has 2.5 s of
  launch overhead before the test fails, and serial queries can never pass); defaults are used as before.
- The test name says seven tools, not three.

## 12. M10 · More space: finding reclaimable data generically

**[New]** (M10, F-070–F-079) Goal: find big regenerable data by **layout**, not by one hand-written rule per app.
Evidence from the owner's Mac (home 582 GB, `fil list` 91.7 GB before M10): Chromium/Electron caches in
`~/Library/Application Support` (Service Worker `CacheStorage` 4.3 GB over 101 folders, `Cache` 0.8 GB, `Code Cache`
0.2 GB), Metal shader caches in the per-user cache folder (Blender `com.apple.gpuarchiver` 29 GB, 21,290 entries),
container caches (`com.apple.CoreDevice.CoreDeviceService` 4.5 GB), unused Android system images (2.3 GB), dragged-file
copies in `~/Library/Caches`, and a 12 GB Maestro output folder that only a generic "large and old" view can reach.

Rules of the whole milestone:

- The scan engine's tree and attributes feed detection (§12.1, chapter 01 §3.2, §5.1). No rule walks the disk with
  `FileManager` or reads a folder's listing again; a rule may `lstat` or read a few small files it names (as
  `project-artifacts` reads manifests today).
- **Virtual machines and emulators are left alone, by owner decision (D22).** No rule matches anything inside UTM
  (`~/Library/Containers/com.utmapp.*`), Parallels, VMware, OrbStack or Docker data (the `docker` rule stays the only
  way into Docker), Claude `vm_bundles`, Android emulators (`~/.android/avd`), or simulator devices
  (`~/Library/Developer/CoreSimulator/Devices`, except `simulators-unavailable` as today). The generic rules of this
  section skip these subtrees explicitly (§12.2).
- Every new item goes to the Trash. No new rule runs a command.

### 12.1 What the scan records for cleanup (ScanCore)

- **[New]** (F-070) **Folder facts.** While a directory is listed, the reader also records, per directory and
  without any extra syscall:
  - `markers: UInt32`: one bit per known file name seen among the directory's **non-directory** entries, compared on
    the raw name bytes (length first, no `String` made). Bits, in order: `package.json`, `Cargo.toml`,
    `Package.swift`, `Podfile`, `pyvenv.cfg`, `build.gradle`, `build.gradle.kts`, `settings.gradle`,
    `settings.gradle.kts`, `pubspec.yaml`, `pom.xml`, `CACHEDIR.TAG`, `.git` (a file: worktree or submodule),
    `next.config.*`, `nuxt.config.*`, `svelte.config.*`, `angular.json`, `turbo.json` (`*` = any suffix after the
    prefix). The table is `DirMarker` (an `OptionSet`) in ScanCore; CleanCore names them.
  - `newestModified: UInt32`: the newest `ATTR_CMN_MODTIME` (seconds since 1970, clamped) of the directory's own
    non-directory entries; 0 when it has none.
  Engine details in chapter 01 §3.2, §3.4, §5.1; snapshot in chapter 03 §6.5.
- **[New]** (F-071) **Large-file table.** `DiskTree.largeFiles: [LargeFile]`: every regular, non-dataless file with
  `alloc >= ScanOptions.largeFileMin` (default 50 MiB; `nil` turns it off): `dir` (node id), `name`, `alloc`,
  `logical`, `fileID`, `cloneID`, `sharesAllBlocks`, `links`, `modified`, `accessed`, `added` (seconds since 1970;
  `ATTR_CMN_MODTIME`, `ATTR_CMN_ACCTIME`, `ATTR_CMN_ADDEDTIME`, all from the same bulk listing). Only these files
  allocate a name. An update that re-reads a directory replaces that directory's records; records of dead nodes are
  dropped by `compact`. Engine details in chapter 01 §5.2; snapshot in chapter 03 §6.5.

### 12.2 Common parts in CleanCore

- **[New]** (F-072) **File candidates.** `Candidate` gains `isFile: Bool` (init default `false`). `RuleContext`
  gains `makeFile(rule:largeFile:safety:note:)`: the path must start with `home + "/"`, not be claimed, and `lstat`
  must show a regular file (`S_IFREG`), `st_nlink == 1`, `st_dev == homeDev`, `st_ino == fileID`; size is the
  table's `alloc`; minimum 1 MiB. The file path is claimed (a later rule skips it). Trash re-check §7.2 step 4
  requires `S_IFREG` and `st_nlink == 1` for `isFile`, `S_IFDIR` otherwise; everything else is as for folders.
  JSON gains no key (the path says it); the app's removal plan treats both alike.
- **[New]** (F-072) **In-use check.** `RuleContext.isInUse(path) -> Bool`, default
  `proc_listpidspath(PROC_ALL_PIDS, 0, path, PROC_LISTPIDSPATH_EXCLUDE_EVTONLY, …) > 0` (a process of this user has a
  file, its working directory or a mapped file below `path`; Finder's and FSEvents' event-only opens do not count).
  A seam (`@Sendable (String) -> Bool`) so tests fake it. Called only for candidates that passed every other check,
  so its cost (one walk of the process table per call) is paid a few hundred times at most; `fil list --timings`
  shows it in the rule's time. A candidate in use is **not reported** (it would come back at once and the owning
  app may break). **As built** (F-072) it is a prefix match over a once-per-run snapshot, not
  `proc_listpidspath`: §12.15.
- **[New]** (F-072) **Excluded subtrees** for the generic rules (`app-data-caches`, `tagged-caches`,
  `project-artifacts`, `large-old-files`, `old-installers`), relative to home: `.Trash`, `.android`, `.orbstack`,
  `.docker`, `.lima`, `.colima`, `.vagrant.d`, `Library/Containers/com.utmapp.*` (UTM, its QEMU helper),
  `Library/Group Containers/*.com.utmapp.UTM`, `Library/Group Containers/*.dev.orbstack`,
  `Library/Containers/com.docker.docker`, `Library/Developer/CoreSimulator`, `Library/Application Support/Claude/vm_bundles`,
  `Library/Parallels`, `Parallels`, `Virtual Machines.localized`, and any folder whose name ends with `.utm`,
  `.vmwarevm`, `.pvm`, `.app`, `.photoslibrary`, `.musiclibrary`, `.tvlibrary`, `.fcpbundle`, `.imovielibrary`,
  `.logicx`, `.band`, `.xcarchive`, `.sparsebundle`, `.bundle`, `.framework`. The list is `Rules.excludedSubtrees`
  and `Rules.excludedPackageSuffixes`; a match anywhere on the path excludes the item.
- **[New]** (F-072) **Owner label.** `CandidateNote.appData(app:)`, description `<app>`: the folder name that tells
  whose data it is (§12.3). Used for per-app grouping: thresholds are per owner, and the CLI and the app show the
  owner on each row. (A sub-heading per app in the app's list is open question 3.)

### 12.3 `app-data-caches`: caches found by layout

**[New]** (F-073 home, F-074 per-user cache folder) Title "Caches inside app data". Explanation: "Temporary files
that apps and websites keep inside their own data folders; they are made again when needed." Runs after
`app-caches`. One candidate per cache folder; all go to the Trash.

| Location (relative to home unless said) | Cache folders matched | Owner label | Safety |
|---|---|---|---|
| A. A **Chromium data folder** `P` below `Library/Application Support/<X>` (any depth ≤ 6): a folder with at least two child folders among `Code Cache`, `GPUCache`, `Service Worker`, `Local Storage`, `Session Storage`, `IndexedDB`, `blob_storage`, `DawnGraphiteCache`, `DawnWebGPUCache` | children of `P`: `Cache` (only with a child `Cache_Data`), `Code Cache`, `GPUCache`, `ShaderCache`, `GrShaderCache`, `DawnCache`, `DawnGraphiteCache`, `DawnWebGPUCache` | `<X>` (`Google`, `Arc`, `Dia`, `Code`, `Slack`) | safe |
| A'. same `P` | `Service Worker/CacheStorage`, `Service Worker/ScriptCache` | `<X>` | review (offline copies of web apps; sites download them again) |
| B. `Library/Application Support/<X>/**/Crashpad` (depth ≤ 4) with child folders `completed` and `pending` | `completed` (crash reports already handled) | `<X>` | safe |
| C. `Library/Containers/<id>/Data/Library/Caches` | that folder | `<id>` | safe; `com.apple.*` → review + `macOSComponent` |
| D. `Library/Group Containers/<g>/Library/Caches` | that folder | `<g>` | review (the owning app is not known for sure) |
| E. Per-user cache folder `C` (§12.4): `C/<id>/` for each `<id>` | `com.apple.gpuarchiver`, `com.apple.metal`, `com.apple.metalfe` (Metal shader caches) | `<id>` | safe; `com.apple.*` → review + `macOSComponent` |

- Not reported: an item in use (§12.2); for C and E, an item whose `<id>` is a running bundle id or starts with
  `r + "."` for a running bundle id `r` (helpers: `com.google.Chrome.helper`); anything in the excluded subtrees.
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

**[New]** (F-074)

- `C` is `confstr(_CS_DARWIN_USER_CACHE_DIR)` (no shell, no `getconf`), `realpath`, trailing `/` dropped. Used only
  when it matches `/private/var/folders/<x>/<y>/C`, is a directory (not a symlink), is owned by `getuid()`, and its
  `st_dev` equals home's. Otherwise location E reports nothing, silently.
- Found and measured by a query that starts with the tool queries (§5.3): `ToolQueries.userCaches`. It lists `C`'s
  children and, for each match of location E, runs `Scanner.scan(path, options: ScanOptions(strictHardlinks:
  false))`; `bytes` is the root's `totalAlloc`, `fileID` from `lstat`. Nothing else below `C` is read. It runs only
  for the real home; `ToolEnvironment.userCacheRoot` (new, default nil = no query) carries the folder, so tests use a
  fixture and `--home` never reaches the real one.
- Candidate id `app-data-caches:<path relative to C>` prefixed with `C/`, e.g.
  `app-data-caches:C/org.blenderfoundation.blender/com.apple.gpuarchiver`; `path` is the resolved absolute path.
- **[Change]** (F-074) `execute` and `executeReporting` gain `userCacheRoot: String? = Cleanup.userCacheDirectory()`.
  The re-check root is chosen by the path: below `home + "/"` → home (as today); below `userCacheRoot + "/"` → `C`,
  with steps 2–6 of §7.2 run from `C` (open `C`, its `st_dev` equals home's and `fileID.dev`; each component with
  `O_NOFOLLOW`; identity of the last; identity in the Trash after the move); `C` itself and anything else →
  `pathChanged`. The item lands in `~/.Trash` (same volume). This is the only place outside home Fil moves anything.

### 12.5 `tagged-caches`: folders that say they are caches

**[New]** (F-076) Title "Folders marked as caches". Explanation: "Folders whose program marked them as a cache that
can be deleted; the program makes them again." Runs after `project-artifacts`.

- Detection: every live node outside the excluded subtrees and outside `Library` (whose caches other rules cover)
  with the `CACHEDIR.TAG` marker bit (§12.1) whose file starts with the 43 bytes
  `Signature: 8a477f597d28d172789f06886806bc55` (the Cache Directory Tagging standard; read at rule time, one small
  read per marked folder). Top-most only: nothing below a match is examined.
- Safety `review`, note `appData(app: <folder name of the tagged folder's parent>)`, removal Trash, not reported in
  use. Examples: `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, Cargo's `target`, `~/.cache/<tool>` folders.
- Claims: `project-artifacts` and `pkg-caches` run earlier, so a Cargo `target` stays a project artifact and
  `~/.gradle/caches` stays a package cache.

### 12.6 `project-artifacts`: by ecosystem, stale projects first

**[Change]** (F-075) Replaces the table of §6.8 (detection there is by sibling manifest found with `lstat`). Now
markers come from the folder facts (§12.1); no `lstat` per candidate except the CACHEDIR.TAG read.

| Folder | Condition on the parent folder (markers) | Ecosystem |
|---|---|---|
| `node_modules` | `package.json` | npm |
| `.next` | `package.json` and `next.config.*` | Next.js |
| `.nuxt`, `.output` | `nuxt.config.*` | Nuxt |
| `.svelte-kit` | `svelte.config.*` | SvelteKit |
| `.turbo`, `.parcel-cache` | `package.json` | Turborepo, Parcel |
| `.angular` | `angular.json` | Angular |
| `target` | `Cargo.toml`, or `pom.xml` | Cargo, Maven |
| `build`, `.gradle` | `build.gradle(.kts)` or `settings.gradle(.kts)`; never `~/.gradle` itself | Gradle |
| `build`, `.dart_tool` | `pubspec.yaml` | Flutter / Dart |
| `Pods` | `Podfile` | CocoaPods |
| `.build` | `Package.swift` | SwiftPM |
| `.venv`, `venv` | `pyvenv.cfg` inside the folder itself | Python |
| `__pycache__` | none (the name is CPython's) | Python |
| `DerivedData`, `build` | a sibling folder ending `.xcodeproj` or `.xcworkspace` | Xcode |

- Never: inside the excluded subtrees (§12.2: the Trash, VMs, emulators, packages), inside `Library`, below another
  match (top-most only, as today).
- **Git-tracked folders are not artifacts.** The repository of a match is the nearest ancestor (or the project
  folder itself) with a child folder `.git` or the `.git` marker bit. For each repository with matches, one query:
  `[<git>, "-C", <repo>, "ls-files", "-z", "--cached", "--", <match paths relative to repo>…]` (batches of 200 paths;
  `GIT_OPTIONAL_LOCKS=0` and `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE` removed from the environment; timeout 3 s;
  at most 4 at a time, through `CommandRunner`). A match with any tracked file below it is dropped. `git` comes from
  `ToolLocator` (`/usr/bin/git` only when Xcode or the Command Line Tools are installed, like `pip3`). Fail safe: git
  missing, failing or timing out drops every match of that repository and adds
  `git ls-files in ~/<repo>: <reason>; its build folders are not listed`. Matches outside any repository need no git.
  `--home` that is not the real home runs no git, so matches inside repositories are not listed there.
- **Staleness.** `daysSinceChange = floor((now - newest) / 86,400)`, where `newest` is the largest `newestModified`
  in the project folder's subtree, leaving out every matched folder's subtree and `.git`. One reverse pass over the
  tree computes it for all projects. Note `projectArtifact(kind:daysSinceManifest:)` keeps its shape; the number is
  now days since the project's sources changed, text `<kind>, project untouched <n> days`.
- **Order.** `Cleanup.scan` sorts all candidates by `bytes`, except `project-artifacts`, which come stalest first
  (then by `bytes`). CLI and app list per rule in the order given, so the user sees stale projects first.
  **[Change]** (F-083) replaced by the ranking of §12.6.4.
- Safety `review` for all (as today). Removal Trash.

**[Change]** (F-083) What the owner's home showed after F-075: `fil list` found 54.1 GB in 904 items (825 Gradle
`build`, 37 `.gradle`, 30 `node_modules`, 9 `__pycache__`, 3 `.build`). 825 per-module Gradle `build` folders of
2–65 MB each (`~/work/sayfa/sayfa-depo-main/android/feature/*/impl/build`) flood the list; stalest-first puts 1–3 MB
items on top; npx's cache (`~/.npm/_npx/<hash>/node_modules`) and tool environments
(`~/.config/gcloud/virtenv/…/__pycache__`) were listed as projects. §12.6.1–§12.6.4 fix this; detection, the git
check and staleness above stay as they are.

#### 12.6.1 Artifact kinds

**[New]** (F-083) `Rules.isArtifact` becomes `Rules.artifactKind(name:parent:own:siblings:) -> ArtifactKind?` (same
conditions, same precedence: for `build`, Gradle before Flutter / Dart before Xcode; for `target`, Cargo before Maven).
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

**[New]** (F-083) Candidates of one project and one kind are shown and selected as one line.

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
  root and kind exist; member ids unchanged); `root` absolute path; `kind`; `label`: inside a repository the
  repository folder's name, followed by `/<root relative to the repository>` when they differ
  (`sayfa-depo-main/android`); outside a repository `<parent folder name>/<root folder name>`, or the root's name when
  its parent is home; `daysSinceChange`: the root's own staleness, from the same reverse pass as the members' (the
  newest file below the root, matched folders and `.git` left out), so one recently edited `settings.gradle.kts` makes
  the whole group recent.
- Group bytes = sum of the members (top-most matches never overlap); count = number of members.
- Display line (CLI and app): `<label> · <Kind> · <n> folders`, size, safety (`review`), note
  `project untouched <n> days` from `daysSinceChange`. Example: `sayfa-depo-main/android · Gradle · 40 folders`,
  1.8 GB.
- Cleaning a group cleans each member exactly as a single candidate (Trash re-check §7.2 per member, one outcome per
  member). The group root and anything outside the members are never moved. A member that fails does not stop the
  others.
- Selecting: `fil clean <group id>` selects every member (§8.1); a member's own id selects that folder alone. In the
  app the group row's checkbox is `CleanupSelection.state(of: members)` / `toggleGroup(members)` and expanding it
  shows the members with their own checkboxes (§12.12).

#### 12.6.3 Tool homes are not projects

**[New]** (F-083) `project-artifacts` skips (and does not descend into) every folder whose path relative to home
starts with a **hidden component** (`.<name>/…`: `.config`, `.local`, `.cache`, `.npm`, `.nvm`, `.pyenv`, `.rbenv`,
`.cargo`, `.rustup`, `.pub-cache`, `.bun`, `.deno`, `.vscode`, `.cursor`, `.claude`, `.gradle`, `.m2`, …), or with one
of the non-hidden tool homes `go`, `miniconda3`, `miniforge3`, `mambaforge`, `anaconda3`. These folders hold
installed tools and their environments (`~/.config/gcloud/virtenv`, pipx venvs in `~/.local/pipx`, npm inside
`~/.nvm/versions/node/*/lib/node_modules`, editor extensions with their own `node_modules`), not the user's projects;
removing them breaks the tool. The check is on the first component only: a hidden folder deeper down (`~/work/app/.venv`,
`~/work/.experiments/x/node_modules`) is matched as before. Replaces the special case `~/.gradle`. The list is
`Rules.toolHomes` (non-hidden names); other rules are not affected (`tagged-caches` still finds `~/.cache/<tool>`,
`pkg-caches` its fixed paths). The npx cache becomes a `pkg-caches` item (§6.7.1).

#### 12.6.4 Ranking

**[New]** (F-083) Replaces "stalest first". The unit is a group or a candidate without a group; its days are the
group's `daysSinceChange` or the candidate's note days.

1. Staleness bucket: **stale** (untouched 90 days or more), then **idle** (30–89 days), then **recent** (under 30).
2. Within a bucket: unit bytes, largest first; ties by id.
3. Members of a group: adjacent, after their group's position, largest first, ties by id.

One sentence for the user (in the chapter and 05, not on each row): "Projects you have not touched for three months
come first, largest first; then those idle for a month; recently changed projects last." `Cleanup.orderForListing`
keeps the slots of `project-artifacts` (other rules stay largest first) and fills them in this order. On the owner's
home the top of the list becomes the large stale Gradle builds instead of 1–3 MB folders.

### 12.7 `large-old-files` and `old-installers`

**[New]** (F-077) Both read the large-file table (§12.1) and make file candidates (§12.2). Both are `review` only,
never preselected, Trash.

- `old-installers` (runs first): title "Old installers in Downloads", explanation "Disk images, installer packages
  and archives you downloaded a while ago; download them again if you need them." Files below `~/Downloads` (any
  depth, not inside an excluded package) whose name ends (case-insensitive) with `.dmg`, `.pkg`, `.zip` or `.xip`,
  `added` more than 30 days ago (D27). Note `installer(daysSinceAdded:)`, text `downloaded <n> days ago`. Skipped in
  use (a mounted disk image is held open by the system).
- `large-old-files`: title "Large files you have not touched in a while", explanation "Big files that were not
  changed, added or opened for months. Check each one before you move it." Files of at least 500 MiB anywhere in home
  except the excluded subtrees and `Library`, not hidden (no path component below home starts with `.`), whose
  `max(modified, added, accessed)` is more than 180 days ago (D28). Skipped: `links > 1` (moving one link frees
  nothing), `sharesAllBlocks` (an APFS clone frees nothing), VM and disk-image extensions `.qcow2`, `.vmdk`, `.vdi`,
  `.vhd`, `.vhdx`, `.utm`, `.hdd`, in use, and anything claimed by an earlier rule. At most the 200 largest. Note
  `largeOld(daysUntouched:)`, text `untouched about <n> days` (approximate: the access time may be stale after an incremental update).
- Caveat stated in the chapter, not in the UI: macOS updates the access time lazily (only when it is older than the
  modification time), so a file read often but last changed long ago can look older than it is. That is why the rule
  is `review`, says "untouched", and never "unused".

### 12.8 `android-system-images`

**[New]** (F-078) Allowed by the owner as a review item because an image is not part of an emulator. Title "Unused
Android system images". Explanation: "Android versions for emulators that no emulator uses; Android Studio
downloads them again when needed."

- SDK: `~/Library/Android/sdk` only. Images: tree nodes at exactly `system-images/<api>/<tag>/<abi>` whose folder
  has a `source.properties` or `package.xml` file (`lstat`).
- In use: the union of `image.sysdir.<n>` values (any `n`) in `config.ini` of every AVD folder found as a child
  `*.avd` of `~/.android/avd` or `~/.android/avd/gradle-managed`, or as the `path=` of an `~/.android/avd/*.ini` file.
  Values trimmed, trailing `/` dropped; relative to the SDK; an absolute value counts only below the SDK. An image is
  in use when a value equals its path or lies below or above it. Reading these small files is all; the emulator
  folders themselves are never candidates (D22).
- Fail safe: an AVD folder without a readable `config.ini`, or a `config.ini` without any `image.sysdir.<n>` → no
  image is reported.
- Note `androidSystemImage(name: "<api> <tag> <abi>")`, text `<name>, no emulator uses it`. Safety `review`.
  Removal Trash (not `sdkmanager --uninstall`: no Java, and it can be put back; the SDK manager finds packages by
  their folders). On the owner's Mac: `android-37.0 android-wear-signed arm64-v8a`, 2.3 GB.

### 12.9 Small changes

**[Change]** (F-079)

- `app-caches`: `com.apple.SwiftUI.Drag-<UUID>` folders (44 on the owner's Mac, 1–3 MB each) are copies SwiftUI
  writes for a drag out of an app; the drop target copies the file during the drop, and the folder stays. A folder
  with that name prefix whose own `st_mtime` (`lstat`) is more than 24 hours old is `safe` with no note; a younger one
  stays `review` + `macOSComponent`.
- `simulator-runtimes`: the second iOS 27.2 runtime on the owner's Mac (24B91016s, 8.3 GB) is already a candidate: its
  `runtimeIdentifier` is `…SimRuntime.iOS-27-2-iPhone19-4`, a device-specific runtime no device uses, while the
  release runtime `…iOS-27-2` (24B8117) is used by 15 devices and stays. No matching by version or build is added (a
  newer build may be the one Xcode needs). Only the name changes, because both read `iOS 27.2 (<build>)`:
  `displayName` adds the variant, the `-`-joined parts of the last identifier component after the all-digit version
  parts: `iOS 27.2 (24B91016s, iPhone19-4)`. `slug` (the candidate id) does not change.
- Gradle, checked: `~/.gradle/caches` (15 GB) is one `pkg-caches` candidate and already holds `build-cache-1`
  (6.4 GB), `modules-2` and the per-version folders with their `transforms`. No change. `~/.gradle/wrapper/dists`,
  `jdks` and `daemon` stay out (open question 4).

### 12.10 Duplicate large files (`duplicates`)

**[New]** (F-080, milestone M12) Files of at least 50 MiB with the same content: Fil finds them on request, keeps one
copy of each and offers the others for the Trash. Command: chapter 05 §11 (F-104); app: chapter 09 §9.6 (F-105).
Decisions D55–D61 (§13.8). It reads file contents, so it never runs during `fil list`, `fil clean` or a refresh of the
Cleanup tab, and `duplicates` is **not** in `Rules.all`; the id joins `Rules.reservedPackIds`. No ScanCore change and
no snapshot change: the input is the large-file table (§12.1).

#### 12.10.1 Types

New files `Sources/CleanCore/FileStamp.swift` and `Sources/CleanCore/Duplicates.swift`:

```swift
/// What must not change between the compare and the move. generation == 0 is never equal to anything.
public struct FileStamp: Sendable, Equatable {
    public let id: FileID; public let size: Int64
    public let modifiedSeconds: Int64; public let modifiedNanoseconds: Int64
    public let generation: UInt32
}
public struct DuplicateFile: Sendable, Identifiable {
    public enum Stays: String, Sendable { case sharesData, hardLink, inRepository, inUse }
    public let id: String            // "duplicates:<path relative to home>"
    public let path: String
    public let bytes: Int64          // what moving it frees
    public let added: Int64
    public let stays: Stays?         // nil: may be moved
    public let alsoAt: [String]      // other hard links and full clones, not read
    public let stamp: FileStamp
}
public struct DuplicateGroup: Sendable, Identifiable {
    public let id: String            // "duplicates#<first 12 hex digits of the SHA-256>"
    public let size: Int64; public let sha256: String
    public let files: [DuplicateFile]    // keep order (§12.10.4): files[0] is kept by default
    /// Candidates for the chosen files; nil when no file of the group would stay.
    public func candidates(moving: Set<String>) -> [Candidate]?
}
public enum Duplicates {
    public struct Plan: Sendable { public let files: Int; public let bytes: Int64 /* and the size groups */ }
    public struct Skipped: Sendable { public let path: String; public let why: Reason }
    // Reason: changed, unreadable(errno), cloudOnly
    public struct Result: Sendable {
        public let groups: [DuplicateGroup]; public let skipped: [Skipped]
        public let filesRead: Int; public let bytesRead: Int64
    }
    public static func plan(tree: DiskTree, home: String, listed: [Candidate],
                            isInUse: @Sendable (String) -> Bool, onlySizesOf: Set<String>? = nil) -> Plan
    public static func compare(_ plan: Plan, light: Bool = false, progress: DuplicateProgress? = nil,
                               cancel: CancelToken? = nil) throws -> Result   // CancellationError
}
```

#### 12.10.2 Plan: attributes only, no content is read

1. Input `tree.largeFiles`. Dropped: files outside home; with a hidden component; under `Library`; excluded
   (`Rules.isExcluded`, and the virtual-machine suffixes of `OldFiles.swift`); below `Music/Music`, `Music/iTunes` or
   `Movies/TV` (their media lies outside the library packages; a list of this feature only); below any folder of
   `listed` whose removal is `.trash` or `.command`. The hidden and `Library` filter is `visibleRecords`
   (`OldFiles.swift`), made internal and shared.
2. Group by `logical`; keep groups of two or more files. `onlySizesOf` limits the plan to the size groups that hold
   the given file ids.
3. One `getattrlist` per remaining file (`FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED`): id, size, link count, flags,
   modification time, `ATTR_CMN_GEN_COUNT`, `ALLOCSIZE`, `ATTR_CMNEXT_PRIVATESIZE`, `CLONEID`, `EXT_FLAGS`. A size or
   inode other than the record's: skipped, `changed`.
4. Files with the same inode collapse into one, then files with `EF_SHARES_ALL_BLOCKS` and the same clone id (a write to
   a clone gives it a new clone id, so equal ids mean equal contents). The others become `alsoAt` and are not read.
5. What moving a file frees (D56): `frees = EF_MAY_SHARE_BLOCKS set ? privateSize : allocSize`. `sharesAllBlocks` is not
   enough: a clone partly rewritten with the same bytes no longer has the flag and still shares almost all its blocks
   (measured: 65 MiB file, 4 MiB freed). `PRIVATESIZE` alone is not enough either: it is 0 for a compressed file.
6. `stays`: `hardLink` (more than one link), `sharesData` (`frees` below 50 MiB), `inRepository` (as
   `RulePacks.insideRepository`), `inUse` (`RuleContext.defaultInUse()`, one process snapshot). Such a file is never
   offered but may be the kept copy.
7. A group with fewer than two files, or with no file that may be moved, is dropped.

#### 12.10.3 Compare: content

1. Largest files first. Four `Thread`s with quality of service `.utility` and one 4 MiB page-aligned buffer each. Each
   thread sets for itself (`IOPOL_SCOPE_THREAD`, nothing for the process): disk policy `IOPOL_UTILITY`; access-time
   updates off (else a compare would hide the files from `large-old-files`, which uses the access time, for 180
   days); materialization of cloud files off. `light`: one thread, `.background`, `IOPOL_THROTTLE`.
2. Open with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` (a path that became a FIFO must not block). `fstat`: a
   regular file without `SF_DATALESS`, else `cloudOnly` or `changed`. `fgetattrlist`: the stamp equals the plan's and
   its generation is not 0. Then `F_NOCACHE`; no `F_RDAHEAD` (measured: no gain).
3. SHA-256 (CryptoKit) of the first and last 64 KiB; regroup; drop groups that no longer qualify (§12.10.2 step 7).
4. SHA-256 of the whole file. The cancel token is checked before every read. At the end the bytes read equal the size
   and the stamp is unchanged, else the file is skipped as `changed`.
5. Group by digest. A cancelled run throws `CancellationError` and returns nothing.

Measured (12 files of 1.5 GiB): 1, 2, 4 and 8 readers give 1.2, 2.5, 4.0 and 4.0 GB/s; a cancel returns within a few
milliseconds. On the owner's home the plan leaves 29 files in 11 groups, 3.3 GB to read, out of 994 large files.

**Known limit:** with two separate clone families of equal content none of the members is offered, because moving one
member of a family frees nothing.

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

D57. `Candidate` gains `duplicate: DuplicateProof?` (default nil): the candidate's own `FileStamp`, and the kept copy's
path and `FileStamp`; `withGroup` copies it. In `executeReporting`, for a `.trash` candidate with a proof, after the
identity check of §7.2 and right before that item's own move:

1. The kept copy: walked from home without following symlinks (as `stillSameItem`); a regular file; stamp equal,
   generation not 0; not the candidate's inode. Else `failed(.keptCopyChanged)`.
2. The candidate: stamp equal, generation not 0. Else `failed(.pathChanged)`.
3. The candidate still frees at least 50 MiB. Else `failed(.sharesData)`.

The APFS write counter (`ATTR_CMN_GEN_COUNT`) replaces a second hash. Measured on the kept copy:

| Change after the compare | Generation | Move |
|---|---|---|
| Extended attribute written; opened; mapped read-only; cloned | same | allowed |
| One byte changed and the modification time put back to the nanosecond | +1 | refused |
| Rewritten with the same bytes | +1 | refused |
| Mapped shared and writable | 0 | refused |
| Deleted; replaced by an equal file; replaced by a symlink to the candidate | - | refused |
| Candidate cloned or hard-linked meanwhile | same | refused (steps 2, 3) |

A volume that does not count writes reports 0 and never gets a duplicate offered. The remaining window is that of §7.2;
the moved file is in the Trash and can be put back.

New `Cleanup.Failure` cases: `keptCopyChanged` ("the copy that would stay changed or is gone; skipped") and
`sharesData` ("it now shares its data with another file; moving it frees nothing; skipped"). New
`CandidateNote.duplicate(of: String)` ("same content as <path relative to home>"). Both enums have exhaustive switches in
FilApp (`OutcomeLine`, `CandidateText`): F-080 adds the cases and their strings (`en`, `tr`) so the app compiles.

#### 12.10.6 Tests

`Tests/CleanCoreTests/DuplicatesTests.swift`: fixtures only, fake `Trasher`; `compare` takes a test seam called between
reads.

| Case | Result |
|---|---|
| two and three plain copies | one group; the other copies offered |
| same size, one byte different in the middle; different first bytes | no group |
| all files clones of each other; a hard-link pair alone | not read, no group |
| clone pair or hard-link pair plus an independent copy | the pair stays, the independent copy is offered |
| clone partly rewritten, contents equal | not offered (`sharesData`) |
| sparse and dense, compressed and plain | found; the freed bytes are the allocated ones |
| unreadable; written, truncated or mapped for writing during the read; placeholder flag set by the seam | skipped with the reason; the placeholder is never read |
| replaced by a FIFO during the read | the move is refused; a new run ignores it |
| each row of the table in §12.10.5 | as stated; when refused, the fake `Trasher` is not called |
| keep order of §12.10.4 with 1 and with 4 readers | the same result |
| `candidates(moving:)` with every file | nil |
| cancel during a read | `CancellationError` within one read, nothing moved |
| access times of all compared files; `getiopolicy_np` at process scope | unchanged |
| `Rules.all`; the files a rule run opens | no `duplicates`; none of the large files |

### 12.11 Rule order and ids after M10

`xcode-derived`, `xcode-device-support`, `simulators-unavailable`, `simulator-runtimes`, `xcode-archives`,
`android-system-images`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, `tagged-caches`, `app-caches`,
`app-data-caches`, `logs`, `docker`, `old-installers`, `large-old-files`, `trash`. The file rules run last but before
`trash`, so every folder rule has claimed its paths first.

### 12.12 The app

**[Exists]** The Cleanup tab builds its groups from `Rules.all` (`Sources/AppCore/CleanupList.swift:26`) and the
CLI's completions from the same list, so a new rule appears in both without code. **[New]** (each item) Still needed
in `Sources/FilApp`, for each new rule and note: `rule.<id>.title` and `rule.<id>.explanation` with `tr` in
`Localizable.xcstrings` (test 13 of 09 §16.2 fails without them), and a case in `CandidateText.text`
(`CleanupView.swift:224`, an exhaustive `switch`: a new `CandidateNote` case does not compile without it). No AppCore
change; file candidates and the `C` root go through `Cleanup.executeReporting` as before.

**[Change]** (F-083) Project groups in the app:

- AppCore: `CleanupGroup` gains `rows: [CleanupRow]`, built from `items` in their order:
  `enum CleanupRow { case item(Candidate); case project(CandidateGroup, [Candidate]) }` (members adjacent, §12.6.4).
  `items`, `bytes` and the rule group's checkbox are unchanged (they still cover every member).
- FilApp: a `.project` row is a `DisclosureGroup`, collapsed by default: checkbox (`state(of: members)`, click →
  `toggleGroup(members)`), `<label> · <Kind> · <n> folders` (`%@ · %@ · %lld folders`, plural rule in the String
  Catalog with `tr`), size, the note `project untouched <n> days` (the existing `projectArtifact` string's second
  part, as `CandidateText` gives it). Expanded: one ordinary row per member with its own checkbox. Context menu on the
  group row: Reveal in Finder and Show in Disk Map on `group.root`.
- Confirmation sheet and progress (09 §9.3, §9.4): a group appears as one line `<label> · <Kind> · <n> folders` with
  its total; progress fills per member and the group line reads "Moved <k> of <n> folders" with the failed members
  listed under it. `RemovalPlan.items` still lists every member, so `executeReporting` is unchanged.

### 12.13 Tests (fixtures only)

All in `Tests/CleanCoreTests` (new `GenericRulesTests.swift`) and `Tests/ScanCoreTests`, on fixtures from
`TestSupport`; never the real home, `~/.Trash`, `/private/var/folders`, a running app or emulator. Fake `Trasher`,
fake `isInUse`, fake `CommandRunner` for git, fixture `userCacheRoot`.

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
- **D25** A cache in use by any process (`proc_listpidspath`) is not reported; a cache of a running app (C, E) is not
  reported.
- **D26** `app-data-caches` reports an owner's caches only when they reach 50 MiB together; Chromium caches and
  Metal caches are `safe`, Service Worker storage, group containers and Apple items `review`.
- **D27** `old-installers`: `.dmg`, `.pkg`, `.zip`, `.xip` in `~/Downloads` added more than 30 days ago, `review`.
- **D28** `large-old-files`: at least 500 MiB, untouched (changed, added and read) for more than 180 days, outside
  `Library` and hidden folders, at most 200, `review`.
- **D29** A folder tracked by git is never a project artifact; without a working `git`, artifacts inside repositories
  are not listed.
- **D30** The first Trash move outside home is the per-user cache folder `C`, and only `C`.
- **D31** Duplicates are designed (§12.10) but built later; they read file contents and run only on request. Built in
  M12 (F-080), unchanged in this respect.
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
   because an image used only by an AVD elsewhere is offered as unused today. A moved SDK is not listed, which is safe.
2. Should `pkg-caches` skip `~/.gradle/caches` while a Gradle daemon runs? **Yes**, by the in-use check for the whole
   rule (F-102, §13.5).
3. A sub-heading per owner app inside `app-data-caches`? **No**: rule packs now group the big apps; the owner stays on
   each row.
4. `~/.gradle/wrapper/dists` and `~/.gradle/jdks`: `dists` is in the `gradle-extras` pack since M11; of `jdks` only the
   leftover archives join it (F-103, §13.7).
5. Hidden tool output folders such as `~/.maestro/tests`: **no rule** (D32 stays). Maestro deletes runs older than 14
   days itself, and no other tool with such a folder is known. The Disk Map shows it.
6. (F-083) Should the stale bucket hide units under 10 MB behind "and <n> small projects" in the CLI? **No**: every
   unit is listed, small ones last within their bucket; hidden rows would hide ids that `fil clean` accepts.

### 12.15 As built (F-072–F-079, F-083)

From the commits `e8afdee`, `11d9ea2` (F-072), `ada8207` (F-073), `a7a4139` (F-074), `7782285` (F-075), `5010c32` (F-076), `3298acc` (F-077), `ec106a9` (F-078), `3aee22c` (F-079), `50aa582`, `68ac691`, `5897add` (F-083):

- **In-use check** (F-072, `OpenPaths.swift`). Not `proc_listpidspath` (it matches the exact path only, so a folder
  with an open file or a working directory below it counted as free). Once per rule run, every process of this user
  is read: current directory, root directory and open vnode descriptors, into a sorted, deduplicated list of real
  paths. A candidate is in use when one of them is its real path or lies below it (`/` boundary). Mapped files
  (dylibs, memory-mapped databases) are **not** read: walking every process's regions cost about 6 s on the owner's
  Mac, and an app that maps a file also keeps its directory or other files open. Processes of other users and
  processes that answer `EPERM` are skipped; an unreadable process list counts everything as in use. D25 holds with
  this meaning.
- **Excluded subtrees** (F-072): a generic folder candidate that contains an excluded package or subtree is dropped
  (checked on the scan tree); subtree patterns match case-insensitively.
- **`app-data-caches` A–D** (F-073): grouped per owner with the 50 MiB threshold; an owner whose app runs is skipped,
  matched by bundle id, helper id, group-container suffix or app name.
- **Location E** (F-074, `UserCaches.swift`, `AppDataCaches.swift`). Each cache is measured with `Scanner.scan`; its
  newest file change is kept, and a cache changed in the last **7 days** is `review`, not `safe` (it may belong to an
  app running under another id). Running apps are found by executable path: for every process `proc_pidpath`, then
  the `CFBundleIdentifier` of each `.app` folder on that path and of each helper app directly in the outermost app's
  `Contents/Frameworks` (catches Electron helpers such as `com.<vendor>.Electron.helper`). `execute` takes `C` as a
  second re-check root and moves only those three folder names. Nothing else under `/var/folders` is read.
- **`project-artifacts`** (F-075, `ProjectArtifacts.swift`). Markers from the scan, no manifest `lstat`. git runs
  through the tool queries' `CommandRunner` (`ToolQueries`), `git` from `ToolLocator`; environment
  `GIT_OPTIONAL_LOCKS=0` and `GIT_LITERAL_PATHSPECS=1` (a folder name with `*` or `?` is taken literally), `GIT_DIR`,
  `GIT_WORK_TREE`, `GIT_INDEX_FILE` removed; batches of 200 paths, 4 at a time, 3 s timeout. git missing gives
  **one** line `git not found; build folders inside repositories are not listed` (not one per repository); a failing
  or slow repository gives its own `git ls-files in ~/<repo>: <reason>; its build folders are not listed`; not the
  real home: no line of its own (the run's `external commands` line says why). A match needs at least **1 MiB**
  (`totalAlloc`) to be a candidate, checked before git; a smaller match still stops the descent. A project folder
  without files of its own anywhere uses its own `lstat` mtime. Note text `<kind>, project untouched <n> days`.
- **`tagged-caches`** (F-076). Marker bit from the scan, then a read of the first 43 bytes against the signature.
  Top-most folder only; not in Library, not in excluded subtrees, not in use; `review`. A tag file that is a symlink
  is not a tag. The note names the parent folder. `~/.gradle/jdks`, `daemon` and `wrapper` are excluded (§12.9).
- **`old-installers`, `large-old-files`** (F-077). Age is max(modified, added, accessed), note "untouched about <n>
  days". Hidden paths and Library are skipped by both rules; `old-installers` skips files whose added time is 0. The
  limit of 200 is applied after the claim check, so claimed files do not use up places.
- **`android-system-images`** (F-078). Lists `~/.android/avd` and the gradle-managed directory directly (few small
  reads, not the scan tree) and follows `*.ini` `path=`. An unreadable AVD, or one without `image.sysdir`, makes the
  rule report nothing.
- **Small changes** (F-079). `com.apple.SwiftUI.Drag-*` older than 24 h is `safe`. `SimRuntime.displayName` adds the
  device variant; the slug is unchanged.
- **Groups and tool homes** (F-083). A repository at home, or a group root equal to home, forms no group. A custom npm
  cache makes `_npx` `careful`. `fil clean` prints group lines only when at least 2 members are chosen. Shell
  completion offers rule ids only, not group ids.

## 13. M12 · Safer cleaning

**[Change]** (F-102, F-103) Each point was reproduced on 0.7.1.

### 13.1 Git-tracked folders after a case-only rename (F-102)

After `mv src Src` the index of a repository on a case-insensitive volume keeps `src`, so
`git ls-files -- Src/build` prints nothing and a tracked build folder is offered. The query passes each path as
`:(icase,literal)<path>` (without `GIT_LITERAL_PATHSPECS`, which would take the prefix literally), and the answer is
compared with `PackPattern.foldKey` on both sides.

### 13.2 Refused matches stay refused (F-102)

A `project-artifacts` match dropped because git tracks it, or because git could not be asked, is **claimed** (§4.2), as
`RulePacks.run` does with `reserve: true`: no later rule offers it. Today `tagged-caches` offers a tracked Cargo
`target`. `tagged-caches` also asks git about each of its own matches inside a repository, with the same query and the
same failure behaviour.

### 13.3 The user's choices in the checkbox list (F-102, D64)

Replaces the first three points of §8.2. `CleanupSelection` stores the user's explicit choices apart from the
selection: `choices: [id: Bool]`, kept when an id disappears (a stopped refresh empties the list). `update(candidates:)`
computes the selection of the present, actionable items: the user's choice when there is one, else checked when `safe`.

- An item the user unchecked stays unchecked after Refresh, Stop, Refresh; an untouched `safe` item is checked again.
- An item without a user choice that becomes `review` (its app started) is unchecked.
- An explicit "on" is dropped when the item becomes `careful`: it needs a new confirmation.
- `toggleGroup` on a group with only careful items clears those that are checked. With none checked, the group state is
  `unavailable` and the checkbox is disabled (careful items are never checked in bulk).

### 13.4 `docker` only on this Mac (F-102, D65)

The rule follows the current Docker context and `DOCKER_HOST`, so it can measure and prune a remote server. Before the
query of §6.11 it runs `docker context inspect --format '{{.Endpoints.docker.Host}}'` (it also reports `DOCKER_HOST`).
Anything but a `unix://` socket gives no candidate and one skipped line `docker: the current context is not on this Mac
(<scheme>)`. The query and both removal commands name the resolved endpoint: `[<docker>, "-H", <endpoint>, "builder",
"prune", "-f"]`, so a later context switch cannot redirect them.

### 13.5 Package caches in use (F-102, D66)

D25 says a cache in use is not reported, but `pkg-caches` has no such check. `RuleContext.isInUse` applies to every
`pkg-caches` location. A location in use gives no candidate, stays claimed, and adds one skipped line, so a cache of
many GB does not vanish silently: `~/<path> is in use; not listed`, for Gradle with ` (stop the daemon with gradle
--stop)`. When one of the two Go paths is in use, neither Go command is offered. `app-caches` and `logs` have no in-use
check either; whether they get one is an owner question (F-108).

### 13.6 AVDs outside the default folder (F-102)

`android-system-images` (§12.8) also reads the AVD `.ini` and `config.ini` files below `$ANDROID_AVD_HOME`,
`$ANDROID_USER_HOME/avd`, `$ANDROID_EMULATOR_HOME/avd` and `$ANDROID_SDK_HOME/.android/avd` when Fil inherits these
variables; only for the real home, injected in tests. This only removes candidates; an unreadable file there means no
candidates, as today, and no AVD folder becomes a candidate (D22). Limit: Fil.app starts from launchd and does not see
variables set in a shell.

### 13.7 Archives of Gradle's downloaded JDKs (F-103)

Gradle leaves the downloaded `.tar.gz` or `.zip` next to the JDK it unpacked in `~/.gradle/jdks` and uses it again
only when that folder is gone. The `gradle-extras` pack gets a file entry for `.gradle/jdks/*.tar.gz` and
`.gradle/jdks/*.zip` (kind `installers`, `review`). The installed JDK folders stay out: they come back only when the
build names a download repository. The pack summary says so in both languages.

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
- **D60** (F-105) In the app: a section at the end of the Cleanup tab, started by a button, with its own progress and its
  own confirmation.
- **D61** (F-080) A copy is never replaced by an APFS clone: Fil would create files in user folders, the inode would
  change under hard links and aliases, and nothing is freed before the Trash is emptied either.
- **D64** (F-102) The user's checkbox choices are remembered apart from the automatic ones (§13.3).
- **D65** (F-102) `docker` works only with an engine on this Mac (§13.4).
- **D66** (F-102) The in-use check covers `pkg-caches` (§13.5), not yet `app-caches` and `logs`.

### 13.9 Tests

Fixtures only (§12.13). Real git: a committed `src/build`, then a case-only rename of `src` → no candidate; a tracked
`target` with `CACHEDIR.TAG` → no candidate of any rule. Selection: each bullet of §13.3, through
`update(candidates: [])` too. Docker with a fake runner: `unix://` → `-H` in every argv; `tcp://` and `ssh://` → no
candidate, one skipped line, no `system df` call. `pkg-caches` with a fake `isInUse`: the four cases of §13.5. AVD: an
image used only through an injected `ANDROID_AVD_HOME` → no candidate; an unreadable `config.ini` there → none at all.

## As built

## Glossary additions

- `Safety`: `safe`, `review`, `careful`.
- `Removal`: `trash`, `command(argv:)`, `none`.
- Candidate id: `<rule id>:<path relative to home>`; external: `simulator-runtimes:<platform>-<version>-<build>`,
  `docker:build-cache`, `docker:dangling-images`.
- Rule ids: `xcode-derived`, `xcode-device-support`, `simulators-unavailable`, `simulator-runtimes`,
  `xcode-archives`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, `app-caches`, `logs`, `docker`,
  `trash`; M10: `android-system-images`, `tagged-caches`, `app-data-caches`, `old-installers`, `large-old-files`;
  M12, not in `Rules.all`: `duplicates`.
- M10: folder facts (`DirMarker` bits, `newestModified`), large-file table (`LargeFile`, `largeFileMin`), file
  candidate (`isFile`), in-use check (`isInUse`), excluded subtrees, owner label, Chromium data folder, per-user cache
  folder `C` (`userCacheRoot`), CACHEDIR.TAG signature, staleness (`daysSinceChange`).
- F-083: `ArtifactKind`, project group (`CandidateGroup`: `id`, `label`, `kind`, `root`, `daysSinceChange`), group
  root, group id `project-artifacts:<root relative to home>#<kind>`, staleness buckets (stale, idle, recent), tool
  homes (`Rules.toolHomes`), `CleanupRow` (AppCore).
- `CandidateNote` cases: `appRunning`, `macOSComponent`, `emptyTrashInFinder`, `projectArtifact`,
  `simulatorRuntime`, `dockerEstimate`, `customCacheLocation` (new, #2).
- `skippedCommands`: one line per tool that was skipped, failed or timed out.
- Claim, claimed ancestor: §4.2.
- Tree candidate / external candidate: §4.1 / §4.3.
- Tool names (cache key): `brew`, `npm`, `pnpm`, `yarn`, `go`, `pip3`, `uv`.
- `tool-paths.json`: the tool-path cache, §6.7.5.
- Custom cache location: §6.7.3 (#2).
- `FileID` (`dev`, `ino`) on `Candidate` (new, #3).
- `Outcome`: `trashed`, `commandRan`, `commandShared`, `nothingToDo`, `failed`; `Failure`: `pathChanged`,
  `system`, `timedOut` (new, #14), `movedOtherItem` (new, #3).
- Query timeout 3 s; removal timeout 600 s with 5 s grace (#14).
- `CleanupSelection`, `GroupSelectionState` (`on`, `off`, `mixed`, `unavailable`).
