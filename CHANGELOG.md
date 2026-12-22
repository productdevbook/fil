# Changelog

All notable changes to Fil are documented in this file.

The format is based on [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

The first scan after upgrading is one full scan: snapshot format 7 records which folders hold files with more than one
link, and an older snapshot is not read.

### Added

- Duplicate large files: files of 50 MiB or more with the same content are found on request by reading them on this
  Mac. One copy of each always stays, clones and hard links are never offered as duplicates, and both files are checked
  again right before a copy goes to the Trash (#80).
- `fil dupes [<id>...]` lists duplicate files and moves the named copies to the Trash, as a dry run unless you pass
  `--yes`; Ctrl-C stops the comparison, and two runs at the same time never move the last copy (#104).
- Fil.app has a Duplicate files section in the Cleanup tab with its own button and confirmation (#105).
- The `gradle-extras` pack finds the archives of Gradle's downloaded JDKs and the `unity` pack Unity's package cache,
  both as `review` (#103).
- A feature request form for GitHub issues (#106).

### Changed

- `fil list` marks a removal that runs a tool's command as permanent (`runs: <command> (permanent)`), and the
  shown commands quote arguments that a shell would read differently (#104).
- Fil.app shows each removal's outcome as it happens, has the rule and safety in the Disk Map's hover bar, shows
  "updating after cleanup…", and translates more of its own messages (#105).
- When macOS asks for access to a folder or volume, Fil.app's text says that Find Duplicates, and only when you choose
  it, reads the contents of large files (#105).
- `fil rules list --long` shows each pack entry's description, and `--json` has it (#104).
- An evidence URL in a rule pack may have up to 500 characters; the pack guide says that `appNames` are names of running
  apps and gives the minimum depth of shared hidden folders (#103).
- The manual page and `fil scan --help` say that the growth of a file under 50 MiB that is held open may be seen only
  after it is closed (#100).
- A release is refused before signing when the tag is not on `main` or does not match the version, when the changelog
  section is missing, or when the format or rule pack lint fails; a rejected notarization prints Apple's log. A recovery
  run of the Homebrew cask refuses a version older than the published one, and an unchanged cask is not pushed (#106).
- Contributors sign the CLA through CLA Assistant instead of a comment (#108).
- `SECURITY.md` covers Fil.app, the rule packs and the released archives (#106).

### Fixed

- An incremental update kept counting a file whose last hard link was deleted, missed a large file that grew while it
  stayed open, could count a new hard-linked file twice, left old clone and hard-link figures on the remaining copy,
  and missed changes in folders whose name starts with a combining character (#100).
- A replaced root folder is now noticed and scanned in full; a folder that was unreadable is read again once it opens;
  a snapshot with damaged sizes gives a full scan instead of a crash; two runs at the same time no longer leave a
  snapshot that skips changes; a mounted volume inside the root no longer makes every update rewrite the snapshot (#101).
- Cleanup no longer offers build folders that hold files tracked by git after a case-only rename, through another rule
  or below a folder whose name starts with a combining character, build folders that are a git worktree or repository of
  their own, package caches that are in use, large files inside document packages, or Android system images used by an
  AVD in another folder (#102, #80, #104).
- The `docker` rule works only with an engine on this Mac, and prunes only that engine's builder (#102).
- Checkboxes in Fil.app keep your choices across a refresh (#102).
- Ctrl-C at the very end of the scan phase stops `fil list` and `fil clean`; it could be lost, and `--yes` went on
  (#104).
- Fil.app no longer lets a removal and a scan overlap, offers no cleaning on last-known sizes, keeps Empty Trash off
  while the Trash is measured, and measures it less often (#105).
- Fil.app moves and cleans nothing while Finder empties the Trash, because an item moved there then could be deleted for
  good (#105).

## [0.7.1] - 2026-12-17

### Fixed

- An update could leave a folder that became readable again with sizes of 0 when FSEvents reported the change only on
  its parent; the folder's totals are now recomputed (#99).

## [0.7.0] - 2026-12-16

The first release with Fil.app (0.4.0 to 0.6.0 were never tagged; their changes are here).

### Added

- Stop a scan or update: `CancelToken` in ScanCore (`Scanner.scan`, `Incremental.update`, `UpdateFailure.cancelled`),
  a Stop button (⌘.) in Fil.app, and Ctrl-C in `fil`; a stopped run saves nothing (#61-#63).
- `fil` exits with status 130 when interrupted and prints `fil: interrupted; no snapshot was saved` (#62).
- Fil.app shows the free space of the scanned volume, the size of the Trash, and what a removal moved to the Trash
  (#64).
- Empty Trash… in Fil.app asks Finder after a confirmation; the app gets the Apple Events entitlement and asks for the
  Automation permission (#65, #66).
- More space (M10): on the owner's Mac the total removable went from 91.7 GB to 178.7 GB. Cleanup now finds caches
  inside app data by layout, Metal shader caches in the per-user cache folder (the only place outside home Fil moves
  items from), folders marked with `CACHEDIR.TAG`, project build folders by ecosystem (git-tracked ones dropped,
  grouped per project, stale ones first), old installers in Downloads, large files untouched for months, Android
  system images no emulator uses, and old SwiftUI drag copies as safe (#72-#79, #83).
- Cleanup candidates can be files; the in-use check sees open files below a folder; `fil list --expand` lists the
  folders of a project group; Fil.app shows groups as expandable rows (#72, #83).
- The scan records marker files and the newest change per folder (snapshot mode bits), so the first scan after the
  update is one full scan (#71).
- Rule packs (M11): declarative, Trash-only cleanup knowledge per app in `rules/packs/*.json`, compiled into `fil` and
  Fil.app by a SwiftPM build-tool plugin; nothing is read from disk at run time. A pack names folders under home by
  path pattern, each entry with a kind, a safety no looser than its kind's floor, evidence and examples. Packs can
  never reach personal data, sign-ins, site data, settings, extensions, cloud folders, `.git`, virtual machines or
  emulators; every match is checked again at run time (in use, app running, git repository, denied names) (#85).
- A catalog of 98 packs: browsers (14: Chrome, Brave, Edge, Vivaldi, Opera, Opera GX, Arc, Dia, Chromium, Firefox,
  Zen, LibreWolf, Floorp, Safari), chat and Electron apps (14, Discord included), editors and IDEs (13, JetBrains and
  Android Studio old versions keep the newest), developer toolchains (37: package caches, downloaded browsers and
  models), creative and media apps (11) and games, cloud and system items (9) (#90-#95).
- `fil rules list [--long] [--json]`, `fil rules lint <file>...`, `fil rules test <file> [--home DIR] [--json]` (lists
  what one pack finds and why other matches are left out; never moves anything, writes no snapshot) and
  `fil rules schema` (the JSON Schema, the same bytes as `rules/rule-pack.schema.json`) (#86).
- Attribution: `fil list` shows a pack group as `<name> · <id> · rule pack by @<maintainers>` and the entry title on
  each row; `fil list --json` candidates and `fil clean --json` items have `pack` (`null` for built-in rules);
  `fil clean <pack>/<entry>` selects one entry; completions offer pack selectors. Fil.app shows the pack's name,
  "Rule pack by @...", the summary and a kind label per row, in English and Turkish (#86, #87).
- `rules/README.md` (how to write a pack), a rule pack pull request template and request form, and a CI job that
  lints every pack (#88, #89).
- Fil.app: a macOS app with a Disk Map, a Cleanup tab, Move to Trash from the map, a Full Disk Access banner, light
  mode, English and Turkish. The Homebrew cask installs the app and the `fil` command; the release has the app zip
  next to the CLI tarball (#53-#58).
- `scripts/build-app.sh` builds `Fil.app`; the `fil` CLI is signed as `com.productdevbook.fil.cli` (#56, #57).
- A GitHub Sponsor button (`.github/FUNDING.yml`).

### Changed

- An exhaustive `switch` over `UpdateFailure` outside ScanCore must handle `.cancelled`.
- Packs run between `project-artifacts` and the generic rules, so some folders `app-caches` or `app-data-caches`
  listed now come from a pack rule, with a new candidate id (`<pack>:<path>`) and maybe a stricter safety (#85).
- Loading the 98 bundled packs takes about 7.5 ms in a release build; `fil rules list` about 14 ms (#85).
- Fil.app is part of this GPL-3.0 repository; `TRADEMARK.md` and `CONTRIBUTING.md` say so.
- A scan option sets the worker priority, used by the app's light mode; sizes are unchanged (#55).

## [0.3.0] - 2026-10-19

### Added

- `fil completion zsh|bash|fish` and a man page; the tarball and the Homebrew cask install both (#27, #45).
- `fil clean --json` prints the plan or the result as JSON (#42).
- `--` ends option parsing (#41).
- `FIL_TIMINGS=1` prints timing laps of the full scan; `scripts/bench.sh` measures scans and update rounds (#44, #51).
- The release workflow can push the Homebrew cask again for an existing release (#24).

### Changed

- Each command accepts only its own options (#9); `-j`, `--top` and the number of directories are validated (#10).
- Exit statuses have one meaning each: 1 error, 2 usage, 3 a failed clean item, 130 interrupted (#12).
- README and `--help` match the binary (#26).
- Faster full scans of trees with many folders or hard links: registry records are indexed by directory, children
  are looked up by name through an index, and hard links are claimed under one lock per directory (#16, #17, #18).
- The treemap lays out clone-aware sizes (#19).

### Fixed

- An incremental update tells a folder deleted and recreated under the same name from the old one and rescans it
  (#49).
- An incremental update fails, and a full scan runs instead, when the fseventsd log is missing changes; before, it
  could show stale sizes as current (#51).
- The release workflow pushes the Homebrew cask to the tap (#24).

## [0.2.0] - 2026-10-18

### Added

- `fil doctor` checks Full Disk Access and warns when a scan skipped an unreadable folder.
- Styled CLI output: live scan progress, size bars and a folder tree.
- Cleanup rules read paths from the tools themselves (`brew`, `docker`, `xcrun simctl`, ...) through
  swift-subprocess, never through a shell string.
- Firmlinked data and APFS clone families are counted once (`docs/design/02-size-accounting.md`).
- Snapshot format 6 records the cross-devices mode and the mounts seen during the scan (#5).
- `scripts/verify.sh` covers a volume mounted and unmounted inside the scanned root (#4).
- CI actions pinned by commit SHA, least-privilege workflow tokens and Dependabot (#23).
- The release workflow runs the build and tests before signing (#22).
- The release workflow renders, audits and installs the Homebrew cask before pushing it to the tap (#24).
- After an incremental update the skipped counters are labelled "as of full scan at HH:mm"; `denied` is always
  current (#15).
- One snapshot per root and mode, and `-v` says why a snapshot was not used (#33, #35).
- Regression tests for the scan engine, the CLI and the cleanup rules (#20, #21); `scripts/verify.sh` prints why
  an expected incremental run fell back (#47).
- `swift format lint --strict` runs in CI (#28).
- Design documents, roadmap and backlog under `docs/design/`; `docs/specs/` points to them (#37).
- `CHANGELOG.md`, issue form, pull request template and `CODEOWNERS`; the release notes come from the changelog.

### Changed

- `fil scan DIR` resolves `DIR` with `realpath` and rejects a missing path or a non-directory (#11).
- Errors end the program with a message instead of a crash (#1).
- `scripts/release.sh` quotes every expansion (#25).
- Removal commands are labelled permanent in `fil clean` output (#8).
- Removal commands time out and run in their own session; Ctrl-C stops a clean at once, exits 130 and never
  reports an interrupted command as done (#14).
- A dry run writes nothing: no snapshot and no `tool-paths.json` (#13).

### Fixed

- A volume mounted inside the scanned root is never counted, and mount and unmount events never add another
  volume's files (#4).
- Tool-reported cache paths can only select cache-like folders; the cache marker must be in the folder itself, and
  a damaged path cache is ignored (#2).
- Before moving an item to the Trash, every ancestor and the item's identity are re-checked; a symlinked default
  cache location is treated as careful; a move without a reported destination is no longer called a mix-up (#3).
- A strict scan ignores a snapshot with uncertain bytes (#32).
- Incremental updates never run on a data-volume root, map events of such a root by its firmlink path, and match
  mounts on data-volume roots (#5).
- The release checksum file names the tarball relatively, so `shasum -c` verifies it (#39).
- Folders whose names are not valid UTF-8 are scanned by their bytes (#6).
- A directory listing that stops early marks the folder incomplete instead of reporting a short size as exact (#7).
- A folder that disappears during a scan is no longer reported as unreadable (#34).
- Sizes on FAT and exFAT volumes, and of a volume mounted inside the root, match `du` (#48).
- `project-artifacts` ignores projects in the Trash (#38).

## [0.1.1] - 2026-10-18

### Added

- Release workflow: pushing a tag `vX.Y.Z` signs, notarizes and publishes the release and updates the Homebrew
  cask in `productdevbook/homebrew-tap`.

### Fixed

- `scripts/release.sh` waits until Gatekeeper can see the notarization ticket before the release is published.

## [0.1.0] - 2026-10-18

### Added

- First release. The `fil` command-line tool with `scan`, `list` and `clean`: a parallel `getattrlistbulk` scan
  whose sizes match `du`, incremental updates from FSEvents snapshots, and cleanup that moves items to the Trash.
- `scripts/release.sh` to build, sign with a Developer ID and notarize the arm64 tarball.
- Homebrew install instructions.

[Unreleased]: https://github.com/productdevbook/fil/compare/v0.7.1...HEAD
[0.7.1]: https://github.com/productdevbook/fil/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/productdevbook/fil/compare/v0.3.0...v0.7.0
[0.3.0]: https://github.com/productdevbook/fil/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/productdevbook/fil/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/productdevbook/fil/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/productdevbook/fil/releases/tag/v0.1.0
