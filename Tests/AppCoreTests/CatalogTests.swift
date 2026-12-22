import AppCore
import CleanCore
import Foundation
import Testing

/// The String Catalog of the app (09 §12, §16.2 test 13).
@Suite struct CatalogTests {
    private func catalog() throws -> [String: Any] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        url.append(path: "Sources/FilApp/Resources/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return try #require(json?["strings"] as? [String: Any])
    }

    /// Every `stringUnit` below `value`, with its state and text.
    private func units(_ value: Any) -> [(state: String, text: String)] {
        guard let d = value as? [String: Any] else { return [] }
        // A value with one substitution per count has both, the text and the variations of each count.
        let own = (d["stringUnit"] as? [String: Any]).map {
            [($0["state"] as? String ?? "", $0["value"] as? String ?? "")]
        }
        return (own ?? []) + d.filter { $0.key != "stringUnit" }.values.flatMap { units($0) }
    }

    @Test func everyKeyHasATranslatedTurkishUnit() throws {
        let strings = try catalog()
        #expect(strings.count > 100)
        for (key, entry) in strings {
            let tr = (entry as? [String: Any])?["localizations"].flatMap { $0 as? [String: Any] }?["tr"]
            let found = tr.map(units) ?? []
            #expect(!found.isEmpty, "no tr unit: \(key)")
            for u in found {
                #expect(u.state == "translated", "tr not translated: \(key)")
                #expect(!u.text.isEmpty, "empty tr: \(key)")
            }
        }
    }

    @Test func everyRuleHasATitleAndAnExplanation() throws {
        let strings = try catalog()
        // Rule packs bring their own text (chapter 11 §10); only built-in rules need catalog keys.
        for rule in Rules.all where rule.pack == nil {
            #expect(strings["rule.\(rule.id).title"] != nil, "\(rule.id) title")
            #expect(strings["rule.\(rule.id).explanation"] != nil, "\(rule.id) explanation")
        }
    }

    /// The English text of a key and its Turkish text, or nil.
    private func pair(_ strings: [String: Any], _ key: String) -> (en: String, tr: String)? {
        let l = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
        guard let en = l?["en"].map(units)?.first?.text, let tr = l?["tr"].map(units)?.first?.text else { return nil }
        return (en, tr)
    }

    @Test func everyPackKindHasALabelAndTheCaptionsExist() throws {
        let strings = try catalog()
        for kind in PackKind.allCases {
            let p = try #require(pair(strings, AppCore.PackWords.kindKey(kind)), "\(kind.rawValue)")
            #expect(p.en == kind.label, "\(kind.rawValue): the catalog's English is the library's label")
            #expect(!p.tr.isEmpty && p.tr != p.en, "\(kind.rawValue)")
        }
        #expect(pair(strings, "Rule pack by %@")?.tr == "%@ tarafından kural paketi")
        #expect(pair(strings, "Rule by %@") != nil)
        for key in ["rule.logs.title", "pack.kind.logs"] {
            #expect(pair(strings, key)?.en == "Logs" && pair(strings, key)?.tr == "Günlükler", "\(key)")
        }
    }

    /// How many counts of a key's text have a form for one and for the others.
    private func plurals(_ value: Any) -> Int {
        guard let d = value as? [String: Any] else { return 0 }
        if let p = d["plural"] as? [String: Any] { return p["one"] != nil && p["other"] != nil ? 1 : 0 }
        return d.values.reduce(0) { $0 + plurals($1) }
    }

    /// 09 §12: a counted noun has a singular; a line with two counts has a substitution for each.
    @Test func countsOfFilesAndFoldersHavePluralForms() throws {
        let strings = try catalog()
        for (key, counts) in [
            "%lld files": 1, "%lld files · %@ so far": 1, "Scanning… %lld files · %lld folders · %@ so far": 2,
            "Moved %lld of %lld folders": 1,
        ] {
            let l = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            #expect(plurals(l?["en"] as Any) == counts, "\(key)")
        }
        // A count passed as text would get no plural form.
        #expect(!strings.keys.contains { $0.contains("%@ files") || $0.contains("%@ folders") })
    }

    /// Fil's own sentences about a run and a removal are in the catalog (09 §9.7).
    @Test func filsOwnSentencesAreTranslated() throws {
        let strings = try catalog()
        for key in [
            "%@ failed: %@", "Interrupted; the command was stopped", "snapshot not used: %@",
            "snapshot has uncertain bytes", "Results from %@ · updating after cleanup…",
            "Skipped: the copy that would stay changed or is gone", "same content as %@",
            "Skipped: another run is moving duplicates in your home folder",
            "Not touched: duplicates are not removed together with other items",
        ] {
            let p = try #require(pair(strings, key), "\(key)")
            #expect(p.en == key && p.tr != p.en, "\(key)")
        }
        #expect(pair(strings, "Wait until the scan has stopped.")?.tr == "Tarama durana kadar bekleyin.")
        let notices: [TrashNotice] = [
            .selectFolder, .waitForScan, .waitForStop, .waitForCompare, .waitForCompareStop, .waitForEmptying,
        ]
        for notice in notices {
            let p = try #require(pair(strings, notice.english), "\(notice)")
            #expect(p.en == notice.english && p.tr != p.en, "\(notice)")
        }
    }

    /// The reasons macOS shows when it asks for access to a folder: the same text for each, in both languages. They must
    /// not deny that Find Duplicates reads files.
    @Test func usageTextsSayWhenFilesAreRead() throws {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        folder.append(path: "packaging/app")
        func texts(_ file: String) throws -> [String: String] {
            let data = try Data(contentsOf: folder.appending(path: file))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            // Not the Apple Events one: it has a text of its own.
            return try #require(plist)
                .filter { $0.key.hasSuffix("UsageDescription") && $0.key != "NSAppleEventsUsageDescription" }
                .compactMapValues { $0 as? String }
        }
        let en = try texts("Info.plist.in"), tr = try texts("tr.lproj/InfoPlist.strings")
        #expect(en.count == 5 && Set(en.keys) == Set(tr.keys))
        #expect(Set(en.values).count == 1 && Set(tr.values).count == 1)
        let button = try #require(pair(try catalog(), "Find Duplicates"))
        #expect(en.values.allSatisfy { $0.contains(button.en) && !$0.contains("never reads") })
        #expect(tr.values.allSatisfy { $0.contains(button.tr) && !$0.contains("asla okumaz") })
    }
}
