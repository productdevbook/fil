# 10. Space back (M9)

Milestone M9 lets the user stop a scan that runs too long, see how much space is free and how much sits in the
Trash, and empty the Trash from the app, so that the space Fil helped find comes back and the user sees it come back.
First released in v0.7.0; changed by M12 (section 11). Items F-061…F-068 ([backlog.md](backlog.md#m9--space-back)).

Status tags: **[Exists]** is in the code today (file reference given), **[Change]** changes something that exists
(reason and issue given), **[New]** does not exist yet; none is open as of M12. The engine rules this milestone added
live in the chapters that own them: cancellation of a full scan in [01 §4.5](01-scan-engine.md#45-cancellation), of an
update in [03 §7.3](03-incremental-and-snapshots.md#73-cancelled-updates), the CLI's Ctrl-C and exit status 130 in [05
§1.5 and §7](05-cli.md#15-interrupt-ctrl-c). This chapter holds the app's side, the reasons and the decisions.

## 1. Why

The owner used a prototype that removed files permanently and reported two problems: "deletion is very slow" and
"some empty folders were not deleted". Measured on the owner's Mac (macOS 27, APFS, warm cache), one folder of
200,000 files, 781 MB:

| Method | Time |
|---|---|
| Move to Trash (`FileManager.trashItem`, one rename) | 0.03 s |
| `rm -rf` | 6.6 s |
| `removefile(3)` | 7.3 s |
| `FileManager.removeItem` | 7.6 s |
| `removefile` per subfolder, in parallel | 9.7 s |

- Removing files for good costs one `unlink` per file, and APFS sets the pace: the fastest tool (`rm -rf`) is the
  floor, and parallel removal is slower, not faster (the work serialises in the file system). No app can make it
  faster.
- Fil's path is already the fast one: one rename into the Trash per folder (chapter 04 §7.2), all or nothing, so
  no folder is ever left half-removed. The prototype's leftover empty folders cannot happen.
- What the owner actually wants is the disk space back, quickly, and to see it. On APFS, moving to the Trash frees
  nothing: the blocks are freed when the Trash is emptied. So the app has to say so, show the Trash, and offer to
  empty it, without Fil itself removing anything for good.

Hence M9 has three parts: stop a running scan (section 2, the owner's other complaint: a whole-disk scan could not be
stopped), free space and the Trash in the status bar (sections 3–4), and emptying the Trash through Finder
(section 5).

## 2. Stopping a scan or an update

### 2.1 Before M9

Nothing in ScanCore could stop a scan or an update: a whole-disk scan (`/`, about a minute) ended only by quitting the app,
and Ctrl-C in the CLI killed the process with the spinner line left on the terminal.

### 2.2 Engine

**[Exists]** (F-061) Cooperative cancellation: a `CancelToken` the caller passes in, checked by the engine between
directories and while it waits for FSEvents. Nothing is interrupted in the middle of a directory read and no thread
is killed. Full contract: chapter 01 §4.5 (scan, workers, threading) and chapter 03 §7.3 (update). In short:

- `Scanner.scan(_:options:progress:cancel:)` throws `CancellationError` when stopped.
- `Incremental.update(_:options:cancel:)` returns `.failure(.cancelled)`. Unlike every other `UpdateFailure`, it is
  not followed by a full scan.
- The outcome is all or nothing: either the call ends as if no token was passed (a complete, correct result) or it
  ends cancelled and its partial tree is unusable. A partial tree is never returned, saved or shown.
- A cancelled update leaves the tree partly changed, exactly like any `UpdateFailure` (chapter 03 §9 rule 1): the
  caller drops it. The snapshot file is not touched, so the next open starts from it again.

### 2.3 Command line

**[Exists]** (F-062, F-104) Ctrl-C during the scan phase of `scan`, `list`, `clean`, `dupes` and `rules test` cancels
the token; the command clears its progress line, prints `fil: interrupted; no snapshot was saved` on stderr, prints
nothing on stdout and exits 130. A second Ctrl-C ends the process at once. The comparison of `dupes` and the removals of
`clean --yes` and `dupes --yes` exit 130 too, each with its own text: chapter 05 §1.5 and §7. Decision D15.

### 2.4 App: Stop

**[Exists]** (F-063)

- **Button.** While a scan or update runs in any session (the shown scope's, or the home session the Cleanup tab opened,
  09 §9.1), or duplicate files are compared (09 §9.6), the status bar shows a Stop button right of the status text
  (`StopButton`, `Sources/FilApp/ContentView.swift`), with help "Stop the scan. Nothing is saved; the last results stay,
  marked." Shortcut ⌘. (Command-period, the macOS convention for stopping). After a click the button reads "Stopping…"
  and is disabled until the run ends. Stop is not shown during a removal (its own sheet has Stop, 09 §9.4) or while only
  the cleanup rules run (`Cleanup.scan`, which is not cancellable).
- **Scope menu, Refresh, Rescan** stay disabled while a run is going (09 §5.4 unchanged): Stop is the one way out.
  Choosing another scope does not cancel implicitly. Decision D21.
- **What the user sees after Stop** (pillar 1):

| Before Stop | After Stop: map and list | Status line (English source) |
|---|---|---|
| First scan of a scope, nothing shown yet | Empty state: "The scan was stopped. Nothing was saved." with Scan Again (Refresh) and Choose Folder… | `Scan stopped` |
| Update of a loaded snapshot (`Results from 12:05 · updating…`) | The last-known view of the snapshot, labelled | `Results from 12:05 · stopped` |
| Full scan after a failed update, Rescan, or update after a removal | The view that was on screen, labelled | `Results from 12:05 · stopped` |

  The map's label strip repeats the status line (09 §5.3), Move to Trash and Clean stay disabled (they need a
  current tree), and the Cleanup tab, when the home session was stopped, shows its existing "no up-to-date scan"
  state with Try Again. Refresh brings everything back.
- **A Stop that comes too late** (after the engine's last check) does not take the result away: the run finishes, its result
  is current and shown as usual. That result is correct, so showing it breaks no rule. Nothing more is started after it,
  such as the home scan for the Cleanup tab in another scope. A stopped comparison never shows a result (09 §9.6).

### 2.5 App: threading contract

**[Exists]** `ScanSession` is an actor on its own `DispatchSerialQueue`; a scan or update blocks that queue for its
whole length (`Sources/AppCore/ScanSession.swift:74`, 09 §3.2). `AppModel.run` starts each job in a detached task
and reads progress on a 10 Hz timer. (F-063):

1. **One token per job.** `AppModel` makes a new `CancelToken` for every job it starts (an open, an update after a
   removal or after emptying the Trash, the home-session job of `refreshCleanup`, a comparison of files) and keeps the
   tokens of the jobs that run in `runningTokens` (`beginJob`, `endJob`, `AppModel.swift:519-530`). A token is used
   once; a job that starts after a Stop gets a fresh one, so Stop never affects a later Refresh.
2. **Stop never goes through the actor.** `AppModel.stop()` (`:512`, main actor) calls `cancel()` on each running token
   directly. It must not `await` the session: the session's queue is blocked inside the engine until the engine
   sees the token. `CancelToken` is `Sendable` and `cancel()` is safe from any thread (chapter 01 §4.5).
3. **The token travels with the call.** `ScanSession.open(forceFull:lightMode:progress:cancel:onChange:)` and
   `refreshAfterRemoval(lightMode:progress:cancel:onChange:)` take the token and hand it to every engine call of that
   job. The `ScanEngine` seam (`Sources/AppCore/Engine.swift:7`) has it in
   `update(_:options:cancel:)` and `scan(rootPath:options:progress:cancel:)`; `SystemEngine` passes it to ScanCore.
   `load`, `advance` and `save` take none (they are short and a save is atomic).
4. **Session rules.**
   - Before each engine call the session checks the token; when set, it does not start the call.
   - `update` returns `.failure(.cancelled)`: `current = nil` (the tree is dropped, chapter 03 §9 rule 1), publish the
     last-known copy made before the update with phase `.stopped`, return. No full scan, no save.
   - `scan` throws `CancellationError`: `current = nil`, publish the view that was on screen (labelled), or no view,
     with phase `.stopped`. No save.
   - `refreshAfterRemoval`: a cancelled update ends the job as above; it does not fall back to `open(forceFull:)`.
   - Light mode's I/O policy is restored on every path, the stopped one included (`IOPolicy.end`).
5. **Model state.** `SessionPhase.stopped` is not running. `finishJob` (`AppModel.swift:616`) treats it like a run without a current
   result: removed-folder marks are cleared, and the Cleanup tab goes to `.failed` when the home session was stopped or, in
   any scope, when the update followed a removal (09 §9.7). `StatusLine` has `.lastKnownStopped(time:)` and `.stopped`.
6. **Latency.** From the click to the session's publish of `.stopped`: one directory read per worker plus at most
   100 ms of FSEvents waiting (chapter 01 §4.5, 03 §7.3). Target under 1 s on a whole-disk scan; F-063 checks it by
   hand.

## 3. Free space

**[Exists]** (F-064)

- `VolumeSpace.available(at:)` (`Sources/AppCore/VolumeSpace.swift:15`): `URL(fileURLWithPath:).resourceValues(forKeys:
  [.volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey])`; `bytes` (Int64) and `volumeName`; nil
  when the call fails. One system call per refresh, never per file. `ForImportantUsage` counts space macOS can free
  by itself (purgeable caches, old local snapshots), the number Finder and System Settings show; decision D17.
- The status bar shows, right-aligned: `236 GB free` (`ByteCountFormatter`, `.file`, as every size in the app), help
  text "Available on Macintosh HD, including space macOS can free up by itself". The volume is the shown scope's
  root's volume.
- Refreshed: when a scan, update or stop ends; when a removal ends; while Finder empties the Trash, every 2 s, and
  when it is done (section 5); when the app becomes active. The value is only ever shown as "free now", never stored.

## 4. The Trash

### 4.1 Where it is

**[Exists]** (F-064) `TrashLocations.roots(home:scannedRoot:uid:volumeOf:)` (`Sources/AppCore/TrashLocations.swift:20`):

- `<home>/.Trash` always (the Trash of the home volume, where the engine moves items, chapter 04 §7.2).
- `<volume root>/.Trashes/<uid>` of the scanned root's volume, when that volume is not the home folder's (an
  external disk: Finder moves items there, not to `~/.Trash`). `volumeOf` maps a path to (volume root, device); the
  default reads `URLResourceKey.volumeURLKey` and `lstat`; tests pass their own.

### 4.2 How big it is

**[Exists]** (F-064) `TrashMeasure.measure(roots:)` (`Sources/AppCore/TrashMeasure.swift:47`), measured with ScanCore, never
with FileManager:

- For each root: `lstat`; missing → counts 0; otherwise `Scanner.scan(root, options: ScanOptions())` (strict hard
  links, default workers, no snapshot is loaded or saved). `TrashSize` sums the roots' `alloc`, `cloneaware` and
  file count, and records `complete`: false when a root could not be opened (`unreadable`) or any folder below was
  unreadable or incomplete.
- `~/.Trash` is privacy-protected: without Full Disk Access the root cannot be opened. Then the size is unknown,
  not 0.
- Runs in a detached task, off the main actor and off every session queue, at most one at a time (a request while
  one runs is remembered and run once after it). Never while a scan or update runs: it is requested when the run
  ends. Decision D18.
- The roots come from the model's injected `trashRoots` provider (default: section 4.1 with the real home), so tests
  measure fixture folders and never the real Trash.

### 4.3 What the status bar shows

**[Exists]** (F-064) After the free space: a Trash item with the Trash icon and the size in the current size mode
(`cloneaware` for On Disk, `alloc` for Allocated):

| `TrashSize` | Text | Help |
|---|---|---|
| complete, 0 bytes | `Trash empty` | |
| complete | `Trash 16.6 GB` | "Moved to the Trash but not yet freed. Empty the Trash to get this space back." |
| not complete, root opened | `Trash at least 16.6 GB` | "Some folders in the Trash could not be read." |
| root not opened | `Trash: size unknown` | "Fil needs Full Disk Access to see inside the Trash." |
| measuring, first time | `Trash …` | |

While a new measurement runs, the previous value stays (it is a number of the Trash as of a moment ago; the help
says "Measured at 12:07"). Next to it the Empty Trash… button (section 5).

### 4.4 After a removal: what moved

**[Exists]** (F-064) When the run is finished the run sheet (`RunSheet`, `Sources/FilApp/RemovalSheet.swift`) adds a
summary, from `RemovalRun.summary` (`AppModel.swift:77`; bytes are the candidates' `bytes`, the numbers the confirmation
showed):

- Items with outcome `trashed`: `Moved 12.4 GB to the Trash (3 items). The space comes back when the Trash is
  emptied.`
- Items with outcome `commandRan` or `commandShared`: `Removed 3.1 GB for good with the tools' own commands.`
  (freed at once, so the free space goes up now).
- Nothing removed: no summary.

The sheet then also offers Empty Trash… (section 5) when at least one item went to the Trash. The Trash measurement
and the free space are refreshed when the run ends, so the status bar shows the Trash growing by what moved.
Decision D19.

## 5. Empty Trash through Finder

### 5.1 The rule it keeps

CLAUDE.md and pillar 2: Fil never unlinks user data. Emptying the Trash is removal for good, so Fil does not do it:
it asks Finder to, with the same Apple Event as the AppleScript `tell application "Finder" to empty trash`
(event class `fndr`, id `empt`, no direct parameter; Finder's scripting dictionary,
`sdef /System/Library/CoreServices/Finder.app`, access group `com.apple.finder.trash`). Finder does the unlinking,
in its own process, with its own progress and its own handling of locked or busy items. Decision D16 (the
alternative and why it was not chosen are there).

### 5.2 Flow

**[Exists]** (F-066; `AppModel.swift:362-435`, `Sources/FilApp/EmptyTrash.swift`, `Sources/AppCore/TrashEmptier.swift`)

1. **Button** "Empty Trash…" in the status bar (section 4.3), in the run sheet after a Trash move (section 4.4) and on
   the Cleanup tab's `trash` row. Disabled while a scan, update, comparison, removal, measurement or emptying runs,
   before the first measurement, and when the Trash is known to be empty.
2. **Confirmation** (Fil's own alert; nothing is sent before it):
   - Title: "Empty the Trash?"
   - Body: "Finder removes everything in the Trash for good, 16.6 GB, including items you put there yourself. This
     cannot be undone." With "at least" before a size that is not complete. When the size is unknown: "Fil cannot see
     inside the Trash without Full Disk Access; Finder removes everything in it for good. This cannot be undone."
   - Second paragraph: "Emptying takes as long as the file system needs, about half a minute per million files.
     Finder does it in the background; you can keep using Fil, but it moves and cleans nothing until Finder is done."
   - Buttons: Cancel (default, Escape) and Empty Trash (destructive role).
3. **Permission.** Off the main actor: `AEDeterminePermissionToAutomateTarget(finder, AEEventClass("fndr"),
   AEEventID("empt"), askUserIfNeeded: true)` with the target `NSAppleEventDescriptor(bundleIdentifier:
   "com.apple.finder")`. The first time, macOS shows its Automation prompt with Fil's `NSAppleEventsUsageDescription`
   (section 5.4). Results: `noErr` → step 4; `errAEEventNotPermitted` (-1743) → denied (section 5.3); `procNotFound`
   (-600) → "Finder is not running. Open Finder and try again."; anything else → "Could not ask Finder: <code>".
4. **Send.** `AESendMessage` with `kAEWaitReply` and `kNoTimeOut` on a detached task (never the main actor, never a
   session queue). Meanwhile the model is in the emptying state: the status bar reads `Finder is emptying the Trash…`
   next to the Trash item, the free space is refreshed every 2 s, the button is disabled.
5. **Reply.** No error → done. `errorNumber` -128 (the user cancelled a dialog Finder showed) → nothing more said. Other
   errors → alert "Finder could not empty the Trash: <errorString or code>". In every case: measure the Trash again,
   refresh the free space, and when the shown session holds a current tree whose root contains a Trash root (Home,
   Macintosh HD, a folder above `~/.Trash`), run the same update as after a removal (09 §9.5 steps 2–3), so the map
   drops the emptied folders. It waits until no run goes and no confirmation is open. Whatever the measurement then says
   is shown: if Finder is still working or kept busy items, the Trash is not shown as empty.
6. **Seam.** `TrashEmptier` protocol in AppCore (`permission() async -> Permission`, `empty() async -> Result`), the
   Apple Event code in its default implementation; tests inject a fake. No code in AppCore or FilApp removes files:
   `grep -rnE "removeItem|unlink|removefile|rmdir" Sources/AppCore Sources/FilApp` finds nothing (as F-054 requires).

F-066 records in As built whether Finder's reply arrives when emptying is finished or at once; steps 4–5 are right
either way (the measurement after the reply decides what is shown).

### 5.3 Denied

**[Exists]** (F-066) When the Automation permission is denied (now or earlier; macOS does not ask twice), an alert:

- "Fil is not allowed to ask Finder to empty the Trash."
- "You can allow it in System Settings › Privacy & Security › Automation, under Fil, or empty the Trash in Finder
  yourself."
- Buttons: Open System Settings (opens `x-apple.systempreferences:com.apple.preference.security?Privacy_Automation`
  with `NSWorkspace.open`), Open Trash (opens the user's Trash in Finder: `NSWorkspace.open` of `<home>/.Trash`),
  Cancel (default).

Nothing else changes: the Trash item and its size stay, the button stays enabled (a later click checks the permission
again, so a permission granted meanwhile works at once).

### 5.4 Bundle

**[Exists]** (F-065)

- `packaging/app/Info.plist.in` has `NSAppleEventsUsageDescription`: "Fil asks Finder to empty the Trash when you
  choose Empty Trash. Fil never asks Finder for anything else." Turkish in `packaging/app/tr.lproj/InfoPlist.strings`.
  Without the key macOS refuses the event without asking.
- `packaging/app/Fil.entitlements` with `com.apple.security.automation.apple-events` = true: under the hardened
  runtime (release builds, 09 §14.1) an app may send Apple Events to other apps only with it. `scripts/build-app.sh`
  signs the app (not the CLI in `Contents/Helpers`) with `--entitlements packaging/app/Fil.entitlements`, ad hoc and
  with an identity alike.
- The app stays unsandboxed (09 §1). Decision D20.

## 6. Status bar layout

**[Exists]** (F-063, F-064, F-066) `StatusBar` (`Sources/FilApp/ContentView.swift:164`), left to right:

`[spinner] status text … [Stop]        236 GB free   Finder is emptying the Trash…   [trash icon] Trash 16.6 GB  [Empty Trash…]`

Stop only while a run goes; the Finder text only while it empties; the free space and the Trash group always (once known),
right-aligned; the status text truncates in the middle first and has the shared-bytes line below it.

## 7. Tests

**[Exists]** (`InterruptTests`, `StopTests`, `SpaceTests`, `EmptyTrashTests`, `RunAndRemovalTests`) All with fixtures
from `TestSupport` and temporary `FIL_SNAPSHOT_DIR` folders; never the home folder, never the real Trash, never a real
Apple Event.

- F-061 (ScanCore): chapter 01 §13 and chapter 03 §11 additions (cancel before the call, mid-walk with the
  `cancelAfterDirs` fault, during the FSEvents wait, during re-reads and subtree walks; snapshot unchanged; every
  worker exits; no change without a token; bench within budget).
- F-062 (`Tests/FilTests`): Ctrl-C through the debug fault of chapter 05 §1.5 for `scan`, `scan --porcelain`,
  `list --json` and `clean <rule>`: exit 130, the stderr line, empty stdout, no snapshot written or the old one
  unchanged; help, README and `man/fil.1` list 130.
- F-063 (`Tests/AppCoreTests`): a fake engine whose `scan` and `update` wait for the token: Stop during a first
  scan (no view, `.stopped`, no save), during an update (the pre-update copy, labelled, no full scan, no save),
  during Rescan from a current view (that view, labelled), during the update after a removal (no full scan); a
  Refresh after Stop runs normally with a new token; the I/O policy is restored after a stopped light-mode run;
  `StatusLine` texts for both stopped cases (fixed clock); one run with `SystemEngine` on a fixture and a token
  cancelled before the call ends `.stopped`.
- F-064: `TrashLocations` (home only; plus `.Trashes/<uid>` for another volume; not for the home volume);
  `TrashMeasure` on fixtures (bytes equal `du -sk` × 1024 of the fixture; a missing root counts 0; a root with mode
  000 gives unknown; a folder with mode 000 inside gives "at least"); `VolumeSpace` non-nil and positive for the
  temporary folder, nil for a missing path; `RemovalRun.summary` sums trashed and command bytes separately; the
  model requests a measurement when a run or removal ends and never starts one while a scan runs (injected measurer
  counts calls).
- F-066: with a fake `TrashEmptier`: nothing is sent before Empty Trash is confirmed; denied shows the alert state
  and sends nothing; granted sends once, sets the emptying state, then measures again and runs the update; a reply
  error is shown; the button is disabled while a scan runs.

By hand (on a built `dist/Fil.app`; open, F-108, because it empties the real Trash): Stop on Macintosh HD within 1 s;
free space and Trash shown; Move to Trash grows the Trash item by the moved size; Empty Trash shows the Automation
prompt once, Finder empties, free space rises, Trash reads empty; after
`tccutil reset AppleEvents com.productdevbook.fil` and Don't Allow, the denied alert opens System Settings.

## 8. Out of scope

- Fil removing anything for good, by any API (the alternative of D16).
- Stopping `Cleanup.scan` or the tool queries; stopping `fil doctor` or `--naive` (they keep SIGINT's default).
- Free space or Trash size in the CLI (`fil scan` prints neither); a later milestone may add a porcelain field.
- Emptying only the items Fil moved, or only one volume's Trash (Finder's `empty` empties every Trash of the user).
- Purgeable space and local Time Machine snapshots: shown only through the `ForImportantUsage` number.

## 9. Decisions

Taken in this chapter (2026-12-16); each is in the M9 owner-decision issue (F-068) as "Confirm or revert". D6 of
chapter 09 (no cancellation) is replaced by D13–D15 and D21.

- **D13** Cancellation is cooperative: a `CancelToken` checked by workers between directories and every 100 ms
  while waiting for FSEvents; no thread is killed, no read is cut short. The outcome is all or nothing
  (`CancellationError`, `UpdateFailure.cancelled`); a partial tree is never returned, saved or shown.
- **D14** A cancelled update is not followed by a full scan, and the snapshot file stays as it was; the app shows
  the previous result labelled "stopped", the CLI prints nothing on stdout.
- **D15** Ctrl-C in `scan`, `list` and the scan phase of `clean` exits 130 (128 + SIGINT, the shell convention,
  already used by `clean --yes`) with `fil: interrupted; no snapshot was saved`; a second Ctrl-C ends at once.
- **D16** Empty Trash asks Finder with an Apple Event; Finder unlinks, Fil never does. **Alternative not chosen:**
  Fil unlinks, for good, only the items it moved to the Trash itself (it knows their paths from `Outcome.trashed`).
  Not chosen because (1) it breaks the rule "Fil never unlinks user data" that CLAUDE.md and pillar 2 make absolute;
  (2) it would not be faster: unlinking is bound by APFS (6.6–7.6 s per 200,000 files whatever the API, parallel
  slower), so the owner's "deletion is slow" would come back inside Fil; (3) it brings back the prototype's partial
  failures (a busy or locked file leaves a half-removed folder) that Fil would then have to explain and retry;
  (4) it frees only part of what the user sees in the Trash, so "Trash 16.6 GB" and the space that comes back would
  disagree. Cost of the choice: an Automation permission prompt, an entitlement, and the whole Trash is emptied, not
  only Fil's items (the confirmation says so).
- **D17** Free space is `volumeAvailableCapacityForImportantUsage` (counts purgeable space, as Finder does), not
  `statfs` `f_bavail`.
- **D18** The Trash is measured with a separate ScanCore scan of the Trash folders (no snapshot), only when no scan
  runs; unknown without Full Disk Access, never 0.
- **D19** After a Trash move the app says how much moved and that the space comes back when the Trash is emptied;
  removals by tool commands are reported apart as freed at once.
- **D20** The app gets its first entitlement, `com.apple.security.automation.apple-events`, and the
  `NSAppleEventsUsageDescription`; it stays unsandboxed.
- **D21** While a run goes, the scope menu, Refresh and Rescan stay disabled; Stop is explicit and switching scope
  never cancels implicitly.

## 10. Open questions for the owner

Answers of 2026-12-22; the open one is in F-108.

- D16: is emptying the whole Trash acceptable? **Yes, as built**: Finder's command has no per-item form, and the
  confirmation names the size and says so.
- D18: measure the Trash when the app becomes active? **Yes, with a limit** (section 11).
- Should `fil scan` print free space and the Trash size? **Owner decides**; for now no. If wanted: `free=` as the last
  porcelain field and no Trash size.

## 11. Changes in M12

**[Exists]** (F-105)

- **Activation** (`trashMayHaveChanged`, `AppModel.swift:312`). When the app becomes active the Trash is measured only
  when the last measurement is older than 60 s, or when the `lstat` modification time of a Trash root differs from the
  one at that measurement (so a Trash emptied in Finder never shows its old size), or when a root is missing or that
  `lstat` fails. Requests after scans, removals and emptying are never limited.
- **Empty Trash while measuring** (`canEmptyTrash`, `:362`). While a measurement runs or is requested, the size is not
  known to be right: the Empty Trash… buttons are disabled. The sentence about Full Disk Access (section 5.2) appears
  only for `.unknown`, never for a size not measured yet.
- **Stop in flight.** Move to Trash… while a stop is in flight says "Wait until the scan has stopped."
  (`TrashNotice.waitForStop`), not "Wait until the scan has finished…". All notices: 09 §9.7.
- **Nothing moves while Finder empties the Trash.** An item moved there meanwhile could be deleted for good. From
  the confirmation of Empty Trash until Finder's reply, Move to Trash, Clean and the duplicates' Move to Trash are
  refused, also in a confirmation that is already open: "Wait until Finder has emptied the Trash; an item moved there now
  could be deleted for good." (`TrashNotice.waitForEmptying`). Emptying is not sent while a removal runs. An emptying
  started in Finder itself is not seen.

## As built

Released in v0.7.0 (2026-12-16); v0.5.0 was never tagged.

- **F-061 (79bd0ac, fe38cbd).** `cancelAfterDirs` (the test hook) counts directories with its own counter per
  `walk` / `readDirectories` call, not `ScanProgress.dirs`. In `Incremental.update`, `.cancelled` wins over
  `historyUntrusted` and over timeouts, so a stopped update never falls back to a full scan. The FSEvents wait
  runs in 100 ms slices only when a token is passed; without one it is the single wait it was. A debug-only
  `HistoryFaults.barrierRoot` puts an update's barrier folder in a folder the test owns, so the HistoryDone cancel
  test no longer depends on other suites' `Fil-fsevents.*` folders.
- **F-062 (e054e1a).** The first Ctrl-C cancels the token and the CLI prints `fil: interrupted; no snapshot was saved`
  on stderr, leaves stdout empty and exits 130. The handler restores the default action, so a second Ctrl-C ends the
  process at once. It is removed after the scan phase; the removal has a handler of its own. Since F-104 a Ctrl-C after
  the engine's last check point also ends `list`, `clean` and `dupes` (chapter 05 §1.5). `exitInterrupted` runs inside
  `withPath`'s closure. Debug builds accept the fault `sigint-after <n>` in `FIL_TEST_FAULTS`. `ReadmeParityTests` now
  checks multi-digit exit codes.
- **F-063 (4cfd7e0).** Cmd-. is bound to the Stop button only, not to a menu item. The notice for a stop in flight followed
  in F-105 (section 11).
- **F-064 (ee511eb).** Readings the engineer chose where the chapter was open: the Trash is never measured while
  `activeChains > 0` (any scan, update or stop in flight), and a request made then is run once the last chain
  ends. `TrashSize` is exact, `.atLeast(n)` (a root opened but some folder below it unreadable) or `.unknown`
  (a root could not be opened), matching the table in 4.3. "Same volume" for 4.1 means the scanned root's mount
  root or its device equals the home volume's (`VolumeIdentity`: `volumeURLKey` and `lstat`'s `st_dev`); only
  otherwise is `.Trashes/<uid>` added.
- **F-065 (ca236be).** `Fil.entitlements` carries only `com.apple.security.automation.apple-events`; it signs the
  app, not the CLI helper, ad hoc and with an identity alike. Turkish usage text is in `tr.lproj`.
- **F-066.** The confirmation is an alert, not a sheet. Pending (F-108): whether Finder's reply arrives when emptying is
  finished or at once is known only after a hand test.
- **F-067.** README, CHANGELOG (section 0.7.0) and CLAUDE.md describe M9.
- **F-105** (commits 9a7c5fc, d3fcb61, cc27e97, 30918a6, 8507dd7, 00813de). Section 11. The update after emptying waits
  for a run or an open confirmation to end, because both would work with numbers it is about to replace.

## Glossary additions

- **Cancel token** (`CancelToken`): a single-use, thread-safe flag passed to `Scanner.scan` and
  `Incremental.update`; `cancel()` asks the run to stop at its next check point.
- **Check point**: where the engine looks at the token: before a worker takes a directory, after each parallel
  phase, every 100 ms while waiting for FSEvents.
- **Cancelled outcome**: `CancellationError` from `Scanner.scan`, `UpdateFailure.cancelled` from
  `Incremental.update`; the only update failure not followed by a full scan.
- **Interrupt**: Ctrl-C (SIGINT) in the CLI; exit status 130.
- **Stop / stopped**: the app's button, and the session phase `.stopped` with the label "Results from 12:05 ·
  stopped".
- **Free space** (`VolumeSpace`): `volumeAvailableCapacityForImportantUsage` of the scanned root's volume.
- **Trash roots** (`TrashLocations`): `~/.Trash`, plus `.Trashes/<uid>` of the scanned volume when it is not the
  home volume.
- **Trash size** (`TrashSize`, `TrashMeasure`): the Trash roots measured with ScanCore; may be "at least" or unknown.
- **Empty Trash**: the Finder Apple Event `fndr`/`empt`, sent after Fil's confirmation; `TrashEmptier` is its seam.
- **Automation permission**: the macOS privacy setting that lets Fil send that event (Privacy & Security ›
  Automation).
- **Removal summary** (`RemovalRun.summary`): bytes moved to the Trash and bytes removed by commands in one run.
