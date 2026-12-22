# 07. Build and release

How Fil is built, checked, signed, notarized and published, and the repository files around that. The code
and the workflow files are the truth; this chapter describes them and gives the reasons. The app bundle is specified in
[09](09-app.md) §13 and §14, the rule packs in [11](11-rule-packs.md).

Status tags: **[Exists]** is in the repository today (file reference given), **[Change]** is a required change
to something that exists (reason and issue given), **[New]** is something that does not exist yet.
Secrets are named, never shown.

## 1. Swift package (`Package.swift`)

**[Exists]** `// swift-tools-version: 6.0`, package name `Fil`, `defaultLocalization: "en"`,
`platforms: [.macOS("27.0")]`. Apple Silicon only is a policy (CLAUDE.md), not a manifest setting; release builds pass
`--arch arm64`.

| Target | Kind | Path | Dependencies | Product |
|---|---|---|---|---|
| `ScanCore` | library | `Sources/ScanCore` | none | `.library(name: "ScanCore")` |
| `CleanCore` | library | `Sources/CleanCore` | `ScanCore`, `Subprocess` (swift-subprocess); plugin `RulePacksPlugin` | `.library(name: "CleanCore")` |
| `RulePackEmbed` | executable (build tool, not a product) | `Sources/RulePackEmbed` | none | none |
| `RulePacksPlugin` | build-tool plugin | `Plugins/RulePacksPlugin` | `RulePackEmbed` | none |
| `MapCore` | library | `Sources/MapCore` | `CleanCore` | `.library(name: "MapCore")` |
| `AppCore` | library (not a product) | `Sources/AppCore` | `ScanCore`, `CleanCore`, `MapCore` | none |
| `fil` | executable | `Sources/fil` | `CleanCore`, `ScanCore` | `.executable(name: "fil")` |
| `FilApp` | executable with resources | `Sources/FilApp` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore` | `.executable(name: "FilApp")` |
| `TestSupport` | library (not a product) | `Tests/TestSupport` | none | none |
| `ScanCoreTests` | test | `Tests/ScanCoreTests` | `ScanCore`, `TestSupport` | |
| `CleanCoreTests` | test | `Tests/CleanCoreTests` | `CleanCore`, `ScanCore`, `TestSupport` | |
| `FilTests` | test | `Tests/FilTests` | `fil`, `CleanCore` | |
| `AppCoreTests` | test | `Tests/AppCoreTests` | `AppCore`, `ScanCore`, `CleanCore`, `MapCore`, `TestSupport` | |
| `MapCoreTests` | test | `Tests/MapCoreTests` | `MapCore`, `CleanCore` | |

External dependency **[Exists]**: `https://github.com/swiftlang/swift-subprocess.git`, `exact: "1.0.2"`.
`Package.resolved` (version 3) pins it at revision `dbe21bd7dfd4ffef8c32588918542a8abfa1b54c` and its transitive
dependency `https://github.com/apple/swift-system` at `1.8.1` (`869129b7bf4ecc57b97d0193ad29690ca2134750`).
`Package.resolved` is committed.

## 2. Toolchain

