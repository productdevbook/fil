# 11 · Rule packs

M11 (v0.7.0), with the corrections of M12. App makers and anyone else add cleanup knowledge for their own apps by pull
request: "when the scan comes across this folder, it can be moved to the Trash". The format, the loader, the safety
checks, `fil rules` and the contributor flow are built, and so is the first catalog of packs (§13). Goal of the catalog:
the most complete list of safely deletable things on a Mac, each with a reason.

Status tags as everywhere: **[Exists]** (file reference), **[Change]** (reason, issue), **[New]**. Decisions D37–D54 and
D67 are collected in §12. File references without a folder are in `Sources/CleanCore/`.

## 1. Goal and scope

- **[Exists]** (`RulePack.swift`) A **rule pack** is a JSON file in `rules/packs/<pack id>.json`: one app or tool, a
  list of **entries**, each a set of folder (or large file) patterns relative to home with a kind, a safety, how the
  data comes back and why that is known. No code.
- **[Exists]** Packs are compiled into the binary (§5): a release contains only packs that were reviewed in a pull
  request, linted in CI and tested on fixtures.
- **[Exists]** A pack can only move items to the Trash, only below home, only under an allowed root (§3), never in an
  excluded subtree (§4), and the checks that protect built-in candidates protect pack candidates too (§4.4).
- **[Exists]** Packs add **precision and attribution**: many of their folders are already found by the generic rules of
  M10 (`app-caches` takes every `~/Library/Caches/<id>`, `app-data-caches` the Chromium layout). A pack claims them
  first (§6), so the row says whose data it is and what it is ("Slack · Cache"), and a pack may give a stricter safety
  than the generic rule did.
- Out of scope: tool commands (D38), anything outside home (the per-user cache folder `C` stays the built-in
  `app-data-caches` location E, D30), a user-local packs folder (D44), virtual machines and emulators (D22).

## 2. Pack format

### 2.1 Why JSON

**[Exists]** (D37) macOS reads JSON with no dependency, editors validate it against a JSON Schema (§9.3) and GitHub
renders a readable diff. YAML and TOML need a parser package; a Swift file per pack would be code a reviewer has to read
as code. Fil reads packs with its own strict parser (`PackJSON.swift:48`): a duplicate key is an error, where Foundation
silently takes the last value. Comments are not allowed in JSON; reasons go in `evidence` and `description`, which a
reviewer reads in the pack file.

### 2.2 Example

`rules/packs/discord.json` (here with an example handle in `maintainers`):

```json
{
  "$schema": "../rule-pack.schema.json",
  "schema": 1,
  "id": "discord",
  "name": "Discord",
  "bundleIds": ["com.hnc.Discord"],
  "homepage": "https://discord.com",
  "maintainers": ["octocat"],
  "summary": {
    "en": "Caches of the Discord app; Discord downloads or rebuilds them while it runs.",
    "tr": "Discord uygulamasının önbellekleri; Discord çalışırken bunları yeniden indirir veya oluşturur."
  },
  "entries": [
    {
      "id": "web-cache",
      "title": { "en": "Web cache", "tr": "Web önbelleği" },
      "kind": "cache",
      "safety": "safe",
      "paths": [
        "Library/Application Support/discord/Cache",
        "Library/Application Support/discord/Code Cache",
        "Library/Application Support/discord/GPUCache"
      ],
      "when": { "appRunning": "review" },
      "regenerates": { "by": "app", "how": "Chromium rebuilds its disk, code and GPU caches on next launch." },
      "evidence": [
        "https://www.chromium.org/developers/design-documents/network-stack/disk-cache/",
        "Electron keeps Chromium's per-profile caches in the app's userData folder; deleting them signs nobody out."
      ],
      "examples": {
        "match": ["Library/Application Support/discord/Cache", "Library/Application Support/discord/GPUCache"],
        "noMatch": ["Library/Application Support/discord/Local Storage", "Library/Application Support/discord"]
      }
    },
    {
      "id": "update-downloads",
      "title": { "en": "Downloaded updates", "tr": "İndirilmiş güncellemeler" },
      "kind": "update-downloads",
      "safety": "safe",
      "paths": ["Library/Caches/com.hnc.Discord.ShipIt"],
      "regenerates": { "by": "app", "how": "Squirrel.Mac downloads the next update again when one is available." },
      "evidence": ["https://github.com/Squirrel/Squirrel.Mac"],
      "examples": { "match": ["Library/Caches/com.hnc.Discord.ShipIt"] }
    }
  ]
}
```

### 2.3 Pack fields

**[Exists]** (`PackValidator.swift:229`) Unknown keys are an error (a typo such as `"safty"` must not silently fall
back to a default). `$schema` is the one key that is accepted and ignored.

| Key | Type | Required | Rule |
|---|---|---|---|
| `schema` | integer | yes | `1`. A loader that does not know the number rejects the pack (lint error; at run time the pack is skipped, §5.3). |
| `id` | string | yes | `^[a-z0-9]+(-[a-z0-9]+)*$`, 2–40 characters, equals the file name without `.json`, unique, not a built-in rule id (§6 list) and not `pack`, `rules`, `all` or `duplicates` (`Rules.reservedPackIds`, `PackPatterns.swift:47`). It is the pack's rule id (D50). |
| `name` | string | yes | The app's or tool's own name, 1–60 characters, not localized (`Slack`, `JetBrains IDEs`, `npm`). |
| `bundleIds` | array of string | no, ≤ 16 | Bundle ids of the app (and of its App Store or beta variants), 1–255 characters, no space, no `/`, no dot at the start or end. Used by the running-app check (§4.4). A pack for a command-line tool has none. |
| `appNames` | array of string | no, ≤ 16 | Names of running apps as macOS shows them, 1–60 characters, for the running check when there is no bundle id. Not process names (D67): a command-line tool is covered by the in-use check (§4.4). Refused as too generic: `node`, `java`, `python`, `python3`, `ruby`, `perl`, `sh`, `bash`, `zsh`, `electron`, `helper`. |
| `homepage` | string | yes | `https://` URL of the app or tool, at most 500 characters. |
| `maintainers` | array of string | yes, 1–20 | GitHub handles without `@`, `^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$`. Informational (D47, §9.5). |
| `summary` | object | yes | `{ "en": string, "tr"?: string }`, each 10–200 characters, one sentence a non-developer understands. Shown as the rule's explanation. A missing `tr` is a lint warning; the app falls back to `en`. |
| `entries` | array of object | yes, 1–50 | §2.4. |

Limits (`PackValidator.swift:37`): file size ≤ 64 KiB, 50 entries, 16 paths per entry; UTF-8, no byte-order mark.

### 2.4 Entry fields

**[Exists]** (`PackValidator.swift:310`)

| Key | Type | Required | Rule |
|---|---|---|---|
| `id` | string | yes | Same pattern as the pack id, unique in the pack. Selector `<pack id>/<entry id>` (§7.1). |
| `title` | object | yes | `{ "en", "tr"? }`, 2–60 characters: what the user sees on the row ("Web cache", "Old IDE versions"). |
| `description` | object | no | `{ "en", "tr"? }`, 1–300 characters: more detail about the entry. Read and validated **[Exists]**, but shown nowhere yet: **[New]** in `fil rules list --long` and `--json` (F-104) and in the app (F-105). |
| `kind` | string | yes | §2.6. |
| `safety` | string | yes | `safe`, `review`, `careful`; never less strict than the kind's floor (§2.6, D41). |
| `match` | string | no | `folder` (default) or `file`. `file` matches only entries of the large-file table (≥ 50 MiB, chapter 04 §12.1) and only kind `installers`, `models`, `offline-media`. |
| `paths` | array of string | yes, 1–16 | Path patterns, §3. |
| `when` | object | no | Conditions, §2.5. |
| `keepNewest` | integer | kind `old-versions` only, required there | 1–5, §2.7. |
| `regenerates` | object | yes | `{ "by": "app" \| "tool" \| "download", "how": string (10–200 chars) }`. `app`: the app makes it again by itself; `tool`: the tool makes it again on its next run; `download`: it comes back only by downloading it again. `download` caps safety at `review` (D41). |
| `evidence` | array of string | yes, 1–5 | Each an `https://` URL of at most 500 characters (vendor documentation, source code, issue) or a sentence of 20–300 characters giving the reason it regenerates. No URL at all is a lint warning, not an error: many apps document nothing. |
| `examples` | object | yes | `{ "match": [path…] (1–32), "noMatch": [path…] (0–32) }`, paths relative to home with no wildcards. `fil rules lint` checks them on a temporary fixture (§8.2). |

