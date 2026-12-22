@testable import CleanCore
import Darwin
import Foundation
import ScanCore
import Testing
import TestSupport

/// Names whose first scalar joins the slash before it into one `Character` (`PathBytes`): cleanup must see the folders
/// around such a file or folder.
@Suite("cleanup of names that start with a joining scalar")
struct JoiningNameTests {
    static let names = ["\u{301}x", "\u{FE0F}y", "\u{1F3FB}z", "\u{200D}w"]

    @Test("excluded subtrees, tool homes and open files are recognised", arguments: names)
    func guards(_ name: String) {
        #expect(Rules.isExcluded(relative: ".Trash/\(name)"))
        #expect(Rules.isExcluded(relative: "Library/Parallels/\(name)/a"))
        #expect(Rules.isToolHome(relative: "go/\(name)"))
        #expect(OpenPaths(paths: ["/a/b/\(name)"]).contains("/a/b"))
        #expect(Rules.isToolHome(relative: ".\(name)/a"))
        #expect(Rules.isGradleToolFolder(relative: ".gradle/jdks/\(name)"))
        #expect(Rules.androidImageInUse("system-images", values: ["system-images/\(name)"]))
        #expect(Rules.androidImageInUse("system-images/\(name)", values: ["system-images"]))
    }

    @Test("the git query keeps the slash before such a name", arguments: names)
    func gitQuery(_ name: String) {
        // Git's `*` matches no slash: without it a tracked folder would be found by no pathspec and be offered.
        let glob = ":(icase,glob)a/*\(name.last!)/build"
        #expect(Rules.gitPathspecs("a/\(name)/build") == [glob, glob + "/**"])
        #expect(Rules.gitPathspecs("a\u{301}/e[b") == [":(icase,glob)*/e\\[b", ":(icase,glob)*/e\\[b/**"])
    }

    @Test("a file with such a name is claimed with its folder and re-checked before it is moved", arguments: names)
    func files(_ name: String) throws {
        try Fixture.with("home") { f in
            try f.mkdir("d")
            try f.mkdir("note.rtfd")
            for folder in ["/", "/d/", "/note.rtfd/"] {
                let fd = open(f.root + folder + name, O_WRONLY | O_CREAT, 0o644)
                try #require(fd >= 0)
                try #require(ftruncate(fd, 3 << 20) == 0)
                close(fd)
            }
            let ctx = RuleContext(
                home: f.root, tree: try Scanner.scan(f.root), runningBundleIds: [], isRealHome: false,
                tools: Cleanup.startToolQueries(home: f.root), isInUse: { _ in false })
            func make(_ path: String) -> Candidate? {
                var st = stat()
                lstat(path, &st)
                return ctx.makeFile(
                    rule: "r", path: path, bytes: 3 << 20, fileID: FileID(dev: st.st_dev, ino: st.st_ino),
                    safety: .review)
            }
            let c = try #require(make(f.root + "/" + name))
            #expect(c.id == "r:" + name)
            let id = try #require(c.fileID)
            #expect(Cleanup.stillSameItem(path: c.path, home: f.root, homeDev: id.dev, id: id, isFile: true))
            #expect(make(f.root + "/note.rtfd/" + name) == nil, "inside a package")
            #expect(ctx.node(absolute: f.root + "/d") == ctx.tree.node(at: f.root + "/d"))
            ctx.claim(f.root + "/d", rule: "other")
            #expect(make(f.root + "/d/" + name) == nil, "inside a claimed folder")
        }
    }
}
