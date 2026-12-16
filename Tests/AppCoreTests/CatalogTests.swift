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
        if let u = d["stringUnit"] as? [String: Any] {
            return [(u["state"] as? String ?? "", u["value"] as? String ?? "")]
        }
        return d.values.flatMap { units($0) }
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
    }
}