### 2.5 Conditions (`when`)

**[Exists]** (`PackValidator.swift:332`) All optional; all must hold.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `minBytes` | integer | 1,048,576 | A match smaller than this (`totalAlloc`; for a file its allocated size) is not reported. From 1 MiB to 2^50 bytes. |
| `minAgeDays` | integer | 0 | At least this many whole days must have passed since the newest modification time in the match's subtree (from the scan's folder facts, chapter 04 §12.1); for `match: file` since the file's own. 0–3650. For folders an app writes to all the time while they are useful. |
| `requireChildren` | array of string | `[]` | At most 8 child folder names (one name each, no `/` or `*`) that must exist directly below the match (e.g. `Cache_Data` for a Chromium `Cache`), so a folder with a common name is only taken in the expected layout. Folders only: the scan tree holds folders, and the key is refused with `match: file`. |
| `appRunning` | string | `review` | What happens while an app of `bundleIds`/`appNames` runs: `review` (the item is at least `review`, with note `app is running`) or `skip` (not reported). |

### 2.6 Kinds and safety floors

**[Exists]** (D41, `RulePack.swift:4-53`) The kind says what the data is; its floor is the least strict safety a pack
may give it. A pack may always be stricter. `regenerates.by: download` raises the floor to `review`. An entry with
`com.apple.` anywhere in a path component (an Apple component, `PackPattern.isApple`) has the floor `review` (D52), as
`app-caches` already does; this includes `243LU875E5.groups.com.apple.podcasts`. A folder that a `*` matched at run
time is held to the same rule.

| Kind | What | Floor | Label (en / tr) |
|---|---|---|---|
| `cache` | Disk, code, GPU, shader, thumbnail caches the app rebuilds | safe | Cache / Önbellek |
| `logs` | Log files | safe | Logs / Günlükler |
| `crash-reports` | Crash reports already sent or processed | safe | Crash reports / Çökme raporları |
| `temp` | Temporary files of finished work, copies of opened attachments | safe | Temporary files / Geçici dosyalar |
| `update-downloads` | Downloaded updates of the app itself (Sparkle, Squirrel, ShipIt) | safe | Downloaded updates / İndirilmiş güncellemeler |
| `web-offline-data` | Service Worker `CacheStorage`, offline copies of web apps | review | Offline web data / Çevrimdışı web verisi |
| `package-cache` | Downloaded libraries of a package manager | review | Package cache / Paket önbelleği |
| `build-output` | Build products a tool rebuilds (outside projects) | review | Build output / Derleme çıktısı |
| `old-versions` | Data folders of older versions of the same app (§2.7) | review | Old versions / Eski sürümler |
| `models` | Downloaded machine-learning models | review | Downloaded models / İndirilmiş modeller |
| `offline-media` | Songs, podcasts, videos downloaded for offline use | review | Offline media / Çevrimdışı medya |
| `installers` | Installer images kept after use (`.ipsw`, bundled `.dmg`) | review | Installers / Yükleyiciler |

There is no kind for settings, documents, messages, accounts or sign-ins: those are never pack material.

### 2.7 Old versions (`keepNewest`)

**[Exists]** (D51, `RulePacks.swift:361`) For apps that keep one data folder per version
(`Library/Caches/JetBrains/IntelliJIdea2025.2`, `…/IntelliJIdea2025.3`). The kind requires `keepNewest`. The matches
of one pattern under the same parent are grouped by their **product name** (`RulePacks.productName`): the folder name
with its trailing version removed (the longest suffix matching `[0-9][0-9.\-_]*`, after an optional separator `-`, `_`
or space). In each group the `keepNewest` folders with the newest subtree modification time are not reported; the rest
are. A name without a version is never reported by an `old-versions` entry. Example: `IntelliJIdea2025.2`,
`IntelliJIdea2025.3`, `PyCharm2025.3` with `keepNewest: 1` → only `IntelliJIdea2025.2`.

## 3. Path patterns

### 3.1 Syntax

**[Exists]** (D39, `PackPatterns.swift:86-281`, `:385`) A pattern is a path relative to home, components separated by
`/`.

- A component is a literal name, or contains `*`, which matches any run of characters inside one component
  (`Profile *`, `*.ipsw`, `*`). No `?`, `[`, `{`, `**`, backslash or escape. At most 3 components with `*`.
- Matching is Fil's own (`PackPattern.Glob`): it ignores case and Unicode normalization, because APFS volumes on a Mac
  do so by default.
- Refused: an absolute path, a leading `~`, an empty component (`a//b`, trailing `/`), `.` or `..` as a component, a
  NUL or control character, more than 12 components, more than 255 bytes.
- The **owner part** (§3.2: up to and including the component that names the app) is literal: no `*`. So every
  pattern belongs to one named app or tool and a reviewer sees whose data it is.
- A last component that is only `*` is allowed only for kinds `logs`, `crash-reports` and `old-versions`
  (`Library/Logs/JetBrains/*`, `Library/Caches/JetBrains/*`); the literal owner part keeps it inside one app.

### 3.2 Allowed roots and minimum depth

**[Exists]** (`PackPattern.root`, `PackPatterns.swift:294`) A pattern must start with one of these roots and have at
least the minimum number of components. Anything else is a lint error and is never loaded.

| Root (owner part in `<>`, literal) | Minimum components | Example | Notes |
|---|---|---|---|
| `Library/Caches/<x>` | 3 | `Library/Caches/com.spotify.client` | |
| `Library/Logs/<x>` | 3 | `Library/Logs/JetBrains/*` | kinds `logs`, `crash-reports` only |
| `Library/Application Support/<App>/<y>` | 4 | `Library/Application Support/Slack/Cache` | never the app's whole folder |
| `Library/Containers/<id>/Data/Library/Caches` | 6 | `Library/Containers/com.microsoft.teams2/Data/Library/Caches` | |
| `Library/Containers/<id>/Data/Library/Application Support/<App>/<y>` | 8 | | not for `com.apple.*` containers |
| `Library/Containers/<id>/Data/tmp` | 5 | | kind `temp` only; not for `com.apple.*` containers |
| `Library/Group Containers/<g>/<y>` | 4 | | |
| `Library/Group Containers/<g>/Library/Caches` for an Apple group | 5 | `Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Caches` | nothing else in an Apple group |
| `Library/Developer/<x>/<y>` | 4 | `Library/Developer/Xcode/DocumentationCache` | |
| `Library/iTunes/<x>` | 3 | `Library/iTunes/iPhone Software Updates` | kind `installers` only |
| `.<tool>/<y>` (a top-level hidden folder) | 2 | `.bun/install/cache` | not the hidden folders of §4.1 |
| `.cache/<tool>/<y>`, `.config/<tool>/<y>`, `.local/<tool>/<y>` | 3 | `.cache/huggingface/hub` | many tools share these folders, so the owner part includes the tool |
| `.local/share/<tool>/<y>`, `.local/state/<tool>/<y>` | 4 | `.local/share/NuGet/http-cache` | as above |
| `<toolhome>/<y>` for `Rules.toolHomes` (`go`, `miniconda3`, `miniforge3`, `mambaforge`, `anaconda3`) | 2 | `miniconda3/pkgs` | |

Named Apple exception (the only path in an Apple container outside `Caches`):
`Library/Containers/com.apple.mail/Data/Library/Mail Downloads` (kind `temp`: copies of attachments that were opened;
the messages keep the originals). The root is supported; no bundled pack uses it (§13.7). Adding another needs an
owner decision.

No root covers `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`, `Applications`, the cloud
folders or any other non-hidden top-level folder of home: those hold the user's own files.

### 3.3 Matching at run time

**[Exists]** (`RulePacks.run`, `RulePacks.swift:107`; `walk`, `:264`) Patterns are matched on the scan tree, never by
listing the disk (the M10 rule of chapter 04 §12): from the home node, each component selects the child folders whose
name matches. With `match: file` the large-file table is searched for files whose folder matches all components but
the last and whose name matches the last. `RulePacks.run` builds the candidates itself, with the checks of §4.4.
Matches are taken top-most first: a match inside another match of the same pack is part of it and not reported twice.

