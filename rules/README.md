# Rule packs

A rule pack tells Fil which folders of one app or tool can go to the Trash, and why that is safe. It is a JSON file in
`rules/packs/<id>.json`; no code. Packs are compiled into `fil` and Fil.app, so a pack reaches users only after it was
reviewed in a pull request, linted and tested. App makers are welcome to write the pack for their own app.

The full specification is [docs/design/11-rule-packs.md](../docs/design/11-rule-packs.md). This page is the short
version.

## What a pack can do, and what it never can

- **Trash only.** Every item a pack finds is moved to the Trash, where the user can put it back. A pack has no
  commands, scripts, URLs or environment variables. A tool that needs its own cleaning command gets a built-in rule
  instead.
- **Only below home, only under an allowed root** (table below), and only folders the scan already found. Fil never
  lists the disk for a pack.
- **Never personal data.** Excluded subtrees and denied folder names are checked both ways, when you lint and again
  on every run: a pattern may not point into one, and a matched folder may not hold one. One exception: for the kinds
  `package-cache` and `models` a matched folder may hold denied names (an npm package can be called `cookies`), but
  never `.git`, `.ssh`, `.gnupg`, an app or another package such as a virtual machine.
- **Every check of the built-in rules applies.** A folder that a process has open is not listed; while the app runs,
  its items are only `review` (or not listed with `"appRunning": "skip"`); a folder inside a git repository is not
  listed; the identity of the folder is checked again right before the move.
- **Safety floors.** Each kind has a least strict safety; a pack may be stricter, never looser. Data that comes back
  only by downloading it again (`"regenerates": { "by": "download" }`) is never `safe`, and a path with an Apple
  component (`com.apple.*`) is at least `review`.
- **Built-in rules win.** The specific built-in rules (Xcode, Android system images, Homebrew, npm, pnpm, Yarn, Go,
  pip, uv, Cargo's registry cache, Gradle's `caches`, CocoaPods) claim their folders first; a pack path at or below one
  of them is a lint error. Packs claim before the generic rules (`app-caches`, `app-data-caches`, `logs`, ...), so your
  pack names the folder ("Slack · Cache") and may make it stricter. Two packs may not match the same folder.

### Never accepted

These are never pack material, whatever the evidence:

- iOS and iPadOS device backups (`Library/Application Support/MobileSync`).
- Cloud sync content: iCloud Drive (`Library/Mobile Documents`), `Library/CloudStorage`, Google Drive (`DriveFS`),
  Dropbox and OneDrive folders.
- Messages, history, attachments and media a chat app keeps; mail (`Library/Mail`).
- Anything in `Documents`, `Desktop`, `Downloads`, `Movies`, `Music`, `Pictures`, `Public`, `Applications`, and the
  Photos, Music, TV, Final Cut and Logic libraries.
- Keychains, accounts, cookies, preferences, browser sign-ins and site data (`Local Storage`, `Session Storage`,
  `IndexedDB`, `databases`, `File System`, `Cookies`, `Network`), extensions and their settings, backups, `.git`,
  `.ssh`, `.gnupg`, `.aws`, `.kube`, `.docker`, `.password-store`.
- Virtual machines and emulators: UTM, Parallels, VMware, OrbStack, Lima, Colima, Vagrant, Docker data, `.android`,
  `Library/Developer/CoreSimulator`, Claude `vm_bundles`. Fil never touches them.
- Anything outside home (`/Library`, `/opt/local`, `/private/var/folders`): packs cannot reach it.

## The format

```json
{
  "$schema": "../rule-pack.schema.json",
  "schema": 1,
  "id": "discord",
  "name": "Discord",
  "bundleIds": ["com.hnc.Discord"],
  "homepage": "https://discord.com",
  "maintainers": ["productdevbook"],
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
    }
  ]
}
```

The `$schema` line lets your editor complete and check the fields
([rule-pack.schema.json](rule-pack.schema.json); `fil rules schema` prints the same). Unknown and duplicate keys are
an error, so a typo never falls back to a default. A file is at most 64 KiB.

