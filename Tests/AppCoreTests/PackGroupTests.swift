import CleanCore
import Foundation
import Testing

@testable import AppCore

/// Rule pack groups of the Cleanup tab (chapter 11 §10): pack name, maintainers, summary and entry titles in the
/// app's language, with English as the fallback. No disk access: candidates are made by hand.
@Suite struct PackGroupTests {
    static let discord = Rules.all.first { $0.id == "discord" }?.pack

    static func candidate(_ entry: String, title: String, kind: PackKind, note: CandidateNote? = nil) -> Candidate {
        Candidate(
            id: "discord:x/\(entry)", ruleId: "discord", path: "/h/x/\(entry)", bytes: 5 << 20, safety: .safe,
            note: note,
            pack: PackSource(id: "discord", entry: entry, name: "Discord", kind: kind, title: title))
    }

    @Test func aPackGroupCarriesItsPackAndText() throws {
        let pack = try #require(Self.discord)
        let builtIn = Candidate(
            id: "logs:Library/Logs/x", ruleId: "logs", path: "/h/Library/Logs/x", bytes: 2 << 20, safety: .safe)
        let sections = CleanupList.sections([
            Self.candidate("web-cache", title: "Web cache", kind: .cache), builtIn,
        ])
        let groups = try #require(sections.first?.groups)
        let group = try #require(groups.first { $0.ruleId == "discord" })
        #expect(group.pack == pack)
        #expect(group.title == "Discord")
        #expect(groups.first { $0.ruleId == "logs" }?.pack == nil)
        #expect(PackWords.maintainers(pack) == pack.maintainers.map { "@" + $0 }.joined(separator: ", "))
        #expect(PackWords.summary(group, language: "en") == pack.summary.en)
        #expect(PackWords.summary(group, language: "tr") == pack.summary.tr)
        #expect(PackWords.summary(groups.first { $0.ruleId == "logs" }!, language: "tr") == nil)
    }

    @Test func rowsShowTheEntryTitleInTheAppsLanguageUnlessANoteApplies() throws {
        let web = Self.candidate("web-cache", title: "Web cache", kind: .cache)
        #expect(PackWords.entryTitle(web, language: "en") == "Web cache")
        #expect(PackWords.entryTitle(web, language: "tr") == "Web önbelleği")
        #expect(PackWords.entryTitle(web, language: "tr-TR") == "Web önbelleği")
        let note: (CandidateNote) -> String = { _ in "uygulama çalışıyor" }
        #expect(PackWords.rowLabel(web, note: note, language: "tr") == "Web önbelleği")
        let running = Self.candidate("web-cache", title: "Web cache", kind: .cache, note: .appRunning)
        #expect(PackWords.rowLabel(running, note: note, language: "tr") == "uygulama çalışıyor")
        let builtIn = Candidate(id: "logs:x", ruleId: "logs", path: "/h/x", bytes: 1, safety: .safe)
        #expect(PackWords.rowLabel(builtIn, note: note, language: "tr") == nil)
        #expect(PackWords.entryTitle(builtIn, language: "en") == nil)
        // An entry the bundled packs do not know keeps the English title the candidate carries.
        let unknown = Self.candidate("gone", title: "Old entry", kind: .logs)
        #expect(PackWords.entryTitle(unknown, language: "tr") == "Old entry")
    }

    /// The cautions authors write for users reach the row's help (chapter 11 §2.4).
    @Test func theEntrysDescriptionIsShownInTheAppsLanguage() throws {
        let pack = try #require(Rules.all.first { $0.id == "maven" }?.pack)
        let entry = try #require(pack.entries.first { $0.description != nil })
        let c = Candidate(
            id: "maven:x", ruleId: "maven", path: "/h/.m2/repository", bytes: 5 << 20, safety: .review,
            pack: PackSource(id: "maven", entry: entry.id, name: pack.name, kind: entry.kind, title: entry.title.en))
        #expect(PackWords.entryDescription(c, language: "en")?.contains("mvn install") == true)
        #expect(PackWords.entryDescription(c, language: "tr") == entry.description?.tr)
        let plain = Candidate(id: "logs:x", ruleId: "logs", path: "/h/x", bytes: 1, safety: .safe)
        #expect(PackWords.entryDescription(plain, language: "en") == nil)
    }

    @Test func englishIsTheFallbackWithoutTurkish() {
        #expect(PackWords.text(PackText(en: "Cache"), language: "tr") == "Cache")
        #expect(PackWords.text(PackText(en: "Cache", tr: "Önbellek"), language: "tr") == "Önbellek")
        #expect(PackWords.text(PackText(en: "Cache", tr: "Önbellek"), language: "en") == "Cache")
        #expect(PackWords.kindKey(.crashReports) == "pack.kind.crash-reports")
    }
}
