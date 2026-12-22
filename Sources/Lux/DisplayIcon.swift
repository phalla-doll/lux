import SwiftUI

/// Display symbol with a filled screen while the display is active. SF Symbols has no filled
/// version of `display` or `laptopcomputer`, so this view fills the screen area of the symbol.
struct DisplayIcon: View {
    let isBuiltin: Bool
    let isActive: Bool

    var body: some View {
        symbol
            .hidden()
            .overlay {
                // One mask for both shapes, so their overlap has the same opacity as the rest.
                Rectangle()
                    .fill(isActive ? .primary : .secondary)
                    .mask {
                        symbol.background { if isActive { screenFill } }
                    }
            }
            .frame(width: 16, alignment: .center)
            .accessibilityElement()
            .accessibilityLabel(isActive ? "Active display" : "Display")
    }

    private var symbol: some View {
        Image(systemName: isBuiltin ? "laptopcomputer" : "display")
            .font(.system(size: 11.5, weight: .medium))
    }

    /// Ends in the middle of the bezel. The values are fractions of the symbol's layout size.
    private var screenFill: some View {
        GeometryReader { geo in
            let screen = isBuiltin
                ? CGRect(x: 0.196, y: 0.135, width: 0.603, height: 0.652)
                : CGRect(x: 0.110, y: 0.110, width: 0.768, height: 0.625)
            Rectangle()
                .frame(width: geo.size.width * screen.width, height: geo.size.height * screen.height)
                .offset(x: geo.size.width * screen.minX, y: geo.size.height * screen.minY)
        }
    }
}
