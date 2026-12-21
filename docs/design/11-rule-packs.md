# 11 · Rule packs

M11 (v0.7.0). App makers and anyone else add cleanup knowledge for their own apps by pull request: "when the scan
comes across this folder, it can be moved to the Trash". The first half of the milestone builds the format, the
loader, the safety checks, `fil rules` and the contributor flow; the second half authors the first catalog of packs.
Goal of the catalog: the most complete list of safely deletable things on a Mac, each with a reason.

Status tags as everywhere: **[Exists]** (file reference), **[Change]** (reason, issue), **[New]**. Decisions D37–D52
are collected in §12 and in the owner decisions issue (F-097).

## 1. Goal and scope

- **[New]** A **rule pack** is a JSON file in `rules/packs/<pack id>.json`: one app or tool, a list of **entries**,
  each a set of folder (or large file) patterns relative to home with a kind, a safety, how the data comes back and
  why that is known. No code.
- **[New]** Packs are compiled into the binary (§5): a release contains only packs that were reviewed in a pull
  request, linted in CI and tested on fixtures.
- **[New]** A pack can only move items to the Trash, only below home, only under an allowed root (§3), never in an
  excluded subtree (§4), and every check that protects built-in candidates applies to pack candidates too (§4.4).
- **[New]** Packs add **precision and attribution**: many of their folders are already found by the generic rules of
  M10 (`app-caches` takes every `~/Library/Caches/<id>`, `app-data-caches` the Chromium layout). A pack claims them
  first (§6), so the row says whose data it is and what it is ("Slack · Cache"), and a pack may give a stricter safety
  than the generic rule did.
- Out of scope: tool commands (D38), anything outside home (the per-user cache folder `C` stays the built-in
  `app-data-caches` location E, D30), a user-local packs folder (D44), virtual machines and emulators (D22).

## 2. Pack format

### 2.1 Why JSON

**[New]** (D37) Foundation decodes JSON (`JSONDecoder`, `JSONSerialization`) with no dependency, editors validate it
against a JSON Schema (§9.3) and GitHub renders a readable diff. YAML and TOML need a parser package; a Swift file per
pack would be code a reviewer has to read as code. Comments are not allowed in JSON; reasons go in `evidence` and
`description`, which are shown to the user anyway.

### 2.2 Example

`rules/packs/discord.json`:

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

**[New]** Unknown keys are an error (a typo such as `"safty"` must not silently fall back to a default). `$schema` is
the one key that is accepted and ignored.

| Key | Type | Required | Rule |
|---|---|---|---|
| `schema` | integer | yes | `1`. A loader that does not know the number rejects the pack (lint error; at run time the pack is skipped, §5.3). |
| `id` | string | yes | `^[a-z0-9]+(-[a-z0-9]+)*$`, 2–40 characters, equals the file name without `.json`, unique, not a built-in rule id (§6 list) and not `pack`, `rules`, `all`. It is the pack's rule id (D50). |
| `name` | string | yes | The app's or tool's own name, 1–60 characters, not localized (`Slack`, `JetBrains IDEs`, `npm`). |
| `bundleIds` | array of string | no | Bundle ids of the app (and of its App Store or beta variants). Used by the running-app check (§4.4). A pack for a command-line tool has none. |
| `appNames` | array of string | no | Names of apps with a window (`NSRunningApplication.localizedName`) for the running check when there is no bundle id (`node`, `java` are refused: too generic). **[Change]** (F-103, D67) Not process names: a command-line tool is covered by the in-use check (§4.4). |
| `homepage` | string | yes | `https://` URL of the app or tool. |
| `maintainers` | array of string | yes, ≥ 1 | GitHub handles without `@`, `^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$`. Informational (D47, §9.5). |
| `summary` | object | yes | `{ "en": string, "tr"?: string }`, each 10–200 characters, one sentence a non-developer understands. Shown as the rule's explanation. A missing `tr` is a lint warning; the app falls back to `en`. |
| `entries` | array of object | yes, 1–50 | §2.4. |

Limits: file size ≤ 64 KiB, UTF-8, no byte-order mark.

### 2.4 Entry fields

| Key | Type | Required | Rule |
|---|---|---|---|
| `id` | string | yes | Same pattern as the pack id, unique in the pack. Selector `<pack id>/<entry id>` (§7.3). |
| `title` | object | yes | `{ "en", "tr"? }`, 2–60 characters: what the user sees on the row ("Web cache", "Old IDE versions"). |
| `description` | object | no | `{ "en", "tr"? }`, ≤ 300 characters: more detail for `fil rules list --long` and the app's help popover. |
| `kind` | string | yes | §2.6. |
| `safety` | string | yes | `safe`, `review`, `careful`; never less strict than the kind's floor (§2.6, D41). |
| `match` | string | no | `folder` (default) or `file`. `file` matches only entries of the large-file table (≥ 50 MiB, chapter 04 §12.1) and only kind `installers`, `models`, `offline-media`. |
| `paths` | array of string | yes, 1–16 | Path patterns, §3. |
| `when` | object | no | Conditions, §2.5. |
| `keepNewest` | integer | no | Only kind `old-versions`, 1–5, §2.7. |
| `regenerates` | object | yes | `{ "by": "app" \| "tool" \| "download", "how": string (10–200 chars) }`. `app`: the app makes it again by itself; `tool`: the tool makes it again on its next run; `download`: it comes back only by downloading it again. `download` caps safety at `review` (D41). |
| `evidence` | array of string | yes, 1–5 | Each an `https://` URL (vendor documentation, source code, issue) or a sentence of 20–300 characters giving the reason it regenerates. At least one URL is a lint warning when missing, not an error: many apps document nothing. |
| `examples` | object | yes | `{ "match": [path…] (≥ 1), "noMatch": [path…] }`, paths relative to home with no wildcards. `fil rules lint` checks them on a temporary fixture (§8.2). |

### 2.5 Conditions (`when`)

**[New]** All optional; all must hold.

