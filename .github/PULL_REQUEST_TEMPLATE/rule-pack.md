## Rule pack

<!-- Opened from ?template=rule-pack.md. Spec: docs/design/11-rule-packs.md; guide: rules/README.md. -->

Pack file: `rules/packs/<id>.json`

- **App or tool, version(s) checked:**
- **macOS version:**
- **Maintainer handle(s)** (who knows this app's data; added to `maintainers`): @
- **I am** the app's maker / I use the app (say which):

## Entries

For each entry: what the folder holds, how it comes back (`regenerates`), and the evidence (link or reasoning).

| Entry id | What the folder holds | Comes back by | Evidence |
| --- | --- | --- | --- |
|  |  |  |  |

## Safety reasoning

Why is each entry safe to move to the Trash at the safety you chose? What does the user lose if they delete it
while the app is running, or never get back?

## `fil rules lint` output

```text
$ fil rules lint rules/packs/<id>.json
```

## `fil rules test` output

On your own Mac, paths may be redacted. Add a fixture or `examples` for every entry.

```text
$ fil rules test rules/packs/<id>.json
```

## Checklist

- [ ] Trash only: no commands, scripts or URLs
- [ ] Nothing under Documents, Desktop, cloud folders, mail, messages, backups, VMs or emulators
- [ ] No sign-ins, cookies or site data
- [ ] `examples` cover every entry
- [ ] `fil rules lint rules/packs/*.json` has no errors; warnings are explained above
- [ ] `fil rules test` run with a fixture or on a real home folder
- [ ] `CHANGELOG.md` `[Unreleased]` updated
- [ ] I have signed the [CLA](https://github.com/productdevbook/fil/blob/main/CLA.md)
