import Darwin
import Foundation
@testable import ScanCore
import Testing
import TestSupport

/// First scalars that join the slash before them into one `Character`: a combining mark, a variation selector, an emoji
/// skin tone and a zero-width joiner.
let joiningNames = ["\u{301}x", "\u{FE0F}y", "\u{1F3FB}z", "\u{200D}w"]

@Suite("Paths by bytes")
struct PathBytesTests {
    @Test("a slash before a joining scalar is still a separator", arguments: joiningNames)
    func joiningScalars(_ name: String) {
        #expect(!"/r/\(name)".hasPrefix("/r/"), "the case this helper exists for")
        #expect(PathBytes.isInside("/r/\(name)", "/r"))
        #expect(PathBytes.isInside("/\(name)", ""))
        #expect(PathBytes.relative("/r/\(name)/\(name)", to: "/r").map(String.init) == "\(name)/\(name)")
        #expect(PathBytes.components("a/\(name)/b") == ["a", Substring(name), "b"])

        #expect(PathBytes.parent("/r/\(name)") == "/r" && PathBytes.isAbsolute("/\(name)"))
        #expect(PathBytes.isHidden(".\(name)"))
        #expect(PathBytes.suffix(of: "rule:\(name)", after: "rule:").map(String.init) == name)

        #expect(FirmlinkTable.isInside("/r/\(name)", "/r", orEqual: false))
        let table = FirmlinkTable(dataRoot: "/D", links: [.init(source: "/s", target: "t")])
        #expect(table.dataVolumePath("/s/\(name)") == "/D/t/\(name)")
        #expect(table.firmlinkPath("/D/t/\(name)") == "/s/\(name)")
        #expect(table.aliases(for: "/").translate("/D/t/\(name)").elementsEqual("/s/\(name)"))
    }

    @Test("folders, siblings with the same start, the root and other normalizations")
    func plainPaths() {
        #expect(PathBytes.isInside("/a/b", "/a") && PathBytes.isInside("/a", ""))
        #expect(!PathBytes.isInside("/ab", "/a") && !PathBytes.isInside("/a", "/a") && !PathBytes.isInside("/", "/a"))
        #expect(PathBytes.relative("/a/b/c", to: "/a") == "b/c")
        #expect(PathBytes.relative("/a", to: "/a") == nil)
        #expect(PathBytes.components("/a//b/") == ["a", "b"])
        #expect(PathBytes.components("/a//b/", omittingEmpty: false) == ["", "a", "", "b", ""])
        #expect(PathBytes.trimmed("/a//") == "/a" && PathBytes.trimmed("//") == "/")
        #expect(PathBytes.parent("a/b/c") == "a/b" && PathBytes.parent("/a") == "" && PathBytes.parent("a") == nil)
        #expect(!PathBytes.isAbsolute("a/b") && !PathBytes.isAbsolute("") && !PathBytes.isHidden("a."))
        #expect(PathBytes.suffix(of: "rule", after: "rule:") == nil && PathBytes.suffix(of: "a:", after: "a:") == "")
        // A root typed as NFC and a path the disk gives as NFD.
        #expect(PathBytes.relative("/e\u{301}/b/c", to: "/\u{E9}/b") == "c")
        #expect(PathBytes.relative("/e\u{301}b/c", to: "/\u{E9}") == nil)
        #expect(Incremental.relativeComponents("/x", prefixes: ["/y", ""]) == ["x"])
        #expect(Incremental.relativeComponents("/", prefixes: [""]) == [])
        #expect(Incremental.relativeComponents("/x/", prefixes: ["/x"]) == [])
        #expect(Incremental.relativeComponents("/xy", prefixes: ["/x"]) == nil)
    }
}
