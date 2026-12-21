import Foundation

/// Side of the built-in display that external monitors should be arranged on.
public enum DisplayPlacement: String, CaseIterable, Identifiable, Sendable {
    case left
    case right
    case above
    case below

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .above: return "Above"
        case .below: return "Below"
        }
    }
}

/// A display's current position and size in Quartz global display coordinates
/// (points, origin at the main display's top-left corner, y grows downward).
public struct DisplayArrangementFrame: Equatable, Sendable {
    public let key: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(key: String, x: Int, y: Int, width: Int, height: Int) {
        self.key = key
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Target origin for a display in Quartz global display coordinates.
public struct DisplayOriginTarget: Equatable, Sendable {
    public let key: String
    public let x: Int32
    public let y: Int32

    public init(key: String, x: Int32, y: Int32) {
        self.key = key
        self.x = x
        self.y = y
    }
}

/// Pure geometry for built-in-relative display arrangement presets.
public enum DisplayArrangementPolicy {
    /// Computes target origins that place `externals` on the `placement` side of `builtin`,
    /// chained in order without overlapping each other.
    ///
    /// - Left/right placements align the external display's top edge with the built-in's top edge.
    /// - Above/below placements center the external display horizontally under/over the built-in.
    /// - The built-in display itself is never included in the result (it stays anchored in place).
    public static func targetOrigins(
        builtin: DisplayArrangementFrame,
        externals: [DisplayArrangementFrame],
        placement: DisplayPlacement
    ) -> [DisplayOriginTarget] {
        guard !externals.isEmpty else { return [] }
        var targets: [DisplayOriginTarget] = []

        switch placement {
        case .left:
            var cursorX = builtin.x
            for external in externals {
                cursorX -= external.width
                targets.append(DisplayOriginTarget(
                    key: external.key,
                    x: Int32(cursorX),
                    y: Int32(builtin.y)
                ))
            }
        case .right:
            var cursorX = builtin.x + builtin.width
            for external in externals {
                targets.append(DisplayOriginTarget(
                    key: external.key,
                    x: Int32(cursorX),
                    y: Int32(builtin.y)
                ))
                cursorX += external.width
            }
        case .above:
            var cursorY = builtin.y
            for external in externals {
                cursorY -= external.height
                targets.append(DisplayOriginTarget(
                    key: external.key,
                    x: Int32(centeredX(container: builtin, item: external)),
                    y: Int32(cursorY)
                ))
            }
        case .below:
            var cursorY = builtin.y + builtin.height
            for external in externals {
                targets.append(DisplayOriginTarget(
                    key: external.key,
                    x: Int32(centeredX(container: builtin, item: external)),
                    y: Int32(cursorY)
                ))
                cursorY += external.height
            }
        }
        return targets
    }

    /// Returns the preset placement matching the current layout of `externals` relative to
    /// `builtin`, or `nil` when the displays are manually positioned (custom offsets or
    /// diagonal layouts) so no preset button is highlighted.
    public static func currentPlacement(
        builtin: DisplayArrangementFrame,
        externals: [DisplayArrangementFrame]
    ) -> DisplayPlacement? {
        guard !externals.isEmpty else { return nil }
        let currentByKey = Dictionary(
            externals.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for placement in DisplayPlacement.allCases {
            let targets = targetOrigins(builtin: builtin, externals: externals, placement: placement)
            let matches = targets.allSatisfy { target in
                guard let current = currentByKey[target.key] else { return false }
                return current.x == Int(target.x) && current.y == Int(target.y)
            }
            if matches { return placement }
        }
        return nil
    }

    private static func centeredX(container: DisplayArrangementFrame, item: DisplayArrangementFrame) -> Int {
        let raw = Double(container.x) + (Double(container.width) - Double(item.width)) / 2.0
        return Int(raw.rounded())
    }
}
