# 05 · The `fil` command line

Every command, option, line of output, exit status and file of the CLI, in the order a user meets them. The app has its
own chapter (09). Code: `Sources/fil/`: `main.swift`, `Scan.swift`, `Cleanup.swift`, `CleanOutput.swift`, `Dupes.swift`,
`RulesCommand.swift`, `Permissions.swift`, `Interrupt.swift`, `UI.swift`, `CommandTable.swift` and `Completion.swift`.

Status tags:

- **[Exists]**: the code does this today (file reference given). Everything in this chapter exists as of M12; the example
  outputs come from a release build run on a fixture.
- **[Change]**: the code must change to this; the reason and the GitHub issue are given. None is open.
- **[New]**: does not exist yet. None is open.

Where this chapter and the code disagree, the code describes what exists today and this chapter has to be corrected or the
code changed through an issue.

---

## 1. Global conventions

### 1.1 Streams

**[Exists]**

- Results go to stdout. Live progress, `--timings` rows, warnings and errors go to stderr.
- Every error on stderr starts with `fil: `. A runtime error is one line and exits 1 (`fail`, `main.swift:162`). A usage
  error is two lines and exits 2 (`usageError`, `main.swift:171`):

  ```
  fil: <message>
  Run 'fil help <command>' for usage.
  ```

  The second line is `Run 'fil --help' for usage.` when no command was recognised. The help itself is not printed: it would
  push the one line that matters off the screen.
- No error ends the process with a Swift "Fatal error": the dispatch (`main.swift:226`) catches every thrown error and
  prints it (`errorMessage`, `main.swift:118`): the `description` of our own error types, `strerror` for a POSIX error,
  `localizedDescription` otherwise, with the path in front when one is known:
  `fil: /nonexistent/x: No such file or directory`.
- A snapshot that cannot be saved is not an error: the result is right, only the cache is missing. stderr gets
  `fil: warning: could not save the snapshot (<reason>); the next run does a full scan` and the run goes on
  (`saveSnapshot`, `main.swift:150`).
- With `--porcelain` or `--json` an error leaves stdout empty: no partial line, no partial document.

### 1.2 Styling

**[Exists]** `UI.swift`

- Colour is on only when all hold: no `--no-color`, stdout is a terminal, `NO_COLOR` is unset or empty, `TERM` is not
  `dumb` (`UI.setup`, `:11`).
- SGR codes: bold `1`, dim `2`, red `31`, green `32`, yellow `33`, cyan `36` (spinner frame only); each styled span ends
  with `\e[0m` (`:16`).
- Share colouring of a size or bar: 20 % of the total or more red, 5 % or more yellow, else plain (`:24`).
- Safety labels are padded to 7 characters: `safe` green, `review` yellow, `careful` red (`:50`).
- Layout does not depend on colour: size bars, tree guides and padding are the same when piped.
- The width is that of the terminal on fd 1; 80 when there is none (`:28`).
- Paths under the user's home are shown as `~` or `~/…` (`UI.tilde`, `:59`). JSON and porcelain output never shorten paths.

### 1.3 Number and time formats

**[Exists]** `UI.swift`. All independent of the locale.

| Kind | Rule | Examples | Source |
| --- | --- | --- | --- |
| Size | Decimal (1000) units like Finder; below 1000 `N B`; else one decimal with `KB`/`MB`/`GB`/`TB`, moving up when the value would round to 1000.0; TB is the last unit | `512 B`, `7.6 MB`, `105.3 GB` | `human`, `:76` |
| Part of a total (progress) | The part in the unit of the total | `1.2 of 3.3 GB` | `humanPart`, `:87` |
| Count | Thousands separated with `,` | `1,234,567` | `count`, `:118` |
| Duration | below 1 s `N ms`; below 60 s `N.N s`; else `Nm SSs` | `850 ms`, `1.4 s`, `2m 05s` | `humanDuration`, `:109` |
| Timing (`-v`, `--timings`) | Whole milliseconds; one decimal in the row of a rule | `148 ms` | `ms`, `:93` |
| Percent (tree) | `<1%` below 0.5 %, else a whole percent | `69%` | `Scan.swift` |

### 1.4 Argument parsing

**[Exists]** `CommandLineWords`, `main.swift:184`

- The first argument is the command; its options and operands can come in any order.
- `--` ends the options: every later word is an operand, so a directory whose name starts with `-` can be named.
- `--help` or `-h` after a command, before any `--`, prints that command's help on stdout and exits 0.
- An option that needs a value and is last on the line: usage error `<option> needs a value`.
- Each command takes only its own options. Another one: usage error `unknown option <opt> for 'fil <command>'`. An operand
  for a command that takes none: `unexpected argument '<a>' for 'fil <command>'` (`fil doctor` says `unknown option <a>`).

### 1.5 Interrupt (Ctrl-C)

**[Exists]** (F-062, F-104; `Interrupt.swift`; engine side chapter 01 §4.5 and 03 §7.3; decision D15 of chapter 10)

| When | stdout | stderr | Exit |
| --- | --- | --- | --- |
| load, update or full scan of `scan`, `list`, `clean`, `dupes`, `rules test` | empty | `fil: interrupted; no snapshot was saved` | 130 |
| `dupes` while it plans and compares, up to and including the last read | empty | `fil: interrupted while comparing; nothing was moved` | 130 |
| removal of `clean --yes` and `dupes --yes` | what was done so far, then yellow `Interrupted; the remaining items were not touched.` | — | 130 |
| the same with `--json` | the document, with the items that ran | `fil: interrupted; the remaining items were not touched` | 130 |
| the rules phase between them; `--naive`, `doctor`, `help`, `completion`, `rules list`, `lint` and `schema` | — | — | killed by the signal; the shell shows 130 |

- `ScanInterrupt` (`:38`) installs a signal source, then `SIG_IGN`. The first SIGINT cancels the run's `CancelToken` and
  restores the default action, so a second one ends the process at once. A stopped scan is followed by no full scan and no
  save. `CancellationError` never reaches the top-level `catch`, which would exit 1.
- **After the engine's last check point.** For `fil scan` a Ctrl-C changes nothing any more: the result is complete and
  is printed. `list`, `clean`, `dupes` and `rules test` stop there too (`loadHome`, `Cleanup.swift:177`), and `dupes`
  after its last read: a Ctrl-C must never be followed by a removal.
