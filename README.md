# Lux

A minimal, native macOS brightness controller for Apple Silicon Macs and external DDC/CI monitors — built as a zero-bloat alternative to heavier display utilities like BetterDisplay.

## Why Lux?

macOS doesn't natively support controlling hardware backlight brightness on third-party external monitors (such as Dell UltraSharp displays) using the built-in brightness keys. Lux solves this in a ~500 KB native Swift/AppKit menu bar app with zero third-party dependencies, no Electron, and no background bloat.

## Features

- **Native brightness keys (`F1`/`F2`, `F14`/`F15`) applied to the active monitor:**
  - **External monitor active** → adjusts real hardware backlight brightness via DDC/CI (`VCP 0x10`) and displays a minimal frosted-glass HUD on that monitor.
  - **Built-in display active** → passes brightness keys straight through to macOS so native Liquid Retina XDR brightness, Auto-Brightness, and macOS HUD remain untouched.
  - Hold **`Option + Shift`** with brightness keys for fine increments (`~2%` steps).
- **Active monitor detection:** defaults to **Mouse** (screen under the cursor), with a one-click toggle to **Focused Window** in the menu bar popover.
- **Fast & responsive DDC/CI:** reads hardware brightness asynchronously and coalesces rapid key presses or slider drags on a serial I2C queue so monitors never lag or drop packets.
- **Minimal menu bar popover:** sliders for all connected displays, an `Active` indicator badge, automatic sync with physical monitor buttons when opened, **Launch at login** (`SMAppService`), and manual refresh.
- **Hotplug & sleep/wake resilient:** automatically re-discovers displays and syncs hardware brightness after monitor plug/unplug or wake from sleep.

## Requirements

- **Apple Silicon Mac** (M1 / M2 / M3 / M4 series)
- **macOS 14.0+**
- **External monitor with DDC/CI enabled** (usually on by default on Dell UltraSharp and most USB-C / DisplayPort / HDMI monitors)
- Xcode Command Line Tools (`swift`, `codesign`, `iconutil`) to build from source

## Build & Install

```bash
# Build build/Lux.app
make build

# Run unit tests
make test

# Run a read-only diagnostic check of connected displays & DDC/CI brightness
make check

# Build and install to /Applications/Lux.app
make install

# Launch Lux
open /Applications/Lux.app
```

## Permissions

Intercepting native brightness keys (`F1`/`F2`) requires macOS **Accessibility** permission:

1. Launch **Lux** (installing to `/Applications/Lux.app` first keeps the app path stable across rebuilds).
2. Click the sun icon in the menu bar and click **Grant** (or open **System Settings → Privacy & Security → Accessibility**).
3. Enable **Lux**. Key interception activates automatically as soon as permission is granted — no restart needed.

> Note: Menu bar brightness sliders work immediately even without Accessibility permission.

## How It Works

| File | Responsibility |
| --- | --- |
| `Sources/LuxCore/DDCPacket.swift` | Pure DDC/CI `Get`/`Set VCP` packet encoding, reply checksum validation, and Apple Silicon `dispextN` IORegistry tag parsing. |
| `Sources/LuxCore/BrightnessMath.swift` | Pure brightness stepping/clamping math, Quartz-to-Cocoa window-center conversion, and screen-edge distance helpers. |
| `Sources/Lux/DDCController.swift` | Discovers external `DCPAVServiceProxy` (`IOAVService`) endpoints, matches them to `CGDirectDisplayID` via `IODisplayLocation` (`dispextN`), and runs coalesced async I2C reads/writes. |
| `Sources/Lux/BuiltinBrightness.swift` | Dynamic bindings to macOS `DisplayServices` (built-in brightness) and `CoreDisplay` (display metadata & IORegistry location). |
| `Sources/Lux/DisplayManager.swift` | Tracks online displays, resolves the active monitor (Mouse or Focused Window), guards async DDC reads against in-flight writes, handles hotplug/wake callbacks, and routes brightness adjustments. |
| `Sources/Lux/BrightnessKeyTap.swift` | Non-blocking `CGEventTap` for `NX_SYSDEFINED` brightness media keys and external keyboard `F14`/`F15` (`107`/`113`, `144`/`145`) keys, with automatic tap recovery and Accessibility polling. |
| `Sources/Lux/BrightnessHUD.swift` | Non-activating frosted-glass 16-segment HUD panel at screen-saver window level anchored to the active external monitor (works over full-screen apps). |
| `Sources/Lux/PopoverView.swift` | Compact SwiftUI menu bar popover for sliders, active-monitor mode, and Launch at Login. |
| `Sources/Lux/LuxApp.swift` | App entry point, single-instance guard, menu bar status item + `NSPopoverDelegate`, and `--check` CLI diagnostics. |
| `Tests/LuxTests/` | Swift Testing suites covering DDC/CI framing, checksum validation, real Dell reply parsing, `dispext` tag matching, stepping/clamping, and coordinate conversion. |