## 4. Safety model

Non-negotiable; none of it can be turned off by a pack.

### 4.1 Exclusions (D40)

**[Exists]** `Rules.packExcludedSubtrees` (`PackPatterns.swift:6`) = the M10 list `Rules.excludedSubtrees`
(`Rules.swift:171`), plus the subtrees below. The package suffixes `Rules.excludedPackageSuffixes` (`Rules.swift:181`)
are refused as well.

- Personal data: `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`, `Applications`,
  `Library/Mobile Documents`, `Library/CloudStorage`, `Library/Mail`, `Library/Messages`, `Library/Keychains`,
  `Library/Accounts`, `Library/Cookies`, `Library/Calendars`, `Library/Safari`, `Library/Preferences`,
  `Library/Application Support/MobileSync` (iOS device backups, D49), `Library/Application Support/AddressBook`,
  `Library/Application Support/CloudDocs`, `Library/Application Support/FileProvider`,
  `Library/Application Support/Google/DriveFS`, `Library/Application Support/com.apple.TCC`,
  `Library/Containers/com.apple.Notes`, `Library/Group Containers/group.com.apple.notes`.
- Secrets and repositories: `.ssh`, `.gnupg`, `.aws`, `.kube`, `.docker` (already in M10), `.password-store`.
- Virtual machines and emulators (D22), already in the M10 list: `.android`, `.orbstack`, `.lima`, `.colima`,
  `.vagrant.d`, UTM, Parallels, VMware, Docker data, `Library/Developer/CoreSimulator`, Claude `vm_bundles`.

**Denied component names** (`Rules.deniedComponentNames`, `PackPatterns.swift:20`), anywhere in a pattern or in a
matched path, case-insensitive: `Local Storage`, `Session Storage`, `IndexedDB`, `databases`, `File System`,
`Cookies`, `Network` (Chromium keeps cookies there), `Extensions`, `Local Extension Settings`, `Sync Data`,
`Keychains`, `Preferences`, `Backup`, `Backups`, `.git`, `.ssh`, `.gnupg`. These hold sign-ins, site data, extensions,
settings or backups.

### 4.2 Checked both ways, twice

**[Exists]** At lint time (`PackPattern.exclusionErrors`, `PackPatterns.swift:419`; §8.2) and again at run time
(`Rules.packExclusion`, `PackPatterns.swift:67`; `RulePacks.descendantFacts`, `RulePacks.swift:297`):

1. **Inside:** no pattern and no matched path is at or below an excluded subtree, has a denied component or a
   component with a package suffix. At lint time a pattern with `*` is also refused when it *can* name a denied
   folder; a component that is only `*` is left to the run-time check, and so is one that ends in `*` for package
   names.
