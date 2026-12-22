import AppCore
import Foundation
import Testing

@Suite struct LabelTests {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private func ns(_ iso: String) -> Int64 {
        Int64(ISO8601DateFormatter().date(from: iso)!.timeIntervalSince1970 * 1e9)
    }
    private func now(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test func todayShowsOnlyTheTime() {
        let t = LastKnownTime.text(
            scanStart: ns("2026-12-16T12:05:30Z"), now: now("2026-12-16T18:00:00Z"), calendar: calendar,
            locale: Locale(identifier: "en_GB"))
        #expect(t == "12:05")
    }

    @Test func anotherDayShowsDayMonthAndTime() {
        let t = LastKnownTime.text(
            scanStart: ns("2026-12-03T09:07:00Z"), now: now("2026-12-16T18:00:00Z"), calendar: calendar,
            locale: Locale(identifier: "en_GB"))
        #expect(t.contains("3") && t.contains("Dec") && t.hasSuffix("09:07"))
    }

    @Test func timeIs24HourInEnglishAndTurkish() {
        for id in ["en_US", "tr_TR"] {
            let t = LastKnownTime.text(
                scanStart: ns("2026-12-16T15:45:00Z"), now: now("2026-12-16T18:00:00Z"), calendar: calendar,
                locale: Locale(identifier: id))
            #expect(t == "15:45")
        }
    }

    @Test func statusLineNamesWhatTheNumbersAre() {
        var p = ProgressSnapshot()
        p.files = 10
        let running = SessionState(view: nil, phase: .scanning(reason: nil))
        #expect(
            StatusLine.make(state: running, progress: p, allocated: false)
                == .scanning(files: 10, dirs: 0, bytes: 0, reason: nil))
        let again = SessionState(view: nil, phase: .scanning(reason: .uncertainBytes))
        #expect(
            StatusLine.make(state: again, progress: p, allocated: false)
                == .scanning(files: 10, dirs: 0, bytes: 0, reason: .uncertainBytes))
        // The update after a removal says so, and counts as a run.
        let after = SessionState(view: nil, phase: .updatingAfterCleanup)
        guard case .lastKnownUpdatingAfterCleanup = StatusLine.make(state: after, progress: p, allocated: false) else {
            Issue.record("not after cleanup")
            return
        }
        #expect(after.isRunning)
        let failed = SessionState(view: nil, phase: .failed(message: "boom"))
        #expect(StatusLine.make(state: failed, progress: p, allocated: false) == .failed(message: "boom"))
    }
}