- **[Exists]** Local: Xcode 27 with the macOS 27 SDK (`xcode-select -p` = `/Applications/Xcode.app/Contents/Developer`,
  Apple Swift 6.4, target `arm64-apple-macosx27.0.0` on the maintainer's machine). The bundled `swift format`
  is available (`swift format --version` prints `main`).
- **[Exists]** CI and release: GitHub-hosted runner label `xcode-27`, a preview image (macOS 27.0.1; Xcode 27.0,
  27.1, 27.2; arm64), the only hosted image with the macOS 27 SDK. Preview images are outside the Actions
  SLA. The `macos-*` labels (latest macOS 26) cannot build the package. Both workflows set
  `DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer` in one place each.
- **[Exists]** (F-106) A renamed Xcode path on the image fails at once: the "Toolchain" step of both workflows runs
  `test -d "$DEVELOPER_DIR"`, else prints `::error::… missing on this image` and the Xcodes that are there.

## 3. CI workflow (`.github/workflows/ci.yml`)

**[Exists]**

- `name: CI`. Triggers: `push` on `main` only, and `pull_request`. A pull request's commit is built once, not twice, and a
  tag is built by the release workflow (F-106).
- `permissions: contents: read`. `concurrency: group: ci-${{ github.ref }}`, `cancel-in-progress: true`.
- One job `build-and-test` (the name a required status check would use), `runs-on: xcode-27`, `timeout-minutes: 30`:

| Step | Runs | Fails when |
|---|---|---|
| checkout | `actions/checkout` by SHA, `persist-credentials: false` | |
| Toolchain | `DEVELOPER_DIR` check, SDK and Swift version | the Xcode path is missing |
| Format | `swift format lint --strict --recursive Package.swift Sources Tests` | any finding |
| Build (release) | `swift build -c release` | |
| Lint rule packs | `fil rules lint rules/packs/*.json`, all packs together; errors become annotations, warnings one notice | an error, or no packs |
| Time the bundled rule packs | the best of 10 runs of `fil rules list`, process start included | 100 ms or more |
| Test | `swift test` (if fseventsd misbehaves on the runner, `--skip FSEvents`) | |
| App bundle (ad hoc) | `scripts/build-app.sh`, `codesign --verify --strict`, the icon is there | |

- The timing step catches a pack load that grew several times, not the 20 ms budget of chapter 11 §5.3: the test that
  asserts that budget needs a release test build, which does not compile (the tests use debug faults).
- `scripts/verify.sh`, `scripts/verify-clean.sh` and `scripts/bench.sh` do not run in CI: they are run by hand before a
  release (section 13.1) and by `scan-tester`.

## 4. Verification scripts

All are bash (`#!/usr/bin/env bash`). The two `verify` scripts use `set -uo pipefail` **without** `-e` on purpose (they
count failures and keep going; a comment above the line says so); `bench.sh` uses `set -euo pipefail`. The `verify`
scripts build with `swift build -c release`, use `$ROOT/.build/release/fil`, create every fixture with `mktemp -d` under
`/private/tmp`, set `FIL_SNAPSHOT_DIR` to a private temp directory (never the real snapshot cache), and remove only
paths that start with their own prefixes (trap on `EXIT`; `INT`/`TERM` exit 130). Exit 0 = all pass, 1 = a failure or
build failure.

### 4.1 `scripts/verify.sh`: scan engine **[Exists]**

Checks `fil scan --porcelain` incrementally (FSEvents) against a full scan and against `du -skx`.

- Prefixes: fixtures `/private/tmp/fil-verify.`, snapshots `/private/tmp/fil-verify-snap.`. `FSEVENTS_WAIT=3` seconds.
- Probe (exit 2 if it fails): `fil scan <tmp> --porcelain` must print exactly one line matching
  `^mode=(full|incremental) alloc=N logical=N files=N dirs=N cloneaware=N shared=N( unreadable=N)?$`.
- Per scenario: setup -> baseline scan (must be `mode=full`) -> change -> sleep -> scan (the incremental run)
  -> `scan --full`. Checks:
  - incremental mode when the scenario expects it (`EXPECT=incremental`; `any` accepts a full fallback);
  - `alloc`, `logical`, `files`, `dirs`, `cloneaware`, `shared` equal between incremental and full;
  - full `alloc` == `du -skx` KiB x 1024;
  - `cloneaware + shared == alloc`;
  - for clone scenarios, `shared` equals an expected value computed from `stat -f %b` x 512.
- 19 scenarios: add files; delete dir tree; new nested dirs with files; grow existing file; rename dir;
  move file between dirs; delete 1 of 1000 files; hardlink: new link, old file (`any`); hardlink: delete owner
  link; hardlink: delete peer link; hardlink: new file, 2 links; no wait: rapid changes (wait 0);
  hardlink: grow via link A; hardlink: grow via link B; clone: new file, 2 clones; clone: old file, 2 new clones;
  clone: delete original; clone: grow one clone; mount: attach and detach a volume inside the root (a disk image made with
  `hdiutil`).
- Output: `PASS <name>  (...)` / `FAIL <name>: <diffs>`, then `N/M scenarios passed`.
- Changes without an event (chapter 03 §5.8) have no scenario here; `SilentChangeTests` covers them.

### 4.2 `scripts/verify-clean.sh`: `fil list` / `fil clean` **[Exists]**

Every `fil` call gets `--home <fixture>`. `clean --yes` really moves items to `~/.Trash`; the script then
removes exactly the Trash path `fil` printed, after checking it lies under `~/.Trash/`.

- Prefixes: `/private/tmp/fil-verify.`, `/private/tmp/fil-verify-outside.`, `/private/tmp/fil-verify-snap.`.
- Build retried up to 3 times, 10 s apart (another build may hold the lock).
- Fixture: DerivedData `a` 5,000,000 B; `x.xcarchive` 2,000,000; `Caches/com.example.app` 3,000,000;
  `Caches/com.apple.bird` 2,000,000; `Caches/Homebrew` 2,000,000; `Logs/foo` 2,000,000; `proj/node_modules`
  4,000,000 with a nested `node_modules`; `rust/target` 2,000,000; `Caches/tiny` 500,000; a symlink
  `Caches/link` to a 3,000,000 B directory outside the fixture.
- Checks (`PASS`/`FAIL` lines, then `N/M checks passed`):
  1. `fil list --json` parses; the candidate set is exactly the expected 8 ids; rule, safety, removal per
     candidate; the `com.apple.bird` note mentions macOS; tiny, link and nested `node_modules` absent; each
     candidate's `bytes` == `du -sk` x 1024; exit 0. (Run in `python3 -I`.)
  2. `fil clean xcode-archives` without `--yes` changes nothing (name, size, mtime of every entry).
  3. `fil clean xcode-archives --yes` (by rule id) keeps the `careful` archive.
  4. `fil clean xcode-derived --yes`: exit 0, output names a `~/.Trash` path that exists; the next `list` no
     longer shows the candidate.
  5. `fil clean xcode-archives:Library/Developer/Xcode/Archives/x.xcarchive --yes` (by candidate id) moves the
     careful archive to the Trash.
  6. A nonexistent id makes `clean` exit non-zero.

### 4.3 `scripts/bench.sh`: scan and update times **[Exists]**

Builds a fixture of 1,000,000 file names (or `--links N`, `--wide`), runs full scans interleaved with `du -skx` and
updates compared with `--full`, and prints medians with the machine and its load. Budget: chapter 01 §12; options and
results: chapter 01, As built.

## 5. Versioning

- **[Exists]** The single version constant is `let version = "X.Y.Z"` at `Sources/fil/main.swift:4`
  (0.7.1 when this was written). `fil --version` / `fil -V` print `fil <version>`; `build-app.sh` writes it to the app's
  Info.plist. Tags are `v<version>`.
- **[Exists]** Checks that keep them equal: the release workflow compares the tag with the constant before anything else
  (section 7); `scripts/release.sh` requires the constant to be the version it was given, and compares `fil --version` of
  the signed binary with it.
- **[Exists]** Scheme: Semantic Versioning. Before 1.0, a minor bump (`0.x.0`) may break the public API of the
  libraries or exit codes; porcelain fields are still only appended. Patch = fixes only.

## 6. `scripts/release.sh` **[Exists]**

zsh (`#!/bin/zsh`), `set -euo pipefail`. Usage `scripts/release.sh X.Y.Z`. Builds, signs and notarizes Fil.app and the
CLI; publishing is the workflow's job. In order:

1. Notary auth: if `FIL_NOTARY_KEY` is set, an App Store Connect API key (with `FIL_NOTARY_KEY_ID` and
   `FIL_NOTARY_ISSUER`, both required); otherwise a notarytool keychain profile (`FIL_NOTARY_PROFILE`, default
   `fil-notary`).
2. Guards: `main.swift` declares the version; `git status --porcelain` is empty.
3. Identity: `FIL_SIGN_IDENTITY`, or the SHA-1 hash of the first "Developer ID Application" identity (by hash, because the
   same certificate can be listed twice).
4. `swift build -c release --arch arm64` (all products).
5. Stage and sign the CLI: `codesign --force --options runtime --timestamp --identifier com.productdevbook.fil.cli`,
   verify, `fil --version` must print `fil X.Y.Z`.
6. Completions, written by the signed binary (`fil completion zsh|bash|fish`), none empty; `man/fil.1` copied.
7. `scripts/build-app.sh --cli <signed fil> --identity … --out dist`; `cmp` proves that `Contents/Helpers/fil` is the
   tarball's binary.
8. Notarize the app zip: `notarytool submit --wait --output-format json`. The `status` of the answer decides: anything but
   `Accepted` prints the answer and `notarytool log` and exits 1, before stapling (F-106). One submission covers the CLI
   too, which is code inside the app.
9. `stapler staple`, `stapler validate`, `spctl --assess --type execute` on the app.
10. Gatekeeper wait: up to 40 tries, 30 s apart, until `codesign -v --check-notarization -R=notarized` accepts the bare
    CLI. A bare Mach-O cannot be stapled, "Accepted" comes minutes before the online lookup finds the ticket, and a binary
    published earlier is killed on first run.
11. Archives in `dist/`: `fil-X.Y.Z-arm64.tar.gz` (`fil`, `completions/_fil`, `completions/fil.bash`,
    `completions/fil.fish`, `man/fil.1`) and `Fil-X.Y.Z-arm64.zip` (the stapled app).
12. One `.sha256` per archive with the relative file name, checked with `shasum -c`.

## 7. `.github/workflows/release.yml` **[Exists]**

Triggers: a pushed tag `v*`, and `workflow_dispatch` with the optional input `tap_version`. Top level
`permissions: {}`; `concurrency: group: release`, never cancelled. Four jobs, so the signing secrets, the write token and
the tap key never share one:

| Job | Runner, limit | Token | Secrets | Tag run | Manual run | Recovery run (`tap_version`) |
|---|---|---|---|---|---|---|
| `test` | `xcode-27`, 30 min | `contents: read` | none | yes | yes | no |
| `build` | `xcode-27`, 60 min | `contents: read` | certificate, notary key | after `test` | after `test` | no |
| `publish` | `ubuntu-24.04`, 10 min | `contents: write` | none | after `build` | no | no |
| `tap` | `xcode-27`, 20 min | `contents: read` | `TAP_DEPLOY_KEY` | after `publish` | no | yes, alone |

### 7.1 Release gates (`test`)

Nothing is signed unless all of these pass on the tagged commit, in this order:

1. **Version**: `main.swift` holds an `X.Y.Z`, and the tag is `v` + that version.
2. **Changelog**: `scripts/changelog-section.sh X.Y.Z` finds a non-empty `## [X.Y.Z] - date` section in
   `CHANGELOG.md`. The same
   script cuts the release notes later.
3. **Tag is on main** (tag runs): `git merge-base --is-ancestor "$GITHUB_SHA" origin/main`; the checkout has the whole
   history.
4. **Toolchain**, **format lint**, **release build**, **pack lint**, **`swift test`**, as in CI.

Chosen over "check that CI succeeded for the SHA", because it does not depend on the timing of another run. A manual run
passes the same gates but 3.

### 7.2 `build` and `publish`

- `build`: import the certificate into a temporary keychain with a random password; run `scripts/release.sh` with the API key
  in `$RUNNER_TEMP`; output `app_sha256` and `cli_sha256`; list both archives in the log; upload the artifact `release` (four
  files plus the unpacked completions and man page, 7 days). An `always()` step removes the keychain, `cert.p12` and
  `AuthKey.p8`.
- `publish` (a `push` event on a tag only): check both checksum files, write the notes (changelog section, install line,
  both SHA-256 values), `gh release create --verify-tag` with the two archives and their `.sha256` files.

### 7.3 `tap`

1. **Resolve the release.** A tag run takes the SHA-256 from `build`. A recovery run needs a version of at least 0.4.0 (the
   first cask template with an app), an existing tag and a release that is not a draft, and takes the value from the
   published `Fil-X.Y.Z-arm64.zip.sha256`, whose file name is checked.
2. **Tap.** Clone `productdevbook/homebrew-tap` over HTTPS with `brew tap`, then `brew trust`. The deploy key is used only by
   the final `git push`, with GitHub's host keys from `gh api meta` and `StrictHostKeyChecking=yes`.
3. **Refuse to downgrade the cask** (recovery runs only): a version below the one in the tap's `Casks/fil.rb` fails.
4. **Write the cask** from `packaging/homebrew/fil.rb.in` (section 13.3) and check the version line, the SHA-256 line and
   that no placeholder is left.
5. **Audit**: `brew audit --cask --strict --online`.
6. **Install smoke test**: install the cask; `fil --version`; `fil` links into `Fil.app/Contents/Helpers`; the app's version;
   `codesign`, `spctl` and `stapler validate`; a scan; uninstall. This also runs Gatekeeper on a quarantined download.
7. **Push.** When the rendered cask equals the published one, the job ends green with a notice and pushes nothing.
8. An `always()` step removes the key and the host keys.

If `tap` fails, the GitHub release exists and the old cask stays live: fix the cause and start a recovery run.

### 7.4 Limits

- A **tag** run does not compare its version with the tap: a tag for an older version than the published cask would take
  the cask back. Gate 1 only ties the tag to `main.swift`. Tag versions in order.
- The gates and the recovery changes of F-106 were tried on local fixtures. **No GitHub run has used them yet**, and
  `actionlint` was not run. The first tag after v0.7.1 is their first real run.
- Signing, notarization, the online audit and the smoke test run only in the workflow.

## 8. Secrets (names only)

| Secret | Used by | Content (description only) |
|---|---|---|
| `DEVELOPER_ID_CERTIFICATE_BASE64` | `build`, import step | base64 of the "Developer ID Application" certificate + private key as .p12 |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | `build`, import step | password of that .p12 |
| `ASC_KEY_P8` | `build`, notarize step | App Store Connect API private key (.p8 text) |
| `ASC_KEY_ID` | `build`, notarize step | its key id |
| `ASC_ISSUER_ID` | `build`, notarize step | its issuer id |
| `TAP_DEPLOY_KEY` | `tap` | SSH private key of a deploy key with write access to `productdevbook/homebrew-tap` |
| `GITHUB_TOKEN` (built in) | `publish`, `tap` (release lookups), CLA workflow | not a stored secret |

Local equivalents for `scripts/release.sh`: `FIL_NOTARY_KEY` (path to .p8), `FIL_NOTARY_KEY_ID`,
`FIL_NOTARY_ISSUER`, or `FIL_NOTARY_PROFILE`; optional `FIL_SIGN_IDENTITY`.

## 9. Contribution flow

- **[Exists]** `CONTRIBUTING.md`: `swift build`, `swift build -c release`, `swift test`, `scripts/verify.sh`
  before a PR; follow `CLAUDE.md` and the file's style; the three engine rules (no per-file syscalls on the
  hot path; sizes equal `du -skx`; never unlink user data); engine changes come with a before/after benchmark and a
  `du` comparison; one change per PR, tests added, what and why described; CLA required.
