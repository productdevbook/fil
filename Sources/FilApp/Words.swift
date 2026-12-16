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
        case .refused(let why, let path):
            path.map { String(localized: "\($0): \(text(why))", bundle: .module) } ?? text(why)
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

    static func ruleExplanation(_ group: CleanupGroup) -> String {
        Bundle.module.localizedString(
            forKey: "rule.\(group.ruleId).explanation", value: group.explanation, table: nil)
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
