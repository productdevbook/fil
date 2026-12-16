@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-079 (chapter 04 §12.9): old SwiftUI drag copies are safe; device-specific simulator runtime names.

private func setMtime(_ path: String, secondsAgo: Double) {
    let t = Int(Date().timeIntervalSince1970 - secondsAgo)
    var times = [timeval(tv_sec: t, tv_usec: 0), timeval(tv_sec: t, tv_usec: 0)]
    utimes(path, &times)
}

@Suite("small changes of chapter 04 section 12.9")
struct SmallChangesTests {
    @Test("a SwiftUI drag copy older than 24 hours is safe without a note; a younger one stays review")
    func dragCopies() async throws {
        try await Fixture.withAsync("home") { f in
            for name in ["old", "new", "other"] {
                let dir = name == "other" ? "com.apple.Other-1" : "com.apple.SwiftUI.Drag-\(name)"
                try f.mk("Library/Caches/\(dir)/file", bytes: 2 << 20)
            }
            setMtime(f.path("Library/Caches/com.apple.SwiftUI.Drag-old"), secondsAgo: 2 * 86_400)
            setMtime(f.path("Library/Caches/com.apple.SwiftUI.Drag-new"), secondsAgo: 3_600)
            setMtime(f.path("Library/Caches/com.apple.Other-1"), secondsAgo: 2 * 86_400)
            let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
            let ctx = RuleContext(
                home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
                tools: Cleanup.startToolQueries(home: f.root))
            let rule = try #require(Rules.all.first { $0.id == "app-caches" })
            let byName = Dictionary(
                uniqueKeysWithValues: await rule.candidates(ctx).map { (($0.path as NSString).lastPathComponent, $0) })
            #expect(byName["com.apple.SwiftUI.Drag-old"]?.safety == .safe)
            #expect(byName["com.apple.SwiftUI.Drag-old"]?.note == nil)
            #expect(byName["com.apple.SwiftUI.Drag-new"]?.safety == .review)
            #expect(byName["com.apple.SwiftUI.Drag-new"]?.note == .macOSComponent)
            #expect(byName["com.apple.Other-1"]?.safety == .review)
        }
    }

    private func runtime(_ id: String, version: String = "27.2", build: String = "24B91016s") -> SimRuntime {
        SimRuntime(
            identifier: "U", runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.\(id)", version: version,
            build: build, sizeBytes: 1, path: "")
    }

    @Test("displayName adds the device variant; a release runtime and the slug are unchanged")
    func displayNames() {
        let variant = runtime("iOS-27-2-iPhone19-4")
        #expect(variant.displayName == "iOS 27.2 (24B91016s, iPhone19-4)")
        #expect(variant.slug == "iOS-27.2-24B91016s")
        let release = runtime("iOS-27-2", build: "24B8117")
        #expect(release.displayName == "iOS 27.2 (24B8117)")
        #expect(release.slug == "iOS-27.2-24B8117")
        #expect(runtime("xrOS-27-0", version: "27.0", build: "24M362").displayName == "visionOS 27.0 (24M362)")
    }
}