- **[Exists]** `CLA.md`: individual CLA modelled on the Apache ICLA (copyright and patent license incl. the right to
  relicense; representations). How it is signed, and what is wrong with that today: section 13.7.
- **[Exists]** Security reports go to GitHub Security Advisories (`SECURITY.md`, which covers the CLI, the libraries, AppCore
  and Fil.app); only the latest release and `main` get fixes. The advisory form works only while private vulnerability
  reporting is on (section 14).
- **[Exists]** New rule packs: `rules/README.md`, an issue form and a pull request template of their own (chapter 11).

## 10. Repository files

**[Exists]**

| Path | Purpose |
|---|---|
| `README.md`, `CHANGELOG.md` | what Fil is, install, usage, safety model; changes per release |
| `LICENSE`, `TRADEMARK.md` | GPL-3.0; name and logo policy |
| `CONTRIBUTING.md`, `CLA.md`, `SECURITY.md` | contribution rules and release steps, CLA text, vulnerability reporting |
| `CLAUDE.md`, `.claude/settings.json`, `.claude/agents/*.md` | conventions and engine rules; shared permissions; the agents `designer`, `macos-engineer`, `release-engineer`, `scan-tester` |
| `.gitignore`, `.git-blame-ignore-revs`, `.swift-format` | build output and local settings; the reformatting commit; formatter rules |
| `Package.swift`, `Package.resolved` | package manifest and pinned dependencies |
| `Sources/`, `Plugins/`, `Tests/` | code, build-tool plugin, tests (section 1) |
| `rules/` | `packs/*.json`, `rule-pack.schema.json`, contributor guide (chapter 11) |
| `scripts/verify.sh`, `verify-clean.sh`, `bench.sh` | section 4 |
| `scripts/build-app.sh`, `release.sh`, `changelog-section.sh` | app bundle (chapter 09 §13), sections 6 and 7 |
| `packaging/app/`, `packaging/homebrew/fil.rb.in` | Info.plist template, entitlements, Turkish strings of the bundle; cask template |
| `man/fil.1` | man page |
| `.github/workflows/ci.yml`, `release.yml`, `cla.yml` | sections 3, 7 and 13.7 |
| `.github/ISSUE_TEMPLATE/` | `bug.yml`, `feature_request.yml`, `rule-pack-request.yml`, `config.yml` |
| `.github/PULL_REQUEST_TEMPLATE.md`, `PULL_REQUEST_TEMPLATE/rule-pack.md` | pull request texts |
| `.github/CODEOWNERS`, `dependabot.yml`, `FUNDING.yml` | review owner, weekly updates, sponsor button |
| `docs/design/`, `docs/specs/` | design chapters; one-line pointers to chapters 02 and 04 (F-037) |
| `branding/` | `fil-icon.svg`, `fil-mark.svg` and PNG renders |