- `Sigint` (`Interrupt.swift:9`) counts every SIGINT from the start of the process with a kernel queue, so none is lost while one phase
  hands over to the next.
- During a removal the running tool command is stopped (SIGTERM, then SIGKILL) and later items are not started
  (`cleanChosen`, `Cleanup.swift:93`).
- Debug builds only: lines of `FIL_TEST_FAULTS` make the process send itself SIGINT at a known point (`sigint-after <n>`,
  `sigint-loaded`, `sigint-comparing`, `sigint-compared`, `sigint-removing`), for `Tests/FilTests/InterruptTests.swift` and
  `DupesTests.swift`.

---

## 2. Top level

### 2.1 Commands and global options

**[Exists]** `main.swift:226`

| Invocation | Effect |
| --- | --- |
| `fil scan [DIR] …` | Section 3 |
| `fil doctor …` | Section 4 |
| `fil list …` | Section 5 |
| `fil clean <id\|rule>… …` | Section 6 |
| `fil dupes [<id>]… …` | Section 11 |
| `fil rules <list\|lint\|test\|schema> …` | Chapter 11 §7.2 |
| `fil completion <zsh\|bash\|fish>` | Section 8 |
| `fil help`, `fil help help`, `fil --help`, `fil -h` | Main help on stdout, exit 0 |
| `fil help <command>` | That command's help on stdout, exit 0; unknown command: usage error `unknown command '<name>'` |
| `fil --version`, `fil -V` | `fil <version>` (the `version` constant, `main.swift:4`), exit 0 |
| `fil` (nothing) | Usage error `missing command` |
| `fil <other>` | Usage error `unknown command '<other>'` |

### 2.2 Main help text

**[Exists]** `main.swift:6`; the "Commands:" block is generated from `commandTable` (section 8).

```
Usage: fil <command> [options]

Commands:
  scan [DIR]                     Scan a directory and print its size (default: home folder)
  doctor                         Check Full Disk Access for the terminal app
  list                           List cleanup candidates in the home folder
  clean <id|rule>...             Clean candidates (dry run unless --yes)
  dupes [id]...                  Find large files with the same content (dry run unless --yes)
  rules <list|lint|test|schema>  List, check and try rule packs; print their JSON Schema
  completion <shell>             Print a completion script for zsh, bash or fish
  help [command]                 Show help for a command

Options:
  --help, -h          Show this help
  --version, -V       Print the version

Exit status:
  0  success
  1  error (doctor: Full Disk Access missing or unknown; rules lint: errors found)
  2  usage error
  3  clean --yes, dupes --yes: one or more items failed
  130  interrupted (Ctrl-C)

Run 'fil help <command>' for details.
```

---

## 3. `fil scan [DIR]`

Scans one directory tree and prints its size. **[Exists]** `Scan.swift:7`.

### 3.1 Options

| Option | Value | Default | Validation and effect |
| --- | --- | --- | --- |
| `DIR` | path | home folder | At most one, else usage error `more than one directory given`. Resolved with `realpath(3)`; errors (exit 1) quote it as typed: `fil: <arg>: No such file or directory`, `fil: <arg>: not a directory` (`resolveDirectory`, `Scan.swift:288`) |
| `-j N` | whole number 1–64 | 8 | else usage error `-j needs a whole number from 1 to 64, got '<v>'`. Throughput stops growing at 8 |
| `--top N` | whole number, 0 or more | 15 | else usage error `--top needs a whole number of 0 or more, got '<v>'`; `0` prints no tree |
| `--private` | — | off | sizes are the bytes private to each file (blocks shared by clones are left out) |
| `--full` | — | off | ignore the snapshot and scan from scratch; the snapshot is still written |
| `--naive` | — | off | time a plain FileManager walk instead; with `--porcelain` usage error `--naive cannot be combined with --porcelain` |
| `--porcelain` | — | off | one machine-readable line, 3.4 |
| `--tolerant-hardlinks` | — | off (strict) | an unknown old hard link is counted and reported as uncertain instead of forcing a full scan |
| `-q`, `--quiet` | — | off | no warning about unreadable folders |
| `-v`, `--verbose` | — | off | timing and skipped-entry block |
| `--no-color` | — | off | plain output |

`-q` and `-v` have no effect with `--porcelain`; this is not an error.

The resolved path is used everywhere: the scan, the header and the snapshot key, so `.`, relative paths and symlinks of one
folder share one snapshot. The porcelain line has no path field: paths may contain spaces and would break splitting it.

### 3.2 Help text

**[Exists]** `main.swift:26`

```
Usage: fil scan [DIR] [-j N] [--private] [--full] [--top N] [--naive] [--porcelain] [--tolerant-hardlinks]
           [-q] [-v] [--no-color]

  DIR                   directory to scan (default: home folder)
  -j N                  worker threads
  --private             size in private (non-shared) bytes
  --full                ignore the snapshot and scan from scratch
  --top N               list the N largest directories (0 = none, default 15)
  --naive               time a plain FileManager walk instead
  --porcelain           one machine-readable line
  --tolerant-hardlinks  count unknown hard links and report them as uncertain
  -q, --quiet           no warning about folders that could not be read
  -v, --verbose         show timing details and skipped-entry counts
  --no-color            plain output (also when NO_COLOR is set or stdout is not a terminal)

Sizes are on-disk bytes with each APFS clone family counted once; a scan of / counts each firmlinked
directory once (see docs/design/02-size-accounting.md). Output is styled only on a terminal. --porcelain fields
are only ever appended: alloc= stays du-compatible, cloneaware= is the clone-aware size and shared= the
bytes du counts again for clones (not with --private); unreadable= is the number of folders that
could not be read (permission denied). If some were privacy-protected, scan points to `fil doctor` (Full Disk
Access for the terminal app).

A scan updates the last one from the changes macOS reports. A file under 50 MiB that grows while a program holds
it open can be counted at its old size until the program closes it; --full reads every size again.

Exit status: 0 success, 1 error (DIR missing or not a directory), 2 usage error, 130 interrupted.
```

### 3.3 Human output, in order

Example (piped, `--full`):

