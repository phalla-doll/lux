import Testing
@testable import LuxCore

@Suite("DisplayArrangementPolicy")
struct DisplayArrangementPolicyTests {
    /// Matches the live built-in Liquid Retina XDR point size (1800 × 1169).
    private static let builtin = DisplayArrangementFrame(
        key: "builtin",
        x: 0,
        y: 0,
        width: 1800,
        height: 1169
    )

    /// Matches the live DELL P2414H HiDPI point size (1920 × 1080).
    private static let external = DisplayArrangementFrame(
        key: "external",
        x: 1800,
        y: 0,
        width: 1920,
        height: 1080
    )

    @Test("Right placement anchors external to the right edge, top-aligned")
    func rightPlacement() {
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external],
            placement: .right
        )
        #expect(targets == [DisplayOriginTarget(key: "external", x: 1800, y: 0)])
    }

    @Test("Left placement uses negative origin relative to the built-in display")
    func leftPlacement() {
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external],
            placement: .left
        )
        #expect(targets == [DisplayOriginTarget(key: "external", x: -1920, y: 0)])
    }

    @Test("Only left, right, and above placements are offered")
    func availablePlacements() {
        #expect(DisplayPlacement.allCases == [.left, .right, .above])
    }

    @Test("Above placement centers the external display above the built-in")
    func abovePlacement() {
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external],
            placement: .above
        )
        #expect(targets == [DisplayOriginTarget(key: "external", x: -60, y: -1080)])
    }

    @Test("Origins are relative to a non-zero built-in origin")
    func nonZeroBuiltinOrigin() {
        let shiftedBuiltin = DisplayArrangementFrame(key: "builtin", x: 100, y: 50, width: 1800, height: 1169)
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: shiftedBuiltin,
            externals: [Self.external],
            placement: .left
        )
        #expect(targets == [DisplayOriginTarget(key: "external", x: -1820, y: 50)])
    }

    @Test("Multiple external displays chain without overlapping")
    func multipleExternalsChain() {
        let second = DisplayArrangementFrame(key: "second", x: 0, y: 0, width: 1440, height: 900)

        let rightTargets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external, second],
            placement: .right
        )
        #expect(rightTargets == [
            DisplayOriginTarget(key: "external", x: 1800, y: 0),
            DisplayOriginTarget(key: "second", x: 3720, y: 0)
        ])

        let leftTargets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external, second],
            placement: .left
        )
        #expect(leftTargets == [
            DisplayOriginTarget(key: "external", x: -1920, y: 0),
            DisplayOriginTarget(key: "second", x: -3360, y: 0)
        ])

        let aboveTargets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [Self.external, second],
            placement: .above
        )
        #expect(aboveTargets == [
            DisplayOriginTarget(key: "external", x: -60, y: -1080),
            DisplayOriginTarget(key: "second", x: 180, y: -1980)
        ])
    }

    @Test("Centering rounds to the nearest point")
    func centeringRounds() {
        let builtin = DisplayArrangementFrame(key: "builtin", x: 0, y: 0, width: 1801, height: 1000)
        let external = DisplayArrangementFrame(key: "external", x: 0, y: 0, width: 1000, height: 500)
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: builtin,
            externals: [external],
            placement: .above
        )
        #expect(targets == [DisplayOriginTarget(key: "external", x: 401, y: -500)])
    }

    @Test("Rotated external panel uses its rotated bounds footprint")
    func rotatedExternalPanel() {
        let rotated = DisplayArrangementFrame(key: "rotated", x: 0, y: 0, width: 1080, height: 1920)
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [rotated],
            placement: .right
        )
        #expect(targets == [DisplayOriginTarget(key: "rotated", x: 1800, y: 0)])
    }

    @Test("Empty external list yields no targets")
    func noExternals() {
        let targets = DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [],
            placement: .right
        )
        #expect(targets.isEmpty)
    }

    @Test("Current placement classifier detects matching presets")
    func currentPlacementDetectsPresets() {
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: Self.builtin,
            externals: [Self.external]
        ) == .right)

        let leftExternal = DisplayArrangementFrame(key: "external", x: -1920, y: 0, width: 1920, height: 1080)
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: Self.builtin,
            externals: [leftExternal]
        ) == .left)

        let aboveExternal = DisplayArrangementFrame(key: "external", x: -60, y: -1080, width: 1920, height: 1080)
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: Self.builtin,
            externals: [aboveExternal]
        ) == .above)
    }

    @Test("Custom manual layouts match no preset")
    func customLayoutMatchesNoPreset() {
        // Same side, but vertically centered/offset rather than top-aligned.
        let offsetExternal = DisplayArrangementFrame(key: "external", x: 1800, y: 45, width: 1920, height: 1080)
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: Self.builtin,
            externals: [offsetExternal]
        ) == nil)

        // Diagonal placement between right and above.
        let diagonalExternal = DisplayArrangementFrame(key: "external", x: 1800, y: -1080, width: 1920, height: 1080)
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: Self.builtin,
            externals: [diagonalExternal]
        ) == nil)
    }

    @Test("Zero-size frames from stale or offline display IDs are ignored")
    func zeroSizeFramesIgnored() {
        let invalidBuiltin = DisplayArrangementFrame(key: "builtin", x: 0, y: 0, width: 0, height: 0)
        let invalidExternal = DisplayArrangementFrame(key: "external", x: 0, y: 0, width: 0, height: 0)

        #expect(DisplayArrangementPolicy.targetOrigins(
            builtin: invalidBuiltin,
            externals: [Self.external],
            placement: .right
        ).isEmpty)
        #expect(DisplayArrangementPolicy.targetOrigins(
            builtin: Self.builtin,
            externals: [invalidExternal],
            placement: .right
        ).isEmpty)
        #expect(DisplayArrangementPolicy.currentPlacement(
            builtin: invalidBuiltin,
            externals: [invalidExternal]
        ) == nil)
    }
}