2. **Around:** no pattern and no matched folder is an ancestor of an excluded subtree. At lint time two components
   meet when some name matches both (`*` in either). At run time the descendants of the match are also walked in the
   scan tree: a `.git` folder or file, `.ssh`, `.gnupg` or a package below refuses every kind; another denied name
   below refuses every kind except `package-cache` and `models` (D53). Those two hold third-party files under names
   their authors chose (an npm package `cookies`, a crate's `extensions` folder). A denied name in the pattern or the
   matched path itself always refuses.
3. **Shared locations:** no pattern equals or is an ancestor of a shared location (`Rules.sharedLocations`,
   `Rules.swift:276`), home, or `Library`.
4. **Git** (run time, `RulePacks.insideRepository`, `RulePacks.swift:320`): a match inside a git repository (an ancestor
   below home, or the match itself, has a `.git` child folder or the `.git` marker bit of chapter 04 §12.1) is not
   reported. No `git` runs for packs: app data is never in a repository, so finding one means the pattern hit the wrong
   place.

A pack that fails 1–3 at lint time is refused as a whole. A match that fails 1–4 at run time is dropped silently in
`fil list` and listed with its reason by `fil rules test` (§7.2).

### 4.3 Trash only, no code (D38)

**[Exists]** Every pack candidate has `removal: .trash`. Packs have no `command`, no script, no URL to fetch, no
environment variable: a JSON review cannot show what an argv would do on every Mac, a command removal is permanent
(pillar 2), and a tool that has its own cleaning command gets a hand-written Swift rule with tests, as Go, Docker and
`simctl` have. Everything a pack finds can be put back from the Trash.

### 4.4 The checks every pack candidate goes through

**[Exists]** In this order (`RulePacks.swift:155-259`):

1. Pattern match on the tree (§3.3), `requireChildren`.
2. Below home, not claimed, no claimed descendant (chapter 04 §4.1, §4.2); at least `minBytes` (≥ 1 MiB).
3. Exclusions both ways and the git check (§4.2).
4. `lstat`: a plain folder (or for `match: file` a regular file with one link) on the home device, the item the scan
   saw; its identity is recorded (`FileID`) for the Trash re-check of chapter 04 §7.2.
5. In use: a process of this user has a file, its working directory or root below it (`isInUse`, chapter 04 §12.15) →
   not reported.
6. Running app (`RulePacks.appRuns`, `RulePacks.swift:335`): a running bundle id equals an entry of `bundleIds` or
   starts with it and `.` (helpers), or a running app's name equals one of `appNames`; case is ignored. With
   `appRunning: skip` → not reported.
7. `minAgeDays`, then `keepNewest` (§2.7).
8. Safety = the entry's safety, never below the floor, at least `review` while the app runs (note `app is running`) or
   when the matched path has an Apple component.

A match that a check declines is still claimed by the pack, so no generic rule after the packs offers the same folder
instead. Not claimed: a match without a required child, one that is already claimed, and one that changed since the
scan.

The Trash re-check of chapter 04 §7.2 runs again right before the move, as for every candidate.

## 5. Where packs live and how they load

### 5.1 In the repository

**[Exists]**

```
rules/
  README.md                 how to write a pack (§9.1)
  rule-pack.schema.json     JSON Schema, draft 2020-12 (§9.3)
  packs/
    discord.json
    jetbrains.json
    …
```

### 5.2 Compiled into the binary (D43)

**[Exists]** A SwiftPM **build-tool plugin** `RulePacksPlugin` (`Plugins/RulePacksPlugin/`) runs a small executable
target `RulePackEmbed` on every `rules/packs/*.json` (declared as input files, so a changed pack rebuilds) and writes
`BundledPacks.swift` into the plugin work directory: `enum BundledPacks { static let sources: [(file: String, base64:
String)] }`, each file as a Base64 string. `CleanCore` uses the plugin. `RulePackEmbed` validates nothing (D54). No
dependency, no generated file in git (so catalog pull requests never conflict on it), no resource bundle next to the
`fil` binary (the CLI tarball and the cask's `Contents/Helpers/fil` link stay single files).

Why not the alternatives: a resource bundle (`Bundle.module`) must sit next to the executable and breaks the
symlinked CLI; `.embedInCode` resources must live inside the target's folder (`Sources/CleanCore/`), not in `rules/`;
a checked-in generated Swift file conflicts in every parallel catalog pull request.

### 5.3 Loading

**[Exists]** `RulePacks.bundledFiles` (`RulePacks.swift:56`, static, decoded once on first use) holds every bundled
file; `RulePacks.bundled` (`:71`) the packs that validated, in id order. Each source passes
`PackValidator.validateForLoading` (`PackValidator.swift:85`, D54): the errors of §8.2 1–7 for one file, without
warnings and without checking the examples. A bundled pack that fails is skipped, never half-loaded, and listed by
`fil rules list` as `invalid: <first error>`; a test (`RulePackTests.bundledPacksAreValid`) runs the full validation
and makes that impossible in a release.

Budget: decoding all packs costs less than 20 ms in a release build. The timing test asserts that number only in a
release test build, which does not compile today; in a debug build its bound is 250 ms. CI therefore times the release
binary: the best of 10 runs of `fil rules list`, process start included, stays under 100 ms
(`.github/workflows/ci.yml`).

### 5.4 No user-local packs in v0.7.0 (D44)

**[Exists]** Fil does not read packs from `~/.config/fil/rules/` or anywhere else at run time. Reason: any program that
can write a file in home could plant a pack and have Fil, a tool the user trusts, suggest moving their project folders
to the Trash with a friendly title. Authors try a pack with `fil rules test <file>` (§7.2), which only lists. A local
folder with every candidate capped at `review` and marked "local pack" is an open question (§12, Q1).

## 6. Order and claims

**[Exists]** (D42, `Rules.swift:153`, `:158`) Rule order (also in chapter 04 §12.11):

`xcode-derived`, `xcode-device-support`, `simulators-unavailable`, `simulator-runtimes`, `xcode-archives`,
`android-system-images`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, **every pack in id order**,
`tagged-caches`, `app-caches`, `app-data-caches`, `logs`, `docker`, `old-installers`, `large-old-files`, `trash`.

- **Specific built-in rules win.** The rules before the packs know a tool (they ask it, or read its layout exactly)
  and some remove by command; they claim first. A pack pattern at or below a path they claim is a lint error ("claimed
  by built-in rule `<id>`; the pack would never report it"); the list is `Rules.builtinClaims`
  (`PackPatterns.swift:28`): `Library/Developer/Xcode/DerivedData`, `Library/Developer/Xcode/*DeviceSupport`,
  `Library/Developer/Xcode/Archives`, `Library/Android/sdk/system-images`, `Library/Caches/Homebrew`, `.npm/_cacache`,
  `.npm/_npx`, `Library/pnpm/store`, `Library/Caches/Yarn`, `go/pkg/mod`, `Library/Caches/go-build`,
  `Library/Caches/pip`, `.cache/uv`, `.cargo/registry/cache`, `.gradle/caches`, `Library/Caches/CocoaPods`. A custom
  location a tool reports at run time is claimed first anyway.
- **Packs before the generic rules.** `tagged-caches`, `app-caches`, `app-data-caches`, `logs` and the file rules find
  the same folders without knowing whose they are; a pack claims them first and gives them a name. The claim rule of
  chapter 04 §4.2 then keeps a parent from being reported as a whole: when the Chrome pack claims
  `Library/Caches/Google/Chrome/Default/Cache`, `app-caches` no longer offers `Library/Caches/Google` (which also holds
  other Google apps' caches).
- **Between packs.** Two bundled packs whose patterns can match the same path, or one inside the other, are a lint
  error (CI lints all packs together, §8.2). At run time the first pack in id order claims; a path is reported once.
- A pack may be **stricter** than the generic rule it shadows (`ms-playwright`: `app-caches` says `safe`, the
  Playwright pack says `review` because the browsers download again). It cannot be looser than its kind's floor.

## 7. Command line

### 7.1 `fil list` and `fil clean`

- **[Exists]** Each pack is one rule (D50): rule id = pack id, title = pack `name`, explanation = `summary.en`.
  `fil list` prints a pack's section like any rule, with the attribution on the header line:

  ```
  Discord  412.3 MB  3 items · discord · rule pack by @octocat
    Caches of the Discord app; Discord downloads or rebuilds them while it runs.
    301.0 MB  safe    ~/Library/Application Support/discord/Cache  Web cache
               id discord:Library/Application Support/discord/Cache -> trash
  ```

  The note column shows the entry title (English) unless a note applies (`app is running`).
- **[Exists]** `fil list --json`: every candidate has `pack`: `null` for built-in rules, else
  `{ "id", "entry", "name", "kind", "title" }` (`title` English); the items of `fil clean --json` carry it too. Keys
  only added (pillar 4). Candidate ids keep the form `<rule id>:<path relative to home>`, e.g.
  `discord:Library/Application Support/discord/Cache`.
- **[Exists]** Selectors (chapter 04 §8.1): `<pack id>` selects the pack's candidates minus `careful`, as a rule id
  does; `<pack id>/<entry id>` selects that entry's candidates minus `careful`. A candidate id selects one item.
- `--timings` lists each pack as its own rule.

### 7.2 `fil rules`

**[Exists]** (`Sources/fil/RulesCommand.swift`) A command with four subcommands. Usage errors exit 2 as everywhere
(chapter 05 §1.4, §7).

| Command | What it does | Exit |
|---|---|---|
| `fil rules list [--long] [--json] [--no-color]` | Every rule in run order: built-in (`built-in`) and packs (`pack`, entries count, maintainers, `invalid: <reason>` if skipped). `--long` adds each entry with kind, safety, title and patterns. `--json`: `{ "rules": [{ "id", "kind": "built-in" \| "pack", "name", "entries": [{ "id", "title", "kind", "safety", "paths" }], "maintainers", "error" }] }`. **[New]** (F-104) The entry's `description` in `--long` and `--json`. | 0 |
| `fil rules lint <file>...` | Validates each file (§8.2) and all given files together (overlaps between packs, duplicate ids). One line per finding: `<file>: <JSON path>: error: <message>` or `warning:`. Last line `<n> errors, <m> warnings in <k> files`. | 0 no errors, 1 errors or an unreadable file, 2 usage |
| `fil rules test <file> [--home DIR] [--json] [--no-color]` | Lints the file (errors → exit 1), then loads the tree as `fil list` does and runs the built-in rules that run before the packs and this pack only (`Cleanup.testPack`, `Engine.swift:92`). Prints the pack's candidates as `fil list` does, then every path a pattern matched that was **not** listed, with its reason (below). `--json`: `{ "file", "findings", "home", "candidates", "notListed": [{ "entry", "path", "reason" }] }`. Writes no snapshot and no tool-path cache, never moves anything; there is no `--yes`. | 0, 1 lint errors or an unreadable file, 2 usage, 130 interrupted |
| `fil rules schema` | Prints the JSON Schema bundled with this binary (same text as `rules/rule-pack.schema.json`). | 0 |

Reasons (`PackMissReason`, `RulePacks.swift:5`): `claimed by <rule>`, `excluded (<subtree or name>)`,
`inside a git repository`, `in use`, `under <n> bytes`, `changed <n> days ago (minAgeDays <m>)`,
`kept: newest of <product>`, `no version in the name`, `missing <child>`, `app is running`,
`not a plain folder or file on the home volume`.

`fil rules test` does not report overlaps with other packs; `fil rules lint` with all files does. Help text,
completions (zsh, bash, fish; also `<pack>/<entry>` selectors) and the man page (`man/fil.1`) cover `rules` and its
subcommands (chapter 05 §8).

## 8. Validation (`PackValidator`)

### 8.1 Where it runs

**[Exists]** One implementation in CleanCore: `fil rules lint`, `fil rules test`, the loader (§5.3) and the tests use
it.

### 8.2 Checks

**[Exists]** Errors (the pack is refused):

1. JSON parses with the strict parser (no duplicate key, at most 32 levels); top level is an object; no unknown key at
   any level; types as in §2.3–§2.5; limits (size, counts, lengths).
2. `schema` is 1; ids match their patterns; the file name equals the id; entry ids unique; the pack id is not a
   built-in rule id or reserved word.
3. Every pattern passes §3.1 and §3.2 for its kind and `match`.
4. Exclusions both ways, shared locations, denied names (§4.2 1–3).
5. Safety not below the kind's floor, `download` cap, Apple-component floor (§2.6).
6. `keepNewest` with `old-versions` and only there; `match: file` only with its three kinds and without
   `requireChildren`; `regenerates.by` present.
7. Not at or below a built-in claim (§6); across the files given, no two packs' patterns overlap.
8. **Examples on a fixture.** A temporary home is built with one folder per `examples.match` and
   `examples.noMatch` path (each holding a 1 MiB file so sizes pass; `requireChildren` folders created for matches);
   the pack runs on a real scan of it with size, age, running, in-use and the `keepNewest` count off. Every `match` path
   must be a candidate of that entry; no `noMatch` path may be a candidate of any entry. Example paths have no
   wildcards; a `match` path must pass §4.2 (a `noMatch` path may name an excluded folder, to prove it is not taken).

Warnings (reported, the pack loads; `PackValidator.swift:441`): no `tr` text, no URL in `evidence`, a pattern
`Library/Caches/<x>` or a Chromium cache layout that a generic rule already finds with the same safety (the pack only
adds attribution, which is fine, but the reviewer should know).

## 9. Contributor flow

### 9.1 `rules/README.md`

**[Exists]** The author's guide, linked from `CONTRIBUTING.md` and the README: what a pack is, the safety rules of §4 in
plain words, the format with the example of §2.2, the kinds table, how to find the folders (`fil scan ~ --top 50`,
the Disk Map), how to test (`fil rules lint`, `fil rules test`), what evidence is accepted, and what is never accepted
(D49 list).

### 9.2 Pull request template

**[Exists]** `.github/PULL_REQUEST_TEMPLATE/rule-pack.md` (linked as `?template=rule-pack.md` from `rules/README.md`):

- App or tool, version(s) checked, macOS version, maintainer handles; the app's maker or a user of it.
- For each entry: what the folder holds, how it comes back (`regenerates`), evidence link or reasoning.
- Output of `fil rules lint` and of `fil rules test` for the pack on the author's Mac (paths may be redacted).
- Checklist: Trash-only; nothing under Documents, Desktop, cloud folders, mail, messages, backups, VMs or emulators;
  no sign-in, cookies or site data; `examples` cover every entry; lint of all packs has no errors; `CHANGELOG.md`
  updated; CLA signed.

An issue template `.github/ISSUE_TEMPLATE/rule-pack-request.yml` lets users ask for a pack (app, folder, size seen).
Label `rule-pack`.

### 9.3 JSON Schema

**[Exists]** `rules/rule-pack.schema.json`, draft 2020-12, describing §2.3–§2.5 (types, enums, patterns, limits,
`additionalProperties: false`). Its text is generated in Swift (`PackSchema.text`, enums taken from the Swift enums);
a test compares the file byte for byte, and `fil rules schema` prints the same. Packs point to it with
`"$schema": "../rule-pack.schema.json"` so editors complete and check fields. The schema is for editors;
`PackValidator` is the authority (the schema cannot express §3.2, §4 or §8.2 7–8).

### 9.4 CI

**[Exists]** `.github/workflows/ci.yml`, after the release build: `.build/release/fil rules lint rules/packs/*.json`
(all packs together, so overlaps between packs are caught); errors become annotations on the pack file. `swift test`
runs `RulePackTests`. The workflow has no path filter, so a pull request that only touches `rules/` runs the same job.

### 9.5 Maintainers and review (D47)

**[Exists]** `maintainers` names who knows the app's data; it is shown by `fil list`, `fil rules list` and in the app.
It is not turned into `CODEOWNERS` entries: GitHub ignores code owners without write access, and the repository owner
reviews every pack anyway (`* @productdevbook`, `.github/CODEOWNERS`). A change to a pack by someone else should
mention its maintainers (`rules/README.md` asks for it). An app maker who wants to be the maintainer adds themselves
in their first pull request.

### 9.6 `CONTRIBUTING.md`

**[Exists]** A short section "Rule packs": what they are, the link to `rules/README.md`, and the pull request template
with its two command outputs and the evidence.

## 10. The app

**[Exists]** (F-087; `Sources/AppCore/CleanupList.swift:55-101`, `Sources/FilApp/Words.swift:55-78`)

- The Cleanup tab builds its groups from `Rules.all`, so pack rules appear without new grouping code. A pack group's
  header is the pack `name`; under it a caption "Rule pack by @a, @b" (`Rule pack by %@` /
  `%@ tarafından kural paketi`), and the pack `summary` in the user's language (`tr` if present and the app runs in
  Turkish, else `en`).
- A row shows the entry `title` (localized the same way) and the kind label (§2.6, from the String Catalog:
  `pack.kind.<kind>` with `tr`); the hover help says "Rule by <pack name>". `app is running` replaces the title as the
  note as for built-in rules.
- **[New]** (F-105) The entry's `description` is shown in the app; today no view reads it.
- Built-in rule groups keep `rule.<id>.title`; pack groups have no catalog key of their own (the text comes from the
  pack). `CatalogTests`: every built-in rule needs its keys; every `PackKind` needs `pack.kind.<kind>` with `tr`; the
  caption key exists with `tr`.
- **[Change]** (F-105, §12 question 12) `rule.logs.title` says "Kayıtlar" in Turkish while the kind label says
  "Günlükler"; both become "Günlükler".
- Selection, confirmation, removal and progress are unchanged: pack candidates are ordinary Trash candidates.

## 11. Tests and budget

**[Exists]** All on fixtures (`TestSupport`), never the real home, Trash or a running app:
`Tests/CleanCoreTests/RulePackTests.swift`, `Tests/FilTests/RulesCLITests.swift`,
`Tests/AppCoreTests/PackGroupTests.swift`.

| Test | Covers |
|---|---|
| decoding: the §2.2 example loads; an unknown key, `schema: 2`, a file name ≠ id, a built-in id, duplicate entry ids → the expected error with its JSON path | §2.3, §8.2 1–2 |
| patterns: `/abs`, `~/x`, `a/../b`, `a//b`, `**`, `?`, 13 components, `*` in the owner part, `Library/Application Support/Slack` (too shallow), `Library/Caches/*`, `Documents/x/cache` → refused; every root of §3.2 at its minimum depth → accepted | §3 |
| exclusions both ways: `Library/Application Support/Google/Chrome/Default` (holds `Local Storage` at run time → dropped), a pattern equal to `.ssh/x`, `Library/Containers/com.utmapp.UTM/Data/Library/Caches`, a pattern that is an ancestor of `Library/Developer/CoreSimulator` via `Library/Developer/*`, `Library/Mail/x`, case variants (`library/caches/…`, `LOCAL STORAGE`) | §4.1, §4.2 |
| floors: `package-cache` + `safe`, `regenerates.by: download` + `safe`, `com.apple.foo` + `safe` → errors; `cache` + `careful` → fine | §2.6 |
| built-in claims: a pack pattern `Library/Caches/Homebrew/x` or `.gradle/caches` → error; overlapping packs A and B → error naming both | §6, §8.2 7 |
| examples: a `match` example the patterns miss → error; a `noMatch` example they hit → error | §8.2 8 |
| run: a fixture with Discord's layout gives the two entries' candidates with `pack` set; `Library/Caches/com.hnc.Discord.ShipIt` is not offered again by `app-caches`; `Library/Caches/Google` is not offered as a whole once a pack claims a child | §3.3, §6 |
| running app → `review` + `appRunning`; `appRunning: skip` → nothing; fake `isInUse` → nothing; a match inside a folder with `.git` → nothing; `minAgeDays` 30 with a file touched yesterday → nothing; `requireChildren` | §4.4, §2.5 |
| `keepNewest: 1` with `IntelliJIdea2025.2`, `IntelliJIdea2025.3`, `PyCharm2025.3`, `Toolbox` → only `IntelliJIdea2025.2` | §2.7 |
| `match: file` on the large-file table: `Library/iTunes/iPhone Software Updates/x.ipsw` of 60 MiB → file candidate | §3.3 |
| `resolve`: `discord` selects both entries, `discord/web-cache` only that entry, careful items left out | §7.1 |
| bundled packs: every bundled pack validates, ids unique, no two overlap; loading all of them < 20 ms in a release build (§5.3 says what runs today) | §5.3 |
| schema: enums equal the Swift enums; `fil rules schema` equals the file | §9.3 |
| CLI: `fil rules lint` exit 0/1/2 and line format; `fil rules test --home <fixture>` lists candidates and not-listed reasons and moves nothing; `fil rules list --json` schema; `fil list --json` has `pack` (null for built-in); completions offer `rules` | §7 |

Budget: on the owner's home, `fil list --timings` shows every pack together under 50 ms more than without packs (the
patterns walk only named subtrees of the tree).

## 12. Decisions and open questions

The owner confirms or reverts each in F-097. A reverted decision changes this chapter first. D22 (virtual machines and
emulators are never touched) holds for packs without exception.

- **D37** Packs are JSON files `rules/packs/<id>.json`, one per app or tool, `schema: 1`; JSON because it needs no
  dependency and editors validate it with a JSON Schema.
- **D38** Packs are path-only and Trash-only: no commands, scripts, URLs or environment variables. Tools that need
  their own cleaning command get a built-in Swift rule.
- **D39** Pattern syntax: home-relative, `*` inside one component only, at most 3, case-insensitive; the owner part
  literal; one of the allowed roots of §3.2 at its minimum depth; no `..`, absolute paths, `~` or `**`.
- **D40** Pack exclusions = the M10 excluded subtrees and package suffixes + personal data, secrets and cloud folders
  (§4.1) + denied component names (sign-ins, site data, extensions, settings, backups, `.git`); checked both ways, at
  lint time and at run time.
- **D41** Each kind has a safety floor; a pack may be stricter, never looser; `regenerates.by: download` is never
  `safe`.
- **D42** Specific built-in rules run first and win (a pack path they claim is a lint error); packs run before the
  generic rules and take their folders with attribution; overlapping packs are a lint error; at run time a path is
  claimed and reported once.
- **D43** Packs are compiled into the binary by a SwiftPM build-tool plugin from `rules/packs/*.json`; a release holds
  only reviewed packs; nothing is read from disk at run time.
- **D44** No user-local packs folder in v0.7.0; `fil rules test <file>` runs any file as a listing only.
- **D45** Pack candidates pass every M10 check: in use → not reported; owner app running → `review` + `app is running`
  (or `skip`); inside a git repository → not reported.
- **D46** Every entry carries `examples` (checked on a fixture by `fil rules lint` and CI) and `evidence` (a URL or a
  reason); the PR template asks for both and for `fil rules test` output.
- **D47** `maintainers` is informational; no generated `CODEOWNERS`; the repository owner reviews every pack.
- **D48** Pack text: English required, Turkish optional (warning); kind labels and the caption are in the String
  Catalog; the CLI prints English.
- **D49** Never pack material: iOS device backups (`MobileSync`), cloud sync content (iCloud, Google Drive `DriveFS`,
  Dropbox, OneDrive folders), message data and attachments of chat apps, anything in `Documents`, `Desktop`,
  `Downloads`, `Movies`, `Music`, `Pictures`, Photos/Music/TV/Final Cut/Logic libraries, keychains, browser profiles'
  sign-in and site data, VMs and emulators. Items outside home (QuickLook thumbnails and font caches in
  `/private/var/folders`, MacPorts in `/opt/local`, Logic's sound library in `/Library`) are not reachable by packs.
- **D50** One rule per pack, rule id = pack id; selectors `<pack>` and `<pack>/<entry>`; `fil list --json` adds `pack`.
- **D51** `old-versions`: `keepNewest` per product name (trailing version stripped), newest by subtree modification
  time.
- **D52** An Apple component (`com.apple.` anywhere in a path component) has the floor `review` in packs, as in
  `app-caches`; Apple containers allow only `Data/Library/Caches` and the named exception `Mail Downloads`, Apple group
  containers only `Library/Caches`.
- **D53** (as built, 264467b) Denied names below a match are weighed by kind: for `package-cache` and `models` only
  `.git`, `.ssh`, `.gnupg` and packages below refuse the match; every other kind keeps the full check (§4.2).
- **D54** (as built, 0c2f2ff) The loader runs `PackValidator.validateForLoading`: every error that decides what a pack
  may take and how safe it is, without warnings and without the example fixture. `fil rules lint`, CI and the test
  `bundledPacksAreValid` run the full validation and are the gate; `RulePackEmbed` validates nothing at build time
  (it would make CleanCore depend on itself).
- **D67** (F-103, M12) `appNames` means app names, not process names (§2.3). Reading the process table for them would
  catch little: a tool that has files open below the match already hides it (in-use check).

Open questions, with the answers of 2026-12-22 (measured on the owner's Mac; open ones are in F-108):

1. A user-local packs folder (`~/.config/fil/rules/`)? **Owner decides**; for now no: any process that can write to home
   could add cleanup rules, and the review of packs would be bypassed.
2. A per-pack minimum total (like D26's 50 MiB)? **No**: 1 MiB per item stays. A 50 MiB floor would hide 5 rows (31 MB)
   and make small packs look broken to their authors.
3. A workflow that mentions a pack's maintainers on pull requests? **Not before** a pack has a maintainer other than
   the owner; then from the base branch, without a checkout, `pull-requests: write` only.
4. Turkish text from contributors? **Accepted**; the owner reviews it with the pack.
5. Should `fil rules test` be able to clean (`--yes`)? **No**: that would clean from a file nobody reviewed.
6. Tool-command packs (e.g. `conda clean`, `brew cleanup`)? **No** in schema 1 (D38). A tool that needs its own command
   gets a built-in rule.
7. Should `build-output` also skip denied names below the match, as D53 does for `package-cache` and `models`? **No**;
   no bundled entry loses a match to it.
8. `old-versions` for bare version folder names (Blender)? **No**: those folders hold the user's settings, extensions
   and presets, which are never pack material (§2.6).
9. Unity's `Library/Unity`? **Not a root**: it holds Asset Store packages that may not come back. The package cache,
   `Library/Caches/Unity/upm` in current versions, is an entry of the `unity` pack (`package-cache`, `review`; F-103),
   so `app-caches` no longer offers it as `safe`.
10. Podcasts downloads in the Apple group container? **No** (D52): a feed may have dropped the episode. Reopened only
    with a test on a Mac that has downloads.
11. Folders that hold `.git` inside package caches of named tools? **No**: "a folder with `.git` is never listed" stays
    simple, and Cargo removes unused checkouts itself.
12. Turkish label for `logs`: **"Günlükler"** in both places, as macOS's Console says. The kind label says so; the
    built-in rule's `rule.logs.title` changes in F-105.

## 13. The catalog

**[Exists]** (F-090–F-095, F-103) 98 packs with 263 entries in `rules/packs/`; the files are the truth, the tables say
what is in them and why. Whoever writes or changes a pack must, for every entry, check the folder on a real Mac or in
the app's documentation or source, cite the evidence in the pack, and show `fil rules test` output in the pull
request. A path that cannot be confirmed is left out; what was left out is in §13.7.

In the tables `Caches/`, `Logs/`, `App Support/`, `Containers/` and `Group Containers/` stand for the folders of those
names in `Library/` (`App Support/` for `Library/Application Support/`). "Overlap" names the generic built-in rule
that finds the folder without the pack (the pack then adds attribution and maybe a stricter safety).

### 13.1 Browsers (F-090)

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `chrome` | `Caches/Google/Chrome*/*/Cache` (cache, safe); `Code Cache` in both places (cache, safe); GPU and shader caches (cache, safe); `GPUPersistentCache`, `component_crx_cache` (cache, review); `…/*/Service Worker/CacheStorage`, `ScriptCache` (web-offline-data, review); `…/Crashpad/completed` (crash-reports, safe); `…/OptGuideOnDeviceModel` (models, review) | `app-caches` (`Library/Caches/Google` whole), `app-data-caches` A/A'/B |
| `brave`, `edge`, `vivaldi`, `arc`, `dia`, `chromium` | The same Chromium layout under each browser's `Caches/<x>` and `App Support/<x>`, without the on-device model | as Chrome |
| `opera`, `opera-gx` | Chromium layout without profile folders; the HTTP cache is `Caches/com.operasoftware.Opera` (or `OperaGX`) whole (cache, review) | as Chrome |
| `firefox`, `zen`, `librewolf`, `floorp` | `Caches/<x>/Profiles/*/cache2`, `…/startupCache`, `…/thumbnails` (cache, safe) | `app-caches` |
| `safari` | `Caches/com.apple.Safari`, `Containers/com.apple.Safari/Data/Library/Caches` (cache, review: Apple floor); never `Library/Safari` (excluded) | `app-caches` review |

### 13.2 Chat and Electron apps (F-091)

Caches only, never messages, attachments or media a chat keeps as history (D49).

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `slack` | HTTP, code and GPU caches (cache, safe), Service Worker caches (web-offline-data, review), `Crashpad/completed` (crash-reports, safe), `logs` (logs, safe), each below `App Support/Slack` and below its container; `Caches/com.tinyspeck.slackmacgap` (cache, safe) and its `.ShipIt` (update-downloads, safe) | `app-data-caches` A, `app-caches` |
| `discord` | as §2.2 | same |
| `teams` | `Containers/com.microsoft.teams2/Data/Library/Caches` (cache, safe); WebView2 caches below `…/EBWebView/*/` in the container and the group container (cache, safe); caches of the classic app in `App Support/Microsoft/Teams` (cache, safe) and its Service Worker caches (web-offline-data, review) | `app-data-caches` C |
| `zoom` | `Caches/us.zoom.xos` (cache, safe); `Logs/zoom.us` (logs, safe) | `app-caches`, `logs` |
| `whatsapp` | `Containers/net.whatsapp.WhatsApp/Data/Library/Caches` (cache, review) only | `app-data-caches` C |
| `telegram` | `Caches/ru.keepcoder.Telegram` and the container's caches (cache, safe) only; media in `postbox` is history (left out) | `app-caches` |
| `signal` | HTTP, code and GPU caches (cache, safe), `Crashpad/completed` (crash-reports, safe), `logs` (logs, safe); never `attachments.noindex`, `sql` | `app-data-caches` A |
| `notion`, `obsidian`, `postman`, `linear` | HTTP, code and GPU caches (cache, safe), Service Worker caches (web-offline-data, review), `Crashpad/completed` (crash-reports, safe) under `App Support/<App>` | `app-data-caches` A |
| `claude` | As above, plus `Caches/com.anthropic.claudefordesktop` (cache, safe) and its `.ShipIt` (update-downloads, safe); never `vm_bundles` (D22) | `app-data-caches` A, `app-caches` |
| `chatgpt` | `Caches/com.openai.chat` (cache, review) | `app-caches` safe → stricter |

`figma` (§13.5) has the same layout below `App Support/Figma/DesktopProfile/*`.

### 13.3 Editors and IDEs (F-092)

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `vscode`, `vscode-insiders`, `cursor`, `windsurf`, `vscodium`, `kiro` | `App Support/<App>/`: `Cache`, `CachedData`, `CachedProfilesData`, `Code Cache` and GPU caches, `CachedExtensionVSIXs` (cache, safe), `logs` (logs, safe), `Crashpad/completed` (crash-reports, safe), Service Worker caches (web-offline-data, review); `Caches/<bundle id>` (cache, safe; not `kiro`) and its `.ShipIt` (update-downloads, safe; not `kiro`, `vscodium`); never `User`, `extensions` | `app-data-caches` A, `app-caches` |
| `zed` | `Caches/Zed` (cache, safe); `Logs/Zed` (logs, safe); `App Support/Zed/languages`, `node`, `prettier` (package-cache, review) | `app-caches`, `logs` |
| `jetbrains` | `Caches/JetBrains/*` (old-versions, `keepNewest: 1`, review); `Logs/JetBrains/*` (logs, safe); `App Support/JetBrains/*` (old-versions, `keepNewest: 1`, careful: old settings and plugins) | `app-caches`, `logs` |
| `android-studio` | `Caches/Google/AndroidStudio*` (old-versions, `keepNewest: 1`, review); `Logs/Google/AndroidStudio*` (logs, safe); `App Support/Google/AndroidStudio*` (old-versions, `keepNewest: 1`, careful); never `.android` (D22) | `app-caches` |
| `xcode-extras` | `Library/Developer/Xcode/DocumentationCache`, `DocumentationIndex` (cache, review); `Library/Developer/Xcode/iOS Device Logs` (logs, review); `Caches/com.apple.dt.Xcode` (cache, review); never `UserData/Previews` (simulator devices, D22), never the built-in claims | `app-caches` |
| `sublime-text` | Cache and index folders (cache, review), `App Support/Sublime Text/Log` (logs, review) | `app-caches` |
| `nova`, `bbedit` | `Caches/<id>` (cache, safe) | `app-caches` |

### 13.4 Developer toolchains (F-093, F-103)

Built-in already: npm `_cacache` and `_npx`, pnpm store, Yarn, Go, pip, uv, `.cargo/registry/cache`, `.gradle/caches`,
CocoaPods, Homebrew (a pack may not add them).

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `npm` | `.npm/_logs` (logs, safe); `.npm/_prebuilds` (package-cache, review) | none |
| `pnpm`, `yarn`, `corepack` | `Caches/pnpm` (cache, review); `.yarn/berry/cache`, `.cache/node/corepack` (package-cache, review) | `app-caches` for pnpm |
| `bun` | `.bun/install/cache` (package-cache, review) | none |
| `deno` | `Caches/deno/deps`, `remote`, `npm` (package-cache, review); `Caches/deno/gen` (cache, safe) | `app-caches` safe → stricter |
| `cargo` | `.cargo/registry/src`, `.cargo/registry/index`, `.cargo/git/db` (package-cache, review) | none |
| `rustup` | `.rustup/downloads`, `.rustup/tmp` (temp, safe); never `toolchains` | none |
| `sccache` | `Caches/Mozilla.sccache` (build-output, review) | `app-caches` |
| `pipx`, `poetry` | `.local/pipx/.cache`, `Caches/pipx`, `App Support/pipx/.cache` (cache, review); `Caches/pypoetry/cache`, `artifacts` (package-cache, review), never `virtualenvs` | `app-caches` |
| `conda` | `pkgs` in `miniconda3`, `miniforge3`, `anaconda3`, `mambaforge` and `.conda` (package-cache, review; environments hard-link from `pkgs`, so little may be freed) | none |
| `maven` | `.m2/repository` (package-cache, **careful**: `mvn install` puts local builds there) | none |
| `sbt-ivy-coursier` | `.ivy2/cache`, `.sbt/boot`, `Caches/Coursier` (package-cache, review) | `app-caches` |
| `gradle-extras` | `.gradle/wrapper/dists` whole (package-cache, review); `.gradle/jdks/*.tar.gz`, `*.zip` (installers, review, `match: file`); never an installed JDK, never `daemon` | none |
| `swiftpm`, `carthage` | `Caches/org.swift.swiftpm`, `Caches/org.carthage.CarthageKit` (package-cache, review) | `app-caches` safe → stricter |
| `dart-flutter` | `.pub-cache/hosted`, `.pub-cache/git/cache` (package-cache, review); never `bin`, `global_packages` | none |
| `composer`, `rubygems`, `nuget` | `Caches/composer`, `.composer/cache`; `.gem/ruby/*/cache`, `.cache/gem/specs`; `.nuget/packages`, `.local/share/NuGet/http-cache`, `v3-cache` (package-cache, review) | `app-caches` |
| `terraform` | `.terraform.d/plugin-cache` (package-cache, review) | none |
| `playwright`, `puppeteer`, `cypress` | `Caches/ms-playwright`, `ms-playwright-go`; the browser folders of `.cache/puppeteer`; `Caches/Cypress` (package-cache, review: browsers download again) | `app-caches` safe → stricter |
| `huggingface`, `torch`, `whisper`, `llama-cpp` | `.cache/huggingface/hub`, `.cache/torch/hub`, `.cache/whisper/*.pt`, `Caches/llama.cpp` (models, review); `.cache/huggingface/datasets` (package-cache, review), `xet` (cache, review) | `tagged-caches` for some |
| `ollama`, `lm-studio` | `.ollama/models`; `.lmstudio/models`, `.cache/lm-studio/models` (models, **careful**: user-made models live there too) | none |
| `bazelisk` | `Caches/bazelisk` (package-cache, review) | `app-caches` |
| `node-gyp`, `electron`, `electron-builder`, `prisma` | `Caches/node-gyp`, `Caches/electron`, `Caches/electron-builder`, `.cache/prisma/master` (package-cache, review) | `app-caches` |
| `homebrew-logs` | `Logs/Homebrew/*` (logs, safe) | `logs` |

### 13.5 Creative and media (F-094, F-103)

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `adobe` | `App Support/Adobe/Common/Media Cache Files`, `Media Cache`, `Peak Files` (cache, safe; Adobe documents cleaning them); `Caches/Adobe Camera Raw 2`, `Caches/CSXS/cep_cache` (cache, safe); `Caches/Adobe` whole (cache, review) | `app-caches` |
| `figma` | HTTP, code and GPU caches (cache, safe), Service Worker caches (web-offline-data, review), `Crashpad/completed` (crash-reports, safe) below `App Support/Figma/DesktopProfile/*` | `app-data-caches` A |
| `sketch` | `Caches/com.bohemiancoding.sketch3` and the container's caches (cache, safe) | `app-caches` |
| `affinity` | `Caches/<id>` and container caches of the Affinity apps (cache, review) | `app-caches` |
| `davinci-resolve` | `App Support/Blackmagic Design/DaVinci Resolve/logs` (logs, review); `CacheClip` in `Movies` is out of reach (excluded) | none |
| `unity` | `Logs/Unity/*` (logs, safe); `Caches/Unity/upm` (package-cache, review); the Hub's web caches (cache, safe) and `logs` (logs, review) | `app-caches`, `logs` |
| `unreal-engine` | `App Support/Epic/UnrealEngine/Common/DerivedDataCache` (cache, review); `Logs/Unreal Engine/*` (logs, review) | `logs` |
| `spotify` | One entry (offline-media, review): `Caches/com.spotify.client` and `App Support/Spotify/PersistentCache/Storage`, because offline songs live there | `app-caches` safe → stricter |
| `apple-music`, `apple-tv`, `apple-podcasts`, `apple-pro-apps` | Caches of the apps and their containers (cache, review: Apple floor) | `app-caches` review |
| Not reachable | Final Cut render files (inside `.fcpbundle`: use Final Cut's "Delete Generated Library Files"), Logic and GarageBand sound libraries (`/Library`) | — |

### 13.6 Games, cloud and system items (F-095)

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `steam` | below `App Support/Steam`: `appcache/httpcache`, `steamapps/shadercache` (cache, safe), `depotcache` (package-cache, review), `logs` (logs, safe), `dumps` (crash-reports, safe) | none |
| `epic-games`, `battle-net`, `minecraft` | Epic's web caches, logs and crash reports (safe); Battle.net's `Cache` and `Logs` as one entry (cache, review); Minecraft's logs and crash reports (safe); never game installs or saves | none |
| `onedrive`, `dropbox` | OneDrive's container caches and `Logs/OneDrive` (review); Dropbox's web caches and `.dropbox/logs` (safe), its updater (update-downloads, review); never sync content (D49) | `app-data-caches` C |
| `microsoft-office` | container caches of the Office apps (cache, review) | `app-data-caches` C |
| `ios-updates`, `apple-configurator` | `.ipsw` files in `Library/iTunes/<device> Software Updates` (iPhone, iPad, iPod) and in Configurator's group container (installers, review, `match: file`) | none (`large-old-files` skips `Library`) |
| Not reachable | iOS backups (D49), QuickLook thumbnails and font caches (outside home, `atsutil` is a command), MacPorts | — |

### 13.7 Left out

Planned at first and in no pack. "Unverified" means that nobody confirmed the path on a Mac or in the vendor's
documentation or source; it may join its pack once that is done (evidence and examples as for every entry).

| Path or pack | Why it is left out | Offered by another rule? |
|---|---|---|
| `App Support/Firefox/Crash Reports/submitted` (`firefox`), and the same folder for `zen`, `librewolf`, `floorp` | unverified | no |
| `Logs/Microsoft/Teams` (`teams`) | unverified | `logs`, without attribution |
| `Caches/com.google.SoftwareUpdate` (`chrome`) | unverified | `app-caches`, without attribution |
| `pdm`, `hatch`, `google-drive`, `apple-system` | unverified or no source | `app-caches` for what is in `Library/Caches` |
| `apple-mail` (`Mail Downloads`) | unverified; the root of §3.2 is supported | no |
| `blender` (`App Support/Blender/*`) | bare version folders hold settings, extensions and presets (§12 question 8) | no |
| `bazel` (`.cache/bazel`) | Linux only; the macOS output base is outside home. `bazelisk` is built | no |
| `pre-commit`, cargo `git/checkouts`, pub `git` outside `git/cache` | they hold `.git` and are never listed (§12 question 11) | no |
| `Library/Unity` | no allowed root (§12 question 9) | no |
| Podcasts episodes | Apple group container, outside `Library/Caches` (§12 question 10) | no |
| An update folder of Zoom (`zoom`) | unverified; the plan named no path | only if it is in `Library/Caches` (`app-caches`) |
| `.ShipIt` folders of `kiro` and `vscodium` | unverified | `app-caches`, without attribution |
| Caches in `App Support/Blackmagic Design/DaVinci Resolve` (`davinci-resolve`) | unverified; `CacheClip` is in `Movies` or where the user chose, out of reach | no |
| `Library/Developer/Xcode/Products` | the Organizer's data | no |
| Adobe Team Projects cache | may hold edits that were not shared | no |

## As built

Where the build differs from the first plan or adds to it; the sections above already say what the code does.

- **F-085 (5ac4d64, 0c2f2ff, 264467b).**
  - `RulePackEmbed` writes Base64, not raw strings, and does not validate: doing so would make it depend on CleanCore,
    which depends on its output. CI lint and the test `bundledPacksAreValid` are the gate (D54).
  - The strict parser `PackJSON` replaces Foundation's decoder, to refuse duplicate keys.
  - A match that a run-time check declines is still claimed (§4.4).
  - Denied names (264467b, D53): `~/.bun/install/cache` held an npm package `cookies`, `~/.cargo/registry/src` a crate's
    `extensions` folder; both were refused before.
  - Performance: 98 packs load in 7.5 ms in a release build (38 ms before 0c2f2ff), `fil rules list` in 13.5 ms;
    `fil list --timings` rules total about 160 ms on the owner's home. The timing test measures the thread's CPU time
    of `RulePacks.load`, best of three, so a parallel test run does not fail it. The budget of §11 held.
- **F-086 (4823bb1).** `fil rules test` checks only the given pack: it does not report overlaps with other packs.
  Completions offer `<pack>/<entry>` selectors.
- **F-087 (02e9b29).** As specified. The Turkish kind label for `logs` is "Günlükler"; the built-in `logs` rule says
  "Kayıtlar" (§12 question 12).
- **F-088 (8bce099).** The schema is generated in Swift; every bundled pack must point to it with `$schema`.
- **F-089 (0e649e0).** CI lint, the pull request template and the issue form.
- **F-090–F-095 (5a8f756, cf2ef7d, 9b58c0b, df5f467, 2c4de26, bfb5eb0).** 98 packs, 261 entries at the time: browsers
  14, chat and Electron 14 (with `discord`), editors and IDEs 13, developer toolchains 37, creative and media 11,
  games, cloud and system 9.
  - Left out: §13.7.
  - Gradle wrapper dists are one `package-cache` entry at `review`, not `old-versions`: names like `gradle-9.8.0-bin`
    carry no trailing version (D51).
  - Spotify is one `offline-media` entry at `review`, not a `safe` cache and an offline entry. WhatsApp's and ChatGPT's
    caches are `review`.
  - Claude's `Cache` is a symlink the scan does not follow, so only `Cache.noindex` is matched on such a Mac.
  - Unconfirmed paths with no source (Affinity caches, Resolve, Unity Hub and Unreal logs) are `review`.
  - Real home, read only: the packs found about 6.8 GB before 264467b; after it, also `~/.bun/install/cache`
    (2.9 GB) and `~/.cargo/registry/src` (369 MB).
- **F-096.** README "Rule packs" section, CHANGELOG and CLAUDE.md describe M11.
- **F-103 (a0c8161, 668895d).** An evidence URL may have 500 characters in the validator as in the schema; schema and
  `rules/README.md` say that `appNames` are app names (D67); the README has the depths of the shared hidden folders
  and the exception of D53. Two entries more (263): `gradle-extras/jdk-archives` and `unity/package-cache`. The three
  unverified paths of `firefox`, `teams` and `chrome` stay out (§13.7).

## Glossary additions

rule pack (pack), pack id, entry, entry id, kind (`PackKind`: `cache`, `logs`, `crash-reports`, `temp`,
`update-downloads`, `web-offline-data`, `package-cache`, `build-output`, `old-versions`, `models`, `offline-media`,
`installers`), safety floor, path pattern, owner part, allowed root, minimum depth, pack exclusions
(`Rules.packExcludedSubtrees`), denied component names, built-in claims (`Rules.builtinClaims`), conditions (`when`:
`minBytes`, `minAgeDays`, `requireChildren`, `appRunning`), `keepNewest`, product name, `regenerates` (`app`, `tool`,
`download`), evidence, examples (`match`, `noMatch`), maintainers, bundled packs (`RulePacks.bundled`,
`BundledPacks`), `RulePacksPlugin`, `RulePackEmbed`, `PackValidator`, `PackJSON`, `PackSource` (`Candidate.pack`),
`fil rules` (`list`, `lint`, `test`, `schema`), selector `<pack>/<entry>`, `rules/rule-pack.schema.json`, label
`rule-pack`.