| Key | Type | Default | Meaning |
|---|---|---|---|
| `minBytes` | integer | 1,048,576 | A match smaller than this (`totalAlloc`) is not reported. Never below 1 MiB. |
| `minAgeDays` | integer | 0 | The newest modification time in the match's subtree (from the scan's folder facts, chapter 04 §12.1) must be older than this many days. For folders an app writes to all the time while it is useful (offline copies, models). |
| `requireChildren` | array of string | `[]` | Child folder names that must exist below the match (e.g. `Cache_Data` for a Chromium `Cache`), so a folder with a common name is only taken in the expected layout. Folders only: the scan tree holds folders. |
| `appRunning` | string | `review` | What happens while an app of `bundleIds`/`appNames` runs: `review` (the item is shown as `review` with note `app is running`) or `skip` (not reported). |

### 2.6 Kinds and safety floors

**[New]** (D41) The kind says what the data is; its floor is the least strict safety a pack may give it. A pack may
always be stricter. `regenerates.by: download` raises the floor to `review`. Any entry whose path has a component
starting with `com.apple.` (an Apple component) has the floor `review` (D52), as `app-caches` already does.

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

**[New]** (D51) For apps that keep one data folder per version (`Library/Caches/JetBrains/IntelliJIdea2025.2`,
`…/IntelliJIdea2025.3`). The matches of one pattern under the same parent are grouped by their **product name**: the
folder name with its trailing version removed (the longest suffix matching `[0-9][0-9.\-_]*`, after an optional
separator `-`, `_` or space). In each group the `keepNewest` folders with the newest subtree modification time are not
reported; the rest are. A name without a version is never reported by an `old-versions` entry. Example:
`IntelliJIdea2025.2`, `IntelliJIdea2025.3`, `PyCharm2025.3` with `keepNewest: 1` → only `IntelliJIdea2025.2`.

## 3. Path patterns

### 3.1 Syntax

**[New]** (D39) A pattern is a path relative to home, components separated by `/`.

- A component is a literal name, or contains `*`, which matches any run of characters inside one component
  (`Profile *`, `*.ipsw`, `*`). No `?`, `[`, `{`, `**`, backslash or escape. At most 3 components with `*`.
- Matching is case-insensitive (`fnmatch` with `FNM_CASEFOLD`), like the M10 exclusions, because APFS volumes on a Mac
  are case-insensitive by default.
- Refused: an absolute path, a leading `~`, an empty component (`a//b`, trailing `/`), `.` or `..` as a component, a
  NUL or control character, more than 12 components, more than 255 bytes.
- The **owner part** (§3.2: up to and including the component that names the app) is literal: no `*`. So every
  pattern belongs to one named app or tool and a reviewer sees whose data it is.
- A last component that is only `*` is allowed only for kinds `logs`, `crash-reports` and `old-versions`
  (`Library/Logs/JetBrains/*`, `Library/Caches/JetBrains/*`); the literal owner part keeps it inside one app.

### 3.2 Allowed roots and minimum depth

**[New]** A pattern must start with one of these roots and have at least the minimum number of components. Anything
else is a lint error and is never loaded.

| Root (owner part in `<>`, literal) | Minimum components | Example | Notes |
|---|---|---|---|
| `Library/Caches/<x>` | 3 | `Library/Caches/com.spotify.client` | |
| `Library/Logs/<x>` | 3 | `Library/Logs/JetBrains/*` | kinds `logs`, `crash-reports` only |
| `Library/Application Support/<App>/<y>` | 4 | `Library/Application Support/Slack/Cache` | never the app's whole folder |
| `Library/Containers/<id>/Data/Library/Caches` | 6 | `Library/Containers/com.microsoft.teams2/Data/Library/Caches` | |
| `Library/Containers/<id>/Data/Library/Application Support/<App>/<y>` | 8 | | not for `com.apple.*` containers |
| `Library/Containers/<id>/Data/tmp` | 5 | | kind `temp` only |
| `Library/Group Containers/<g>/<y>` | 4 | `Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Caches` | Apple groups: only below `Library/Caches` or the named exceptions |
| `Library/Developer/<x>/<y>` | 4 | `Library/Developer/Xcode/DocumentationCache` | |
| `Library/iTunes/<x>` | 3 | `Library/iTunes/iPhone Software Updates` | kind `installers` only |
| `.<tool>/<y>` (a top-level hidden folder) | 2 | `.bun/install/cache` | not the hidden folders of §4.1 |
| `<toolhome>/<y>` for `Rules.toolHomes` (`go`, `miniconda3`, `miniforge3`, `mambaforge`, `anaconda3`) | 2 | `miniconda3/pkgs` | |

Named Apple exceptions (the only paths in an Apple container outside `Caches`): `Library/Containers/com.apple.mail/
Data/Library/Mail Downloads` (kind `temp`: copies of attachments that were opened; the messages keep the originals).
Adding one needs an owner decision.

No root covers `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`, `Applications`, the cloud
folders or any other non-hidden top-level folder of home: those hold the user's own files.

### 3.3 Matching at run time

**[New]** Patterns are matched on the scan tree, never by listing the disk (the M10 rule of chapter 04 §12): from the
home node, each component selects children by name (`RuleContext.children(of:)`, `fnmatch` for `*`). A match that is
a folder becomes a folder candidate through `RuleContext.make`; with `match: file` the large-file table is searched
for files whose directory matches all components but the last and whose name matches the last. Top-most only: a match
inside another match of the same pack is not reported twice.

## 4. Safety model

Non-negotiable; none of it can be turned off by a pack.

### 4.1 Exclusions (D40)

**[New]** `Rules.packExcludedSubtrees` = the M10 list `Rules.excludedSubtrees` **[Exists]** (`Rules.swift:182`) plus
the package suffixes `Rules.excludedPackageSuffixes` **[Exists]** (`Rules.swift:192`), plus:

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

**Denied component names**, anywhere in a pattern or in a matched path, case-insensitive: `Local Storage`,
`Session Storage`, `IndexedDB`, `databases`, `File System`, `Cookies`, `Network` (Chromium keeps cookies there),
`Extensions`, `Local Extension Settings`, `Sync Data`, `Keychains`, `Preferences`, `Backup`, `Backups`, `.git`,
`.ssh`, `.gnupg`. These hold sign-ins, site data, extensions, settings or backups.