| Key | Required | What |
| --- | --- | --- |
| `schema` | yes | `1` |
| `id` | yes | lower case and `-`, 2–40 characters, equal to the file name; it is the rule id in `fil list` and `fil clean`. Not a built-in rule id and not `pack`, `rules`, `all` or `duplicates` |
| `name` | yes | the app's or tool's own name, not translated |
| `bundleIds` | no | bundle ids of the app (and its App Store or beta variants), at most 16, for the running-app check |
| `appNames` | no | at most 16 names of running apps, as macOS shows them, for the running check when there is no bundle id (`node`, `java`, ... are too generic). Command-line tools and daemons are not matched; for those only the check for open files applies |
| `homepage` | yes | `https://` URL, up to 500 characters |
| `maintainers` | yes | 1–20 GitHub handles without `@`; shown in `fil list` and the app. Add yourself if you know the app's data |
| `summary` | yes | `{ "en", "tr"? }`, one sentence (10–200 characters) a non-developer understands |
| `entries` | yes | 1–50 entries |

Each entry:

| Key | Required | What |
| --- | --- | --- |
| `id` | yes | unique in the pack; `fil clean <pack>/<entry>` selects it |
| `title` | yes | `{ "en", "tr"? }`, 2–60 characters, what the row says ("Web cache") |
| `description` | no | `{ "en", "tr"? }`, up to 300 characters: more detail about the entry. `fil rules list --long` and `--json` show the English text; Fil.app shows it when the pointer rests on a row |
| `kind` | yes | one of the kinds below |
| `safety` | yes | `safe`, `review` or `careful`; not below the kind's floor |
| `match` | no | `folder` (default) or `file` (a file of 50 MiB or more; kinds `installers`, `models`, `offline-media` only) |
| `paths` | yes | 1–16 path patterns |
| `when` | no | `minBytes` (default and least 1 MiB), `minAgeDays` (0–3650: that many whole days without a change), `requireChildren` (at most 8 names of child folders that must exist; not with `match: file`), `appRunning` (`review` or `skip`) |
| `keepNewest` | `old-versions` only | 1–5: that many newest version folders of each product are kept |
| `regenerates` | yes | `{ "by": "app" \| "tool" \| "download", "how": "..." }`: who makes it again, and how |
| `evidence` | yes | 1–5 items, each an `https://` link (up to 500 characters) or a sentence (20–300 characters) |
| `examples` | yes | `{ "match": [...], "noMatch": [...] }`: plain paths relative to home that the patterns must (1–32) and must not (up to 32) match |

Turkish (`tr`) is optional; without it the app shows English, and `fil rules lint` warns. The command line always
prints English.

### Kinds and safety floors

| Kind | What | Floor |
| --- | --- | --- |
| `cache` | disk, code, GPU, shader and thumbnail caches the app rebuilds | safe |
| `logs` | log files | safe |
| `crash-reports` | crash reports already sent or processed | safe |
| `temp` | temporary files of finished work, copies of opened attachments | safe |
| `update-downloads` | downloaded updates of the app itself (Sparkle, Squirrel, ShipIt) | safe |
| `web-offline-data` | Service Worker `CacheStorage`, offline copies of web apps | review |
| `package-cache` | downloaded libraries of a package manager | review |
| `build-output` | build products a tool rebuilds (outside projects) | review |
| `old-versions` | data folders of older versions of the same app (needs `keepNewest`) | review |
| `models` | downloaded machine-learning models | review |
| `offline-media` | songs, podcasts and videos downloaded for offline use | review |
| `installers` | installer images kept after use (`.ipsw`, bundled `.dmg`) | review |

There is no kind for settings, documents, messages, accounts or sign-ins.

### Path patterns

A pattern is a path relative to home, components separated by `/`. A component is a name, or contains `*`, which
matches any run of characters inside that one component (`Profile *`, `*.ipsw`). At most three components have a
`*`. Matching ignores case. Not allowed: `/` at the start, `~`, `.` or `..`, `**`, `?`, `[`, `{`, a backslash, an empty
component, more than 12 components or 255 bytes.

The part up to and including the folder that names the app (the owner part, `<...>` below) has no `*`, so every
pattern belongs to one named app. A last component that is only `*` is allowed for `logs`, `crash-reports` and
`old-versions`.

