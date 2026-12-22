import CoreGraphics
import Foundation
import LuxCore

/// Answers "which display do brightness keys control now?" on any thread. The main actor publishes
/// the display list; the event tap thread reads it without waiting for the main thread.
final class BrightnessKeyRoute: @unchecked Sendable {
    struct Target: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        /// The display that has the screen area: the virtual display while Virtual HiDPI is active.
        let screenID: CGDirectDisplayID
        let isBuiltin: Bool
    }

    private let lock = NSLock()
    private var targets: [Target] = []
    private var focusedDisplayID: CGDirectDisplayID?

    /// `focusedDisplayID` must be `nil` in Mouse mode.
    func publish(targets: [Target], focusedDisplayID: CGDirectDisplayID?) {
        lock.lock()
        self.targets = targets
        self.focusedDisplayID = focusedDisplayID
        lock.unlock()
    }

    func resolve() -> Target? {
        lock.lock()
        let targets = self.targets
        let focused = focusedDisplayID
        lock.unlock()

        // Read the bounds now, because a layout can change before the next display refresh.
        // Mirror masters come first: a display and its mirror have the same bounds.
        let masters = targets.filter { CGDisplayMirrorsDisplay($0.screenID) == kCGNullDirectDisplay }
        let mirrors = targets.filter { CGDisplayMirrorsDisplay($0.screenID) != kCGNullDirectDisplay }
        let candidates = (masters + mirrors).map {
            ActiveDisplayResolver.Candidate(displayID: $0.displayID, frame: CGDisplayBounds($0.screenID))
        }
        let resolved = ActiveDisplayResolver.resolve(
            candidates: candidates,
            focusedDisplayID: focused,
            cursor: CGEvent(source: nil)?.location
        )
        return targets.first { $0.displayID == resolved }
    }
}