```
/private/tmp/tree  7.6 MB on disk
7.6 MB logical · 3 files · 5 folders · 1 ms · full scan

Largest folders
   5.2 MB  █████████████▊         69%  a/b
   2.1 MB  █████▌                 27%  c

1 folder could not be read (permission denied); sizes below it are missing.
  /private/tmp/tree/c/locked  (no permission)
```

1. **Progress (stderr).** **[Exists]** `Progress`, `UI.swift:130`.
   - Only when stderr is a terminal and `TERM` is not `dumb`; never with `--porcelain` or `--naive`. `NO_COLOR` and
     `--no-color` do not hide it; they only remove its colour.
   - Redrawn every 100 ms as `\r\e[K` + line: spinner frame (`⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`, cyan) + ` Scanning`; once a folder was read, dim
     `  <folders> folders · <files> files · <size>`; then dim `  <elapsed>`. Example:
     `⠼ Scanning  1,204 folders · 18,330 files · 2.1 GB  1.4 s`.
   - During an incremental update the counters stay at zero and only the time moves. Cleared before any stdout output.
2. **Unattributed hard links.** Only when the update was refused because of unknown hard links (strict mode): one line per
   path, `  unattributed hard link: <path>`, before the header.
3. **Header.** Bold root path (tilde form), two spaces, bold total, then dim ` on disk` (clone-aware bytes) or ` private`
   (with `--private`).
4. **Status line**, dim: `<logical> logical · <files> files · <folders> folders · <duration> · <summary>`. `folders`
   includes the root. `<summary>` is `full scan`, `up to date from snapshot` (the update changed nothing in the tree) or
   `updated from snapshot, <N> change(s)` (N counts events and mount changes).
5. **Shared line.** Only when shared bytes > 0, never with `--private`, dim:
   `<shared> shared by clones, counted once (du without clone dedupe: <alloc>)`.
6. **Uncertain line.** Only when uncertain bytes > 0, yellow: `<size> uncertain (hard links that may be counted twice)`.
7. **Verbose block.** Only with `-v`, dim:

   ```

   timing   97 ms [incremental: load 1 ms, 0 events in 95 ms, apply 0 ms (0 dirs re-read, 0 subtrees walked, 0 removed)]
            snapshot saved in 0 ms
   skipped  denied 0 · as of full scan at 06:26: errors 0 · hardlinks 0 · mounts 0 · cloud-dirs 0 (cloud files 0 B)
            firmlinked data dirs 0 · clone files counted once 0
   ```

   - The mode in brackets: `full scan`, `full scan (snapshot not used: <why>)`, `full scan (snapshot has uncertain bytes)`,
     `full scan (incremental not usable: <why>)`, or the `incremental: …` text above, with `<n> mount changes, ` before
     `apply` when there are any.
   - `denied` is current: unreadable folders that still exist. The other counters are the last full scan's; after an update
     they are labelled with its time, and left out when the snapshot does not have it (chapter 03 §9).
8. **Tree.** **[Exists]** `printTree`, `Scan.swift:241`. Not with `--top 0` or when the total is 0.
   - Selection: every directory except the root that holds more than 1/200 of the total and whose largest child holds less
     than 90 % of it (a parent that is mostly one child is skipped; the child stands for it). Largest first, first N kept.
     Size = clone-aware bytes, or private bytes with `--private`.
   - Placement: each row sits under its nearest listed ancestor; siblings by size. The label is the path relative to that
     ancestor, so skipped folders show as `a/b`.
   - Blank line, bold `Largest folders`, then per directory: size (9 wide), bar (20 cells in eighths, `█` and
     `▏▎▍▌▋▊▉`), percent (4 wide), dim guide (`├─ `, `└─ `, `│  `; none at depth 0), label. Size and bar take the share
     colour of 1.2.
   - The label is shortened in the middle with `…` to the space that is left, at least 8 characters.
9. **Unreadable warning.** **[Exists]** `Permissions.warningLines`, `Permissions.swift:8`. Last, unless `-q`; only when some
   folder could not be read. A blank line, then yellow lines:
   - `<n> folder(s) could not be read (permission denied); sizes below it are missing.` (`them are` for several). When
     one of them was read only in part: `<n> folder(s) could not be read fully; sizes below it are too low.`
   - Up to 5 paths, each with its kind: `  (owned by another user)`, `  (no permission)`,
     `  (could not be read completely)`, none for a privacy-protected one; then `  … and <n> more`. Order:
     `Permissions.unreadable` (`Sources/ScanCore/Access.swift:40`).
   - When any is privacy-protected: `` Give <terminal app> Full Disk Access: run `fil doctor` `` (the app is found as in
     4.2).
   - When any is owned by another user: `Folders owned by another user cannot be read without their permission; Full Disk
     Access does not change that.`

`--naive` replaces all of this with one line, `naive  <size>  <files> files  <ms>` (file count without separators); no
snapshot is read or written.

### 3.4 `--porcelain` line

**[Exists]** `Scan.swift:155`. Exactly one line on stdout, no styling, no progress, no warning:

```
mode=incremental alloc=7647232 logical=7647232 files=3 dirs=5 cloneaware=7647232 shared=0 unreadable=1
```

Fields, space separated, `key=value`, values are base-10 integers except `mode`:

| # | Field | Present | Meaning |
| --- | --- | --- | --- |
| 1 | `mode` | always | `full` or `incremental` (the result came from a snapshot plus FSEvents) |
| 2 | `alloc` | always | Allocated bytes, du-compatible (`du -skx` × 1024 matches); with `--private`, private bytes |
| 3 | `logical` | always | Sum of logical file sizes |
| 4 | `files` | always | Files counted (hard links once) |
| 5 | `dirs` | always | Directories including the root |
| 6 | `uncertain` | only with `--tolerant-hardlinks` | Bytes of hard links that may be counted twice |
| 7 | `cloneaware` | always | Allocated bytes with each APFS clone family counted once |
| 8 | `shared` | not with `--private` | `alloc − cloneaware`: bytes du counts again for clones |
| 9 | `unreadable` | always | Folders that could not be read, or only in part (all kinds; `-q` does not change it) |

Compatibility rule: fields are never removed, renamed or reordered, and new ones are added only at the end. Parsers must
split on spaces and read the pairs by key, because `uncertain` and `shared` are conditional. On error nothing is printed on
stdout; exit status: section 7.

---

## 4. `fil doctor`

Checks whether the terminal app running fil has Full Disk Access. **[Exists]** `runDoctor`, `Permissions.swift:109`.

