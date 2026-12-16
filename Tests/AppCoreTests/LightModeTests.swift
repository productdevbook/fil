import AppCore
import Darwin
import Foundation
import ScanCore
import Testing
import TestSupport

@Suite(.serialized) struct IOPolicyTests {
    struct Boom: Error {}

    @Test func throttlesInsideAndRestoresAfter() {
        let before = IOPolicy.current
        let policy = IOPolicy.begin()
        #expect(IOPolicy.current == IOPOL_THROTTLE)
        policy.end()
        #expect(IOPolicy.current == before)
    }

    @Test func restoresAfterAnError() {
        let before = IOPolicy.current
        #expect(throws: Boom.self) {
            try IOPolicy.run(light: true) {
                #expect(IOPolicy.current == IOPOL_THROTTLE)
                throw Boom()
            }
        }
        #expect(IOPolicy.current == before)
    }

    @Test func notLightLeavesThePolicyAlone() {
        let before = IOPolicy.current
        IOPolicy.run(light: false) { #expect(IOPolicy.current == before) }
    }

    /// A stopped light-mode run restores the policy too (F-063, 10 §2.5). Here, with the other policy tests, because
    /// the policy is the process's.
    @Test func aStoppedLightRunRestoresThePolicy() async throws {
        let dir = try snapshotDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try Fixture(label: "stop-light")
        defer { f.remove() }
        try populate(f)
        let before = IOPolicy.current
        let gate = GateEngine(directory: dir)
        gate.hold(scan: true)
        let session = ScanSession(rootPath: f.root, engine: gate)
        let token = CancelToken()
        let run = Task.detached { await session.open(lightMode: true, cancel: token) { _ in } }
        await gate.waitUntilHeld()
        #expect(gate.policyInside == IOPOL_THROTTLE)
        token.cancel()
        let last = await run.value
        #expect(last.phase == .stopped)
        #expect(IOPolicy.current == before)
        #expect(gate.count(.save) == 0)
    }
}