| Allowed root | Least components | Example |
| --- | --- | --- |
| `Library/Caches/<x>` | 3 | `Library/Caches/com.spotify.client` |
| `Library/Logs/<x>` (kinds `logs`, `crash-reports`) | 3 | `Library/Logs/JetBrains/*` |
| `Library/Application Support/<App>/<y>` (never the app's whole folder) | 4 | `Library/Application Support/Slack/Cache` |
| `Library/Containers/<id>/Data/Library/Caches` | 6 | `Library/Containers/com.microsoft.teams2/Data/Library/Caches` |
| `Library/Containers/<id>/Data/Library/Application Support/<App>/<y>` (not `com.apple.*`) | 8 | |
| `Library/Containers/<id>/Data/tmp` (kind `temp`, not `com.apple.*`) | 5 | |
| `Library/Group Containers/<g>/<y>` | 4 | |
| `Library/Group Containers/<g>/Library/Caches` (the only path in an Apple group) | 5 | `Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Caches` |
| `Library/Developer/<x>/<y>` | 4 | `Library/Developer/Xcode/DocumentationCache` |
| `Library/iTunes/<x>` (kind `installers`) | 3 | `Library/iTunes/iPhone Software Updates` |
| `.<tool>/<y>` (a hidden folder at the top of home) | 2 | `.bun/install/cache` |
| `.cache/<tool>/<y>`, `.config/<tool>/<y>`, `.local/<tool>/<y>` (folders many tools share) | 3 | `.cache/huggingface/hub` |
| `.local/share/<tool>/<y>`, `.local/state/<tool>/<y>` | 4 | |
| `<toolhome>/<y>` for `go`, `miniconda3`, `miniforge3`, `mambaforge`, `anaconda3` | 2 | `miniconda3/pkgs` |

The only path allowed in an Apple container outside its caches is
`Library/Containers/com.apple.mail/Data/Library/Mail Downloads` (kind `temp`).

## Writing a pack

1. **Find the folders.** `fil scan ~ --top 50` lists the largest folders; the Disk Map in Fil.app shows them. Look
   in the app's own folders under `Library/Caches`, `Library/Application Support/<App>`, `Library/Containers/<id>`
   and `Library/Logs`.
2. **Know why each one is safe.** For every entry, find out what the folder holds and what happens when it is gone:
   does the app make it again by itself (`app`), does the tool make it on its next run (`tool`), or does it have to be
   downloaded again (`download`, at least `review`)? If you cannot tell, leave the folder out.
3. **Give evidence.** A link to the vendor's documentation, the app's source code or an issue is best. When an app
   documents nothing, a sentence that explains how you know is accepted ("Electron keeps Chromium's caches in the
   userData folder; deleting them signs nobody out"). Without any link, lint warns.
4. **Add examples.** `match` lists real paths (relative to home) the entry must find; `noMatch` lists paths it must not,
   such as the app's own folder or its `Local Storage`. Lint builds a temporary home from them and runs your pack on
   it.
5. **Lint and test.**

   ```sh
   swift build -c release
   .build/release/fil rules lint rules/packs/<id>.json
   .build/release/fil rules test rules/packs/<id>.json
   ```

   `fil rules lint` prints one line per finding, `<file>: <JSON path>: error: <message>` (or `warning:`), and exits 1
   when there is an error. Lint all packs together before you open the pull request, so overlaps show:
   `.build/release/fil rules lint rules/packs/*.json`.

   `fil rules test` lints the file, then runs it on your home folder (or `--home DIR`) after the built-in rules that
   run before packs, and prints what it would list and every matched folder it does not list, with the reason
   (`claimed by ...`, `excluded (...)`, `inside a git repository`, `in use`, `under ... bytes`, ...). It never moves
   anything and has no `--yes`. Only bundled packs run in `fil list` and `fil clean`; a pack file on disk is never
   loaded at run time.
6. **Open a pull request** with the
   [rule pack template](https://github.com/productdevbook/fil/compare?template=rule-pack.md): the app and the versions
   you checked, the macOS version, what each folder holds and how it comes back, and the output of `fil rules lint`
   and `fil rules test` (redact paths if you like). One pack per pull request is easiest to review. The repository
   owner reviews every pack; changes to a pack should mention its maintainers.

See [CONTRIBUTING.md](../CONTRIBUTING.md) for the build, the CLA and pull request rules.
