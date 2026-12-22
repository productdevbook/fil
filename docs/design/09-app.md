# 09. App (Fil.app)

Fil.app is a native macOS app that shows a scan as a Disk Map and cleans what CleanCore finds. It ships with the
`fil` command line in one signed, notarized bundle, first released in v0.7.0, under the same GPL-3.0 licence, free of
charge.
The app adds no engine of its own: it calls ScanCore, CleanCore and MapCore exactly as the CLI does, and every rule
of chapters 01–06 applies to it unchanged. Where the app needs something a library does not offer, this chapter
names the change and why (section 2.2); nothing else in the libraries changes.

Status tags: **[Exists]** is in the code today (file reference given), **[Change]** is a required change to
something that exists (reason and issue given), **[New]** is something that does not exist yet. As of M12 everything
here exists. Built by the backlog items of milestone M8 (F-053…F-058, [backlog.md](backlog.md#m8--app)), then changed by
F-063…F-067 (chapter 10), F-083, F-087 and F-105.

## 1. Goal and scope

**Goal:** someone who never opens a terminal sees where the space went, in sizes that match `fil scan`, and frees
space with the same safety rules as `fil clean`: Trash only, a confirmation that lists what goes, nothing removed
that the rules did not list or the user did not pick.

In scope **[Exists]**: one window with a scope menu (Home, Macintosh HD, Choose Folder), the Disk Map with a size-sorted
list, the Cleanup tab, Move to Trash from the map, a Full Disk Access banner, light mode, English and Turkish, the
bundle with the CLI inside, the release and the Homebrew cask that install both.

Stopping a run, free space, the Trash size and Empty Trash through Finder: [chapter 10](10-space-back.md) (M9).

Out of scope: App Store distribution and the App Sandbox (a sandboxed app cannot read the whole disk); automatic updates
(Homebrew upgrades the cask); a menu bar extra, scheduled scans or notifications; more than one window; permanent deletion
by the app itself. Only a tool's own command, or Finder when it empties the Trash, removes for good, each after a
confirmation that says so.

## 2. Package

### 2.1 Targets

**[Exists]** (F-053; `Package.swift:36-47`; the other targets: chapter 07 §1):

| Target | Kind | Path | Dependencies | Product |
|---|---|---|---|---|
| `AppCore` | library (not a product) | `Sources/AppCore` | `ScanCore`, `CleanCore`, `MapCore` | none |
| `FilApp` | executable | `Sources/FilApp` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore` | `.executable(name: "FilApp", targets: ["FilApp"])` |
| `AppCoreTests` | test | `Tests/AppCoreTests` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore`, `TestSupport` | |

- `FilApp` declares `resources: [.process("Resources")]`; `Sources/FilApp/Resources/Localizable.xcstrings` is the
  String Catalog (section 12); the package has `defaultLocalization: "en"`.
- `AppCore` holds everything that can be tested without a window: the scan session, the tree view the map and the
  list read, the view model, the deletion guard, the removal plan, the I/O policy switch (section 3). It imports
  Foundation and Observation, never SwiftUI or AppKit (CleanCore already brings AppKit for `NSWorkspace`; AppCore
  does not use it directly).
- `FilApp` holds the SwiftUI views, the `@main` `App`, menus and AppKit calls (`NSWorkspace`, `NSOpenPanel`).
  It has no logic a test would need: a view reads the model and calls one model method per user action.
- `swift build -c release` builds `FilApp` as a bare executable (`.build/release/FilApp`) and its resource bundle
  `Fil_FilApp.bundle`; `scripts/build-app.sh` turns them into `Fil.app` (section 13). CI builds, tests and lints these
  targets with the others and checks the bundle (section 14.4).

### 2.2 What the app needed from the libraries

**[Exists]** (F-055, F-057)

1. **Access checks are in ScanCore.** `UnreadableKind`, `Permissions.classify`, `Permissions.unreadable(in:home:)` and
   `FullDiskAccess` with `settingsURL` are public in `Sources/ScanCore/Access.swift`. `Permissions.warningLines` (CLI
   text, uses `UI`), `ResponsibleApp` and `runDoctor` stay in the CLI. Why ScanCore: both clients need the same answer
   to "was this folder unreadable because of privacy, ownership or permissions, and does this process have Full Disk
   Access"; two copies would drift, an executable target cannot be imported, and the code needs only Darwin and
   Foundation, which ScanCore already uses. A fourth library for four types is not worth a target.
2. **Worker quality of service.** `ScanOptions.workerQoS` (default `.userInitiated`) reaches every worker of a full scan and
   of an update's subtree walks. Why: light mode (section 11) needs background CPU priority, and the calling thread's QoS
   does not reach the workers. The counting rules do not change.
3. **The CLI's code-signing identifier** is `com.productdevbook.fil.cli`. Why: the app's bundle id is
   `com.productdevbook.fil`; macOS privacy settings tell programs apart by identifier, so a CLI that runs as its
   own responsible process (from `launchd` or `cron`) must not look like the app.
4. **Since M12** (F-105) CleanCore reports each outcome as it happens (`executeReporting(onResult:)`, chapter 04 §7) and has
   typed failures for what the app must translate.

Move to Trash from the map needs nothing of its own in CleanCore (section 8.1), and `DiskTree` no `MapSource` conformance in
ScanCore (section 7.1).

## 3. Architecture

### 3.1 Ownership of the tree

**[Exists]** `DiskTree` is owned by `Incremental.update` and `Snapshot.save` while they run
(`DiskTree.swift`, `acquire`/`release`), and after an `UpdateFailure` the tree is partly updated: "neither
current nor last-known: never show it" (chapter 03 §9 rule 1).

**[Exists]** (F-053) Hence the app never draws from a `DiskTree`:

- `ScanSession` (`ScanSession.swift:74`, an `actor` in AppCore, one per root) owns the `DiskTree` and is the only code
  that touches it: load, update, scan, save, `Cleanup.scan`, the plan of the duplicate files, and the copy below. All of
  these run one after another on the actor.
- `TreeView` (`TreeView.swift:10`, a `struct`, `Sendable`) is what the UI reads: the root path, a copy of `tree.nodes`
  (Swift arrays are copy-on-write, so the copy costs nothing until the next update writes the tree; then one extra node
  array, 104 bytes per folder, chapter 01 §12), a child index built from it (section 7.1), the safety of each node that
  roots a cleanup candidate and the rule it belongs to, `scanStart`, `fullScanStart`, and the label state of section
  5.3. A `TreeView` is made before every update starts and after every update, scan or load that succeeded; it is never
  made from a tree after an `UpdateFailure`.
- `AppModel` (`AppModel.swift:134`, `@MainActor @Observable`, in AppCore) holds the current `TreeView`, scope, shown
  folder, selection, hover, size mode, cleanup candidates and selection (`CleanupSelection`), banners and the running
  state. SwiftUI views observe it. It talks to the sessions with `await`.

### 3.2 Threads

**[Exists]**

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

**[Exists]** (F-053; `Scope.swift`, `ScopeMenu` in `ContentView.swift:280`) The scope menu in the toolbar:

| Item | Root scanned | Title shown | Snapshot |
|---|---|---|---|
| Home (default at every launch) | `realpath(NSHomeDirectory())` | the home folder's name, e.g. `code` | shared with `fil scan` without DIR |
| Macintosh HD | `/` | the volume's localized name (`URLResourceKey.volumeLocalizedNameKey` of `/`) | shared with `fil scan /` |
| Choose Folder… | `realpath` of the folder picked in `NSOpenPanel` (directories only) | the folder's name; the full path as tooltip | shared with `fil scan DIR` |

- Snapshots live where the CLI keeps them (`Snapshot.url`, `~/Library/Caches/com.vucod.Fil/snapshots`, chapter 03
  §6.1) **[Exists]**: a scan in the app makes the next `fil scan` of the same root incremental and the other way
  round. `Snapshot.save` writes atomically, so an app and a CLI saving the same root leave
  one valid file (the later one).
- The whole-disk scope scans `/`, not `/System/Volumes/Data`. With root `/`, ScanCore's firmlink aliases
  (chapter 02 §2.2) skip `/System/Volumes/Data/Users`, `.../Applications`, `.../private/var` and the rest, so the
  data volume is counted once and every path reads as Finder shows it (`/Users/code`, `/Applications`), and
  incremental updates work (chapter 03 §8.4 maps events for root `/`). A root of `/System/Volumes/Data` holds
  firmlink targets, so `Incremental.update` always refuses it with `UpdateFailure.dataVolumeRoot` (chapter 03 §7.1):
  every open would be a full scan, and its paths would read `/System/Volumes/Data/Users/...`. The sealed system
  volume (`/System`, `/usr`, about 14 GB) is part of `/` and shows as such; it is never removable (section 8.2).
  Decision D2.
- While a scan or update runs, the scope menu, Refresh and Rescan are disabled (section 5.4).

## 5. Scan flow

### 5.1 Steps

**[Exists]** (F-053) `ScanSession.open` (`ScanSession.swift:115`) follows `runScan` of the CLI step for step, with the
app's strict options (`ScanOptions()`: strict hard links, `alloc` sizes, 8 workers, `workerQoS` per light mode). It
calls the engine through the `ScanEngine` protocol (`Sources/AppCore/Engine.swift:7`), so tests can inject failures.

1. Unless Rescan (`forceFull`): `Snapshot.load`. A `LoadFailure` is kept as the reason (`ScanReason`,
   `ScanSession.swift:23`) and shown in the status line.
2. A loaded tree with `uncertainBytes > 0` is not used: a strict client never presents those bytes
   as exact. Full scan, reason "snapshot has uncertain bytes".
3. Otherwise the session publishes a `TreeView` of the loaded tree with the last-known label (section 5.3) at
   once, so the map is on screen within the load time, then calls `Incremental.update`.
   - `.success(report)`: the tree is current; publish a new `TreeView` without label. If `report.treeChanged` is
     false and `Snapshot.advance(tree)` succeeds, nothing more is written; otherwise `Snapshot.save`.
   - `.failure(why)`: drop the tree (never shown, section 3.1); the last-known view stays on screen, labelled; go
     on with step 4. The reason is kept (`UpdateFailure.description`, chapter 03 §7.1).
4. Full scan: `Scanner.scan` with live progress (section 3.2), then
   `Snapshot.save`. A failing save is a notice in the status line ("could not save the snapshot; the next open
   scans again"), not an error: the result is shown (chapter 05 §1.1 has the same rule for the CLI).
5. Each result that is current also feeds the cleanup scan (section 9.1) when the root is the home folder, and
   refreshes the unreadable-folder banner (section 10).

`Refresh` (⌘R) runs steps 1–5; `Rescan` (⇧⌘R) runs step 4 only. Opening a scope runs steps 1–5. A run that was stopped
is never saved or shown (chapter 10 §2).

### 5.2 Errors

- The root cannot be read (`Scanner.scan` throws, e.g. a removed folder or a volume that went away): with a
  last-known view, that view stays with its label and "Could not scan again: <system message>"; without one, the
  window shows the message and a Choose Folder… button.
- Nothing is ever presented as current that did not come from a successful update or full scan of this run.

### 5.3 Labels (pillar 1)

**[Exists]** (`StatusLine`, `Scope.swift:97`; texts `Sources/FilApp/StatusText.swift`) The status line under the toolbar
always says what the numbers are. Times follow chapter 03 §9 rule 2: `HH:mm`
when today, `d MMM HH:mm` otherwise, from `scanStart` of the shown tree; month names localized, 24-hour in every
language (`LastKnownTime`).

| State | Status line (English source) |
|---|---|
| Load succeeded, update running | `Results from 12:05 · updating…` |
| Update failed, full scan running | `Results from 12:05 · scanning again: <reason> · 1,234,567 files · 412 GB so far` |
| No snapshot, full scan running | `Scanning… 1,234,567 files · 48,210 folders · 412 GB so far` |
| Full scan failed after a last-known view | `Results from 12:05 · could not scan again: <message>` |
| Full scan failed, nothing to show | `Could not scan: <message>` |
| Stopped, with a last-known view | `Results from 12:05 · stopped` |
| Stopped, nothing to show | `Scan stopped` |
| Current, from an update | `412 GB on disk · 1,234,567 files · updated from snapshot, 12 changes · 0.8 s` |
| Current, unchanged | `412 GB on disk · 1,234,567 files · up to date from snapshot · 0.3 s` |
| Current, full scan | `412 GB on disk · 1,234,567 files · full scan · 7.4 s` |
| After a removal, update running | `Results from 12:05 · updating after cleanup…` (section 9.5) |

- "on disk" is `cloneaware` of the root; with the size toggle on Allocated it is `alloc` and reads "allocated".
  Clone-shared bytes, when non-zero, get a second line as in `fil scan`: "X shared by clones, counted once".
- While a label is shown, the map draws normally but a strip across its top repeats the label, so a screenshot of
  the map alone never shows last-known sizes as current. Move to Trash and Clean are disabled while a label is
  shown (they need the current tree for the identity checks of sections 8 and 9); their help text says what to wait for
  (section 9.7).

### 5.4 While a run goes

**[Exists]** (F-061, F-063) Every run can be stopped: the Stop button of the status bar and Cmd-. (chapter 10 §2). The scope
menu, Refresh and Rescan are disabled while one goes (chapter 10 D21) and while a removal waits for its confirmation
(`AppModel.canScan`). A quit ends the process.

## 6. Window

**[Exists]** (F-053, F-055; `FilApp.swift`, `ContentView.swift`) One `Window` scene titled "Fil", minimum 960 × 600 points;
closing it quits the app (`applicationShouldTerminateAfterLastWindowClosed` through an `NSApplicationDelegateAdaptor`). From
top to bottom:

1. **Toolbar:** scope menu (label: the scope title); the tabs, a segmented control in the middle: Disk Map and Cleanup,
   which shows its total once known ("Cleanup · 18.2 GB"); Refresh; Rescan; the size-mode picker "On Disk / Allocated"
   (default On Disk, kept in `UserDefaults` key `sizeMode`); the light-mode toggle (section 11).
2. **Status bar** (section 5.3), with a progress indicator and Stop while anything runs, and free space, the Trash size and
   Empty Trash at the right (chapter 10 §3–§6).
3. **Banners**, at most two, each dismissible for the session: Full Disk Access (section 10); unreadable folders
   ("12 folders could not be read; sizes below them are missing", a disclosure lists them with the CLI's
   classification texts: owned by another user, no permission, could not be read completely).
4. The content of the chosen tab.

Menus: File (Refresh ⌘R, Rescan ⇧⌘R), View (Disk Map ⌘1, Cleanup ⌘2, On Disk / Allocated, Enclosing Folder ⌘↑),
Help (Fil Help opens the README on GitHub; Sponsor Fil… opens `https://github.com/sponsors/productdevbook`) and the standard
ones. About is the standard panel: the version from `CFBundleShortVersionString` and the copyright line with "GPL-3.0"
(section 13.2).

## 7. Disk Map

### 7.1 Tree as `MapSource`

**[Exists]** `MapSource` (`Sources/MapCore/MapLayout.swift:6-22`) needs `children(of:)`, `totalAlloc`,
`ownAlloc`, `totalCloneAware`, `ownCloneAware`, `name`, `parent`, `safety`; `DiskTree` has the numbers but no
public child index.

**[Exists]** (F-053, `TreeView.swift:10`) `TreeView: MapSource` in AppCore. The child index is built once per `TreeView`
from the node copy: one pass counts live children per parent, a prefix sum gives offsets, a second pass fills one
`[Int32]`; `children(of:)` returns a slice of it. Dead nodes (`DirNode.isDead`) are left out. Cost O(folders), two
`Int32` per folder. `safety(of:)` reads a `[Int32: Safety]` filled from the cleanup candidates whose `path` is a node of
this tree (`colouring`, `:87`), and `ruleId(covering:)` gives the rule for the hover bar. No ScanCore change is needed:
everything comes from public `DiskTree` members (`nodes`, `rootPath`, `scanStart`, `fullScanStart`, `aliases`,
`node(at:)`).

### 7.2 Layout and drawing

- **[Exists]** `MapLayouter.build(view, node: shown, size: canvasSize, mode: sizeMode)` (chapter 06 §6), default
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
| a folder moved to the Trash since this view was made (section 9.5) | hatched grey, label "Moved to Trash" |

  Colours come from the asset-free palette in code, with light and dark appearance variants; safety colours
  always carry a text equivalent (hover bar and list), never colour alone.
- Labels: a depth-0 folder's name in its 16-point header strip (`MapLayouter.headerHeight`) with `sizeText`
  right-aligned when it fits; a tile that is not expanded gets its name from 40 × 14 points on and, on a second line,
  `sizeText` when the tile is at least 44 × 30 points. `.files` reads "Files" and `.rest(count:)` reads "N smaller
  items" (MapCore leaves their text empty for the UI to localize, `MapLayout.swift`, `MapTile.name`).
- Selection: a 2-point outline in the accent colour; hover: a 1-point white outline.

### 7.3 Interaction

**[Exists]** (`DiskMapView.swift`, `FolderActions.swift`)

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

**[Exists]** (`HoverBar`, `DiskMapView.swift:143`) A bar along the bottom edge of the map (not a floating tooltip, so it
never hides the tile under the pointer): path shown with `~` for the home folder, or "N smaller items" for `.rest`; size
in the current mode; share of the shown folder (`12 %`); file count (`totalFiles` for a folder, `ownFiles` of the owner
for `.files`); for a tile with a safety colour, the rule title and safety of the candidate it is or lies in ("Xcode
DerivedData · safe to clean"); for an unreadable or incomplete folder instead, "could not be read: size missing" or
"read in part: size too low".

### 7.5 List beside the map

**[Exists]** (`FolderList.swift`) An `HSplitView`: map left (minimum 420 points), list right (280–420 points). The list
shows the shown folder's live children sorted by the current size mode, largest first, then a "Files in this folder" row
(own size) when non-zero. Each row: folder icon tinted by safety, name, a share bar, size, and the safety text when the
folder is a candidate. The list uses `contextMenu(forSelectionType:menu:primaryAction:)`: the menu is the map's, the
primary action (double-click, Return) zooms in. List and map share one selection.

## 8. Move to Trash from the map

### 8.1 How it moves

**[Exists]** (F-054) A folder picked on the map or in the list becomes a `Candidate` and goes through
`Cleanup.executeReporting` (chapter 04 §7), the same path as the Cleanup tab, so it gets the
whole Trash re-check of chapter 04 §7.2 (ancestors opened with `O_NOFOLLOW`, identity compared, the item in the
Trash checked after the move) and never `removeItem`:

```swift
Candidate(id: "map:<path relative to home>", ruleId: "map", path: path, bytes: tile bytes,
          safety: .review, removal: .trash, fileID: FileID(dev: tree.rootDev, ino: node.fileID))
```

- `home` is `realpath(NSHomeDirectory())`. The engine refuses anything not strictly inside it or on another device
  (`pathChanged`); the guard of section 8.2 refuses those earlier, with a reason.
- `DirNode.fileID == 0` (identity unknown: mount points, firmlink sources, folders rescanned in full,
  chapter 01 §5.1): the item is refused with "Fil does not know
  this folder's identity; Refresh and try again" rather than moved unchecked.
- CleanCore needs nothing for this: `Candidate` has a public initializer and the engine takes any list.
  Map candidates are never mixed into the Cleanup tab's list.

### 8.2 Protected folders

**[Exists]** (F-054; `TrashGuard.check`, `Sources/AppCore/TrashGuard.swift:50`) It returns nil (allowed) or a refusal with
its reason. Paths are
compared after `realpath` of `home`, component by component (`/Users/code/Library2` is not inside
`/Users/code/Library`). Refused:

1. Anything not strictly inside the home folder. This covers `/`, `/System`, `/Library`, `/Applications`,
   `/Users`, `/private`, `/usr`, `/bin`, `/sbin`, `/etc`, `/var`, `/tmp`, `/opt`, `/cores`, `/Volumes` and every
   other volume, and every folder below them. Reason: "Fil moves items to the Trash only inside your home folder.
   Use Finder for other places."
2. The home folder itself.
3. These folders of the home folder (exact paths, not their contents): `~/Applications`, `~/Desktop`,
   `~/Documents`, `~/Downloads`, `~/Library`, `~/Movies`, `~/Music`, `~/Pictures`, `~/Public`, `~/.Trash`.
4. Every direct child of `~/Library` (e.g. `~/Library/Application Support`, `~/Library/Caches`, `~/Library/Mail`).
   Folders below them are allowed, except those of rule 5.
5. The roots of cloud-synced data, `~/Library/CloudStorage` and `~/Library/Mobile Documents`, with their immediate children
   (one provider or app each), and the folders `~/Library/Containers` and `~/Library/Group Containers` themselves. Reason:
   "This folder syncs to the cloud or holds app data; moving it to the Trash can also delete it from the cloud and your
   other devices, or break apps."
6. Anything inside `~/.Trash`. Reason: "This is already in the Trash. Empty the Trash in Finder to free the space."
7. The scan root and every folder on the breadcrumb (the shown folder and its ancestors). Reason: "Go up a level to move the
   folder you are in."
8. A folder whose identity is unknown (section 8.1).

Reason for 2–4: "This is a system or user folder that macOS and apps expect to exist." The menu item stays visible but
disabled, with the reason as its help text; the ⌘⌫ shortcut shows the reason in an alert. A multiple selection with one
refused item refuses the whole action and names that item.

### 8.3 Confirmation and after

**[Exists]** (`ConfirmSheet`, `RemovalSheet.swift:6`)

- Selected folders nested inside another selected folder are dropped first (counted and moved once).
- Sheet: "Move 3 folders to the Trash?", one row per folder (`~` path, size in the current mode), the total, and
  "The space comes back when you empty the Trash. You can put them back until then." Buttons: Cancel (default,
  Escape) and Move to Trash. No permanent option exists (pillar 2).
- The outcomes are shown as in section 9.4; then the update of section 9.5 runs.

## 9. Cleanup tab

### 9.1 Candidates

- **[Exists]** `Cleanup.scan(home:tree:tools:)` (`Sources/CleanCore/Engine.swift:100`) runs every rule against a tree whose root is the
  home folder (`RuleContext(home: tree.rootPath, ...)`); `Cleanup.startToolQueries(home:)`
  starts the tool queries (simctl, docker, cache locations) concurrently.
- **[Exists]** (F-054) The app starts the tool queries at launch, before the home snapshot is loaded, as the CLI does
  (chapter 04 §5.3). The home session runs `Cleanup.scan` after every current result (section 5.1 step 5), with the
  same strict tree the map shows, and publishes `candidates` and `skippedCommands` to the model;
  `CleanupSelection.update(candidates:)` keeps the user's choices (chapter 04 §8.2). Tool queries start again on
  Refresh and after a removal.
- In the Macintosh HD and folder scopes the map's tree is not rooted at home, so the Cleanup tab uses a second
  `ScanSession` for the home folder, opened (load, update or scan, section 5.1) the first time the Cleanup tab is
  shown in that scope. Its candidates colour the map wherever their paths are nodes of the shown tree. Decision D3.
- The candidate list is empty and says "Scanning…" until the first current home tree exists; never computed from a
  last-known tree.

### 9.2 List

**[Exists]** (`CleanupList.swift`, `CleanupView.swift`)

- Sections by safety, in `Safety` order: "Safe to clean", "Review first", "Careful: your data". Within a section,
  groups by rule in `Rules.all` order: rule title, total, item count, the rule's explanation as help text, and a
  group checkbox driven by `CleanupSelection.state(of:)` / `toggleGroup(_:)` (careful items are never checked in
  bulk).
- Row: checkbox (`set(_:to:confirmed:)`), `~` path, size, the note (`CandidateNote`, localized per case), and how it
  goes: "Trash" or "Command: `xcrun simctl delete unavailable` (permanent)". Checking a careful row that returns
  `needsConfirmation` shows an alert naming the item and why it is careful; only "Select" calls again with
  `confirmed: true`.
- Rule packs (F-087): the group header is the pack's name with its maintainers and summary under it; a row shows the entry
  title and kind, and the entry's description as hover help (chapter 11 §10).
- (F-083) Project groups of `project-artifacts`: one collapsed row `<label> · <Kind> · <n> folders` with
  a tri-state checkbox over its members, expandable to the member rows; built from `CleanupGroup.rows` (chapter 04
  §12.12). Confirmation and progress show the group as one line with "Moved <k> of <n> folders".
- Info-only candidates (the `trash` rule) show without a checkbox, with "Empty the Trash in Finder to free this."
- Skipped tool commands (`skippedCommands`) are listed under the list as "Not checked: <line>".
- Context menu on a row: Reveal in Finder (trash candidates), Show in Disk Map (switches tab and zooms to the
  node's parent with the node selected, when it is in the shown tree).
- Bottom bar: "4 items selected · 12.4 GB" (`CleanupSelection.totalBytes(in:)`) and Clean….

### 9.3 Confirmation sheet (pillar 2)

**[Exists]** (F-054) `RemovalPlan(selected:)` (`RemovalPlan.swift`) in AppCore splits the selection, in list order:

- **Move to the Trash**: every `.trash` item: `~` path and size; footer "The space comes back when you empty the
  Trash."
- **Removed by the tool's own command (permanent)**: every `.command(argv)` item: its path or key, size, and the
  command as one line (argv joined by spaces, as `fil clean`'s dry run prints it, chapter 05 §6.2); footer, in the
  warning colour: "These are removed permanently by the tool. They cannot be put back from the Trash."
- Total bytes of the plan (the same numbers `fil list` shows).

Buttons: Cancel (default) and Clean (destructive role). Nothing runs before Clean.

### 9.4 Running

**[Exists]** (`AppModel.confirmRemoval`, `AppModel.swift:886`; `RunSheet`, `RemovalSheet.swift`)

- `Cleanup.executeReporting(plan.items, home:onResult:)` in a `Task`; never anything else.
  The sheet turns into a progress list (one row per item, "Waiting…" until its outcome arrives, "Not touched" when the run
  ended before it) with a Stop button that cancels
  the task: the running command is stopped (chapter 04 §7.3) and `stoppedEarly` is reported as "Stopped; the
  remaining items were not touched."
- Outcome texts (localized, from the typed cases): `trashed` "Moved to the Trash"; `commandRan` "Removed by <tool>";
  `commandShared` "Removed with the item above"; `nothingToDo` none; `failed(.pathChanged)` "Skipped: the folder changed
  since the scan" (or "the file"); `failed(.movedOtherItem(url))` "A different item was moved to the Trash at <path>;
  put it back" with a Reveal button; `failed(.movedUnverified)` "Moved to the Trash, but macOS did not say where; check
  the Trash"; `failed(.timedOut(seconds:))` "Stopped after <n> s"; `failed(.commandFailed(tool:reason:))` "<tool>
  failed: <reason>"; `failed(.interrupted)` "Interrupted; the command was stopped"; for duplicates `keptCopyChanged`,
  `sharesData`, `mixedRun` and `duplicatesBusy`, each with a sentence of its own; `failed(.system(text))` the system's
  text.
- When the run has ended the sheet sums up what moved and what was removed for good, and offers Empty Trash… (chapter 10
  §4.4).

### 9.5 After a removal: the tree catches up

**[Exists]** (F-054, F-105; `finishRemoval`, `AppModel.swift:919`) Whatever was removed (from this tab, the map or the
duplicates section):

1. The model marks the path of every item whose outcome is `trashed`: the map draws the folder hatched "Moved to Trash"
   and the list greys it out. An item a command removed is not marked: a tool may keep the folder and only empty it, and
   the update shows what is left. The status line shows the last-known label "updating after cleanup…" (section 5.3). It
   is never drawn as present.
2. The session runs `Incremental.update` on the tree (the moves are FSEvents like any other), then section 5.1 step
   3 or 4 as usual. A moved folder now appears under `~/.Trash` (the space is not free until the Trash is emptied;
   the map shows exactly that).
3. The home session reruns `Cleanup.scan`; `CleanupSelection.update(candidates:)` drops what is gone. When the map's
   session is not the home session, both are updated.

### 9.6 Duplicate files

**[Exists]** (F-105; `AppModel.swift:968-1077`, `DuplicateFiles.swift`, `DuplicatesView.swift`; engine F-080, chapter 04
§12.10; decision D60) The last section of the Cleanup list. It shows once the home folder has a cleanup list, also an
empty one, and starts only by its button.

- **AppCore.** `DuplicatesPhase` is `idle`, `comparing`, `ready` or `stopped`. `AppModel` holds `duplicateGroups`
  (`DuplicateSet`: the files of a group that are still there), `duplicatesSkipped`, `duplicateProgress` (read ten times a
  second) and `duplicateChoice: Set<String>`. `ScanSession.duplicatePlan(listed:)` picks the files, because the session owns
  the tree. `DuplicateFinder` is the seam for tests; `SystemDuplicateFinder` runs `Duplicates.compare`, which blocks, on a
  dispatch queue of its own, never on the cooperative pool.
- The run is a job like a scan: Stop (Cmd-.) works, Refresh, the scope menu and removals are off, and the Trash is not
  measured meanwhile. Light mode passes `light: true`. The button is off while anything runs, on last-known numbers and
  while Finder empties the Trash.
- **States.** Idle: "Find files of 50 MB or more with the same content." and the button "Find Duplicates". Comparing: a
  bar and "Comparing 12 of 29 files" ("Comparing…" while the files are picked). Ready: one `DisclosureGroup` per group,
  "<name of the kept file> · 3 copies · 700 MB each", with one row per file: a checkbox, the path and what moving it
  frees; the kept file reads "Kept"; a file with `stays` has no checkbox and shows the reason. Then "Not compared: 2
  files (changed, unreadable or only in the cloud)" when there are any. No groups: "No duplicate files of 50 MB or
  more." Stopped: "The comparison was stopped." and the button again; a Stop that comes after the last read still gives
  no result.
- Context menu: Reveal in Finder, and Show in Disk Map, which shows the file's folder (the map has folders only).
- Nothing is preselected. The checkbox of the last unchecked file of a group is disabled, so one copy always stays.
- "2 copies selected · 1.4 GB" and its own button "Move to Trash…"; never mixed with "Clean…", so a folder that holds a kept
  copy cannot go in the same run. The confirmation is titled "Move N copies to the Trash?" and shows under each file
  "Stays: <kept path>". The removal is section 9.4, with the re-check of chapter 04 §12.10.5.
- A new scan or update drops the results, except the update after the section's own removal (`updateDuplicates`). Then
  moved files leave their group, and so do files that turned out to have changed, the kept one included; a file that was
  not touched because of a system error or another run stays. A group with one file left disappears. When every file left
  in a group was checked, the group is unchecked.
- Not shown: the other paths (hard links, clones) of a file; `fil dupes --json` has them (`alsoAt`).

### 9.7 What keeps numbers and actions together

**[Exists]** (F-105)

- **A run and a confirmation never overlap.** `canScan` is off while a removal request is open, so Refresh, Rescan, the
  scope menu and Find Duplicates do nothing under the sheet. `confirmRemoval` still checks: when a run started or the
  numbers are last-known, nothing is removed and the notice says why.
- **Nothing is cleaned on old numbers.** Clean and Move to Trash are off while a last-known label shows. When the update
  after a removal is stopped or fails, the Cleanup tab is emptied in **every** scope and shows Try Again (`retryCleanup`);
  no new home scan starts by itself, because the user has just pressed Stop. A removal also discards the answers of the
  tool queries.
- **The notice names what is in the way** (`AppModel.busyNotice`, `AppModel.swift:837`; it is also the hover help of the
  disabled buttons), in this order:

| `TrashNotice` | When |
|---|---|
| `waitForEmptying` | Finder empties the Trash (chapter 10 §11) |
| `waitForCompare`, `waitForCompareStop` | duplicates are compared, or that is stopping |
| `waitForStop` | a scan or update is stopping |
| `waitForScan` | a scan or update runs, or the numbers are last-known |

- **Fil's own sentences are translated**: `Cleanup.Failure` and `ScanReason` are typed and have `en` and `tr` strings. The
  descriptions of `UpdateFailure` and `LoadFailure` stay English (D7).
- Known gap: choosing the Cleanup tab (⌘2) under an open confirmation in another scope can still start the home scan; the
  confirmation is then refused with the notice.

## 10. Full Disk Access

- **[Exists]** `FullDiskAccess.probe(home:)` (`Sources/ScanCore/Access.swift:77`) opens the user TCC database
  (`~/Library/Application Support/com.apple.TCC/TCC.db`) and then `~/Library/Safari`; `EPERM`/`EACCES` mean denied,
  success means granted, `ENOENT` on both is unknown. `fil doctor` uses it too (chapter 05 §4.3); for the app
  the responsible process is Fil.app itself, so the answer is about Fil.app.
- **[Exists]** (F-055, `Banners.swift`) Banner when the probe says `denied`: "Fil cannot read some folders, such as Mail
  and other apps' data, so sizes are too low. Give Fil Full Disk Access in System Settings." Button "Open System
  Settings" opens `FullDiskAccess.settingsURL` with `NSWorkspace.open(_:)`; a second line: "After turning it on, quit
  and reopen Fil." `unknown` shows no banner. The probe runs at launch and whenever the app becomes active
  (`NSApplication.didBecomeActiveNotification`, `NSApplicationDidBecomeActiveNotification` in `NSApplication.h`); the
  banner disappears when it says `granted`.
- The unreadable-folder banner (section 6) uses `Permissions.unreadable(in:)` on the current tree (computed on the
  session), and adds "Full Disk Access lifts this" only when an item is `privacyProtected`, as the CLI does.
- Info.plist carries the folder usage descriptions (section 13.2), so the first scan of Home without Full Disk Access
  asks for Desktop, Documents and Downloads with a reason instead of failing silently.

## 11. Light mode

**[Exists]** (F-055) A toolbar toggle "Light Mode" (help: "Scan slower in the background so other apps stay fast"),
default off, kept in `UserDefaults` key `lightMode`. While a scan or update runs with it on:

- `ScanOptions.workerQoS = .background` (section 2.2) for the scan and update workers.
- `IOPolicy` (`IOPolicy.swift`) in AppCore saves `getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS)`, sets
  `setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)` before the scan and restores the saved
  policy after it, also on failure. Process scope because a request's policy is "the lowest priority policy of the
  current thread and the current process" (`setiopolicy_np(3)`), so it reaches the scan workers and the update's
  `concurrentPerform` workers alike. The policy is never left set outside a scan: a removal command started later
  would inherit it ("the I/O policy of a newly created process is inherited from its parent process").
- The status line adds "· light mode". Sizes are the same; only time changes.

## 12. Strings and localization

- **[Exists]** (F-055) Every user-visible string of FilApp is an English source key in
  `Sources/FilApp/Resources/Localizable.xcstrings`, with a Turkish (`tr`) translation for each, plural variations where
  a count is shown ("%lld folders"; a line with two counts has a substitution per count). SwiftPM compiles the catalog
  into `Fil_FilApp.bundle/Contents/Resources/ {en,tr}.lproj/Localizable.{strings,stringsdict}` (checked with a test
  package on macOS 27).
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

**[Exists]** (F-056)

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

**[Exists]** Template `packaging/app/Info.plist.in`, rendered by `scripts/build-app.sh`; `plutil -lint` must pass.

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
| `NSAppleEventsUsageDescription` | why Fil asks Finder to empty the Trash (chapter 10 §5.4) |
| `NSHighResolutionCapable` | true |

`packaging/app/Fil.entitlements` holds `com.apple.security.automation.apple-events`, the only entitlement (F-065): Empty
Trash sends one Apple Event to Finder. The app is not sandboxed and uses nothing else the hardened runtime restricts (no
JIT, no unsigned libraries, no camera or microphone).

### 13.3 Icon

**[Exists]** The `.icns` is produced at build time from `branding/fil-icon.svg` with tools on a stock Mac; nothing
generated is committed:

1. `sips -s format png branding/fil-icon.svg --out "$TMP/icon_1024.png"` (the SVG's `viewBox` is 1024 × 1024, so
   the PNG is 1024 × 1024 with alpha; `sips --formats` lists `public.svg-image` on macOS 27).
2. For each size `s` in 16, 32, 128, 256, 512: `sips -z s s` into `Fil.iconset/icon_<s>x<s>.png` and
   `sips -z 2s 2s` into `Fil.iconset/icon_<s>x<s>@2x.png`.
3. `iconutil -c icns -o Fil.app/Contents/Resources/Fil.icns Fil.iconset`.

The script checks that step 1 gave `pixelWidth: 1024` and `hasAlpha: yes` (`sips -g`) and fails otherwise, so a
broken or missing render never ships a blank icon.

### 13.4 Version

The version is `let version = "X.Y.Z"` in `Sources/fil/main.swift` **[Exists]**, read with
`sed -n 's/^let version = "\(.*\)"$/\1/p'` as `release.yml` does. `build-app.sh` writes it into both version keys
and checks `Contents/Helpers/fil --version` prints `fil X.Y.Z`. The app reads its own version from
`Bundle.main` (`CFBundleShortVersionString`) for About; nothing else stores it.

### 13.5 `scripts/build-app.sh`

**[Exists]** (F-056) zsh, `set -euo pipefail`, quoted expansions (chapter 07 §11.1). Usage
`scripts/build-app.sh [--cli PATH] [--identity ID] [--out DIR]` (without `--identity` it reads `FIL_SIGN_IDENTITY`):

1. `swift build -c release --arch arm64 --product FilApp`; without `--cli` also `--product fil`.
2. Assemble section 13.1 in `--out` (default `dist/`), `rm -rf` of the old `Fil.app` first: executable, resource
   bundle, Info.plist (13.2), icon (13.3), `InfoPlist.strings`, completions written by the CLI itself
   (`fil completion zsh|bash|fish`), `man/fil.1`.
3. Sign inside out, never `--deep`: the CLI (unless `--cli` gave an already signed one) with
   `--identifier com.productdevbook.fil.cli`, then the app bundle; with `--identity` both use
   `--force --options runtime --timestamp --sign <ID>`, without it ad-hoc (`--sign -`) for local use.
4. `codesign --verify --strict --verbose=2 Fil.app`; `plutil -lint Fil.app/Contents/Info.plist`; the version checks
   of 13.4.

## 14. Release and cask

**[Exists]** (F-056, F-057, F-106) [Chapter 07](07-build-and-release.md) is the authority; this section says what the
app asks of it and why.

### 14.1 `scripts/release.sh`

- The CLI is built and signed once, with `--identifier com.productdevbook.fil.cli`. `build-app.sh --cli` puts that same file
  into the app, so the tarball and the app hold a byte-identical `fil`.
- One notarization, of the app: the ticket lists every signed code in the archive, `Contents/Helpers/fil` included, so it
  covers the tarball's `fil` too. The app is stapled; a bare Mach-O cannot be, so Gatekeeper is asked until it knows the CLI
  (chapter 07 §6).
- Archives, each with its `.sha256`: `fil-X.Y.Z-arm64.tar.gz` (`fil`, `completions`, `man`) and `Fil-X.Y.Z-arm64.zip`,
  zipped after stapling so the ticket is inside.

### 14.2 `.github/workflows/release.yml`

Four assets are published; the cask's `sha256` is the zip's. A recovery run refuses a version below 0.4.0, because releases
before it have no app. The install smoke test checks the version, that `fil` links into `Fil.app/Contents/Helpers`, the
signature, Gatekeeper and the staple, and that uninstalling removes the app (chapter 07 §7).

### 14.3 Cask template `packaging/homebrew/fil.rb.in`

- `app "Fil.app"`, `binary "#{appdir}/Fil.app/Contents/Helpers/fil"`, then the man page and the bash, zsh and fish
  completions from `Contents/Resources`, in the order `brew style` asks for. `binary "#{appdir}/..."` is the documented
  form for a tool inside an app: a relocated artifact's source is `staged_path.join(source)`, so an absolute path is
  taken as is.
- `depends_on macos: :golden_gate` is macOS 27.
- `zap` trashes `~/Library/Caches/com.vucod.Fil/snapshots`, `~/Library/Preferences/com.productdevbook.fil.plist` and
  `~/Library/Saved Application State/com.productdevbook.fil.savedState`.
- `brew install --cask productdevbook/tap/fil` thus installs `/Applications/Fil.app` and links `fil`, its completions
  and its man page; `brew upgrade` from 0.3.x replaces the bare binary with the link.

### 14.4 CI

`ci.yml` runs `scripts/build-app.sh` after the tests (ad hoc, no secrets), then checks the signature and the icon. It
proves on every push that the bundle assembles, the icon renders on the runner and Info.plist is valid.

## 15. README and sponsorship

**[Exists]** (F-058) README.md has an "App" section before "Usage" (scopes, Disk Map, Cleanup, Trash only, Full Disk
Access for Fil.app and not the terminal, light mode, languages), says that the cask installs Fil.app and the `fil`
command, and names the sponsor page; `.github/FUNDING.yml` gives the repository its Sponsor button. A comment holds the
place of the screenshot `docs/images/fil-app.png` until the owner adds it (F-108).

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

### 16.2 `AppCoreTests` **[Exists]**

Fixtures from `TestSupport` (temporary trees; never the home folder, never the real Trash), snapshots in a temporary
`FIL_SNAPSHOT_DIR`; `ScanEngine` and `DuplicateFinder` are the seams for injected failures. Chapter 10 §7 lists the
tests of Stop, space and Empty Trash.

F-053 (`TreeViewTests`, `SessionTests`, `LabelTests`):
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

F-054 (`ModelTests`, `RemovalTests`, `CleanupTabTests`):
8. `TrashGuard`: a table of paths, each refused with the expected reason, for every rule of section 8.2 (including
   `~/Library2` allowed while `~/Library` is refused, a direct child of `~/Library` refused and its child allowed,
   `/Applications/X.app` refused); a folder two levels below home allowed; `fileID == 0` refused.
9. Map removal: a fixture folder trashed through the engine with a test `Trasher` that renames into the
   fixture's own trash folder; after the session's update the node is gone from the new `TreeView` and its bytes
   are under the trash folder. While the update runs, the model reports the node as removed.
10. `RemovalPlan`: trash and command items split in list order; command lines are argv joined by spaces; info-only
    items never in a plan; total equals `CleanupSelection.totalBytes(in:)`.
11. Nested selection: a folder and its child selected → one item, bytes counted once.

F-055 (`LightModeTests`, `CatalogTests`):
12. `IOPolicy`: inside `begin`/`end`, `getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS) == IOPOL_THROTTLE`;
    after `end`, and after an error thrown between them, it equals the value before.
13. String Catalog: `Sources/FilApp/Resources/Localizable.xcstrings` (found from `#filePath`, as
    `ReadmeParityTests` finds README) parses as JSON; every key has a `tr` localization whose units are all in state
    `translated`; every built-in rule id has `rule.<id>.title` and `rule.<id>.explanation`.

F-083, F-087 (`ProjectRowTests`, `PackGroupTests`): project groups and rule packs as rows (04 §11, 11 §11).

F-105 (`DuplicateFilesTests`, `RunAndRemovalTests`): the section's states, Stop, light mode, the last copy, what leaves
a group after a removal; outcomes as they arrive, no run under a confirmation and no removal under a run, nothing
cleaned on last-known numbers, a stopped or failed update after a removal.

### 16.3 Library tests

- **[Exists]** `Tests/ScanCoreTests/AccessTests.swift`: folder classification and the probe. The warning-line and
  responsible-app tests are in `Tests/FilTests/PermissionsTests.swift`.
- **[Exists]** A fixture scanned with `workerQoS = .background` gives the same sizes and counts as the default.

### 16.4 Checked by hand (no UI tests)

The app has no UI test target (an XCTest UI runner needs an Xcode project). F-053, F-054, F-055 and F-105 each list the
interactions to check by hand on a built `dist/Fil.app`; the orchestrator runs them before closing. Open: the checks of
F-105 and those with the real Finder (F-108).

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
  Finder. This reuses the engine's home and device checks unchanged, and the Trash it moves to is always on
  the home volume.
- **D6** (replaced by chapter 10 D13–D15 and D21 before the first release) No cancellation of a running scan.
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

The app was first released in v0.7.0 (2026-12-16) with everything of M8 to M11; v0.4.0 to v0.6.0 were never tagged.

- **F-053, F-055**: the tabs are in the toolbar, not below the banners, so the map keeps its height. About is the standard
  panel; its licence line is `NSHumanReadableCopyright`.
- **F-054**: `TrashGuard` also refuses the cloud-sync roots, their immediate children and the two container folders (section
  8.2, rule 5): the plan allowed everything two levels below `~/Library`, but trashing `~/Library/CloudStorage/<provider>`
  deletes from the cloud.
- **F-055**: launch arguments `-FilHome`, `-FilTab` and `-FilFullDiskAccess` (`LaunchArguments`, `Scope.swift:63`) open
  the app on a fixture, for screenshots and hand checks. They are read from the command line only, never from stored
  preferences.
- **F-056, F-057**: the cask lists the man page before the completions because `brew style` asks for that order.
- **F-105** (commits 9a7c5fc, d3fcb61, cc27e97, 30918a6, 8507dd7, 00813de): sections 9.6 and 9.7. Differences from the
  plan: an item a command removed is not hatched (9.5); `busyNotice` has five texts where the plan had one; Find
  Duplicates needs the finished cleanup list, because files below a listed folder are left out; Show in Disk Map shows
  the file's folder. The window itself was not checked by hand; `AppCoreTests` cover the logic.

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
