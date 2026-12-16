import ApplicationServices
import Foundation

/// Whether Fil may ask Finder to empty the Trash (10 §5.2 step 3).
public enum TrashEmptierPermission: Sendable, Equatable {
    case granted
    /// Automation was refused, now or earlier (-1743).
    case denied
    /// Finder is not running (-600).
    case finderNotRunning
    case failed(Int32)
}

/// What Finder answered (10 §5.2 step 5).
public enum TrashEmptierResult: Sendable, Equatable {
    case done
    /// The user cancelled a dialog Finder showed (-128): nothing more is said.
    case cancelled
    case failed(String)
}

/// Asks Finder to empty the Trash. Fil never removes the files itself (10 §5.1); tests inject a fake.
public protocol TrashEmptier: Sendable {
    func permission() async -> TrashEmptierPermission
    func empty() async -> TrashEmptierResult
}

/// The real thing: the Apple Event of `tell application "Finder" to empty trash` (`fndr`/`empt`). Both calls block, so
/// they run on a global queue, never on the main actor or in the cooperative pool.
public struct SystemTrashEmptier: TrashEmptier {
    public init() {}

    private static func code(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
    private static let eventClass = code("fndr")
    private static let eventID = code("empt")

    private static func finder() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
    }

    private static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) }
        }
    }

    public func permission() async -> TrashEmptierPermission {
        await Self.onQueue {
            let target = Self.finder()
            let status = AEDeterminePermissionToAutomateTarget(
                target.aeDesc, Self.eventClass, Self.eventID, true)
            switch status {
            case noErr: return .granted
            case OSStatus(errAEEventNotPermitted): return .denied
            case OSStatus(procNotFound): return .finderNotRunning
            default: return .failed(status)
            }
        }
    }

    public func empty() async -> TrashEmptierResult {
        await Self.onQueue {
            let event = NSAppleEventDescriptor(
                eventClass: Self.eventClass, eventID: Self.eventID, targetDescriptor: Self.finder(),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            var reply = AppleEvent()
            let status = AESendMessage(
                event.aeDesc!, &reply, AESendMode(kAEWaitReply | kAECanInteract), Int(kNoTimeOut))
            let answer = NSAppleEventDescriptor(aeDescNoCopy: &reply)
            if status != noErr {
                return status == OSStatus(userCanceledErr) ? .cancelled : .failed("\(status)")
            }
            let number = answer.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0
            if number == 0 { return .done }
            if number == -128 { return .cancelled }
            let text = answer.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue
            return .failed(text.flatMap { $0.isEmpty ? nil : $0 } ?? "\(number)")
        }
    }
}
