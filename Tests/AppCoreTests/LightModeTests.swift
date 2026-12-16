import AppCore
import Darwin
import Foundation
import Testing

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
}