### 4.2 Checked both ways, twice

**[New]** At lint time (§8.2) and again at run time:

1. **Inside:** no pattern and no matched path is at or below an excluded subtree or a denied component.
2. **Around:** no pattern and no matched folder is an ancestor of an excluded subtree. At lint time a pattern is an
   ancestor when each of its components `fnmatch`es the corresponding component of an exclusion (or the other way
   round, for `*` in either); at run time `RuleContext.holdsExcluded` **[Exists]** (`Model.swift:273`) walks the
   match's descendants in the scan tree, extended with the pack exclusions, the denied names and `.git` folders.
   **[Change]** (D53, 264467b) For kinds `package-cache` and `models` a denied name *below* the matched folder does
   not refuse it: those caches hold third-party files under names their authors chose (an npm package `cookies`, a
   crate's `extensions` folder). A denied name in the pattern or the matched path still refuses, and `.git`, `.ssh`,
   `.gnupg` and packages below refuse every kind.
3. **Shared locations:** no pattern equals or is an ancestor of a shared location (`Rules.sharedLocations`
   **[Exists]**, `Rules.swift:224`), home, or `Library`.
4. **Git:** a match inside a git repository (an ancestor below home, or the match itself, has a `.git` child folder or
   the `.git` marker bit of chapter 04 §12.1) is not reported. No `git` runs for packs: app data is never in a
   repository, so finding one means the pattern hit the wrong place.

A pack that fails 1–3 at lint time is refused as a whole. A match that fails 1–4 at run time is dropped silently in
`fil list` and listed with its reason by `fil rules test` (§7.2).

### 4.3 Trash only, no code (D38)

**[New]** Every pack candidate has `removal: .trash`. Packs have no `command`, no script, no URL to fetch, no
environment variable: a JSON review cannot show what an argv would do on every Mac, a command removal is permanent
(pillar 2), and a tool that has its own cleaning command gets a hand-written Swift rule with tests, as Go, Docker and
`simctl` have. Everything a pack finds can be put back from the Trash.

### 4.4 The checks every pack candidate goes through

**[New]** In this order, all through `RuleContext.make` / `makeFile` with `generic: true` **[Exists]**
(`Model.swift:252`, `Model.swift:295`) plus the pack checks:

1. Pattern match on the tree (§3.3), `requireChildren`.
2. At least `minBytes` (≥ 1 MiB), below home, not claimed, no claimed descendant (chapter 04 §4.1, §4.2).
3. Exclusions both ways and the git check (§4.2).
4. `lstat`: a directory (or for `match: file` a regular file with one link), the home device, identity recorded
   (`FileID`) for the Trash re-check of chapter 04 §7.2 **[Exists]**.
5. In use: a process of this user has a file, its working directory or root below it (`isInUse`, chapter 04 §12.15)
   → not reported.
6. Running app: any `bundleIds` entry equals a running bundle id or is its prefix with `.` (helpers), or `appNames`
   equals a running app's name (`Rules.ownerRuns` **[Exists]**, `AppDataCaches.swift:47`) → `appRunning` behaviour
   of §2.5 (`review` + note `app is running`, or not reported).
7. `minAgeDays` against the subtree's newest modification time; `keepNewest` (§2.7).
8. Safety = the entry's safety, raised to the floor if a bug let a lower one through, raised to `review` by step 6.

The Trash re-check of chapter 04 §7.2 runs again right before the move, as for every candidate.

## 5. Where packs live and how they load

### 5.1 In the repository

**[New]**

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

**[New]** A SwiftPM **build-tool plugin** `RulePacksPlugin` (in `Plugins/RulePacksPlugin/`) runs a small executable
target `RulePackEmbed` on every `rules/packs/*.json` (declared as input files, so a changed pack rebuilds) and writes
`BundledPacks.swift` into the plugin work directory: `enum BundledPacks { static let sources: [(file: String, json:
String)] }`, each JSON as a raw string literal with enough `#` delimiters for its content. `CleanCore` uses the plugin.
No dependency, no generated file in git (so catalog pull requests never conflict on it), no resource bundle next to
the `fil` binary (the CLI tarball and the cask's `Contents/Helpers/fil` link stay single files).

Why not the alternatives: a resource bundle (`Bundle.module`) must sit next to the executable and breaks the
symlinked CLI; `.embedInCode` resources must live inside the target's folder (`Sources/CleanCore/`), not in `rules/`;
a checked-in generated Swift file conflicts in every parallel catalog pull request. Fallback if the plugin cannot be
made to run in CI: `scripts/gen-rule-packs.sh` writes `Sources/CleanCore/BundledPacks.generated.swift` and a test
fails when it is out of date; the engineer records which one was built in "As built".

### 5.3 Loading

**[New]** `RulePacks.bundled` (static, decoded once on first use of `Rules.all`): each source is decoded and
validated by the same `PackValidator` that `fil rules lint` uses (§8.2), minus the fixture check. A bundled pack that
fails validation is skipped, never half-loaded, and listed by `fil rules list` as `invalid: <first error>`; a test
(`RulePackTests.bundledPacksAreValid`) makes that impossible in a release. Decoding all packs must cost less than
20 ms (§11).

### 5.4 No user-local packs in v0.7.0 (D44)

**[New]** Fil does not read packs from `~/.config/fil/rules/` or anywhere else at run time. Reason: any program that
can write a file in home could plant a pack and have Fil, a tool the user trusts, suggest moving their project folders
to the Trash with a friendly title. Authors try a pack with `fil rules test <file>` (§7.2), which only lists. A local
folder with every candidate capped at `review` and marked "local pack" is an open question (§12, Q1).

## 6. Order and claims

**[Change]** (D42) Rule order after M11 (chapter 04 §12.11 **[Exists]** gives the M10 order):

`xcode-derived`, `xcode-device-support`, `simulators-unavailable`, `simulator-runtimes`, `xcode-archives`,
`android-system-images`, `homebrew-cache`, `pkg-caches`, `project-artifacts`, **every pack in id order**,
`tagged-caches`, `app-caches`, `app-data-caches`, `logs`, `docker`, `old-installers`, `large-old-files`, `trash`.

- **Specific built-in rules win.** The rules before the packs know a tool (they ask it, or read its layout exactly) and
  some remove by command; they claim first. A pack pattern at or below a path they claim is a lint error ("claimed by
  built-in rule `<id>`; the pack would never report it"); the list is `Rules.builtinClaims`: `Library/Developer/Xcode/
  DerivedData`, `Library/Developer/Xcode/*DeviceSupport`, `Library/Developer/Xcode/Archives`, `Library/Android/sdk/
  system-images`, `Library/Caches/Homebrew`, `.npm/_cacache`, `.npm/_npx`, `Library/pnpm/store`, `Library/Caches/Yarn`,
  `go/pkg/mod`, `Library/Caches/go-build`, `Library/Caches/pip`, `.cache/uv`, `.cargo/registry/cache`,
  `.gradle/caches`, `Library/Caches/CocoaPods`. A custom location a tool reports at run time is claimed first anyway.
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

- **[New]** Each pack is one rule (D50): rule id = pack id, title = pack `name`, explanation = `summary.en`. `fil list`
  prints a pack's section like any rule, with the attribution on the header line:

  ```
  Discord  412.3 MB  3 items  discord · rule pack by @octocat
    Caches of the Discord app; Discord downloads or rebuilds them while it runs.
    301.0 MB  safe    ~/Library/Application Support/discord/Cache  Web cache
               id discord:Library/Application Support/discord/Cache -> move to the Trash
  ```

  The note column shows the entry title (English) unless a note applies (`app is running`).
- **[New]** `fil list --json`: every candidate gains `pack`: `null` for built-in rules, else `{ "id", "entry", "name",
  "kind", "title" }` (`title` English). Keys only added (pillar 4). Candidate ids keep the form `<rule id>:<path
  relative to home>`, e.g. `discord:Library/Application Support/discord/Cache`.
- **[New]** Selectors (chapter 04 §8.1): `<pack id>` selects the pack's candidates minus `careful`, as a rule id does;
  new step: `<pack id>/<entry id>` selects that entry's candidates minus `careful`. A candidate id selects one item.
- `--timings` lists each pack as its own rule.

### 7.2 `fil rules`

**[New]** A new command with four subcommands. Usage errors exit 2 as everywhere (chapter 05 §1.4, §7).

| Command | What it does | Exit |
|---|---|---|
| `fil rules list [--long] [--json]` | Every rule in run order: built-in (`built-in`) and packs (`pack`, entries count, maintainers, `invalid: <reason>` if skipped). `--long` adds each entry with kind, safety and patterns. `--json`: `{ "rules": [{ "id", "kind": "built-in" \| "pack", "name", "entries": [{ "id", "title", "kind", "safety", "paths" }], "maintainers", "error" }] }`. | 0 |
| `fil rules lint <file>...` | Validates each file (§8.2) and all given files together (overlaps between packs). One line per finding: `<file>: <JSON path>: error: <message>` or `warning:`. Last line `<n> errors, <m> warnings in <k> files`. | 0 no errors, 1 errors, 2 usage |
| `fil rules test <file> [--home DIR] [--json]` | Lints the file (errors → exit 1), then loads the tree as `fil list` does and runs the built-in rules up to `project-artifacts` and this pack only (the bundled pack with the same id is left out). Prints the pack's candidates as `fil list` does, then every path a pattern matched that was **not** listed, with its reason: `claimed by <rule>`, `excluded (<subtree or name>)`, `inside a git repository`, `in use`, `under <minBytes>`, `changed <n> days ago (minAgeDays <m>)`, `kept: newest of <product>`, `missing <child>`. Never moves anything; there is no `--yes`. | 0, 1 lint errors |
| `fil rules schema` | Prints the JSON Schema bundled with this binary (same text as `rules/rule-pack.schema.json`). | 0 |

Help text, completions (zsh, bash, fish) and the man page gain `rules` and its subcommands (chapter 05 §8).

## 8. Validation (`PackValidator`)

### 8.1 Where it runs

**[New]** One implementation in CleanCore: `fil rules lint`, `fil rules test`, the loader (§5.3) and the tests use it.

### 8.2 Checks

Errors (the pack is refused):

1. JSON parses; top level is an object; no unknown key at any level; types as in §2.3–§2.5; limits (size, counts,
   lengths).
2. `schema` is 1; ids match their patterns; the file name equals the id; entry ids unique; the pack id is not a
   built-in rule id or reserved word.
3. Every pattern passes §3.1 and §3.2 for its kind and `match`.
4. Exclusions both ways, shared locations, denied names (§4.2 1–3).
5. Safety not below the kind's floor, `download` cap, Apple-component floor (§2.6).
6. `keepNewest` only with `old-versions`; `match: file` only with its three kinds; `regenerates.by` present.
7. Not at or below a built-in claim (§6); across the files given, no two packs' patterns overlap.
8. **Examples on a fixture.** A temporary home is built with one folder per `examples.match` and
   `examples.noMatch` path (each holding a 1 MiB file so sizes pass; `requireChildren` folders created for matches);
   the entry's patterns run on a real scan of it with size, age, running and in-use checks off. Every `match` path
   must be a candidate of that entry; no `noMatch` path may be a candidate of any entry. Example paths have no
   wildcards; a `match` path must pass §4.2 (a `noMatch` path may name an excluded folder, to prove it is not taken).

Warnings (reported, pack loads): no `tr` text, no URL in `evidence`, a pattern under `Library/Caches/<x>` or a
Chromium cache layout that a generic rule already finds with the same safety (the pack only adds attribution, which is
fine, but the reviewer should know).

## 9. Contributor flow

### 9.1 `rules/README.md`

**[New]** The author's guide, linked from `CONTRIBUTING.md` and the README: what a pack is, the safety rules of §4 in
plain words, the format with the example of §2.2, the kinds table, how to find the folders (`fil scan ~ --top 50`,
the Disk Map), how to test (`fil rules lint`, `fil rules test`), what evidence is accepted, and what is never accepted
(D49 list).

### 9.2 Pull request template

**[New]** `.github/PULL_REQUEST_TEMPLATE/rule-pack.md` (linked as `?template=rule-pack.md` from `rules/README.md`):

- App or tool, version(s) checked, macOS version.
- For each entry: what the folder holds, how it comes back (`regenerates`), evidence link or reasoning.
- Output of `fil rules lint rules/packs/<id>.json` and of `fil rules test rules/packs/<id>.json` on the author's Mac
  (paths may be redacted).
- Checklist: Trash-only; nothing under Documents, Desktop, cloud folders, mail, messages, backups, VMs or emulators;
  no sign-in, cookies or site data; `examples` cover every entry; I am the app's maker / I use the app (say which);
  CLA signed.

An issue template `.github/ISSUE_TEMPLATE/rule-pack-request.yml` lets users ask for a pack (app, folder, size seen).
Label `rule-pack`.

### 9.3 JSON Schema

**[New]** `rules/rule-pack.schema.json`, draft 2020-12, describing §2.3–§2.5 (types, enums, patterns, limits,
`additionalProperties: false`). Packs point to it with `"$schema": "../rule-pack.schema.json"` so editors complete and
check fields. The schema is for editors; `PackValidator` is the authority (the schema cannot express §3.2, §4 or §8.2
7–8). A test checks that the schema's enums (kinds, safety, `regenerates.by`, `match`, `appRunning`) equal the Swift
enums, and `fil rules schema` prints the same bytes.

### 9.4 CI

**[New]** (release-engineer) In `.github/workflows/ci.yml`, after the release build: `.build/release/fil rules lint
rules/packs/*.json` (all packs together, so overlaps between packs are caught). `swift test` already runs
`RulePackTests`. A pull request that only touches `rules/` runs the same job.

### 9.5 Maintainers and review (D47)

**[New]** `maintainers` names who knows the app's data; it is shown by `fil rules list` and in the app. It is not
turned into `CODEOWNERS` entries: GitHub ignores code owners without write access, and the repository owner reviews
every pack anyway (`* @productdevbook` **[Exists]**, `.github/CODEOWNERS`). A change to a pack by someone else should
mention its maintainers; the PR template asks for it. An app maker who wants to be the maintainer adds themselves in
their first pull request.

### 9.6 `CONTRIBUTING.md`

**[New]** A section "Rule packs" of five lines: what they are, link to `rules/README.md`, the two commands, the PR
template, "packs only ever move folders to the Trash".

## 10. The app

**[New]** (F-087)

- The Cleanup tab builds its groups from `Rules.all` **[Exists]** (`Sources/AppCore/CleanupList.swift:26`), so pack
  rules appear without new grouping code. A pack group's header is the pack `name`; under it a caption
  "Rule pack by @a, @b" (`Rule pack by %@` / `%@ tarafından kural paketi`), and the pack `summary` in the user's
  language (`tr` if present and the app runs in Turkish, else `en`).
- A row shows the entry `title` (localized the same way) and the kind label (§2.6, from the String Catalog:
  `pack.kind.<kind>` with `tr`); the hover help says "Rule by <pack name>". `app is running` replaces the title as the
  note as for built-in rules.
- Built-in rule groups keep `rule.<id>.title`; pack groups have no catalog key of their own (the text comes from the
  pack). `CatalogTests` **[Change]**: every built-in rule still needs its keys; every `PackKind` needs
  `pack.kind.<kind>` with `tr`; the caption key exists with `tr`.
- Selection, confirmation, removal and progress are unchanged: pack candidates are ordinary Trash candidates.

## 11. Tests and budget

All on fixtures (`TestSupport`), never the real home, Trash or a running app. `RulePackTests.swift` in
`Tests/CleanCoreTests`, CLI cases in `Tests/FilTests`.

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
| bundled packs: every bundled pack validates, ids unique, no two overlap; decoding all of them < 20 ms in a release build | §5.3 |
| schema: enums equal the Swift enums; `fil rules schema` equals the file | §9.3 |
| CLI: `fil rules lint` exit 0/1/2 and line format; `fil rules test --home <fixture>` lists candidates and not-listed reasons and moves nothing; `fil rules list --json` schema; `fil list --json` has `pack` (null for built-in); completions offer `rules` | §7 |

Budget: on the owner's home, `fil list --timings` shows every pack together under 50 ms more than without packs (the
patterns walk only named subtrees of the tree).

## 12. Decisions and open questions

The owner confirms or reverts each in F-097. A reverted decision changes this chapter first. D22 (virtual machines and
emulators are never touched) holds for packs without exception.

- **D37** Packs are JSON files `rules/packs/<id>.json`, one per app or tool, `schema: 1`; JSON because Foundation
  decodes it with no dependency and editors validate it with a JSON Schema.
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
- **D52** An Apple component (`com.apple.*` in the path) has the floor `review` in packs, as in `app-caches`; Apple
  containers allow only `Data/Library/Caches` and the named exception `Mail Downloads`.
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
7. Should `build-output` also skip denied names below the match, as D53 does for `package-cache` and `models`? **No**; no
   bundled entry loses a match to it.
8. `old-versions` for bare version folder names (Blender)? **No**: those folders hold the user's settings, extensions and
   presets, which are never pack material (§2.6).
9. Unity's `Library/Unity`? **Not a root**: it holds Asset Store packages that may not come back. The package cache is
   `Library/Caches/Unity/upm` in current versions; it joins the `unity` pack (`package-cache`, `review`) in F-103, so
   `app-caches` no longer offers it as `safe`.
10. Podcasts downloads in the Apple group container? **No** (D52): a feed may have dropped the episode. Reopened only
    with a test on a Mac that has downloads.
11. Folders that hold `.git` inside package caches of named tools? **No**: "a folder with `.git` is never listed" stays
    simple, and Cargo removes unused checkouts itself.
12. Turkish label for `logs`: **"Günlükler"** in both places, as macOS's Console says; `rule.logs.title` changes (F-105).

## 13. The catalog

**[New]** (F-090–F-095) The second half of the milestone. Each issue authors the packs of one category; each pack is a
separate file and may be its own pull request. The agent that writes a pack must, for every entry, check the folder on
a real Mac or in the app's documentation or source, cite the evidence in the pack, and show `fil rules test` output in
the pull request. Paths below are starting points to verify, not facts: a path that cannot be confirmed is left out.
"Overlap" names the built-in rule that finds the folder today (the pack then adds attribution and maybe a stricter
safety); "built-in" means a lint error, do not add.

### 13.1 Browsers (F-090)

| Pack | Entries (kind, proposed safety) | Overlap |
|---|---|---|
| `chrome` | `Library/Caches/Google/Chrome/*/Cache`, `…/Code Cache` (cache, safe); `Library/Application Support/Google/Chrome/*/{Code Cache,GPUCache,DawnGraphiteCache,DawnWebGPUCache}`, `…/GrShaderCache`, `…/ShaderCache`, `…/GraphiteDawnCache` (cache, safe); `…/*/Service Worker/CacheStorage`, `ScriptCache` (web-offline-data, review); `…/Crashpad/completed` (crash-reports, safe); `…/OptGuideOnDeviceModel` (models, review); `Library/Caches/com.google.SoftwareUpdate` (update-downloads, safe) | `app-caches` (`Library/Caches/Google` whole), `app-data-caches` A/A'/B |
| `brave`, `edge`, `vivaldi`, `opera`, `arc`, `dia`, `chromium` | Same Chromium layout under each browser's `Library/Caches/<x>` and `Library/Application Support/<x>` | as Chrome |
| `firefox` | `Library/Caches/Firefox/Profiles/*/cache2`, `…/startupCache`, `…/thumbnails` (cache, safe); `Library/Application Support/Firefox/Crash Reports/submitted` (crash-reports, safe) | `app-caches` |
| `zen`, `librewolf`, `floorp` | Firefox layout under their names | `app-caches` |
| `safari` | `Library/Caches/com.apple.Safari` (cache, review: Apple floor), `Library/Containers/com.apple.Safari/Data/Library/Caches` (cache, review); never `Library/Safari` (excluded) | `app-caches` review |

### 13.2 Chat and Electron apps (F-091)

Caches only, never messages, attachments or media a chat keeps as history (D49).

| Pack | Entries | Overlap |
|---|---|---|
| `slack` | `Library/Application Support/Slack/{Cache,Code Cache,GPUCache}` (cache, safe), `…/Service Worker/CacheStorage` (web-offline-data, review), `…/logs` (logs, safe); same below `Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack`; `Library/Caches/com.tinyspeck.slackmacgap.ShipIt` (update-downloads, safe) | `app-data-caches` A, `app-caches` |
| `discord` | as §2.2 | same |
| `teams` | `Library/Containers/com.microsoft.teams2/Data/Library/Caches` (cache, safe); WebView2 caches below `…/Application Support/Microsoft/MSTeams/EBWebView/*/{Cache,Code Cache,GPUCache}` (cache, safe); `Library/Logs/Microsoft/Teams` (logs) | `app-data-caches` C, `logs` |
| `zoom` | `Library/Caches/us.zoom.xos` (cache, safe); `Library/Logs/zoom.us` (logs); update folder if confirmed | `app-caches`, `logs` |
| `whatsapp` | `Library/Containers/net.whatsapp.WhatsApp/Data/Library/Caches` (cache, safe) only | `app-data-caches` C |
| `telegram` | `Library/Caches/ru.keepcoder.Telegram` and container caches only; media in `postbox` is history (left out) | `app-caches` |
| `signal` | `Library/Application Support/Signal/{Cache,Code Cache,GPUCache}`; never `attachments.noindex`, `sql` | `app-data-caches` A |
| `notion`, `obsidian`, `figma` (desktop shell), `postman`, `linear`, `claude`, `chatgpt` | Chromium caches under each `Library/Application Support/<App>`; `claude` never `vm_bundles` (D22) | `app-data-caches` A |

### 13.3 Editors and IDEs (F-092)

| Pack | Entries | Overlap |
|---|---|---|
| `vscode` | `Library/Application Support/Code/{Cache,CachedData,CachedExtensionVSIXs,CachedProfilesData,Code Cache,GPUCache}` (cache, safe), `…/logs` (logs, safe), `…/Crashpad/completed`, `…/Service Worker/CacheStorage` (review); `Library/Caches/com.microsoft.VSCode.ShipIt` (update-downloads); never `User`, `extensions` | `app-data-caches` A |
| `cursor`, `windsurf`, `vscodium`, `vscode-insiders`, `kiro` | VS Code layout under their names; their ShipIt folders | same |
| `zed` | `Library/Caches/Zed`, `Library/Logs/Zed` | `app-caches`, `logs` |
| `jetbrains` | `Library/Caches/JetBrains/*` (old-versions, `keepNewest: 1`, review); `Library/Logs/JetBrains/*` (logs, safe); `Library/Application Support/JetBrains/*` (old-versions, `keepNewest: 1`, careful: old settings and plugins) | `app-caches`, `logs` |
| `android-studio` | `Library/Caches/Google/AndroidStudio*` (old-versions `keepNewest: 1`), `Library/Logs/Google/AndroidStudio*`; never `.android` (D22) | `app-caches` |
| `xcode-extras` | `Library/Developer/Xcode/DocumentationCache`, `Library/Developer/Xcode/iOS Device Logs` (logs), `Library/Developer/Xcode/Products` (build-output, review) if confirmed; never `UserData/Previews` (simulator devices, D22), never the built-in claims | `app-caches` |
| `sublime-text`, `nova`, `bbedit` | `Library/Caches/<id>` | `app-caches` |

### 13.4 Developer toolchains (F-093)

Built-in already: npm `_cacache` and `_npx`, pnpm store, Yarn, Go, pip, uv, `.cargo/registry/cache`, `.gradle/caches`,
CocoaPods, Homebrew (do not add).

| Pack | Entries (kind, safety) | Overlap |
|---|---|---|
| `bun` | `.bun/install/cache` (package-cache, review) | `tagged-caches`? |
| `deno` | `Library/Caches/deno` (package-cache, review) | `app-caches` safe → stricter |
| `cargo` | `.cargo/registry/src`, `.cargo/registry/index`, `.cargo/git/db`, `.cargo/git/checkouts` (package-cache, review) | none |
| `rustup` | `.rustup/downloads`, `.rustup/tmp` (temp, safe); never `toolchains` | none |
| `pipx`, `poetry`, `pdm`, `hatch` | `.local/pipx/.cache`, `Library/Caches/pypoetry/{cache,artifacts}` (never `virtualenvs`), `Library/Caches/pdm`, `Library/Caches/hatch` (package-cache, review) | `app-caches` |
| `conda` | `miniconda3/pkgs`, `miniforge3/pkgs`, `anaconda3/pkgs`, `mambaforge/pkgs`, `.conda/pkgs` (package-cache, review; note: environments hard-link from `pkgs`, so little may be freed; the evidence must say so) | none |
| `maven` | `.m2/repository` (package-cache, **careful**: `mvn install` puts local builds there) | none |
| `sbt-ivy-coursier` | `.ivy2/cache`, `.sbt/boot`, `Library/Caches/Coursier` (package-cache, review) | `app-caches` |
| `gradle-extras` | `.gradle/wrapper/dists/*` (old-versions, `keepNewest: 2`), never `jdks`, `daemon` (M10 Q4) | none |
| `swiftpm`, `carthage` | `Library/Caches/org.swift.swiftpm`, `Library/Caches/org.carthage.CarthageKit` (package-cache, review) | `app-caches` safe → stricter |
| `dart-flutter` | `.pub-cache/hosted`, `.pub-cache/git` (package-cache, review); never `bin`, `global_packages` | none |
| `composer`, `rubygems`, `nuget` | `Library/Caches/composer`, `.composer/cache`, `.gem/ruby/*/cache`, `.nuget/packages`, `.local/share/NuGet/http-cache` (package-cache, review) | `app-caches` |
| `terraform` | `.terraform.d/plugin-cache` (package-cache, review) | none |
| `playwright`, `puppeteer`, `cypress` | `Library/Caches/ms-playwright`, `.cache/puppeteer`, `Library/Caches/Cypress` (package-cache, review: browsers download again) | `app-caches` safe → stricter |
| `huggingface`, `torch`, `ollama`, `lm-studio`, `whisper` | `.cache/huggingface/hub`, `.cache/huggingface/datasets`, `.cache/torch/hub`, `.ollama/models`, `.lmstudio/models`, `.cache/whisper` (models: review; `ollama` and `lm-studio` **careful**: user-made models live there too) | `tagged-caches` for some |
| `bazel` | `.cache/bazel` (build-output, review) | none |
| `node-gyp`, `electron-builder`, `prisma`, `pre-commit` | `Library/Caches/node-gyp`, `Library/Caches/electron`, `Library/Caches/electron-builder`, `.cache/prisma`, `.cache/pre-commit` (package-cache, review) | `app-caches` |

### 13.5 Creative and media (F-094)

| Pack | Entries | Overlap |
|---|---|---|
| `adobe` | `Library/Application Support/Adobe/Common/Media Cache Files`, `…/Common/Media Cache`, `…/Common/Peak Files` (cache, safe; Adobe documents cleaning them); `Library/Caches/Adobe/*` | `app-caches` |
| `figma` | `Library/Application Support/Figma/DesktopProfile/*/{Cache,Code Cache,GPUCache}` (cache, safe) | `app-data-caches` A |
| `sketch` | `Library/Caches/com.bohemiancoding.sketch3` | `app-caches` |
| `davinci-resolve` | logs and caches under `Library/Application Support/Blackmagic Design/DaVinci Resolve` if confirmed; `CacheClip` in `Movies` is out of reach (excluded) | none |
| `blender` | old version folders `Library/Application Support/Blender/*` (old-versions, `keepNewest: 1`, careful: they hold settings) | none; Metal caches are built-in (location E) |
| `spotify` | `Library/Caches/com.spotify.client` (cache, safe); `Library/Application Support/Spotify/PersistentCache` (offline-media, review: offline songs live there) | `app-caches` |
| `apple-music`, `podcasts` | `Library/Caches/com.apple.Music` (cache, review); Podcasts downloads in its group container (offline-media, review) | `app-caches` |
| Not reachable | Final Cut render files (inside `.fcpbundle`: use Final Cut's "Delete Generated Library Files"), Logic and GarageBand sound libraries (`/Library`) | — |

### 13.6 Games, cloud and system items (F-095)

| Pack | Entries | Overlap |
|---|---|---|
| `steam` | `Library/Application Support/Steam/appcache/httpcache` (cache, safe), `…/steamapps/shadercache` (cache, safe), `…/depotcache` (package-cache, review), `…/logs` (logs), `…/dumps` (crash-reports) | none |
| `epic-games`, `battle-net`, `minecraft` | web caches and logs of the launchers; never game installs or saves | none |
| `onedrive`, `dropbox`, `google-drive` | only the apps' own `Library/Containers/<id>/Data/Library/Caches` and logs; never sync content (D49: `DriveFS`, `CloudStorage` excluded) | `app-data-caches` C |
| `ios-updates` | `Library/iTunes/iPhone Software Updates/*.ipsw`, `…/iPad Software Updates/*.ipsw` (installers, review, `match: file`) | none (`large-old-files` skips `Library`) |
| `apple-mail` | `Library/Containers/com.apple.mail/Data/Library/Mail Downloads` (temp, review) | none |
| `apple-system` | user-level Apple caches with clear evidence (e.g. `Library/Caches/com.apple.helpd`, `Library/Caches/com.apple.amsengagementd`) (cache, review) | `app-caches` review |
| Not reachable | iOS backups (D49), QuickLook thumbnails and font caches (outside home, `atsutil` is a command), MacPorts | — |

## As built

- **F-085 (5ac4d64, 0c2f2ff, 264467b).**
  - §5.2: the build-tool plugin `RulePacksPlugin` runs `RulePackEmbed`, which writes every pack into a generated
    Swift file as Base64 strings; CleanCore decodes them on first use. `RulePackEmbed` does not validate: doing so
    would make it depend on CleanCore, which depends on its output. CI lint and the test `bundledPacksAreValid` are
    the gate (D54).
  - JSON is read by Fil's own strict parser (`PackJSON`), which refuses duplicate keys; Foundation's decoder takes
    the last value silently.
  - A match that a run-time check declines (in use, git, `minAgeDays`, `appRunning: skip`, ...) is still claimed, so
    no generic rule (`app-caches`, `app-data-caches`, `tagged-caches`) offers the same folder instead.
  - `com.apple.` anywhere in a component raises a `*` match to `review` (D52), not only a literal `com.apple.*` owner.
  - Under the shared hidden folders (`.cache`, `.config`, `.local`) the owner part is one level
    deeper: `.cache/huggingface/hub`, not `.cache/*`.
  - Kind `old-versions` requires `keepNewest`.
  - `appNames` refuses generic process names (`python`, `node`, `java`, `bash`, `electron`, ...).
  - Apple group containers allow only `Library/Caches` below the group; the §3.2 example used `Library/Cache` and
    was invalid (fixed).
  - `CatalogTests` skip the pack rules: their text comes from the packs, not the String Catalog.
  - Performance: 98 packs load in 7.5 ms in a release build (38 ms before 0c2f2ff), `fil rules list` in 13.5 ms;
    `fil list --timings` rules total about 160 ms on the owner's home. The timing test measures the thread's CPU time
    of `RulePacks.load`, best of three, so a parallel test run does not fail it. The budget of §11 holds.
  - Denied names (264467b, D53): for `package-cache` and `models` a denied name below the matched folder no longer
    refuses it (`~/.bun/install/cache` held an npm package `cookies`, `~/.cargo/registry/src` a crate's `extensions`
    folder); `.git`, `.ssh`, `.gnupg` and packages below refuse every kind.
- **F-086 (4823bb1).** `fil rules test` writes no snapshot and no tool-path cache, and checks only the given pack: it
  does not report overlaps with other packs (`fil rules lint` with all files does). `fil clean --json` items carry
  `pack` as `fil list --json` candidates do. A pack group's dry-run line ends `id <pack> -> trash`. Completions offer
  `<pack>/<entry>` selectors.
- **F-087 (02e9b29).** As specified. The Turkish kind label for `logs` is "Günlükler"; the built-in `logs` rule says
  "Kayıtlar" (§12 question 12).
- **F-088 (8bce099).** The schema is generated in Swift (`PackSchema.text`, enums taken from the Swift enums);
  `rules/rule-pack.schema.json` is checked byte for byte against it by a test, and every bundled pack must point to
  it with `$schema`.
- **F-089 (0e649e0).** CI lints `rules/packs/*.json` with the release `fil`; `.github/PULL_REQUEST_TEMPLATE/
  rule-pack.md` and `.github/ISSUE_TEMPLATE/rule-pack-request.yml`.
- **F-090–F-095 (5a8f756, cf2ef7d, 9b58c0b, df5f467, 2c4de26, bfb5eb0).** 98 packs, 261 entries: browsers 14, chat
  and Electron 14 (with `discord`), editors and IDEs 13, developer toolchains 37, creative and media 11, games, cloud
  and system 9. Differences from §13:
  - Not built: `blender` (bare version folders, D51; §12 question 8); `bazel` (`~/.cache/bazel` is Linux-only, the
    macOS output base is outside home; only `bazelisk`); `pre-commit`, cargo `git/checkouts` and pub `git` (they hold
    `.git` and are never listed; question 11); Unity's `Library/Unity` (no allowed root; question 9); Podcasts
    episodes (group container `Library/Cache`; question 10); `pdm`, `hatch`, `google-drive`, `apple-mail`,
    `apple-system` (not confirmed or no source).
  - Gradle wrapper dists are one `package-cache` entry at `review`, not `old-versions`: names like
    `gradle-9.8.0-bin` carry no trailing version (D51).
  - `xcode-extras`: documentation cache, device logs and Xcode's cache, all `review`; `Products` dropped (Organizer
    data). Adobe Team Projects cache dropped (may hold unshared edits). Claude's `Cache` is a symlink the scan does
    not follow, so only `Cache.noindex` is matched. Unconfirmed paths with no source (Affinity caches, Resolve, Unity
    Hub and Unreal logs) are `review`.
  - Real home, read only: the packs found about 6.8 GB before 264467b; after it, also `~/.bun/install/cache`
    (2.9 GB) and `~/.cargo/registry/src` (369 MB).
- **F-096.** README "Rule packs" section, CHANGELOG `[Unreleased]` and CLAUDE.md describe M11.

## Glossary additions

rule pack (pack), pack id, entry, entry id, kind (`PackKind`: `cache`, `logs`, `crash-reports`, `temp`,
`update-downloads`, `web-offline-data`, `package-cache`, `build-output`, `old-versions`, `models`, `offline-media`,
`installers`), safety floor, path pattern, owner part, allowed root, minimum depth, pack exclusions
(`Rules.packExcludedSubtrees`), denied component names, built-in claims (`Rules.builtinClaims`), conditions (`when`:
`minBytes`, `minAgeDays`, `requireChildren`, `appRunning`), `keepNewest`, product name, `regenerates` (`app`, `tool`,
`download`), evidence, examples (`match`, `noMatch`), maintainers, bundled packs (`RulePacks.bundled`,
`BundledPacks`), `RulePacksPlugin`, `RulePackEmbed`, `PackValidator`, `PackSource` (`Candidate.pack`), `fil rules`
(`list`, `lint`, `test`, `schema`), selector `<pack>/<entry>`, `rules/rule-pack.schema.json`, label `rule-pack`.