### 4.1 Options

| Option | Default | Effect |
| --- | --- | --- |
| `--no-open` | off | only print; do not open System Settings when access is missing |
| `--no-color` | off | plain output |
| anything else | | usage error `unknown option <a> for 'fil doctor'` |

### 4.2 Finding the terminal app

**[Exists]** `ResponsibleApp.find`, `Permissions.swift:73`.

1. Start at `getpid()`. For each pid, read its executable path with `proc_pidpath` and its parent with
   `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid)`.
2. In each executable path take the outermost `.app` component
   (`/A/Code.app/Contents/Frameworks/H.app/Contents/MacOS/H` → `/A/Code.app`).
3. Walk up until pid 1 (launchd), a pid that is its own parent, or 64 steps. The bundle found nearest to
   launchd wins, so the terminal is chosen over a helper app or shell wrapper inside it.
4. Display name: `CFBundleName`, else `CFBundleDisplayName`, else the bundle's file name without `.app`.
5. No bundle (ssh session, launchd job): the name is `your terminal app`.

### 4.3 Checking Full Disk Access

**[Exists]** `FullDiskAccess.probe`, `Sources/ScanCore/Access.swift:77` (shared with the app since F-046). Full Disk
Access is granted to the responsible app and inherited by fil, so fil tests its own access:

1. `open("~/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)` (the user TCC database, readable
   only with Full Disk Access). Success → **granted**. `EPERM`/`EACCES` → **denied**.
2. Otherwise (for example `ENOENT`): `opendir("~/Library/Safari")`. Success → **granted**;
   `EPERM`/`EACCES` → **denied**.
3. Otherwise → **unknown**.

The database is opened and closed; it is never read or parsed.

### 4.4 Output and exit status

**[Exists]** Granted (exit 0):

```
✓ Full Disk Access is granted to Terminal.
```

Unknown (exit 1; System Settings is not opened):

```
? Could not tell whether Terminal has Full Disk Access (the probe files do not exist).
```

Denied (exit 1):

```
✗ Terminal does not have Full Disk Access.

Without it, protected folders (~/Library/Mail, ~/Library/Containers, Photos Library, /private/var/db)
are skipped and scan sizes are too low. `sudo` does not help.

1. Open System Settings → Privacy & Security → Full Disk Access.
2. Turn on Terminal (use + to add it if it is not listed).
3. Quit and reopen Terminal, then run `fil doctor` again.

Opening System Settings…
```

- Marks: `✓` green, `?` yellow, `✗` red.
- Without `--no-open`, after the steps: a blank line, `Opening System Settings…`, then `/usr/bin/open` with
  `FullDiskAccess.settingsURL` (argv, no shell, 10 s timeout). If that fails, a yellow line
  `Could not open System Settings; open it by hand.` The exit status is 1 either way.
- With `--no-open`, the output stops after step 3.

Help text **[Exists]** `Permissions.swift:95`:

```
Usage: fil doctor [--no-open] [--no-color]

Checks whether the terminal app running fil has Full Disk Access. Without it, folders such as
~/Library/Mail, ~/Library/Containers/*, ~/Pictures/Photos Library and /private/var/db cannot be read and
scan sizes come out too low. A command-line tool cannot request the permission itself and `sudo` does not
help: macOS grants it to the terminal app (Terminal, iTerm2, Ghostty, Warp, VS Code, ...).

  --no-open    only print; do not open System Settings
  --no-color   plain output

Exit status: 0 granted, 1 missing or unknown, 2 usage error.
```

---

## 5. `fil list`

Lists cleanup candidates in the home folder. **[Exists]** `runCleanup`, `Cleanup.swift:7`.

### 5.1 What runs

**[Exists]** `loadHome`, `Cleanup.swift:177`; `Cleanup.scan`, `Engine.swift:100`.

1. External tool queries (simctl, docker, cache locations of brew, npm, yarn, go, pip3, …) start at once, so
   they overlap step 2. They run only when `--home` resolves to the real home; otherwise none runs and a
   `Skipped: external commands (not the real home)` line appears.
2. The home tree is loaded from its snapshot and updated from FSEvents, or scanned in full when there is no
   usable snapshot. Hard links are tolerant here (`strictHardlinks: false`). No progress line is shown.
3. The snapshot is saved, or only advanced when nothing changed. A dry run writes nothing (6.2).
4. Every rule runs in `Rules.all` order: `xcode-derived`, `xcode-device-support`, `simulators-unavailable`,
   `simulator-runtimes`, `xcode-archives`, `android-system-images`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, the
   rule packs in id order (chapter 11 §6), `tagged-caches`, `app-caches`, `app-data-caches`, `logs`, `docker`,
   `old-installers`, `large-old-files`, `trash`. `fil rules list` prints this order.
5. Listing order: largest first; `project-artifacts` follow the ranking of 04 §12.6.4 (untouched 90 days or more, then
   30–89, then under 30; largest first within each), with the members of a project group next to each other.

### 5.2 Options

| Option | Value | Default | Effect |
| --- | --- | --- | --- |
| `--home DIR` | path | home folder | resolved and checked as `DIR` in 3.1 |
| `--json` | — | off | 5.4 |
| `--expand` | — | off | print the member folders under each project group; no effect on `--json` |
| `--timings` | — | off | phase and rule timings on stderr |
| `--no-color` | — | off | plain output |

An operand is a usage error (`unexpected argument '<a>' for 'fil list'`), and so is `--yes` (1.4).

### 5.3 Human output, in order

**[Exists]** `CleanOutput.swift` builds the lines without printing, so `CleanOutputTests` can check them with any candidate.

```
Cleanup candidates  ~

Unavailable simulators  2.0 GB  1 item · simulators-unavailable
  …
     2.0 GB  safe     ~/Library/Developer/CoreSimulator/Devices/…
             id simulators-unavailable:… -> runs: xcrun simctl delete unavailable (permanent)

Project build output and dependencies  54.1 GB  41 items · 904 folders · project-artifacts
  Files inside your coding projects that the project's tools can rebuild or download again.
     1.8 GB  review   depot/android · Gradle · 40 folders  (project untouched 212 days)
             id project-artifacts:work/depot/android#gradle -> trash
   612.0 MB  review   ~/old/site/node_modules  (node_modules, project untouched 140 days)
             id project-artifacts:old/site/node_modules -> trash

App caches  3.1 MB  1 item · app-caches
  Temporary files that apps keep to start faster; they recreate them when needed.
     3.1 MB  safe     ~/Library/Caches/com.example.app
             id app-caches:Library/Caches/com.example.app -> trash

Total removable  56.1 GB  (190 ms)
Preview with: fil clean <id|rule>   Clean with: fil clean <id|rule> --yes
```

