<p align="center">
  <img src="branding/fil-icon.svg" width="128" alt="Fil logo">
</p>

# Fil

A very fast disk scanner and cleaner for macOS 27 (Apple Silicon only), as an app and as a command line.

<!-- screenshot: docs/images/fil-app.png (owner adds it, F-059) -->

"Fil" is Turkish for elephant. An elephant never forgets; Fil remembers your disk.

## Why it is fast

- Reads directories in bulk with `getattrlistbulk` instead of one syscall per file, spread across parallel workers.
- The `alloc` size matches `du -skx` exactly; the headline size also counts each APFS clone family once. Hard links are counted once, and iCloud placeholders are never downloaded.
- Later scans update incrementally from FSEvents history instead of walking everything again.

Benchmark, 1.46M files:

| Tool | Time |
| --- | --- |
| Fil | ~7 s |
| `du` | ~40 s |
| `FileManager` | ~42 s |

## Install

Requires macOS 27 on Apple Silicon. The app and the command line are signed with a Developer ID and notarized by Apple.

```sh
brew install --cask productdevbook/tap/fil
```

This installs Fil.app and the `fil` command (with its shell completions and man page).
Homebrew asks you to trust third-party taps; installing by the full name trusts only this cask.
Each [GitHub release](https://github.com/productdevbook/fil/releases) also has the app as `Fil-X.Y.Z-arm64.zip` and the command line as `fil-X.Y.Z-arm64.tar.gz`.

## Build

Requires macOS 27 on Apple Silicon and the Swift toolchain.

```sh
git clone https://github.com/productdevbook/fil.git
cd fil
swift build -c release
.build/release/fil --help
```

`scripts/build-app.sh` builds an ad-hoc signed `dist/Fil.app` for local use.

## App

Fil.app shows where your disk space went, in the same sizes as `fil scan`.

- **Scopes:** Home, Macintosh HD or a folder you choose.
- **Disk Map:** a treemap of the scanned folder with a size-sorted list beside it. Open a folder to look inside it.
- **Cleanup tab:** the same rules as `fil clean`. A confirmation sheet lists exactly what goes before anything is touched.
- **Trash first:** the app moves files to the Trash. A few cleanup rules (simulators, Go caches, Docker) run the tool's own removal command instead; that is permanent, and the confirmation says so before anything runs. Protected folders, cloud-sync folders and app data containers are refused.
- **Full Disk Access:** give it to Fil.app (not to your terminal) in System Settings → Privacy & Security → Full Disk Access, then quit and reopen Fil. The app shows a banner when it is missing.
- **Stop:** a button (or ⌘.) stops a running scan or update. A stopped run saves nothing and is never shown as current.
- **Free space and the Trash:** the status bar shows the free space of the scanned volume and the size of the Trash, which Move to Trash does not free. Empty Trash… asks Finder to empty it, after a confirmation; Fil never removes those files itself, Finder does. The first time, macOS asks for the Automation permission.
- **More rules (M10):** the Cleanup tab also finds caches inside app data, folders marked as caches (`CACHEDIR.TAG`), old installers in Downloads, large files untouched for months, project build folders (grouped per project, stale ones first) and Android system images no emulator uses. Large and old files and installers are review only and never preselected.
- **Rule packs:** a pack's folders appear as one group with the pack's name, "Rule pack by @..." and its summary; each row shows the entry's title and its kind (cache, logs, package cache, ...).
- **Light mode:** scans slower in the background so other apps stay fast.
- Languages: English and Turkish. The app follows the system appearance.

The app and `fil` share their snapshots: a scan in one makes the next scan of the same folder in the other incremental.

## Usage

```sh
fil scan                    # scan the home folder
fil scan ~/Projects --top 20
fil scan / --full -j 8      # full rescan with 8 workers
fil scan --private          # count only non-shared (clone) blocks
fil scan --porcelain        # stable output for scripts
fil scan -q                 # no warning about unreadable folders
fil scan -- -odd-name       # a directory whose name starts with a dash

fil doctor                  # check Full Disk Access for your terminal app (opens System Settings if missing)
fil doctor --no-open        # only print; exit 0 = granted, 1 = missing or unknown

fil list                    # list cleanable items and rules
fil list --json

fil clean <id|rule>...      # dry run: shows what would move to the Trash or which command would run
fil clean <id|rule>... --yes
fil clean <id|rule>... --json

fil dupes                   # find files of 50 MiB or more with the same content; reads them, moves nothing
fil dupes <id>...           # dry run: shows which copies would move to the Trash
fil dupes <id>... --yes

fil rules list              # every rule in run order, built-in and rule packs; also --long, --json
fil rules lint rules/packs/*.json
fil rules test rules/packs/discord.json   # what one pack finds here; never moves anything
fil rules schema            # the JSON Schema of rule packs

fil help <command>          # same as fil <command> --help
fil completion zsh          # print a completion script; also bash and fish
fil --version               # prints "fil 0.7.1"; also -V
```

Options of `fil scan [DIR]`:

| Option | Meaning |
| --- | --- |
| `-j N` | worker threads, a whole number from 1 to 64 (default 8) |
| `--private` | size in private bytes only: excludes blocks shared by APFS clones |
| `--full` | ignore the snapshot and scan from scratch |
| `--top N` | list the N largest folders (0 = none, default 15) |
| `--naive` | time a plain `FileManager` walk instead; cannot be combined with `--porcelain` |
| `--porcelain` | one machine-readable line, see below |
| `--tolerant-hardlinks` | count unknown hard links and report them as `uncertain` instead of forcing a full scan |
| `-q`, `--quiet` | no warning about folders that could not be read |
| `-v`, `--verbose` | timing details and skipped-entry counts |
| `--no-color` | plain output |

Ctrl-C stops `fil scan`, `fil list` and the scan phase of `fil clean` and `fil dupes`: nothing is saved, stdout stays empty, and the exit status is 130. While `fil dupes` compares files, Ctrl-C ends it with the same status and an empty stdout, and nothing is moved. A second Ctrl-C ends the process at once.

`--` ends option parsing: every later argument is a directory.

Options of `fil doctor`: `--no-open` only prints and does not open System Settings; `--no-color` gives plain output.

Options of `fil list`: `--home DIR` uses DIR instead of the home folder, `--json` prints machine-readable output, `--expand` lists every folder of a project group, `--timings` prints phase and rule timings on stderr, `--no-color` gives plain output.

Options of `fil clean <candidate-id|rule-id>...`: `--home DIR`, `--json`, `--timings` and `--no-color` as for `fil list`, and `--yes` to clean for real (the default is a dry run). A rule id selects its safe and review items; a rule pack's id is its rule id and `<pack>/<entry>` selects one entry of it; a project group id selects every folder of that group; name a careful item by its candidate id.

Options of `fil dupes [<id>...]`: `--home DIR`, `--json`, `--timings` and `--no-color` as for `fil list`, and `--yes` to move the named copies to the Trash (the default is a dry run). It finds files of at least 50 MiB with the same content and reads them completely to compare them; without an id it only lists. An id is a file id, a group id (every copy that is offered) or `duplicates` (every copy offered in every group). One copy of each group always stays; name the kept one to keep another instead. A file that shares its data with another one (an APFS clone), has more hard links, lies in a git repository or is in use stays.

Options of `fil rules`: `fil rules list` takes `--long` (each pack entry with its kind, safety, description and paths), `--json` and `--no-color`; `fil rules lint <file>...` prints one line per finding (`<file>: <JSON path>: error: <message>` or `warning:`) and exits 1 when there is an error; `fil rules test <file>` takes `--home DIR`, `--json` and `--no-color`, lints the file, then lists what it finds and why other matches are not listed, and never moves anything. Rule packs are JSON files in `rules/packs/`, compiled into `fil`; to write one, see [rules/README.md](rules/README.md).

`fil completion <shell>` takes `zsh`, `bash` or `fish` and prints the completion script on stdout. It completes commands, options, directories, the rule ids of `fil clean` and `<pack>/<entry>` selectors, the word `duplicates` for `fil dupes`, and the `fil rules` subcommands. For zsh, write it to a file named `_fil` in a directory on your `fpath`; for bash, add `source <(fil completion bash)` to `~/.bashrc`; for fish, write it to `~/.config/fish/completions/fil.fish`. The manual page is `man/fil.1`.

`-h` and `--help` work on every command. A command accepts only its own options; anything else is a usage error.

### Output

The first line of `fil scan` shows the clone-aware size (each APFS clone family counted once), the headline number. Only the `alloc` figure equals `du -skx`, which counts clones again; `shared` is the difference. Output is styled (colour, live progress on stderr) only on a terminal, and colour is off when `NO_COLOR` is set or with `--no-color`. Size bars and tree guides are printed the same when piped. The live progress line follows stderr being a terminal and ignores `NO_COLOR`. `fil scan` lists up to 5 folders it could not read, then `... and N more`.

`fil scan --porcelain` prints one `key=value` line on stdout: `mode`, `alloc` (du-compatible), `logical`, `files`, `dirs`, `uncertain` (only with `--tolerant-hardlinks`), `cloneaware`, `shared` (not with `--private`) and `unreadable` (folders that could not be read). Fields are only ever appended, never removed, renamed or reordered, so read them by key.

`fil list --json` prints `{"home", "candidates", "groups"}`; each candidate has `id`, `rule`, `path`, `bytes`, `safety`, `note`, `removal`, `group` (the id of its project group, else `null`) and `pack` (`null` for built-in rules, else `id`, `entry`, `name`, `kind` and `title` of the rule pack entry). The top-level `groups` lists the project groups, each with `id`, `rule`, `label`, `kind`, `root`, `bytes`, `count` and `daysSinceChange`. `fil clean --json` prints one document at the end, for a dry run and for `--yes`: `dryRun`, `home`, `items`, `leftOut` and `totals`. Each item has `id`, `rule`, `path`, `bytes`, `safety`, `removal`, `argv` (the command for a command removal, else null), `outcome`, `trashPath`, `error`, `group` and `pack`. `totals` has `trashBytes`, `commandBytes`, `handled` and `failed`. `fil dupes --json` with an id prints that same document. Without one it prints `home`, `compared` (`files` and `bytes` that were candidates for comparing), `groups` and `skipped` (`path` and `reason`: `changed`, `unreadable` or `cloudOnly`); each group has `id`, `sha256`, `size`, `bytes` (what the offered copies free), `kept` and `files`, and each file `id`, `path`, `bytes`, `added`, `stays` (`null`, `sharesData`, `hardLink`, `inRepository` or `inUse`) and `alsoAt` (its other hard links and clones). Keys are only ever added.

### Exit status

| Code | Meaning |
| --- | --- |
| 0 | success |
| 1 | error: `DIR` or `--home` missing or not a directory, `clean` or `dupes` matches nothing, `dupes` is asked to move every copy of a file or one that has to stay, `fil doctor` finds Full Disk Access missing or unknown, or `fil rules lint` or `fil rules test` finds an error in a pack file |
| 2 | usage error: unknown command or option, missing or invalid value, more than one `DIR`, `--naive` with `--porcelain`, a `fil completion` shell that is not `zsh`, `bash` or `fish` |
| 3 | `clean --yes`, `dupes --yes`: one or more items failed (others may have succeeded) |
| 130 | interrupted with Ctrl-C: `scan`, `list` and the scan phase of `clean` and `dupes` save no snapshot and print nothing on stdout; while `dupes` compares, nothing was moved; during a removal (`--yes`) the remaining items were not touched |

### Full Disk Access

Without Full Disk Access, macOS hides folders such as `~/Library/Mail`, `~/Library/Containers/*`, `~/Pictures/Photos Library` and `/private/var/db`, so scan sizes are too low. `fil scan` lists the folders it could not read. A command-line tool cannot ask for the permission and `sudo` does not help: macOS grants it to the terminal app (Terminal, iTerm2, Ghostty, Warp, VS Code, ...). `fil doctor` finds that app, checks the permission (by opening the user TCC database, which only a process with Full Disk Access can read) and opens System Settings → Privacy & Security → Full Disk Access. After enabling it, quit and reopen the terminal. Folders owned by another user are reported separately: Full Disk Access does not change those.

## Rule packs

A rule pack is a JSON file that tells Fil which folders of one app or tool are safe to clean: its caches, logs,
crash reports, downloaded updates, package caches, models and old versions. Fil ships 98 packs covering more than 110
apps and tools: browsers (14 packs), chat and Electron apps (14), editors and IDEs (13), developer toolchains (37),
creative and media apps (11), and games, cloud and system items (9).

- **Trash only, paths only:** a pack names folders under your home folder and nothing else. It cannot run a command,
  a script or a download, and everything it finds goes to the Trash.
- **Never your data:** a pack can never reach documents, photos, music, messages and attachments, sign-ins, browser
  profiles' site data, settings, extensions, keychains, cloud-sync folders, git repositories, virtual machines or
  emulators. `fil rules lint` and Fil itself refuse such a pack, and every folder a pack finds is checked again when
  it is found: in use, its app running, inside a git repository, a denied name below it.
- **Compiled in:** packs live in `rules/packs/` in this repository and are built into `fil` and Fil.app; nothing is
  read from disk at run time, so a release holds only reviewed packs. They load in under 10 ms.
- **Attributed:** `fil list` and the app show which pack found a folder and who maintains it; `fil clean discord`
  selects every entry of a pack and `fil clean discord/web-cache` one entry.

```sh
fil rules list --long                      # every rule and every pack entry with its kind, safety, description and paths
fil rules lint rules/packs/my-app.json     # check a pack before you open a pull request
fil rules test rules/packs/my-app.json     # what it finds on this Mac and why other matches are left out
fil rules schema > rule-pack.schema.json   # the JSON Schema for your editor
```

To add or fix a pack, read [rules/README.md](rules/README.md) (what a pack may do, the format, the evidence we
accept) and open a pull request with the
[rule pack template](https://github.com/productdevbook/fil/compare?template=rule-pack.md). To ask for a pack for an
app, open a [rule pack request](https://github.com/productdevbook/fil/issues/new?template=rule-pack-request.yml).

## Safety model

- Fil never deletes files itself: it moves them to the Trash. The exception is a few rules (simulators, Go caches, Docker) that run the tool's own removal command; that removal is permanent, cannot be restored from the Trash, and is marked as such in `fil list` (`runs: <command> (permanent)`) and in the dry run (`would run: <command>`).
- `fil dupes` always keeps one copy of a file. Right before each move it checks that neither the copy nor the kept file has changed since they were compared.
- Every cleaning rule has a safety level: `safe`, `review`, or `careful`.
- `fil clean` is a dry run unless you pass `--yes`: it prints what would be moved to the Trash or removed by a tool's command, and changes nothing: no files, no snapshot, no tool-path cache.
- Rules added in M10, one line each: caches inside app data (found by layout, not by app name); folders marked as caches with a `CACHEDIR.TAG` file; old installers (`.dmg`, `.pkg`, `.zip`, `.xip` in Downloads, added over 30 days ago); large and old files (500 MiB or more, untouched for about 180 days); unused Android system images (no AVD names them). Files found by these rules are review only and never preselected.
- The per-user cache folder (`/var/folders/.../C`) is the only place outside your home folder that Fil moves items from, and only three known cache folder names there. Virtual machines and emulators (VM bundles, AVDs, simulator devices) are never touched.
- Rule packs (M11) only move folders under your home folder to the Trash. A pack's entry is never looser than the floor of its kind (package caches, models, downloaded browsers and anything Apple's are review at least), a built-in rule that knows a folder wins over a pack, and a folder is listed once.
- The first scan after updating to a version with these rules is one full scan, because the snapshot format gained per-folder marker bits.

## Repository layout

- `Sources/ScanCore`: the scan engine. `Sources/CleanCore`: cleanup rules. `Sources/MapCore`: treemap layout.
- `Sources/fil`: the `fil` command-line tool.
- `Sources/AppCore`: the app's logic without UI (scan session, tree view, view model, guards).
- `Sources/FilApp`: the SwiftUI app, built into `Fil.app` by `scripts/build-app.sh`.
- `rules/`: rule packs (`rules/packs/*.json`, compiled into the binary), their JSON Schema and the guide to writing one, [rules/README.md](rules/README.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Contributors sign a [CLA](CLA.md). Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

Fil is free. If it saves you time, you can [sponsor its development on GitHub](https://github.com/sponsors/productdevbook).

## License

This repository is licensed under the GNU General Public License v3.0. See [LICENSE](LICENSE).

The name "Fil" and the elephant logo are trademarks of productdevbook and are not covered by the GPL. See [TRADEMARK.md](TRADEMARK.md).

Fil.app is part of this repository and is licensed the same way.

Copyright (c) 2026 productdevbook.