## 11. Why `scripts/release.sh` is as it is

**[Exists]** The script itself is section 6; these are the reasons behind it.

### 11.1 Quoting (#25)

Every expansion is quoted: unquoted ones are not split by zsh, but still subject to globbing, and break in another shell.

### 11.2 Notarization result (F-106)

A rejected submission used to show up only at stapling or after the 20-minute Gatekeeper wait. notarytool's exit status is
not trusted; the `status` in its JSON answer decides, and Apple's log is printed at once.

### 11.3 Completions and man page (#27, #45)

The completions come from the signed binary itself (`fil completion …`), so they match what ships; no static copies are
kept in the repository. The man page is the source file `man/fil.1`, copied. The cask installs them from the app bundle.

### 11.4 Checksum files

They hold relative names, one file each, so `shasum -c` works for whoever downloads both files (0.1.1 had an absolute
path in it).

## 12. Why the release workflow is as it is

**[Exists]** The workflow itself is section 7.

- (#22) Tests, lints and the version, changelog and branch checks run before a secret is in reach.
- (#23) Actions are pinned by SHA, the top level has no permissions, only `publish` can write, and `checkout` leaves no token
  in `.git/config`.
- (#24) The cask is rendered from a template instead of edited in place, audited and installed before the push. Host keys come
  from GitHub's API, never from trust on first use. Key files are removed in `always()` steps.
- (#28) Release notes come from `CHANGELOG.md`, not from `--generate-notes`.

## 13. Changes by issue

### 13.1 #22 Tests before release **[Exists]**

Section 7.1. The maintainer's checklist in `CONTRIBUTING.md` ("Releasing (maintainer)"):

1. Update `let version` in `Sources/fil/main.swift` and move `## [Unreleased]` entries in `CHANGELOG.md` to
   `## [X.Y.Z] - YYYY-MM-DD`.
2. Locally: `swift test`, `scripts/verify.sh`, `scripts/verify-clean.sh` (all must end with every check passed).
3. Commit `fil X.Y.Z` on `main`, push, wait for CI `build-and-test` to pass.
4. `git tag -a vX.Y.Z -m "fil X.Y.Z" && git push origin vX.Y.Z`.
5. After the workflow: `brew update && brew upgrade --cask fil && fil --version`.

### 13.2 #23 Pins, permissions, Dependabot **[Exists]**

- Every `uses:` names a full 40-character commit SHA followed by the tag as a comment. Resolve a tag with
  `gh api repos/<owner>/<repo>/git/ref/tags/<tag> --jq '.object.type + " " + .object.sha'`; if the type is
  `tag` (annotated), dereference with `gh api repos/<owner>/<repo>/git/tags/<sha> --jq .object.sha`. Never write a SHA from
  memory. In use: `actions/checkout` v4.4.0, `actions/upload-artifact` v4.6.2, `actions/download-artifact` v4.3.0,
  `contributor-assistant/github-action` v2.6.1.
- `.github/dependabot.yml`: weekly updates for `github-actions` (one group) and `swift`. Dependabot updates the SHA and the
  `# vX.Y.Z` comment together. A swift update changes `Package.swift` (`exact:`) and `Package.resolved`; CI must pass before
  merge.

### 13.3 #24 Cask template **[Exists]**

`packaging/homebrew/fil.rb.in` is the source of truth for the cask; the tap's `Casks/fil.rb` is generated output, never
edited by hand. Placeholders `@VERSION@` and `@SHA256@` (of the app zip). It installs `Fil.app`, links
`Contents/Helpers/fil` as `fil`, installs the man page and the bash, zsh and fish completions from the bundle, and
`zap` removes the snapshot folder, the app's preferences and its saved state (chapter 09 §14.3).

### 13.4 #25 Script quoting **[Exists]**

Section 11.1, and the comment above `set -uo pipefail` in the verify scripts (section 4). The comment at
`scripts/verify.sh:350` still names `~/Library/Caches/Fil`; the real default is
`~/Library/Caches/com.vucod.Fil/snapshots` (chapter 03 §6.1). **[Change]** (#25) Correct it with the next change to that
file: a wrong path in a safety comment.

### 13.5 #27 Completions and man page **[Exists]**

`fil completion bash|zsh|fish` prints the script (chapter 05); `man/fil.1` is mdoc source. `CompletionTests` and
`ReadmeParityTests` in `Tests/FilTests` keep them in step with the commands and options.

### 13.6 #28 Changelog, templates, formatter, branch protection

- **[Exists]** `CHANGELOG.md`, format "Keep a Changelog 1.1.0", header lines `## [X.Y.Z] - YYYY-MM-DD` exactly (the release
  gate looks for it), `## [Unreleased]` on top.
- **[Exists]** Issue forms `bug.yml`, `feature_request.yml` (F-106; Problem, Proposed behaviour, Alternatives; label
  `enhancement`) and `rule-pack-request.yml`. Blank issues are off (`config.yml`), which also links to the private
  advisories.
- **[Exists]** `.github/PULL_REQUEST_TEMPLATE.md` (what and why, checklist) and `PULL_REQUEST_TEMPLATE/rule-pack.md`.
  `.github/CODEOWNERS`: `* @productdevbook`.
- **[Exists]** `.swift-format`: 4 spaces, 120 columns, existing line breaks respected, five rules off. The reformatting commit
  is in `.git-blame-ignore-revs`. CI and the release lint `Package.swift`, `Sources` and `Tests`.
- **[Exists]** Branch protection (a GitHub setting, as the M12 review found it): one ruleset, on the default branch. The
  only status check it requires is `build-and-test`. There is no ruleset for tags.
- **[Change]** (owner, F-108, section 14) The ruleset should also block deletion and force pushes and require a pull
  request (whether it does was not recorded); bypass for the role "Repository admin", because the agent workflow of
  CLAUDE.md commits to `main` directly. The CLA status is not required (section 13.7).

### 13.7 #29 CLA check

- **[Exists]** `.github/workflows/cla.yml` (`contributor-assistant/github-action` v2.6.1 by SHA, `pull_request_target` and
  `issue_comment`; it never checks out pull request code; signatures on the branch `cla-signatures`). `CONTRIBUTING.md` and
  `CLA.md` section 6 describe it.
- **It does not work.** Since 2026-12-13 every `pull_request_target` run ends in `startup_failure`: GitHub blocks that
  event in public repositories unless an Actions policy allows it. The runs of October 2026 failed because the branch
  `cla-signatures` did not exist yet. The action it uses is archived.
- The hosted CLA Assistant is active as well and sets the status `license/cla`. For now that is the check that counts, and
  neither status is a required check.
- **[Change]** (owner decision, F-108) When the owner confirms the hosted one, `cla.yml` is removed, and `CONTRIBUTING.md`,
  `CLA.md` section 6 and this section change with it. Until then `cla.yml` stays untouched.

### 13.8 #30 Agent settings and CLAUDE.md **[Exists]**

`.claude/settings.json` allows only this project's build, test and check commands; personal entries go to
`.claude/settings.local.json`, which is gitignored. The four agent files have no list of unrelated tools, only
`disallowedTools: Agent` (chapter 08). **[Change]** (#30) The list still allows `scripts/check-completions.sh`, which does
not exist: remove the entry.

### 13.9 M12: checks before signing (F-106) **[Exists]**

Designed earlier and missing at 0.7.1; now built:

| Check | Where |
|---|---|
| tag = `main.swift`, changelog section, tag on `main`, format and pack lint before signing | section 7.1 |
| recovery run refuses a lower version and skips an unchanged cask | section 7.3, steps 3 and 7 |
| a rejected notarization stops with Apple's log | sections 6 (step 8) and 11.2 |
| `push` only on `main`; `DEVELOPER_DIR` check; lint covers `Package.swift`; pack load time | sections 2 and 3 |
| feature request form; `SECURITY.md` covers Fil.app and AppCore | sections 13.6 and 9 |

What they do not cover: section 7.4. The CLA decision is in section 13.7.

## 14. Steps only the repository owner can do

Tracked in F-108. Nothing in the repository can check them.

1. Complete the ruleset on `main` (section 13.6), and create one for tags `v*`, so that only the owner can create them.
2. Decide the CLA check (section 13.7).
3. Turn on private vulnerability reporting: `SECURITY.md` and the issue forms send reporters there.
4. Settings, Actions, "Workflow permissions" can be "Read repository contents": every workflow declares its own.
5. Dependabot alerts; topics.
6. Keep the six secrets of section 8 valid (certificate and API key expiry; write access of the deploy key). Moving them to
   a protected environment would put an approval before signing.
7. Hand-check the first release after F-106: the run passes every gate, `shasum -c` of both published files,
   `brew install --cask productdevbook/tap/fil`, `man fil`, tab completion in zsh.

## As built

- #23 (2026-10-18): actions pinned to the latest v4.x, not the newest majors (checkout v4.4.0, upload-artifact
  v4.6.2, download-artifact v4.3.0), to avoid untested major jumps; Dependabot proposes the majors.
- #24: `tap` taps `productdevbook/tap` with the deploy key, renders `packaging/homebrew/fil.rb.in` into it, audits
  and installs from the local tap, smoke-tests `fil --version` and `fil scan --porcelain`, then pushes. The
  template had no completion/man stanzas until #45.
  - v0.2.0 run 39158157151: `tap` failed at the host-key fetch (`curl https://api.github.com/meta` got 403 from the
    runner). The job now has `contents: read` and `GH_TOKEN: ${{ github.token }}` and uses `gh api meta --jq`;
    host keys are still pinned (`StrictHostKeyChecking=yes`), never trust-on-first-use. `/meta` needs no scope;
    `contents: read` is for the release lookups below.
  - Recovery path: a manual run with the `tap_version` input (`X.Y.Z`) skips `test`, `build` and `publish` and runs
    only `tap`. A step first checks that tag `vX.Y.Z` exists and its release is not a draft, downloads
    `fil-X.Y.Z-arm64.tar.gz.sha256` with `gh release download`, checks the file name and a 64-hex digest, and takes
    SHA256 from it; the render, audit, install and push steps are the tag path's. A manual run without the input is
    unchanged (builds, signs, notarizes, publishes nothing). `publish` now also requires a `push` event, so a manual
    run on a tag ref cannot release.
  - Recovery run 39159124092: `brew tap ... git@github.com:...` failed with `Permission denied (publickey)`; the
    key was never offered (Homebrew runs git with a filtered environment, so `GIT_SSH_COMMAND` is not passed
    through). The tap is now cloned over HTTPS (public repo, no key) and only the final `git push` goes to
    `git@github.com:productdevbook/homebrew-tap.git` (branch `main`) with the deploy key and the pinned
    `known_hosts`, which `GIT_SSH_COMMAND` carries to plain git.
- #45: the tarball is `fil`, `completions/_fil`, `completions/fil.bash`, `completions/fil.fish`, `man/fil.1`.
  `scripts/release.sh` writes the three completions with the signed binary (`fil completion zsh|bash|fish`, from
  #27, not static files as first planned) and copies `man/fil.1`, after the version check and
  before the archive; the checksum still covers the tarball.
  - Names: zsh is `_fil`, not the issue's `fil.zsh`. zsh finds a completion by the file name `_fil` on `fpath`, so
    a user unpacking the tarball by hand can use it as is. Checked in Homebrew's cask source
    (`cask/artifact/{zsh,bash,fish}completion.rb`): `zsh_completion` renames a source without a leading `_` to
    `_<basename without extension>`, so `fil.zsh` would also work, but `_fil` needs no rename. `bash_completion`
    drops the extension (`fil.bash` is installed as `fil`); `fish_completion` keeps `fil.fish`. `manpage` takes the
    section from `.1`.
  - Cask stanzas: `zsh_completion "completions/_fil"`, `bash_completion "completions/fil.bash"`,
    `fish_completion "completions/fil.fish"`, `manpage "man/fil.1"`, next to `binary "fil"`.
  - `build` lists the tarball (`tar -tzvf`) in its log, and the `release` artifact also holds the unpacked
    `completions` and `man` directories, so a manual run shows the files without extracting. `publish` still
    uploads only the tarball and its `.sha256`.
- #57 (09 §14): the release ships `Fil.app` with the CLI.
  - `scripts/release.sh` signs the CLI as `com.productdevbook.fil.cli`, runs `scripts/build-app.sh --cli ... --identity ...`
    (the app embeds that signed `fil`; `build-app.sh` no longer re-signs a CLI given with `--cli`, so
    `Contents/Helpers/fil` is byte-identical to the tarball's, and `release.sh` checks it with `cmp`), notarizes the app
    once, staples it, runs `stapler validate` and `spctl --assess --type execute`, waits for the Gatekeeper lookup of the
    bare CLI, then writes `fil-X.Y.Z-arm64.tar.gz` and `Fil-X.Y.Z-arm64.zip` (zipped after stapling) with one
    `.sha256` each, checked with `shasum -c` from `dist/`.
  - `release.yml`: `build` has 60 minutes and outputs `app_sha256` and `cli_sha256`; the artifact and the release hold
    four assets; the notes carry both SHA-256 values; `tap` uses the zip's checksum, recovery downloads
    `Fil-X.Y.Z-arm64.zip.sha256` and refuses a version below 0.4.0, and the install smoke test is the one of 09 §14.2.
  - Cask template: the stanzas follow Homebrew's order (`manpage`, `bash_completion`, `zsh_completion`,
    `fish_completion`), which `brew style` requires, not the order printed in 09 §14.3; the content is the same.
  - Checked locally without signing: `zsh -n`, the workflow's `run` blocks with `bash -n`, `ruby -c` and `brew style` on
    the rendered cask, an ad-hoc `build-app.sh`. Signing, notarization, `brew audit --online` and the smoke test run only in
  CI.
- F-106 (8950111, 3858f73, 0fb235e, 2bee89a, b803e98): sections 3, 6, 7 and 13.9 as described. Readings: the pack lint of the
  release writes plain output, only CI makes annotations; the changelog check is a script of its own
  (`scripts/changelog-section.sh`), used by the gate and the release notes; "unchanged cask" is decided after audit and
  smoke test, so a repeated recovery run still proves that the cask installs. The shell of the version, changelog,
  downgrade and unchanged-cask checks was tried on local fixtures; see section 7.4 for what was not run.

## Glossary additions

- **Developer ID**: Apple's certificate for signing software distributed outside the App Store; Fil.app and `fil` are signed
  with a "Developer ID Application" identity and the hardened runtime (`--options runtime`).
- **Notarization**: Apple's automated malware check of a signed binary (`xcrun notarytool submit`); the result is a
  ticket that Gatekeeper looks up.
- **Stapling**: attaching the notarization ticket to a file so Gatekeeper need not look it up online. Done for Fil.app; not
  possible for a bare Mach-O like `fil`, hence the wait until the ticket is visible online.
- **Gatekeeper wait**: the loop in `scripts/release.sh` that polls `codesign -v --check-notarization -R=notarized`
  up to 20 minutes before a release is published.
- **Tap / cask**: a Homebrew third-party repository (`productdevbook/homebrew-tap`, used as `productdevbook/tap`) and
  the Ruby file in it (`Casks/fil.rb`) that installs Fil.app and links `fil`.
- **Cask template**: `packaging/homebrew/fil.rb.in`, rendered by the release workflow into the tap's `Casks/fil.rb`.
- **Runner image `xcode-27`**: the GitHub-hosted preview macOS image with the macOS 27 SDK used by both workflows.
- **SHA pin**: referencing a GitHub Action by full commit SHA instead of a movable tag.
- **CLA check**: what tells whether a pull request's author has signed `CLA.md` (section 13.7: the hosted CLA Assistant today).
- **Release gate**: a check of the `test` job of the release workflow; nothing is signed or published unless all pass.
- **Recovery run**: a manual run with `tap_version` that updates only the cask, for a release already published.