1. **Header**: bold `Cleanup candidates`, two spaces, home (tilde form).
2. **One section per rule** with candidates, in `Rules.all` order (`sectionLines`, `:40`):
   - blank line; bold `<rule title>  <total>`, then dim `  <n> item(s) · <rule id>`; a project group counts as one item and
     adds ` · <m> folders`; a pack adds ` · rule pack by @<maintainer>, …` (chapter 11 §7.1);
   - dim `  <rule explanation>`;
   - per candidate: size (9 wide), safety label, path (tilde form), then dim `  (<note>)` when a note applies, else the
     entry title for a pack item;
   - under it, dim: `id <candidate id> -> <removal>`: `trash`, `info only`, or `runs: <command> (permanent)` (`:26`). The
     command is shown as it would be typed: an argument with a space or a shell character is quoted (`shownCommand`, `:18`).
     Fil runs it from its argv, never through a shell.
   - A project group (04 §12.6.2) is one entry in place of its members:
     `<label> · <Kind> · <n> folders`, dim `  (project untouched <n> days)`, and its group id under it. With `--expand` each
     member follows as an ordinary entry indented by two more spaces.
3. **Skipped lines**: per skipped external query, a blank line and yellow `Skipped: <reason>`.
4. **Total**: blank line, bold `Total removable  <size>`, dim `  (<duration>)`. Info-only candidates (the Trash) are
   excluded.
5. **Hint** (`listFooter`, `:32`), dim: `Preview with: fil clean <id|rule>   Clean with: fil clean <id|rule> --yes`. It does
   not promise the Trash, because command rules do not use it.

`--timings` writes to stderr before the output: `snapshot load` (`(not used: <why>; full scan)`), `incremental update`
(`(<n> events[, <n> uncertain bytes])` or `(not usable: <why>; full scan)`), `full scan`, `snapshot save`
(`(advance only)`; the row also appears for a dry run, which saves nothing), `rules total`, one deeper row per rule,
`total`.

### 5.4 `--json` schema

**[Exists]** `candidateJSON`, `Cleanup.swift:152`; `printJSON`, `:232`. Pretty-printed, keys sorted, `/` escaped as
`\/`, one trailing newline. No colour, no `Skipped` lines, no total.

```json
{
  "candidates" : [
    {
      "bytes" : 3145728,
      "group" : null,
      "id" : "app-caches:Library\/Caches\/com.example.app",
      "note" : null,
      "pack" : null,
      "path" : "\/Users\/me\/Library\/Caches\/com.example.app",
      "removal" : "trash",
      "rule" : "app-caches",
      "safety" : "safe"
    }
  ],
  "groups" : [

  ],
  "home" : "\/Users\/me"
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `home` | string | Home folder the rules ran against, resolved |
| `candidates` | array of object | Every candidate once, in the listing order of 5.1; members of a group too |
| `candidates[].id` | string | Candidate id, `<rule>:<path relative to home>` or `<rule>:<key>`; the selector for `clean` |
| `candidates[].rule` | string | Rule id: a built-in rule of 5.1 or a pack id |
| `candidates[].path` | string | Absolute path |
| `candidates[].bytes` | integer | Bytes freed when cleaned (Docker: Docker's own estimate) |
| `candidates[].safety` | string | `safe`, `review` or `careful` |
| `candidates[].note` | string or null | English note, e.g. `app is running`, `macOS component`, `<kind>, project untouched <n> days` (all: `CandidateNote`, chapter 04) |
| `candidates[].removal` | string | `trash`, `info only`, or the command's argv joined with single spaces (not quoted) |
| `candidates[].group` | string or null | Id of the project group the candidate belongs to (04 §3.4) |
| `candidates[].pack` | object or null | null for a built-in rule, else `id`, `entry`, `name`, `kind`, `title` (chapter 11 §7.1) |
| `groups` | array of object | One per project group, in listing order: `id`, `rule` (`project-artifacts`), `label`, `kind` (`ArtifactKind` raw value), `root` (absolute path), `bytes` (sum of members), `count` (members), `daysSinceChange`; `[]` when none |

Compatibility rule: keys are only added, never removed or retyped. `scripts/verify-clean.sh` and user scripts parse it.

---

## 6. `fil clean <id|rule>...`

Cleans the named candidates. Dry run unless `--yes`. **[Exists]** `runCleanup`, then `cleanChosen` (`Cleanup.swift:93`).
Steps 1–4 of 5.1 run first, then selection.

### 6.1 Options and selectors

| Option / argument | Default | Validation and effect |
| --- | --- | --- |
| `<id\|rule>...` | — | One or more selectors. None: usage error `clean needs at least one candidate id or rule id`. One that matches nothing: `fil: nothing matches '<s>'`, exit 1 (it depends on the disk, not on the syntax). `duplicates…`: usage error `use 'fil dupes' for duplicates` |
| `--home DIR` | home folder | as in 5.2 |
| `--yes` | off (dry run) | clean for real |
| `--json` | off | 6.4 |
| `--timings`, `--no-color` | off | as in 5.2 |

Selection **[Exists]** `Cleanup.resolve`, `Engine.swift:243`:

- a candidate id selects that candidate, `careful` ones included;
- a project group id (`project-artifacts:<root>#<kind>`) selects every member of that group (04 §8.1);
- a rule id, a pack id or `<pack>/<entry>` selects its `safe` and `review` candidates; the `careful` ones are "left out" and
  must be named by their own id.

Selector order is kept and duplicates are removed. Info-only candidates can be selected but do nothing. `--yes` shows no
question: naming the item is the confirmation.

### 6.2 Dry run output (no `--yes`)

**[Exists]** `dryRunLines`, `CleanOutput.swift:79`.

