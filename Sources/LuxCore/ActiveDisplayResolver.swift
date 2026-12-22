import CoreGraphics

/// Pure selection of the display that brightness keys control.
public enum ActiveDisplayResolver {
    public struct Candidate: Equatable, Sendable {
        public let displayID: UInt32
        /// Bounds in Quartz global coordinates (origin at the main display's top-left corner).
        public let frame: CGRect

        public init(displayID: UInt32, frame: CGRect) {
            self.displayID = displayID
            self.frame = frame
        }
    }

    /// Order of preference: the only display, the display of the focused window, the display that
    /// contains the cursor, then the display nearest to the cursor.
    public static func resolve(
        candidates: [Candidate],
        focusedDisplayID: UInt32?,
        cursor: CGPoint?
    ) -> UInt32? {
        if candidates.count == 1 {
            return candidates[0].displayID
        }
        if let focusedDisplayID, candidates.contains(where: { $0.displayID == focusedDisplayID }) {
            return focusedDisplayID
        }
        guard let cursor else { return nil }
        let visible = candidates.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        if let containing = visible.first(where: { $0.frame.contains(cursor) }) {
            return containing.displayID
        }
        return visible.min {
            BrightnessMath.distanceSquared(from: cursor, to: $0.frame)
                < BrightnessMath.distanceSquared(from: cursor, to: $1.frame)
        }?.displayID
    }
}
