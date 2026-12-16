import Foundation
import Testing
import TestSupport

@testable import ScanCore

@Suite struct AccessTests {
    let home = "/Users/me"

    @Test func classifiesPrivacyProtectedFolders() {
        for p in [
            "/Users/me/Library/Mail", "/Users/me/Pictures/Photos Library.photoslibrary", "/Users/me/Desktop",
            "/private/var/db/foo", "/Library/Application Support/com.apple.TCC",
        ] {
            #expect(Permissions.classify(p, ownerUID: 0, home: home, myUID: 501) == .privacyProtected, "\(p)")
        }
    }

    @Test func classifiesPosixFolders() {
        #expect(Permissions.classify("/Users/other", ownerUID: 502, home: home, myUID: 501) == .otherUser)
        #expect(Permissions.classify("/private/var/root", ownerUID: 0, home: home, myUID: 501) == .otherUser)
        #expect(Permissions.classify("/Users/me/locked", ownerUID: 501, home: home, myUID: 501) == .noPermission)
        #expect(Permissions.classify("/Users/me/LibraryX", ownerUID: 501, home: home, myUID: 501) == .noPermission)
    }

    @Test func probeDoesNotCrash() {
        _ = FullDiskAccess.probe()
        #expect(FullDiskAccess.settingsURL.hasPrefix("x-apple.systempreferences:"))
    }
}

@Suite struct WorkerQoSTests {
    @Test func defaultIsUserInitiated() {
        #expect(ScanOptions().workerQoS == .userInitiated)
    }

    @Test func backgroundWorkersGiveTheSameSizes() throws {
        try Fixture.with("qos") { f in
            try f.mk("a/one", bytes: 5000)
            try f.mk("a/b/two", bytes: 123_456)
            try f.mk("c/three", bytes: 1)
            try f.mkdir("empty")
            var light = ScanOptions()
            light.workerQoS = .background
            let a = Totals(try Scanner.scan(f.root, options: ScanOptions()))
            let b = Totals(try Scanner.scan(f.root, options: light))
            #expect(a == b)
            #expect(a.files == 3)
        }
    }
}