```
Would clean  ~
     3.1 MB  safe     app-caches:Library/Caches/com.example.app  -> Trash
     2.0 GB  safe     simulators-unavailable:…  -> would run: xcrun simctl delete unavailable
     1.2 GB  careful  xcode-archives:…  not selected, name its id to remove

Would move 3.1 MB to the Trash; space is freed once the Trash is emptied.
Would remove 2.0 GB permanently with the tools' own commands; this cannot be undone from the Trash.
Dry run, nothing changed; add --yes to do it.
```

1. Bold `Would clean`, two spaces, home.
2. Chosen rows in selection order: size, safety, id, then dim `-> Trash`, `-> would run: <command>` or `-> info only`.
   Two or more members of one project group come under a line `  <label> · <Kind> · <n> folders  <size>`, indented by
   two more spaces.
3. Left-out careful rows, dim `not selected, name its id to remove`.
4. Blank line. `Would move <X> to the Trash; …` only when some chosen item goes to the Trash. `Would remove <Y>
   permanently …` (yellow) only when some chosen item runs a command. Info-only items count in neither. When neither
   applies: `Nothing to clean among the selected items.`
5. Yellow `Dry run, nothing changed; add --yes to do it.`

A dry run writes nothing: no snapshot save or advance, and the tool queries do not write `tool-paths.json`. The snapshot is
still read; the next command replays the same FSEvents again, which is cheap.

### 6.3 `--yes` output

**[Exists]** `outcomeLines`, `CleanOutput.swift:124`. The rows are printed when the run has ended, one per chosen item
in order, no header:

| Outcome | Row |
| --- | --- |
| moved to the Trash | `  ✓ <size>  <id>` + dim `  -> <path in Trash>` |
| command ran | `  ✓ <size>  <id>` + dim `  ran: <command> (permanent)` |
| same command already ran | `  ✓ <size>  <id>` + dim `  done by the same command` |
| info only | `  - <9 spaces>  <id>` + dim `  nothing to do (<note>)` |
| failed | `  ✗ <size>  <id>` + red `  failed: <reason>` (`Cleanup.Failure`, chapter 04 §7) |

`✓` green, `-` dim, `✗` red. Two or more members of one project group: one line
`  ✓ <size>  <label> · <Kind>: moved <k> of <n> folders` (`✗` when none moved), then only the rows of the members that
failed.

Then a blank line and up to two lines, each only when it applies:

```
Moved 3.1 MB to the Trash (1 item). Space is freed when you empty the Trash.
Removed 2.0 GB permanently with the tools' own commands (2 items).
```

When nothing was handled: `Nothing was cleaned: no safe or review items matched.` (nothing was chosen) or `Nothing was
cleaned.` When a rule left out careful items: `Left out <n> careful item(s); name a candidate id to remove it:` and one row
each. Last, yellow, after Ctrl-C `Interrupted; the remaining items were not touched.` (exit 130), or red
`<n> item(s) failed.` (exit 3). The snapshot is saved before cleaning.

### 6.4 `clean --json` schema

**[Exists]** `cleanJSON`, `Cleanup.swift:239`. Same encoding as `list --json`. Printed once at the end, for a dry run
and for `--yes`; no human rows. Exit status as in section 7; stderr gets `fil: <n> item(s) failed` with exit 3.

```json
{
  "dryRun" : false,
  "home" : "\/Users\/me",
  "items" : [
    {
      "argv" : null,
      "bytes" : 3145728,
      "error" : null,
      "group" : null,
      "id" : "app-caches:Library\/Caches\/com.example.app",
      "outcome" : "trashed",
      "pack" : null,
      "path" : "\/Users\/me\/Library\/Caches\/com.example.app",
      "removal" : "trash",
      "rule" : "app-caches",
      "safety" : "safe",
      "trashPath" : "\/Users\/me\/.Trash\/com.example.app"
    }
  ],
  "leftOut" : [

  ],
  "totals" : {
    "commandBytes" : 0,
    "failed" : 0,
    "handled" : 1,
    "trashBytes" : 3145728
  }
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `dryRun` | boolean | true without `--yes` |
| `home` | string | Absolute home |
| `items` | array of object | Chosen candidates in selection order. After Ctrl-C only those that ran |
| `items[].id`, `rule`, `path`, `bytes`, `safety`, `removal`, `group`, `pack` | as in `list --json` | every member of a group is its own item |
| `items[].argv` | array of string or null | The command for a command removal, else null |
| `items[].outcome` | string | Dry run: `planned` (Trash or command) or `info-only`. `--yes`: `trashed`, `ran`, `shared` (same command already ran), `nothing` (info only), `failed` |
| `items[].trashPath` | string or null | Where the item landed in the Trash (`trashed` only) |
| `items[].error` | string or null | Reason (`failed` only), same text as the human row |
| `leftOut` | array of object | Careful candidates of a named rule that were not chosen, each once; fields `id`, `rule`, `path`, `bytes`, `safety` |
| `totals.trashBytes` | integer | Bytes of `trashed` items (dry run: planned Trash items) |
| `totals.commandBytes` | integer | Bytes of `ran` and `shared` items (dry run: planned command items) |
| `totals.handled` | integer | Count of `trashed`, `ran` and `shared` items (dry run: `planned`) |
| `totals.failed` | integer | Count of `failed` items (0 in a dry run) |

There is no `note` key. Same compatibility rule as `list --json`.

### 6.5 Help texts

**[Exists]** `fil list`, `main.swift:55`:

```
Usage: fil list [--home DIR] [--json] [--expand] [--timings] [--no-color]

  --home DIR   use DIR instead of the home folder
  --json       machine-readable output
  --expand     list every folder of a project group
  --timings    phase and rule timings on stderr
  --no-color   plain output (also when NO_COLOR is set or stdout is not a terminal)

Exit status: 0 success, 1 error, 2 usage error, 130 interrupted.
```

`fil clean`, `main.swift:67`:

```
Usage: fil clean <candidate-id|rule-id>... [--home DIR] [--yes] [--json] [--timings] [--no-color]

  --home DIR   use DIR instead of the home folder
  --yes        clean for real (default: dry run)
  --json       machine-readable output
  --timings    phase and rule timings on stderr
  --no-color   plain output (also when NO_COLOR is set or stdout is not a terminal)

A rule id selects its safe and review items; a rule pack's id is its rule id, and <pack>/<entry> selects one
entry of it; a project group id selects every folder of that group; name a careful item by its candidate id.
Most items move to
the Trash; some rules run the tool's own removal command, which is permanent (shown as "would run:").

