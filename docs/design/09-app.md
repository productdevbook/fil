# 09. App (Fil.app)

Fil.app is a native macOS app that shows a scan as a Disk Map and cleans what CleanCore finds. It ships with the
`fil` command line in one signed, notarized bundle, from v0.4.0 on, under the same GPL-3.0 licence, free of charge.
The app adds no engine of its own: it calls ScanCore, CleanCore and MapCore exactly as the CLI does, and every rule
of chapters 01–06 applies to it unchanged. Where the app needs something a library does not offer, this chapter
names the change and why (section 2.2); nothing else in the libraries changes.

Status tags: **[Exists]** is in the code today (file reference given), **[Change]** is a required change to
something that exists (reason and issue given), **[New]** is something that does not exist yet. Issues are the
backlog items of milestone M8 (F-053…F-059, [backlog.md](backlog.md#m8--app)).

## 1. Goal and scope

**Goal:** someone who never opens a terminal sees where the space went, in sizes that match `fil scan`, and frees
space with the same safety rules as `fil clean`: Trash only, a confirmation that lists what goes, nothing removed
that the rules did not list or the user did not pick.

In scope **[New]**: one window with a scope menu (Home, Macintosh HD, Choose Folder), the Disk Map with a size-sorted
list, the Cleanup tab, Move to Trash from the map, a Full Disk Access banner, light mode, English and Turkish, the
bundle with the CLI inside, the release and the Homebrew cask that install both.

Out of scope for v0.4.0: App Store distribution and the App Sandbox (a sandboxed app cannot read the whole disk);
automatic updates (Homebrew upgrades the cask); a menu bar extra, scheduled scans or notifications; stopping a scan
that is running (ScanCore has no cancellation; section 5.4); permanent deletion of any kind from the app; more than
one window. **[Change]** (M9, v0.5.0): stopping a scan, free space, the Trash size and Empty Trash through Finder
are specified in [chapter 10](10-space-back.md); the app itself still never removes anything for good.

## 2. Package

### 2.1 Targets

**[Exists]** `Package.swift` (chapter 07 §1): `ScanCore`, `CleanCore`, `MapCore` libraries, the `fil` executable,
`TestSupport`, four test targets; `swift-tools-version: 6.0`, `platforms: [.macOS("27.0")]`.

**[New]** (F-053):

| Target | Kind | Path | Dependencies | Product |
|---|---|---|---|---|
| `AppCore` | library (not a product) | `Sources/AppCore` | `ScanCore`, `CleanCore`, `MapCore` | none |
| `FilApp` | executable | `Sources/FilApp` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore` | `.executable(name: "FilApp", targets: ["FilApp"])` |
| `AppCoreTests` | test | `Tests/AppCoreTests` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore`, `TestSupport` | |

- `FilApp` declares `resources: [.process("Resources")]`; `Sources/FilApp/Resources/Localizable.xcstrings` is the
  String Catalog (section 12). The package gains `defaultLocalization: "en"`.
- `AppCore` holds everything that can be tested without a window: the scan session, the tree view the map and the
  list read, the view model, the deletion guard, the removal plan, the I/O policy switch (section 3). It imports
  Foundation and Observation, never SwiftUI or AppKit (CleanCore already brings AppKit for `NSWorkspace`; AppCore
  does not use it directly).
- `FilApp` holds the SwiftUI views, the `@main` `App`, menus and AppKit calls (`NSWorkspace`, `NSOpenPanel`).
  It has no logic a test would need: a view reads the model and calls one model method per user action.
- `swift build -c release` builds `FilApp` as a bare executable (`.build/release/FilApp`) and its resource bundle
  `Fil_FilApp.bundle`; `scripts/build-app.sh` turns them into `Fil.app` (section 13). CI already runs
  `swift build -c release`, `swift test` and `swift format lint --strict --recursive Sources Tests`, so the new
  targets are built, tested and linted with no workflow change; the bundle check of section 14.4 is added.

### 2.2 Library changes, and only these

1. **[Change]** (F-055) **Access checks move to ScanCore.** `UnreadableKind`, `Permissions.classify`,
   `Permissions.unreadable(in:home:)` and `FullDiskAccess` (`Sources/fil/Permissions.swift:7-171`) and the
   settings URL `fdaSettingsURL` (`Permissions.swift:173`) move to a new `Sources/ScanCore/Access.swift` and become
   `public`; the URL becomes `FullDiskAccess.settingsURL`. `Permissions.warningLines` (CLI text, uses `UI`),
   `ResponsibleApp` and `runDoctor` stay in the CLI. Why ScanCore: both clients need the same answer to "was this
   folder unreadable because of privacy, ownership or permissions, and does this process have Full Disk Access";
   two copies would drift, an executable target cannot be imported, and the code needs only Darwin and Foundation,
   which ScanCore already uses. A fourth library for four types is not worth a target. Behaviour, CLI output and
   `fil doctor` (chapter 05 §4) do not change; the tests of the moved code move with it (section 16.3).
2. **[Change]** (F-055) **Worker quality of service.** `ScanOptions` gains
   `public var workerQoS: QualityOfService = .userInitiated`; the worker threads of `ParallelScan`
   (`Sources/ScanCore/Scanner.swift:235-238`, `t.qualityOfService = .userInitiated` today) take it. Every path
   that starts workers goes through `ParallelScan` (full scan and the subtree walks of an update,
   `Scanner.swift:76-86`), so one field covers both. Why: light mode (section 11) needs background CPU priority,
   and the threads hard-code theirs, so the calling thread's QoS does not reach them. The default keeps today's
   behaviour and the chapter 01 budget. The counting rules do not change.
3. **[Change]** (F-057) **The CLI's code-signing identifier** becomes `com.productdevbook.fil.cli`
   (`scripts/release.sh`, `--identifier com.productdevbook.fil` today). Why: the app's bundle id is
   `com.productdevbook.fil`; macOS privacy settings tell programs apart by identifier, so a CLI that runs as its
   own responsible process (from `launchd` or `cron`) must not look like the app.

CleanCore and MapCore do not change. Section 8 explains why Move to Trash from the map needs no CleanCore change,
and section 7.1 why `DiskTree` needs no `MapSource` conformance in ScanCore.

## 3. Architecture

### 3.1 Ownership of the tree

**[Exists]** `DiskTree` is owned by `Incremental.update` and `Snapshot.save` while they run
(`DiskTree.swift`, `acquire`/`release`), and after an `UpdateFailure` the tree is partly updated: "neither
current nor last-known: never show it" (chapter 03 §9 rule 1).

**[New]** (F-053) Hence the app never draws from a `DiskTree`:

- `ScanSession` (an `actor` in AppCore, one per root) owns the `DiskTree` and is the only code that touches it:
  load, update, scan, save, `Cleanup.scan`, and the copy below. All of these run one after another on the actor.
- `TreeView` (a `struct`, `Sendable`) is what the UI reads: the root path, a copy of `tree.nodes` (Swift arrays are
  copy-on-write, so the copy costs nothing until the next update writes the tree; then one extra node array,
  104 bytes per folder, chapter 01 §12), a child index built from it (section 7.1), the safety of each node that
  roots a cleanup candidate, `scanStart`, `fullScanStart`, and the label state of section 5.3. A `TreeView` is made
  before every update starts and after every update, scan or load that succeeded; it is never made from a tree
  after an `UpdateFailure`.
- `AppModel` (`@MainActor @Observable`, in AppCore) holds the current `TreeView`, scope, shown folder, selection,
  hover, size mode, cleanup candidates and selection (`CleanupSelection`), banners and the running state. SwiftUI
  views observe it. It talks to the sessions with `await`.

### 3.2 Threads

- The scan engine runs its own worker threads (chapter 01 §4). The actor's calls into ScanCore block their
  executor thread for the length of a scan, so `ScanSession` runs on its own serial executor, a
  `DispatchSerialQueue` (QoS `userInitiated`; it conforms to `SerialExecutor` in the macOS 27 SDK), never on the
  cooperative pool. That thread mostly waits for the workers; light mode acts on the workers and the I/O policy
  (section 11).
- Live progress: the session passes a `ScanProgress` (`Scanner.swift:8-14`, atomic `dirs`, `files`, `bytes`) to
  `Scanner.scan`; the model reads it on a 10 Hz main-actor timer while a scan runs. `Incremental.update` has no
  progress; the status line then says "Updating…" without numbers.
- Layout runs on the main actor only for the visible folder and only when the folder, the view size or the size
  mode changes (section 7.2); drawing reads the cached tiles.

## 4. Scopes

**[New]** (F-053) The scope menu in the toolbar:

| Item | Root scanned | Title shown | Snapshot |
|---|---|---|---|
| Home (default at every launch) | `realpath(NSHomeDirectory())` | the home folder's name, e.g. `code` | shared with `fil scan` without DIR |
| Macintosh HD | `/` | the volume's localized name (`URLResourceKey.volumeLocalizedNameKey` of `/`) | shared with `fil scan /` |
| Choose Folder… | `realpath` of the folder picked in `NSOpenPanel` (directories only) | the folder's name; the full path as tooltip | shared with `fil scan DIR` |

- Snapshots live where the CLI keeps them (`Snapshot.url`, `~/Library/Caches/com.vucod.Fil/snapshots`, chapter 03
  §6.1) **[Exists]**: a scan in the app makes the next `fil scan` of the same root incremental and the other way
  round. `Snapshot.save` writes atomically (`Snapshot.swift:223`), so an app and a CLI saving the same root leave
  one valid file (the later one).
- The whole-disk scope scans `/`, not `/System/Volumes/Data`. With root `/`, ScanCore's firmlink aliases
  (chapter 02 §2.2) skip `/System/Volumes/Data/Users`, `.../Applications`, `.../private/var` and the rest, so the
  data volume is counted once and every path reads as Finder shows it (`/Users/code`, `/Applications`), and
  incremental updates work (chapter 03 §8.4 maps events for root `/`). A root of `/System/Volumes/Data` holds
  firmlink targets, so `Incremental.update` always refuses it with `UpdateFailure.dataVolumeRoot` (chapter 03 §7.1):
  every open would be a full scan, and its paths would read `/System/Volumes/Data/Users/...`. The sealed system
  volume (`/System`, `/usr`, about 14 GB) is part of `/` and shows as such; it is never removable (section 8.2).
  Decision D2.
- While a scan or update runs, the scope menu and Rescan are disabled (section 5.4).

## 5. Scan flow

### 5.1 Steps

**[New]** (F-053) `ScanSession.open(forceFull:)` follows `Sources/fil/Scan.swift:79-132` step for step, with the
app's strict options (`ScanOptions()`: strict hard links, `alloc` sizes, 8 workers, `workerQoS` per light mode).

1. Unless Rescan (`forceFull`): `Snapshot.load(rootPath:options:)` (`Scan.swift:85`). A `LoadFailure` is kept as
   the reason (shown in the status line's detail, e.g. "snapshot not used: written by another version").
2. A loaded tree with `uncertainBytes > 0` is not used (`Scan.swift:93`): a strict client never presents those bytes
   as exact. Full scan, reason "snapshot has uncertain bytes".
3. Otherwise the session publishes a `TreeView` of the loaded tree with the last-known label (section 5.3) at
   once, so the map is on screen within the load time, then calls `Incremental.update(tree, options:)`
   (`Scan.swift:97`).
   - `.success(report)`: the tree is current; publish a new `TreeView` without label. If `report.treeChanged` is
     false and `Snapshot.advance(tree)` succeeds, nothing more is written; otherwise `Snapshot.save`
     (`Scan.swift:132`).
   - `.failure(why)`: drop the tree (never shown, section 3.1); the last-known view stays on screen, labelled; go
     on with step 4. The reason is kept (`UpdateFailure.description`, chapter 03 §7.1).
4. Full scan: `Scanner.scan(root, options:, progress:)` (`Scan.swift:123`) with live progress (section 3.2), then
   `Snapshot.save`. A failing save is a notice in the status line ("Could not save the snapshot; the next open
   scans again"), not an error: the result is shown (chapter 05 §1.1 has the same rule for the CLI).
5. Each result that is current also feeds the cleanup scan (section 9.1) when the root is the home folder, and
   refreshes the unreadable-folder banner (section 10).

`Refresh` (⌘R) runs steps 1–5; `Rescan` (⇧⌘R) runs step 4 only. Opening a scope runs steps 1–5.

### 5.2 Errors

- The root cannot be read (`Scanner.scan` throws, e.g. a removed folder or a volume that went away): with a
  last-known view, that view stays with its label and "Could not scan again: <system message>"; without one, the
  window shows the message and a Choose Folder… button.
- Nothing is ever presented as current that did not come from a successful update or full scan of this run.

### 5.3 Labels (pillar 1)

The status line under the toolbar always says what the numbers are. Times follow chapter 03 §9 rule 2: `HH:mm`
when today, `d MMM HH:mm` otherwise, from `scanStart` of the shown tree; localized (`Date.FormatStyle`), 24-hour
in Turkish.

| State | Status line (English source) |
|---|---|
| Load succeeded, update running | `Results from 12:05 · updating…` |
| Update failed, full scan running | `Results from 12:05 · scanning again: <reason> · 1,234,567 files · 412 GB so far` |
| No snapshot, full scan running | `Scanning… 1,234,567 files · 48,210 folders · 412 GB so far` |
| Full scan failed after a last-known view | `Results from 12:05 · could not scan again: <message>` |
| Current, from an update | `412 GB on disk · 1,234,567 files · updated from snapshot, 12 changes · 0.8 s` |
| Current, unchanged | `412 GB on disk · 1,234,567 files · up to date from snapshot · 0.3 s` |
| Current, full scan | `412 GB on disk · 1,234,567 files · full scan · 7.4 s` |
| After a removal, update running | `Results from 12:05 · updating after cleanup…` (section 9.5) |

- "on disk" is `cloneaware` of the root; with the size toggle on Allocated it is `alloc` and reads "allocated".
  Clone-shared bytes, when non-zero, get a second line as in `fil scan`: "X shared by clones, counted once".
- While a label is shown, the map draws normally but a strip across its top repeats the label, so a screenshot of
  the map alone never shows last-known sizes as current. Move to Trash and Clean are disabled while a label is
  shown (they need the current tree for the identity checks of sections 8 and 9).

### 5.4 No cancellation

`Scanner.scan` and `Incremental.update` cannot be stopped (no cancellation in ScanCore). The app disables the scope
menu, Refresh and Rescan while they run, and a quit ends the process. Making scans cancellable is an engine change
(concurrency, chapter 01) left for later; Decision D6.

**[Change]** (F-061, F-063) Replaced by chapter 10 §2: ScanCore gains a cancel token (chapter 01 §4.5, 03 §7.3) and
the status bar a Stop button. The scope menu, Refresh and Rescan stay disabled while a run goes (chapter 10 D21).

## 6. Window

**[New]** (F-053, F-055) One `Window` scene titled "Fil", minimum 960 × 600 points; closing it quits the app
(`applicationShouldTerminateAfterLastWindowClosed` through an `NSApplicationDelegateAdaptor`). From top to bottom:

1. **Toolbar:** scope menu (label: the scope title); Refresh; Rescan; the size-mode picker "On Disk / Allocated"
   (default On Disk, kept in `UserDefaults` key `sizeMode`); the light-mode toggle (section 11).
2. **Status line** (section 5.3), with a progress indicator while anything runs.
3. **Banners**, at most two, each dismissible for the session: Full Disk Access (section 10); unreadable folders
   ("12 folders could not be read; sizes below them are missing", a disclosure lists them with the CLI's
   classification texts: owned by another user, no permission, could not be read completely).
4. **Tabs** (segmented control): Disk Map, Cleanup. The Cleanup tab shows its total in the tab label once
   known ("Cleanup · 18.2 GB").

Menus: standard App, Edit, View (Disk Map ⌘1, Cleanup ⌘2, On Disk / Allocated, Enclosing Folder ⌘↑), Window,
Help (Fil Help opens the README on GitHub; Sponsor Fil… opens `https://github.com/sponsors/productdevbook`).
About shows the version from `CFBundleShortVersionString` and the licence line "GPL-3.0".

## 7. Disk Map

### 7.1 Tree as `MapSource`

**[Exists]** `MapSource` (`Sources/MapCore/MapLayout.swift:6-22`) needs `children(of:)`, `totalAlloc`,
`ownAlloc`, `totalCloneAware`, `ownCloneAware`, `name`, `parent`, `safety`; `DiskTree` has the numbers but no
public child index, and no type in the package conforms (chapter 06 §1).

**[New]** (F-053) `TreeView: MapSource` in AppCore. The child index is built once per `TreeView` from the node
copy: one pass counts live children per parent, a prefix sum gives offsets, a second pass fills one `[Int32]`;
`children(of:)` returns a slice of it. Dead nodes (`DirNode.isDead`) are left out. Cost O(folders), two `Int32` per
folder. `safety(of:)` reads a `[Int32: Safety]` filled from the cleanup candidates whose `path` is a node of this
tree (`DiskTree.node(at:)`, done on the session before the copy). No ScanCore change is needed: everything comes
from public `DiskTree` members (`nodes`, `rootPath`, `scanStart`, `fullScanStart`, `aliases`, `node(at:)`).

### 7.2 Layout and drawing

- **[New]** `MapLayouter.build(view, node: shown, size: canvasSize, mode: sizeMode)` (chapter 06 §6), default
  `.cloneAware`; the toolbar picker switches to `.allocated`. The result is cached per (shown node, size, mode,
  `TreeView` identity).
- Drawn with SwiftUI `Canvas` in one pass over `layout.tiles` in order (depth-0 tiles come before their depth-1
  children, chapter 06 §6.3), so children paint over their parent's body and under nothing.
- Fill colours:

| Tile | Colour |
|---|---|
| `safety == .safe` | green |
| `safety == .review` | orange |
| `safety == .careful` | red |
| folder, no safety | a hue per depth-0 tile from a fixed 10-hue palette, darker at depth 0 than inside it |
| `.files` | neutral grey |
| `.rest(count:)` | darker neutral grey |
| a node removed since this view was made (section 9.5) | hatched grey, label "Moved to Trash" |

  Colours come from the asset-free palette in code, with light and dark appearance variants; safety colours
  always carry a text equivalent (hover bar and list), never colour alone.
- Labels: a depth-0 folder's name in its 16-point header strip (`MapLayouter.headerHeight`) with `sizeText`
  right-aligned when it fits; a tile that is not expanded gets its name and, on a second line, `sizeText` when the
  tile is at least 44 × 30 points. `.files` reads "Files" and `.rest(count:)` reads "N smaller items" (MapCore leaves
  their text empty for the UI to localize, `MapLayout.swift`, `MapTile.name`).
- Selection: a 2-point outline in the accent colour; hover: a 1-point white outline.

### 7.3 Interaction

| Action | Result |
|---|---|
| Click a folder tile | select it (⌘-click adds or removes); the list selects the same row |
| Click `.files`, `.rest` or empty space | clear the selection |
| Double-click a folder tile | zoom in: it becomes the shown folder |
| Double-click `.rest(count:)` | none (the list shows those items) |
| Breadcrumb item | zoom out to that folder |
| ⌘↑ or Escape | zoom out one level (not above the root) |
| Return | zoom into the selected folder |
| Right-click a folder tile | menu: Open, Reveal in Finder, Copy Path, —, Move to Trash… (section 8) |
| ⌘⌫ | Move to Trash… for the selection |
| Hover | hover bar (section 7.4) |

- Hit test: the last tile in layout order whose rectangle contains the point (the deepest).
- Gestures: `SpatialTapGesture(count: 2)` exclusively before `SpatialTapGesture()`, `onContinuousHover`, and
  `contextMenu` on the canvas, whose items act on the hovered tile (as checked in the SDK's SwiftUI interface).
- Reveal in Finder: `NSWorkspace.activateFileViewerSelecting(_:)` with the folder's URL. Copy Path puts the path
  (with `~` not expanded) on the pasteboard.
- The breadcrumb runs from the scope title to the shown folder; each item is a button.

### 7.4 Hover bar

A bar along the bottom edge of the map (not a floating tooltip, so it never hides the tile under the pointer):
path shown with `~` for the home folder; size in the current mode; share of the shown folder (`12 %`); file count
(`totalFiles` for a folder, `ownFiles` of the owner for `.files`, the item count for `.rest`); for a candidate,
the rule title and safety ("Xcode DerivedData · safe to clean"); for an unreadable or incomplete folder, "could
not be read: size missing" or "read in part: size too low".

### 7.5 List beside the map

An `HSplitView`: map left (minimum 420 points), list right (280–420 points). The list shows the shown folder's
live children sorted by the current size mode, largest first, then a "Files in this folder" row (own size) when
non-zero. Each row: folder icon tinted by safety, name, a share bar, size, and the safety text when the folder is
a candidate. The list uses `contextMenu(forSelectionType:menu:primaryAction:)`: the menu is the map's, the primary
action (double-click, Return) zooms in. List and map share one selection.

## 8. Move to Trash from the map

### 8.1 How it moves

**[New]** (F-054) A folder picked on the map or in the list becomes a `Candidate` and goes through
`Cleanup.execute(_:home:)` (`Sources/CleanCore/Engine.swift:155`), the same path as the Cleanup tab, so it gets the
whole Trash re-check of chapter 04 §7.2 (ancestors opened with `O_NOFOLLOW`, identity compared, the item in the
Trash checked after the move) and never `removeItem`:

```swift
Candidate(id: "map:<path relative to home>", ruleId: "map", path: path, bytes: tile bytes,
          safety: .review, removal: .trash, fileID: FileID(dev: tree.rootDev, ino: node.fileID))
```

- `home` is `realpath(NSHomeDirectory())`. `execute` refuses anything not strictly inside it or on another device
  (`pathChanged`); the guard of section 8.2 refuses those earlier, with a reason.
- `DirNode.fileID == 0` (identity unknown: mount points, firmlink sources, folders rescanned in full,
  chapter 01 §5.1): the item is refused with "Fil does not know
  this folder's identity; Refresh and try again" rather than moved unchecked.
- This needs no CleanCore change: `Candidate` has a public initializer and `execute` already takes any list.
  Map candidates are never mixed into the Cleanup tab's list.

### 8.2 Protected folders

**[New]** (F-054) `TrashGuard.check(path:home:)` in AppCore returns nil (allowed) or a refusal reason. Paths are
compared after `realpath` of `home`, component by component (`/Users/code/Library2` is not inside
`/Users/code/Library`). Refused:

1. Anything not strictly inside the home folder. This covers `/`, `/System`, `/Library`, `/Applications`,
   `/Users`, `/private`, `/usr`, `/bin`, `/sbin`, `/etc`, `/var`, `/tmp`, `/opt`, `/cores`, `/Volumes` and every
   other volume, and every folder below them. Reason: "Fil moves items to the Trash only inside your home folder.
   Use Finder for other places."
2. The home folder itself.
3. These folders of the home folder (exact paths, not their contents): `~/Applications`, `~/Desktop`,
   `~/Documents`, `~/Downloads`, `~/Library`, `~/Movies`, `~/Music`, `~/Pictures`, `~/Public`, `~/.Trash`.
4. Every direct child of `~/Library` (e.g. `~/Library/Application Support`, `~/Library/Caches`,
   `~/Library/Containers`, `~/Library/Group Containers`, `~/Library/Mobile Documents`, `~/Library/Mail`).
   Folders below them are allowed.
5. Anything inside `~/.Trash`.
6. The scan root and every folder on the breadcrumb (the shown folder and its ancestors).

Reason for 2–4: "This is a system or user folder that macOS and apps expect to exist." Reason for 6: "Go up a level
to move the folder you are in." The menu item stays visible but disabled, with the reason as its help text; the
⌘⌫ shortcut shows the reason in an alert. A multiple selection with one refused item refuses the whole action and
names that item.

### 8.3 Confirmation and after

- Selected folders nested inside another selected folder are dropped first (counted and moved once).
- Sheet: "Move 3 folders to the Trash?", one row per folder (`~` path, size in the current mode), the total, and
  "The space comes back when you empty the Trash. You can put them back until then." Buttons: Cancel (default,
  Escape) and Move to Trash. No permanent option exists (pillar 2).
- After `execute`, the outcomes are shown (section 9.4 texts); then the update of section 9.5 runs.

## 9. Cleanup tab

### 9.1 Candidates

- **[Exists]** `Cleanup.scan(home:tree:tools:)` (`Engine.swift:65`) runs every rule against a tree whose root is the
  home folder (`RuleContext(home: tree.rootPath, ...)`); `Cleanup.startToolQueries(home:)` (`Engine.swift:45`)
  starts the tool queries (simctl, docker, cache locations) concurrently.
- **[New]** (F-054) The app starts the tool queries at launch, before the home snapshot is loaded, as the CLI does
  (chapter 04 §5.3). The home session runs `Cleanup.scan` after every current result (section 5.1 step 5), with the
  same strict tree the map shows, and publishes `candidates` and `skippedCommands` to the model;
  `CleanupSelection.update(candidates:)` keeps the user's choices (chapter 04 §8.2). Tool queries start again on
  Refresh.
- In the Macintosh HD and folder scopes the map's tree is not rooted at home, so the Cleanup tab uses a second
  `ScanSession` for the home folder, opened (load, update or scan, section 5.1) the first time the Cleanup tab is
  shown in that scope. Its candidates colour the map wherever their paths are nodes of the shown tree. Decision D3.
- The candidate list is empty and says "Scanning…" until the first current home tree exists; never computed from a
  last-known tree.

### 9.2 List

- Sections by safety, in `Safety` order: "Safe to clean", "Review first", "Careful: your data". Within a section,
  groups by rule in `Rules.all` order: rule title, total, item count, the rule's explanation as help text, and a
  group checkbox driven by `CleanupSelection.state(of:)` / `toggleGroup(_:)` (careful items are never checked in
  bulk).
- Row: checkbox (`set(_:to:confirmed:)`), `~` path, size, the note (`CandidateNote`, localized per case), and how it
  goes: "Trash" or "Command: `xcrun simctl delete unavailable` (permanent)". Checking a careful row that returns
  `needsConfirmation` shows an alert naming the item and why it is careful; only "Select" calls again with
  `confirmed: true`.
- **[Change]** (F-083) Project groups of `project-artifacts`: one collapsed row `<label> · <Kind> · <n> folders` with
  a tri-state checkbox over its members, expandable to the member rows; built from `CleanupGroup.rows` (chapter 04
  §12.12). Confirmation and progress show the group as one line with "Moved <k> of <n> folders".
- Info-only candidates (the `trash` rule) show without a checkbox, with "Empty the Trash in Finder to free this."
- Skipped tool commands (`skippedCommands`) are listed under the list as "Not checked: <line>".
- Context menu on a row: Reveal in Finder (trash candidates), Show in Disk Map (switches tab and zooms to the
  node's parent with the node selected, when it is in the shown tree).
- Bottom bar: "4 items selected · 12.4 GB" (`CleanupSelection.totalBytes(in:)`) and Clean….

### 9.3 Confirmation sheet (pillar 2)

**[New]** (F-054) `RemovalPlan(selected:)` in AppCore splits the selection, in list order:

- **Move to the Trash**: every `.trash` item: `~` path and size; footer "The space comes back when you empty the
  Trash."
- **Removed by the tool's own command (permanent)**: every `.command(argv)` item: its path or key, size, and the
  command as one line (argv joined by spaces, as `fil clean`'s dry run prints it, chapter 05 §6.2); footer, in the
  warning colour: "These are removed permanently by the tool. They cannot be put back from the Trash."
- Total bytes of the plan (the same numbers `fil list` shows).

Buttons: Cancel (default) and Clean (destructive role). Nothing runs before Clean.

### 9.4 Running

- `Cleanup.executeReporting(plan.items, home: home)` (`Engine.swift:168`) in a `Task`; never anything else.
  The sheet turns into a progress list (one row per item, filled as outcomes arrive) with a Stop button that cancels
  the task: the running command is stopped (chapter 04 §7.3) and `stoppedEarly` is reported as "Stopped; the
  remaining items were not touched."
- Outcome texts (localized, from the typed cases): `trashed` "Moved to the Trash"; `commandRan` "Removed by
  <tool>"; `commandShared` "Removed with the item above"; `nothingToDo` none; `failed(.pathChanged)` "Skipped: the
  folder changed since the scan"; `failed(.movedOtherItem(url))` "A different item was moved to the Trash at <path>;
  put it back" with a Reveal button; `failed(.movedUnverified)` "Moved to the Trash, but macOS did not say where;
  check the Trash"; `failed(.timedOut(seconds:))` "Stopped after <n> s"; `failed(.system(text))` the system's text.

### 9.5 After a removal: the tree catches up

**[New]** (F-054) Whatever was removed (from this tab or the map):

1. The model marks the node of every item whose outcome is `trashed`, `commandRan` or `commandShared` and whose path
   is a node of the shown tree: the map draws it hatched "Moved to Trash" (or "Removed"), the list greys it out,
   and the status line shows the last-known label "updating after cleanup…" (section 5.3). It is never drawn as
   present.
2. The session runs `Incremental.update` on the tree (the moves are FSEvents like any other), then section 5.1 step
   3 or 4 as usual. A moved folder now appears under `~/.Trash` (the space is not free until the Trash is emptied;
   the map shows exactly that).
3. The home session reruns `Cleanup.scan`; `CleanupSelection.update(candidates:)` drops what is gone. When the map's
   session is not the home session, both are updated.

### 9.6 Duplicate files

**[New]** (F-105; engine F-080, chapter 04 §12.10; decision D60) The last section of the Cleanup list, also shown when
there is nothing else to clean. It starts only by its button.

- **AppCore.** `enum DuplicatesPhase { idle, comparing, ready, stopped }`. `AppModel`: `duplicateGroups`,
  `duplicatesPhase`, `duplicateProgress`, `duplicateChoice: Set<String>`, `findDuplicates()`, `toggleDuplicate(_:)`,
  `requestDuplicateRemoval()`. `ScanSession` (it owns the tree) gains `duplicatePlan(listed:)`. `Duplicates.compare`
  blocks, so it runs on its own dispatch queue, never on the cooperative pool.
- The run uses `beginJob()`/`endJob()`: Stop (Cmd-.) works unchanged, `isRunning` includes it (Refresh, the scope menu
  and removals are off) and the Trash is not measured meanwhile. Light mode passes `light: true`.
- **States.** Idle: "Find files of 50 MB or more with the same content." and the button "Find Duplicates". Comparing: a
  determinate bar and "Comparing 12 of 29 files". Ready: one `DisclosureGroup` per group, "<name> · 3 copies · 700 MB
  each", with one row per file: a checkbox and the path; the kept file reads "Kept"; a file with `stays` has no checkbox
  and shows the reason. Context menu as in section 9.2. Stopped: no result, the button again.
- Nothing is preselected. The checkbox of the last unchecked file of a group is disabled, so one copy always stays.
- Its own button "Move to Trash…"; never mixed with "Clean…", so a folder that holds a kept copy cannot go in the same
  run. `RemovalRequest.Origin` gains `.duplicates`; the confirmation is titled "Move N copies to the Trash?" and shows
  under each file "Stays: <kept path>". The removal is section 9.4, with the re-check of chapter 04 §12.10.5.
- A new scan or update drops the results, except the update after the section's own removal: then moved files leave
  their group and a group with one file left disappears.

### 9.7 Fixes in M12

**[Change]** (F-105) Sections 5.3, 7.4, 9.4 and 9.5 already ask for the first four; they were not built.

- **Outcomes as they arrive** (9.4). `Cleanup.executeReporting` gets an optional `@Sendable` callback per result;
  `AppModel` publishes each to `removalRun` on the main actor.
- **Hover bar** (7.4): the rule title and the safety of a candidate folder; `TreeView` keeps the rule id per coloured node.
- **"updating after cleanup…"** (5.3): the update after a removal has its own phase or flag and status line.
- **Clean on old numbers** (5.3). Clean is disabled and `requestCleanup` refuses while a last-known label shows. When the
  update after a removal is stopped or fails, the Cleanup tab is invalidated in **every** scope and shows Try Again; no
  new home scan starts by itself, because the user has just pressed Stop.
- **A run and a confirmation never overlap.** `confirmRemoval` refuses with the `waitForScan` notice while a run is going
  or the view is last-known; `open`, `refresh` and `rescan` do nothing while a removal request is open (today Cmd-R works
  under the sheet).
- **[Exists] (F-105) The notice names what is in the way** (`AppModel.busyNotice`): `waitForEmptying` while Finder empties
  the Trash (chapter 10 §11), `waitForCompare` "Wait until the files have been compared." and `waitForCompareStop` "Wait
  until the comparison has stopped." while duplicates are compared, else the scan texts. It is also the hover help of the
  disabled Clean… and Move to Trash… buttons.
- **Fil's own sentences are translated.** "<tool> failed: …" and "interrupted; the command was stopped" become typed
  `Cleanup.Failure` cases, and the reasons for a new scan a typed enum in `SessionPhase`, with `en` and `tr` strings. The
  descriptions of `UpdateFailure` and `LoadFailure` stay English (D7).
- **Plurals** (12). File and folder counts are interpolated as integers with one/other variations; a line with two counts
  uses a substitution per count.

## 10. Full Disk Access

- **[Exists]** `FullDiskAccess.probe(home:)` (`Permissions.swift:159-171`) opens the user TCC database
  (`~/Library/Application Support/com.apple.TCC/TCC.db`) and then `~/Library/Safari`; `EPERM`/`EACCES` mean denied,
  success means granted, `ENOENT` on both is unknown. `fil doctor` uses it (chapter 05 §4.3).
- **[Change]** (F-055) Moved to ScanCore with `Permissions` (section 2.2). The app calls the same probe: for the app
  the responsible process is Fil.app itself, so the answer is about Fil.app.
- **[New]** (F-055) Banner when the probe says `denied`: "Fil cannot read some folders, such as Mail and other apps'
  data, so sizes are too low. Give Fil Full Disk Access in System Settings." Button "Open System Settings" opens
  `FullDiskAccess.settingsURL` with `NSWorkspace.open(_:)`; a second line: "After turning it on, quit and reopen
  Fil." `unknown` shows no banner. The probe runs at launch and whenever the app becomes active
  (`NSApplication.didBecomeActiveNotification`, `NSApplicationDidBecomeActiveNotification` in `NSApplication.h`); the banner disappears when it says `granted`.
- The unreadable-folder banner (section 6) uses `Permissions.unreadable(in:)` on the current tree (computed on the
  session), and adds "Full Disk Access lifts this" only when an item is `privacyProtected`, as the CLI does.
- Info.plist carries the folder usage descriptions (section 13.2), so the first scan of Home without Full Disk Access
  asks for Desktop, Documents and Downloads with a reason instead of failing silently.

## 11. Light mode

**[New]** (F-055) A toolbar toggle "Light Mode" (help: "Scan slower in the background so other apps stay fast"),
default off, kept in `UserDefaults` key `lightMode`. While a scan or update runs with it on:

- `ScanOptions.workerQoS = .background` (section 2.2) for the scan and update workers.
- `IOPolicy` in AppCore saves `getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS)`, sets
  `setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)` before the scan and restores the saved
  policy after it, also on failure. Process scope because a request's policy is "the lowest priority policy of the
  current thread and the current process" (`setiopolicy_np(3)`), so it reaches the scan workers and the update's
  `concurrentPerform` workers alike. The policy is never left set outside a scan: a removal command started later
  would inherit it ("the I/O policy of a newly created process is inherited from its parent process").
- The status line adds "· light mode". Sizes are the same; only time changes.

## 12. Strings and localization

- **[New]** (F-055) Every user-visible string of FilApp is an English source key in
  `Sources/FilApp/Resources/Localizable.xcstrings`, with a Turkish (`tr`) translation for each, plural variations
  where a count is shown ("%lld folders"). SwiftPM compiles the catalog into `Fil_FilApp.bundle/Contents/Resources/
  {en,tr}.lproj/Localizable.{strings,stringsdict}` (checked with a test package on macOS 27).
- Strings are looked up in the target's resource bundle, never the main bundle: `Text("…", bundle: .module)`,
  `String(localized: "…", bundle: .module)`. SwiftPM's generated `Bundle.module` finds `Fil_FilApp.bundle` in
  `Bundle.main.resourceURL` first, so the bundle goes to `Fil.app/Contents/Resources/` (section 13.1).
- The main bundle's Info.plist lists `CFBundleLocalizations` = `en`, `tr` and `CFBundleDevelopmentRegion` = `en`;
  without it the app resolves only English even when the resource bundle has `tr` (checked on macOS 27). The usage
  descriptions are translated in `Contents/Resources/tr.lproj/InfoPlist.strings`
  (`packaging/app/tr.lproj/InfoPlist.strings`).
- Texts that come from libraries in English stay English: `UpdateFailure.description`, `LoadFailure.description`,
  `Failure.system` (system text, already localized by macOS), `skippedCommands` lines, rule titles and
  explanations (CleanCore `Rule.title`, `Rule.explanation`). The app translates the rule titles and explanations by
  rule id (`rule.<id>.title`, `rule.<id>.explanation` keys) and the typed cases of section 9.4 and `CandidateNote`;
  anything else is shown as given. Decision D7.
- Sizes use `ByteCountFormatter` (`.file`) as MapCore's `sizeText` does; numbers and dates use the current locale.

## 13. Bundle

### 13.1 Layout

**[New]** (F-056)

```
Fil.app/Contents/
  Info.plist
  MacOS/Fil                          FilApp executable, renamed
  Helpers/fil                        the fil CLI, signed on its own (com.productdevbook.fil.cli)
  Resources/Fil.icns
  Resources/Fil_FilApp.bundle        SwiftPM resource bundle (String Catalog output)
  Resources/tr.lproj/InfoPlist.strings
  Resources/completions/_fil, fil.bash, fil.fish
  Resources/man/fil.1
```

The CLI goes to `Contents/Helpers`, not `Contents/MacOS`: `Fil` and `fil` cannot share a folder on a
case-insensitive volume (the default for APFS on macOS). Decision D4. Completions and the man page are inside the
app so the cask installs them from it (section 14.3).

### 13.2 Info.plist

Template `packaging/app/Info.plist.in`, rendered by `scripts/build-app.sh`; `plutil -lint` must pass.

| Key | Value |
|---|---|
| `CFBundleName`, `CFBundleDisplayName` | `Fil` |
| `CFBundleIdentifier` | `com.productdevbook.fil` |
| `CFBundleExecutable` | `Fil` |
| `CFBundlePackageType` | `APPL` |
| `CFBundleShortVersionString`, `CFBundleVersion` | `@VERSION@` (section 13.4) |
| `CFBundleIconFile` | `Fil` |
| `CFBundleDevelopmentRegion` | `en` |
| `CFBundleLocalizations` | `en`, `tr` |
| `LSMinimumSystemVersion` | `27.0` |
| `LSApplicationCategoryType` | `public.app-category.utilities` |
| `NSHumanReadableCopyright` | `Copyright © productdevbook. GPL-3.0.` |
| `NSDesktopFolderUsageDescription`, `NSDocumentsFolderUsageDescription`, `NSDownloadsFolderUsageDescription` | "Fil reads folder sizes to show where your disk space goes. It reads the contents of large files only when you choose Find Duplicates, and they never leave this Mac." |
| `NSRemovableVolumesUsageDescription`, `NSNetworkVolumesUsageDescription` | same text |

No entitlements file: the app is not sandboxed and uses nothing the hardened runtime restricts (no JIT, no
unsigned libraries, no Apple Events, no camera or microphone).

**[Change]** (F-065) Empty Trash sends one Apple Event to Finder (chapter 10 §5): the plist gains
`NSAppleEventsUsageDescription`, and `packaging/app/Fil.entitlements` holds
`com.apple.security.automation.apple-events`, the only entitlement; the app stays unsandboxed.

### 13.3 Icon

The `.icns` is produced at build time from `branding/fil-icon.svg` with tools on a stock Mac; nothing generated is
committed:

1. `sips -s format png branding/fil-icon.svg --out "$TMP/icon_1024.png"` (the SVG's `viewBox` is 1024 × 1024, so
   the PNG is 1024 × 1024 with alpha; `sips --formats` lists `public.svg-image` on macOS 27).
2. For each size `s` in 16, 32, 128, 256, 512: `sips -z s s` into `Fil.iconset/icon_<s>x<s>.png` and
   `sips -z 2s 2s` into `Fil.iconset/icon_<s>x<s>@2x.png`.
3. `iconutil -c icns -o Fil.app/Contents/Resources/Fil.icns Fil.iconset`.

The script checks that step 1 gave `pixelWidth: 1024` and `hasAlpha: yes` (`sips -g`) and fails otherwise, so a
broken or missing render never ships a blank icon. The pipeline was run once on macOS 27 while writing this chapter
(341 KB `.icns`).

### 13.4 Version

The version is `let version = "X.Y.Z"` in `Sources/fil/main.swift` **[Exists]**, read with
`sed -n 's/^let version = "\(.*\)"$/\1/p'` as `release.yml` does. `build-app.sh` writes it into both version keys
and checks `Contents/Helpers/fil --version` prints `fil X.Y.Z`. The app reads its own version from
`Bundle.main` (`CFBundleShortVersionString`) for About; nothing else stores it.

### 13.5 `scripts/build-app.sh`

**[New]** (F-056) zsh, `set -euo pipefail`, quoted expansions (chapter 07 §11.1). Usage
`scripts/build-app.sh [--cli PATH] [--identity ID] [--out DIR]`:

1. `swift build -c release --arch arm64 --product FilApp`; without `--cli` also `--product fil`.
2. Assemble section 13.1 in `--out` (default `dist/`), `rm -rf` of the old `Fil.app` first: executable, resource
   bundle, Info.plist (13.2), icon (13.3), `InfoPlist.strings`, completions written by the CLI itself
   (`fil completion zsh|bash|fish`, as release.sh does today), `man/fil.1`.
3. Sign inside out, never `--deep`: the CLI (unless `--cli` gave an already signed one) with
   `--identifier com.productdevbook.fil.cli`, then the app bundle; with `--identity` both use
   `--force --options runtime --timestamp --sign <ID>`, without it ad-hoc (`--sign -`) for local use.
4. `codesign --verify --strict --verbose=2 Fil.app`; `plutil -lint Fil.app/Contents/Info.plist`; the version checks
   of 13.4.

## 14. Release and cask

Changes to chapter 07 §11 (target `scripts/release.sh`), §12 (release workflow) and the cask template. Chapter 07
gets an As built entry when F-057 lands.

### 14.1 `scripts/release.sh` **[Change]** (F-057)

Unchanged: notary auth, version guard, clean-tree guard, identity lookup (chapter 07 §6 steps 1–5). New order:

1. Build: `swift build -c release --arch arm64` (all products).
2. Stage and sign the CLI as today, with `--identifier com.productdevbook.fil.cli` (section 2.2); version check;
   completions; man page (chapter 07 As built #45).
3. `scripts/build-app.sh --cli "$STAGE/fil" --identity "$IDENTITY" --out "$DIST"`: `$DIST/Fil.app`, signed with
   the hardened runtime and a secure timestamp, holding the same signed `fil` (byte-identical to the tarball's).
4. Notarize once: `ditto -c -k --keepParent "$DIST/Fil.app" "$DIST/Fil-notarize.zip"`;
   `xcrun notarytool submit ... --wait`; delete the zip. The ticket lists every signed code in the archive,
   including `Contents/Helpers/fil`, so the tarball's `fil` (same code signature) is covered too.
5. Staple the app: `xcrun stapler staple "$DIST/Fil.app"`, then `xcrun stapler validate "$DIST/Fil.app"` and
   `spctl --assess --type execute "$DIST/Fil.app"`.
6. Gatekeeper wait for the bare CLI as today (`codesign -v --check-notarization -R=notarized "$STAGE/fil"`, up to
   20 minutes, chapter 07 §6 step 9): a bare Mach-O cannot be stapled.
7. Archives: the tarball as today (`fil-$VERSION-arm64.tar.gz`: `fil`, `completions`, `man`), and the app as
   `ditto -c -k --keepParent "$DIST/Fil.app" "$DIST/Fil-$VERSION-arm64.zip"` (after stapling, so the ticket is in
   the archive).
8. Checksums with relative names (chapter 07 §11.4), one file each: `fil-$VERSION-arm64.tar.gz.sha256` and
   `Fil-$VERSION-arm64.zip.sha256`.

### 14.2 `.github/workflows/release.yml` **[Change]** (F-057)

- `test`: unchanged (it already builds all products and runs all tests, so `AppCoreTests` gate the release).
- `build`: `timeout-minutes: 60` (the app build, stapling and its checks add to the 45 minutes of today). Output `sha256` becomes `app_sha256` (the zip's), plus `cli_sha256`. The artifact adds
  `dist/Fil-$VERSION-arm64.zip` and its `.sha256`.
- `publish`: verifies both checksums (`sha256sum -c` on each), uploads four assets, and the notes say "Fil.app and
  the `fil` command line, signed with a Developer ID and notarized by Apple" with the
  `brew install --cask productdevbook/tap/fil` line and both SHA-256 values.
- `tap`: the cask's `sha256` is the zip's. Recovery (`tap_version`) downloads `Fil-$VERSION-arm64.zip.sha256` and
  refuses a version below 0.4.0 ("releases before 0.4.0 have no app; the current cask template needs one").
  Install smoke test:

```sh
brew install --cask productdevbook/tap/fil
[[ "$(fil --version)" == "fil $VERSION" ]]
[[ "$(readlink "$(command -v fil)")" == */Fil.app/Contents/Helpers/fil ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/Fil.app/Contents/Info.plist)" == "$VERSION" ]]
codesign --verify --strict /Applications/Fil.app
spctl --assess --type execute /Applications/Fil.app
xcrun stapler validate /Applications/Fil.app
fil scan "$RUNNER_TEMP" --porcelain | grep -q '^mode=full '
brew uninstall --cask fil
[[ ! -e /Applications/Fil.app ]]
```

### 14.3 Cask template `packaging/homebrew/fil.rb.in` **[Change]** (F-057)

```ruby
cask "fil" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/productdevbook/fil/releases/download/v#{version}/Fil-#{version}-arm64.zip"
  name "Fil"
  desc "Fast disk scanner and cleaner"
  homepage "https://github.com/productdevbook/fil"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :golden_gate

  app "Fil.app"
  binary "#{appdir}/Fil.app/Contents/Helpers/fil"
  zsh_completion "#{appdir}/Fil.app/Contents/Resources/completions/_fil"
  bash_completion "#{appdir}/Fil.app/Contents/Resources/completions/fil.bash"
  fish_completion "#{appdir}/Fil.app/Contents/Resources/completions/fil.fish"
  manpage "#{appdir}/Fil.app/Contents/Resources/man/fil.1"

  zap trash: [
    "~/Library/Caches/com.vucod.Fil/snapshots",
    "~/Library/Preferences/com.productdevbook.fil.plist",
    "~/Library/Saved Application State/com.productdevbook.fil.savedState",
  ]
end
```

- `binary "#{appdir}/..."` is the documented form for a tool inside an app (Homebrew's own fixture
  `with-embedded-binary.rb`; a relocated artifact's source is `staged_path.join(source)`, so an absolute path is
  taken as is). Completion and man stanzas are relocated artifacts too and take the same form.
- `depends_on macos: :golden_gate` is macOS 27 (`macos_version.rb`: `golden_gate: "27"`), as today.
- `brew install --cask productdevbook/tap/fil` thus installs `/Applications/Fil.app` and links `fil`,
  its completions and its man page; `brew upgrade` from 0.3.x replaces the bare binary with the link.

### 14.4 CI **[Change]** (F-056)

`ci.yml` adds one step after Test: `scripts/build-app.sh` (ad-hoc, no secrets), then
`codesign --verify --strict dist/Fil.app` and `test -f dist/Fil.app/Contents/Resources/Fil.icns`. It proves on
every push that the bundle assembles, the icon renders on the runner, and Info.plist is valid.

## 15. README and sponsorship

**[New]** (F-058)

- `README.md`:
  - Under the title: one sentence that Fil is an app and a command line, and a screenshot placeholder
    `<!-- screenshot: docs/images/fil-app.png (owner adds it, F-059) -->` (an HTML comment, so nothing broken
    shows before the image exists).
  - New section `## App` before `## Usage`: scopes, the Disk Map, the Cleanup tab, Trash only, Full Disk Access for
    Fil.app (not the terminal), light mode, languages (English, Turkish).
  - `## Install`: the same `brew install --cask productdevbook/tap/fil`, now "installs Fil.app and the `fil`
    command"; the GitHub release has the app zip and the CLI tarball.
  - `## Build`: `scripts/build-app.sh` builds an ad-hoc signed `dist/Fil.app`.
  - `## Repository layout`: adds `AppCore` and `FilApp`.
  - Before `## License`: "Fil is free. If it saves you time, you can [sponsor its development on GitHub](https://github.com/sponsors/productdevbook)."
  - `ReadmeParityTests` keep passing (`## Usage` stays; every CLI option stays documented).
- `.github/FUNDING.yml`: `github: [productdevbook]` (GitHub then shows the Sponsor button on the repository).
- `CLAUDE.md` lists `Sources/AppCore` and `Sources/FilApp` with the other targets and milestones M1–M8.
- `CHANGELOG.md`: `## [Unreleased]` gets the app under Added.

## 16. Tests

### 16.1 What exists

- **[Exists]** MapCore (`Tests/MapCoreTests`): squarify areas, exact tiling, no overlap, edge cases, aspect ratio;
  two-level layout, sizes and kinds, children below the header, safety colouring and inheritance, tiny rectangles
  skipped, rest tile, empty input, clone-aware vs allocated ranking, clone family once, expansion and label
  thresholds, tile ids (chapter 06 §7, §8.4). The app relies on these and adds no layout tests.
- **[Exists]** CleanCore (`Tests/CleanCoreTests`): every rule's branches, the Trash re-check and post-move check,
  removal commands, timeouts and cancellation, the path cache, and `CleanupSelection` (first-seen checking,
  refresh keeps choices, careful confirmation, info-only, tri-state groups, bulk excludes careful, totals; chapter 04
  §11). The Cleanup tab's selection behaviour is these tests.
- **[Exists]** ScanCore and the CLI: scan, update and snapshot behaviour the session replays (chapter 03 §11).

### 16.2 `AppCoreTests` **[New]**

Fixtures from `TestSupport` (temporary trees; never the home folder, never the real Trash), snapshots in a
temporary `FIL_SNAPSHOT_DIR`. `ScanSession` takes an engine seam (a protocol with `load`, `update`, `scan`, `save`;
the default calls ScanCore) so failures can be injected.

F-053:
1. `TreeView` child index: for a scanned fixture, `children(of:)` of every node equals the live children found by
   walking `nodes` by `parent`; dead nodes never appear; a child id is larger than its parent's.
2. `TreeView` as `MapSource`: `MapLayouter.build` over the fixture gives folder tiles whose `bytes` equal
   `totalCloneAware` (default) or `totalAlloc` (`.allocated`) of their node.
3. Session flow, no snapshot: states are scanning → current (full scan); a snapshot file exists afterwards.
4. Session flow with a snapshot: the first published view carries the last-known label and `scanStart` of the
   snapshot; the next is current and unlabelled; the fixture change made between the two runs is in it.
5. Update failure (injected `.historyUntrusted`): the view on screen until the full scan ends is the copy taken
   before the update (its node count and totals equal the snapshot's), labelled; then current.
6. Snapshot with `uncertainBytes > 0`: never published, full scan.
7. Label text: `Results from HH:mm` today, `d MMM HH:mm` otherwise (fixed clock and locale).

F-054:
8. `TrashGuard`: a table of paths, each refused with the expected reason, for every rule of section 8.2 (including
   `~/Library2` allowed while `~/Library` is refused, a direct child of `~/Library` refused and its child allowed,
   `/Applications/X.app` refused); a folder two levels below home allowed; `fileID == 0` refused.
9. Map removal: a fixture folder trashed through `Cleanup.execute` with a test `Trasher` that renames into the
   fixture's own trash folder; after the session's update the node is gone from the new `TreeView` and its bytes
   are under the trash folder. While the update runs, the model reports the node as removed.
10. `RemovalPlan`: trash and command items split in list order; command lines are argv joined by spaces; info-only
    items never in a plan; total equals `CleanupSelection.totalBytes(in:)`.
11. Nested selection: a folder and its child selected → one item, bytes counted once.

F-055:
12. `IOPolicy`: inside `begin`/`end`, `getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS) == IOPOL_THROTTLE`;
    after `end`, and after an error thrown between them, it equals the value before.
13. String Catalog: `Sources/FilApp/Resources/Localizable.xcstrings` (found from `#filePath`, as
    `ReadmeParityTests` finds README) parses as JSON; every key has a `tr` localization whose units are all in state
    `translated`; every rule id in `Rules.all` has `rule.<id>.title` and `rule.<id>.explanation`.

### 16.3 Moved and added library tests

- **[Change]** (F-055) `classifiesPrivacyProtectedFolders`, `classifiesPosixFolders` and the probe part of
  `realProcessWalkAndProbeDoNotCrash` move from `Tests/FilTests/PermissionsTests.swift` to
  `Tests/ScanCoreTests/AccessTests.swift`; the warning-line and responsible-app tests stay.
- **[New]** (F-055) ScanCore: `ScanOptions().workerQoS == .userInitiated`; a fixture scanned with
  `workerQoS = .background` gives the same `alloc`, `cloneaware` and file count as the default.

### 16.4 Checked by hand (no UI tests)

The app has no UI test target (an XCTest UI runner needs an Xcode project). F-053, F-054 and F-055 each list the
interactions to check by hand on a built `dist/Fil.app`; the orchestrator runs them before closing.

## 17. Decisions

Taken in this chapter (2026-12-16) where the brief gave none; each is in the M8 owner-decision issue (F-059) as
"Confirm or revert".

- **D1** Testable logic goes into a separate library target `AppCore`, not into `FilApp` with `@testable`: tests
  then link no SwiftUI and no `@main`, and AppCore imports no UI framework.
- **D2** The Macintosh HD scope scans `/`, not `/System/Volumes/Data` (section 4): incremental updates work, paths
  read as in Finder, the data volume is still counted once. Cost: the sealed system volume (about 14 GB) is included.
- **D3** The Cleanup tab always works on the home folder; in other scopes it opens its own home session when first
  shown (section 9.1). No CleanCore change to run rules on a tree rooted elsewhere.
- **D4** The CLI lives in `Contents/Helpers/fil` (case-insensitive name clash with `Contents/MacOS/Fil`).
- **D5** Move to Trash from the map only inside the home folder, with the list of section 8.2; elsewhere Reveal in
  Finder. This reuses `Cleanup.execute`'s home and device checks unchanged, and the Trash it moves to is always on
  the home volume.
- **D6** No cancellation of a running scan in v0.4.0; controls are disabled instead (section 5.4). Replaced in
  v0.5.0 by chapter 10 D13–D15, D21 (F-061, F-063).
- **D7** Rule titles, explanations and typed outcomes are translated in the app by id; library texts stay English.
- **D8** The app always opens Home at launch; the scope is not remembered (a whole-disk scan at every launch would
  surprise). Size mode and light mode are remembered.
- **D9** The app uses strict hard links like `fil scan` (`fil list` and `fil clean` use tolerant ones): one tree
  serves the map and the Cleanup tab, and the map never shows uncertain bytes.
- **D10** The CLI tarball stays a release asset next to the app zip, for people and scripts that fetch it; the cask
  moves to the zip. The CLI's signing identifier becomes `com.productdevbook.fil.cli` (section 2.2).
- **D11** The `.icns` is rendered at build time on the runner, not committed; the build fails if the render is
  wrong.
- **D12** New backlog area `app` (`area:app` label) for F-053…F-055; F-052 is not used (#52 is a Dependabot pull
  request).

## 18. Open questions for the owner

Answers of 2026-12-22; open ones are in F-108.

- D2: is including the sealed system volume in "Macintosh HD" acceptable? **Yes**: about 14 GB (1.5 % of the owner's
  disk), real disk use, and updates stay possible.
- D5: should Move to Trash also work outside the home folder (for example `/Applications/Big.app`)? **Owner decides**;
  for now no: it weakens the home-only check every removal relies on, and Reveal in Finder covers it.
- The README screenshot `docs/images/fil-app.png`: **owner**, taken with `-FilHome <fixture>` so that no personal name
  shows. GitHub Sponsors is enabled.

## As built

(Filled in by the orchestrator as F-053…F-058 land: what differs from this chapter and why.)

## Glossary additions

- **Fil.app**: the macOS app; bundle id `com.productdevbook.fil`; contains the `fil` CLI in `Contents/Helpers`.
- **FilApp / AppCore**: the app's executable target (SwiftUI) and its UI-free library target (session, tree view,
  view model, guards).
- **Scope**: what the app scans: Home, Macintosh HD (`/`), or a chosen folder.
- **Scan session** (`ScanSession`): the actor that owns one root's `DiskTree` and runs load, update, scan, save and
  the cleanup scan in order.
- **Tree view** (`TreeView`): an immutable copy of a tree's nodes with a child index, what the map and the list
  read; the `MapSource` of the app.
- **Shown folder**: the folder whose content the map lays out; the end of the breadcrumb.
- **Last-known label**: the status-line and map-strip text "Results from HH:mm · …" on a view that is not current.
- **Protected folder**: a folder Move to Trash refuses (section 8.2).
- **Removal plan** (`RemovalPlan`): the confirmed selection split into Trash moves and permanent tool commands.
- **Light mode**: scan with background QoS workers and the process I/O policy `IOPOL_THROTTLE`.
- **Full Disk Access banner**: the window banner shown while `FullDiskAccess.probe` says `denied`.
- **App zip**: the release asset `Fil-X.Y.Z-arm64.zip` with the stapled `Fil.app`; the cask installs it.
