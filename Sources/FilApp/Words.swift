import AppCore
import CleanCore
import Foundation
import ScanCore

/// Texts that AppCore and the libraries give in English, found in the String Catalog by their typed case (09 §12).
enum Words {
    static func text(_ notice: TrashNotice) -> String {
        switch notice {
        case .selectFolder: String(localized: "Select a folder first.", bundle: .module)
        case .waitForScan:
            String(
                localized:
                    "Wait until the scan has finished; Fil never moves items on numbers that may be out of date.",
                bundle: .module)
        case .waitForStop: String(localized: "Wait until the scan has stopped.", bundle: .module)
        case .waitForCompare: String(localized: "Wait until the files have been compared.", bundle: .module)
        case .waitForCompareStop: String(localized: "Wait until the comparison has stopped.", bundle: .module)
        case .waitForEmptying:
            String(
                localized:
                    "Wait until Finder has emptied the Trash; an item moved there now could be deleted for good.",
                bundle: .module)
        case .refused(let why, let path):
            path.map { String(localized: "\($0): \(text(why))", bundle: .module) } ?? text(why)
        }
    }

    /// Why a scan runs again; ScanCore's own descriptions stay English (09 D7).
    static func text(_ reason: ScanReason) -> String {
        switch reason {
        case .snapshotNotUsed(let why): String(localized: "snapshot not used: \(why)", bundle: .module)
        case .uncertainBytes: String(localized: "snapshot has uncertain bytes", bundle: .module)
        case .updateRefused(let why): why
        }
    }

    static func text(_ why: TrashGuard.Refusal) -> String {
        switch why {
        case .outsideHome:
            String(
                localized: "Fil moves items to the Trash only inside your home folder. Use Finder for other places.",
                bundle: .module)
        case .systemFolder:
            String(
                localized: "This is a system or user folder that macOS and apps expect to exist.", bundle: .module)
        case .insideTrash:
            String(
                localized: "This is already in the Trash. Empty the Trash in Finder to free the space.",
                bundle: .module)
        case .syncsOrHoldsAppData:
            String(
                localized:
                    "This folder syncs to the cloud or holds app data; moving it to the Trash can also delete it from the cloud and your other devices, or break apps.",
                bundle: .module)
        case .onBreadcrumb: String(localized: "Go up a level to move the folder you are in.", bundle: .module)
        case .unknownIdentity:
            String(localized: "Fil does not know this folder's identity; Refresh and try again.", bundle: .module)
        }
    }

    /// `<label> · <Kind> · <n> folders` of a project group (chapter 04 §12.6.2).
    static func groupTitle(_ group: CandidateGroup, folders: Int) -> String {
        String(localized: "\(group.label) · \(group.kind.displayName) · \(folders) folders", bundle: .module)
    }

    /// Rule titles and explanations by rule id (`rule.<id>.title`); the library's English is the fallback.
    static func ruleTitle(_ group: CleanupGroup) -> String {
        Bundle.module.localizedString(forKey: "rule.\(group.ruleId).title", value: group.title, table: nil)
    }

    static func ruleTitle(id: String) -> String {
        let title = Rules.all.first { $0.id == id }?.title ?? id
        return Bundle.module.localizedString(forKey: "rule.\(id).title", value: title, table: nil)
    }

    /// A built-in rule's explanation from the catalog; a rule pack's summary in the app's language.
    static func ruleExplanation(_ group: CleanupGroup) -> String {
        if let summary = PackWords.summary(group, language: language) { return summary }
        return Bundle.module.localizedString(
            forKey: "rule.\(group.ruleId).explanation", value: group.explanation, table: nil)
    }

    /// The language the app's strings resolve to (`en` or `tr`); rule packs follow it (chapter 11 §10).
    static var language: String { Bundle.module.preferredLocalizations.first ?? "en" }

    /// A rule pack kind's label (`pack.kind.<kind>`); the library's English is the fallback.
    static func kindLabel(_ kind: PackKind) -> String {
        Bundle.module.localizedString(forKey: PackWords.kindKey(kind), value: kind.label, table: nil)
    }

    /// "Rule pack by @a, @b".
    static func packCaption(_ pack: RulePack) -> String {
        String(localized: "Rule pack by \(PackWords.maintainers(pack))", bundle: .module)
    }

    /// Hover help of a pack candidate's row: "Rule by <pack name>", then the entry's description when it has one;
    /// empty for a built-in rule's candidate.
    static func packHelp(_ c: Candidate) -> String {
        guard let pack = c.pack else { return "" }
        let by = String(localized: "Rule by \(pack.name)", bundle: .module)
        return PackWords.entryDescription(c, language: language).map { by + "\n\n" + $0 } ?? by
    }

    static func text(_ kind: UnreadableKind) -> String {
        switch kind {
        case .privacyProtected: ""
        case .otherUser: String(localized: "owned by another user", bundle: .module)
        case .noPermission: String(localized: "no permission", bundle: .module)
        case .incomplete: String(localized: "could not be read completely", bundle: .module)
        }
    }
}