Exit status: 0 success, 1 error (nothing matches), 2 usage error, 3 one or more items failed, 130 interrupted.
```

---

## 7. Exit status

**[Exists]**

| Code | Meaning |
| --- | --- |
| 0 | Success; help; version; doctor: granted; `rules lint`: no errors |
| 1 | Runtime error: `DIR` or `--home` missing or not a directory, a selector that matches nothing, a duplicate that cannot be moved or would leave no copy (11.2), any other thrown error; doctor: missing or unknown; `rules lint` and `rules test`: errors in the pack or a file that cannot be read |
| 2 | Usage error only: missing or unknown command or option, missing or invalid value, second `DIR`, unexpected operand, no selector for `clean` or `dupes --yes`, `--naive --porcelain`, `duplicates` given to `clean`, unknown shell or subcommand |
| 3 | `clean --yes`, `dupes --yes`: one or more items failed (others may have succeeded) |
| 130 | Interrupted by Ctrl-C (1.5) |

Per command: `scan` and `list` 0/1/2/130; `doctor` 0/1/2; `clean` and `dupes` 0/1/2/3/130; `rules list` and `schema` 0/2,
`lint` 0/1/2, `test` 0/1/2/130; `completion`, `help` and `--version` 0/2.

---

## 8. Completions and man page

**[Exists]** (F-027; `CommandTable.swift:60`, `Completion.swift:27`, `man/fil.1`)

`commandTable` is the one table of commands, subcommands and options. The main help's command list and the three scripts
are generated from it. The per-command help texts are written by hand; `CompletionTests` fails when their options differ
from the table, or when a script or `man/fil.1` lacks a command, option, rule id or exit status that the help shows.

`fil completion zsh|bash|fish` prints the script for that shell on stdout. Missing or other shell: usage error
`completion needs one of: zsh, bash, fish`. The script completes:

- the commands, and `help <command>`; the subcommands of `rules`;
- per command exactly its options, with `DIR` and `--home` completing directories only;
- `clean`: every rule id and pack id in run order, and `<pack>/<entry>` (`ruleIDs`, `CommandTable.swift:144`), embedded
  when the script is generated. `dupes`: the word `duplicates`. Candidate, project group and duplicate ids are not
  completed: getting them needs a scan of the home folder, too slow for a Tab press;
- `rules lint` and `rules test`: `*.json` files and directories;
- `completion`: the three shell names. The values of `-j` and `--top` are not completed.

Help text (`main.swift:84`):

```
Usage: fil completion <zsh|bash|fish>

Prints a completion script for the shell on stdout. It completes commands, options, directories where a
directory is expected, and the rule ids of 'fil clean'.

  zsh    fil completion zsh > "${fpath[1]}/_fil"
  bash   source <(fil completion bash)
  fish   fil completion fish > ~/.config/fish/completions/fil.fish

Exit status: 0 success, 2 usage error (no shell, or one that is not listed).
```

`man/fil.1` is hand-written mdoc: NAME, SYNOPSIS, DESCRIPTION, COMMANDS, OUTPUT (the porcelain fields of 3.4), ENVIRONMENT
(with `FIL_SNAPSHOT_DIR`), FILES, EXIT STATUS and SEE ALSO. The release tarball, the app bundle and the cask carry the three
scripts and the man page (chapter 07 §13.3, §13.5).

---

## 9. Where state lives

**[Exists]**

| What | Location | Written by |
| --- | --- | --- |
| Snapshots | `~/Library/Caches/com.vucod.Fil/snapshots/`, or `$FIL_SNAPSHOT_DIR` when set and not empty; one `.bin` file per root path and scan mode (`Snapshot.url`, `Sources/ScanCore/Snapshot.swift:81`) | `scan` (not `--naive`), `list`, `clean --yes`, a `dupes` listing, `dupes --yes`; the app |
| Tool path cache | `tool-paths.json` in the same directory (`Sources/CleanCore/Tools.swift:303`) | the same commands except `scan`, on the real home only, when a tool's answer changed |

- The snapshot format (version 7), the key and what makes a file unusable: chapter 03 §6. A file of another version is
  ignored and replaced by a full scan. Saves are atomic; an unchanged tree only gets its event id and scan start rewritten
  in place.
- A scan with `--private` has its own file, so alternating the two modes costs no full scan.
- A dry run of `clean`, `dupes` with ids but without `--yes`, and `rules test` write neither file.
- Nothing else is written: no config file, no log. `FIL_SNAPSHOT_DIR` is meant for tests and is documented only in the man
  page.

---

## 10. README and help parity

**[Exists]** (F-026) The help texts in `Sources/fil/` are the source. README "Usage" lists every command and option they
list and has the "Exit status" of section 7. `ReadmeParityTests` fails when an option or command shown by `--help` is
missing from README.md; `CompletionTests` does the same for the scripts and the man page (section 8).

---

## 11. `fil dupes [<id>...]`

**[Exists]** (F-104; `runDupes`, `Sources/fil/Dupes.swift:35`; engine F-080, chapter 04 §12.10; decision D58) Finds
files of at least 50 MiB with the same content and moves the named copies to the Trash. It reads those files completely,
so it is a command of its own and not a rule of `list` or `clean`.

### 11.1 Help text

```
Usage: fil dupes [<id>...] [--home DIR] [--yes] [--json] [--timings] [--no-color]

  --home DIR   use DIR instead of the home folder
  --yes        move the named copies to the Trash (default: dry run)
  --json       machine-readable output
  --timings    phase timings on stderr
  --no-color   plain output (also when NO_COLOR is set or stdout is not a terminal)

Finds files of at least 50 MiB with the same content and reads them completely to compare them. Without an id it only
lists. An id is a file id, a group id (every copy that is offered) or 'duplicates' (every copy offered in every group).
One copy of each group always stays; name the kept one to keep another instead.

Exit status: 0 success, 1 error (nothing matches, or no copy would stay), 2 usage error, 3 one or more items failed,
130 interrupted.
```

No `--porcelain` (only `scan` has it; scripts use `--json`) and no `--min` (the large-file table starts at 50 MiB).

### 11.2 What runs

1. A selector that is no duplicates id fails before anything is read.
2. Steps 1–4 of 5.1: the rules run once, because files below a folder they list are left out. The snapshot is saved for
   a listing and with `--yes`, not for a dry run with ids.
3. The plan, then the compare. With only file ids, just the size groups that hold those files are compared; a group id
   or `duplicates` compares all.
4. Progress on stderr, terminal only: `Comparing`, then `Comparing 12 of 29 files · 1.2 of 3.3 GB`.
5. Without an id: the listing. With ids: the output of `clean` (6.2, 6.3, 6.4) with rule `duplicates`, safety `review`.

| Input | Result |
| --- | --- |
| no duplicates, also with the selector `duplicates` | `No duplicate files of 50 MB or more.`, exit 0 (`--json`: the document with empty lists) |
| `--yes` without an id | usage error `dupes --yes needs at least one id`, exit 2 |
| an id that matches nothing | `fil: nothing matches '<id>'`, exit 1 |
| every file of a group named | `fil: at least one copy has to stay: <group id>`, exit 1, nothing moved |
| a named file that cannot be moved | `fil: <id> cannot be moved: <reason>`, exit 1, nothing moved. The reasons of 11.3, also for another hard link or clone of a file of the group, or `not compared (<reason>)` |
| `fil clean duplicates`, `fil clean duplicates:…` | usage error `use 'fil dupes' for duplicates`, exit 2 |
| Ctrl-C while comparing | `fil: interrupted while comparing; nothing was moved`, stdout empty, exit 130 (1.5) |

`--timings`: the phases of 5.3, then `rules total` (no rows per rule), `plan`, `compare` (each with files and bytes),
`total`.

### 11.3 Listing

**[Exists]** `dupesLines`, `Dupes.swift:179`; `dupesJSON`, `:217`.

```
Duplicate files  ~
  2.1 GB can be freed  2 groups

  700.0 MB each  3 copies  id duplicates#ccd6014ec0be
      kept    ~/Movies/a.mov
    700.0 MB  ~/Desktop/a.mov    id duplicates:Desktop/a.mov
    700.0 MB  ~/Downloads/a.mov  id duplicates:Downloads/a.mov
  ...

Not compared: 1 file (changed); see --json.
Move copies to the Trash with: fil dupes <id> --yes
```

- `<size> each` is the logical size; the size of a row is what moving that copy frees (04 §12.10.2).
- A file that cannot be moved prints `stays` in place of its size and the reason at the end: `shares its data`, `hard link`,
  `in a git repository`, `in use`. When the kept copy is such a file it prints `stays` too, and the group has no `kept` row.
- The yellow `Not compared` line names the reasons that occurred: `changed`, `unreadable`, `in the cloud only`, joined by
  ` or `.

`--json` without ids:

```json
{ "home": "...", "compared": { "files": 29, "bytes": 3300000000 },
  "groups": [ { "id": "duplicates#...", "sha256": "...", "size": 0, "bytes": 0, "kept": "duplicates:...",
    "files": [ { "id": "...", "path": "...", "bytes": 0, "added": 0, "stays": null, "alsoAt": [] } ] } ],
  "skipped": [ { "path": "...", "reason": "changed" } ] }
```

`compared` is the plan: the files of equal size and their bytes. `groups[].bytes` is the sum over the offered files; `stays`
is null, `sharesData`, `hardLink`, `inRepository` or `inUse`; `alsoAt` holds the other paths of the same data; `reason` is
`changed`, `unreadable` or `cloudOnly`. The compatibility rule of 5.4 applies.

## As built

- #11: `DIR`, `--home` and the default home go through `resolveDirectory` after option parsing, so usage errors come first.
- #42 (`clean --json`): the items have no `note` key; Ctrl-C lists only the items that ran, not the ones skipped.
- #26: the parity check is a unit test (`ReadmeParityTests`), not the `scripts/check-help.sh` planned first.
- #27: the zsh script works as an `_fil` file on `fpath` and when sourced (it calls `compdef` then). The bash script uses no
  bash-completion helpers and works on bash 3.2. The fish script uses its own `__fil_command` helper so that `fil help scan`
  does not offer scan's options; `fish --no-execute` is run by the test only where fish exists.
- F-062: the first version let a Ctrl-C after the last check point pass for every command; since F-104 only `fil scan` does,
  because the others may move files next. `Sigint` was added for the same reason.
- F-104 (commits 4d04b30, be98f35, 5049564, 0d4d942, cc96ed1, d73001a, 4031bf0, b554641, bb159c4, 43e7257): `fil dupes`,
  `runs: … (permanent)` and the new footer of `fil list`, the rows of 6.2 and 6.3 as testable lines in `CleanOutput.swift`,
  `description` in `fil rules list`, and the completion of `duplicates`. Commands are quoted for display only; the JSON
  `removal` value did not change.
- Known gap: `fil completion --help` names only the rule ids of `fil clean`; the scripts also complete `<pack>/<entry>`,
  `duplicates` and pack files.

## Glossary additions

- **Porcelain line**: the single `key=value` line of `fil scan --porcelain`; fields are only appended.
- **Responsible app**: the outermost `.app` nearest to launchd in fil's process ancestry; macOS grants it
  Full Disk Access on fil's behalf.
- **Unreadable folder**: a folder the scan could not open; kinds: privacy-protected (fixed by Full Disk
  Access), owned by another user, no permission.
- **Candidate id**: `<rule>:<path relative to home>` (or `<rule>:<key>`); names one cleanup candidate.
- **Selector**: an argument of `clean` or `dupes`; a candidate id, project group id, rule id, pack id or
  `<pack>/<entry>`, or a duplicates id (11.2).
- **Left-out item**: a `careful` candidate of a rule named by rule id; it is cleaned only when named by its
  own id.
- **Info-only candidate**: shown with its size but nothing can be done for it (the Trash).
- **Command removal**: a candidate removed by running the tool's own command; permanent, not via the Trash.
- **Dry run**: `fil clean`, or `fil dupes` with ids, without `--yes`; reads, prints, writes nothing.
- **Usage error**: a malformed command line; exit 2.
- **Partial failure**: `clean --yes` or `dupes --yes` where at least one item failed; exit 3.
- **Interrupt**: Ctrl-C during a scan, a compare or a removal; nothing more is touched or saved; exit 130 (1.5).
- **Tool path cache**: `tool-paths.json`, cache locations reported by tools such as npm and pip, reused
  between runs.
