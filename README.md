<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-light.png" />
    <img src="assets/logo-light.png" alt="Lux app icon" width="128" height="128" />
  </picture>
</p>

<h1 align="center">Lux</h1>

<p align="center">
  A minimal, native macOS brightness controller for Apple Silicon Macs and external DDC/CI monitors — built as a zero-bloat alternative to heavier display utilities like BetterDisplay.
</p>

<p align="center">
  <img src="assets/screenshot.png" alt="Lux menu bar popover with brightness sliders for the built-in display and a DELL P2414H, display arrangement buttons, and settings" width="382" />
</p>

## Why Lux?

macOS doesn't natively support controlling hardware backlight brightness on third-party external monitors (such as Dell UltraSharp displays) using the built-in brightness keys. Lux solves this in a ~1 MB native Swift/AppKit menu bar binary with zero third-party dependencies, no Electron, and no background bloat.

## Features

- **Native brightness keys (`F1`/`F2`, `F14`/`F15`) applied to the active monitor:**
  - **External monitor active** → adjusts real hardware backlight brightness via DDC/CI (`VCP 0x10`) and displays a minimal Liquid Glass / frosted-glass HUD on that monitor.
  - **Automatic software fallback** → if a monitor or video adapter (such as DP → DVI/HDMI) doesn't respond to DDC/CI, Lux seamlessly falls back to smooth ColorSync gamma LUT dimming (`CGSetDisplayTransferByTable`) with a safe 10% floor and restores your baseline profile on quit. One failed DDC write does not cause this change: Lux reads the monitor and writes the value again first. Lux saves the software level of each monitor and applies it again after a reconnect or a restart.
  - **Built-in display active** → passes brightness keys straight through to macOS so native Liquid Retina XDR brightness, Auto-Brightness, and macOS HUD remain untouched.
  - Hold **`Option + Shift`** with brightness keys for fine increments (`~2%` steps).
- **External Auto-Brightness (shared Retina sensor, non-destructive):** optional zero-polling sync with macOS's built-in Retina Auto-Brightness via `DisplayServices` notifications. Uses software ColorSync gamma dimming so your monitor's hardware OSD brightness is never modified (stays normal immediately when unplugging or switching to another input like a console), preserves per-monitor manual offsets, and pauses automatically in clamshell mode or sleep.
- **HiDPI scaling (supported monitors only):** compact per-display `HiDPI` menu in the popover (backed by a native `NSMenu`) that unlocks crisp Retina scaling on supported external displays — omitted on built-in Retina displays (which macOS scales natively; Lux never changes the built-in panel's resolution, scaling, or gamma — brightness only) and kept explicitly disabled with an explanatory tooltip on externally mirrored displays, rotated sub-4K panels, or unsupported hardware — never touching monitor hardware/OSD settings so unplugging or switching inputs stays normal:
  - **4K/5K/6K monitors (Native HiDPI):** switches macOS's native CoreGraphics HiDPI/LoDPI modes directly — including hidden intermediate HiDPI steps (such as `2048×1152`, `2304×1296`, `3200×1800`) with zero overhead and no DRM/HDCP impact.
  - **Sub-4K monitors (Virtual HiDPI fallback):** enables 2× supersampled Retina scaling on 1440p, 1080p (including panels whose only native HiDPI modes are too small for desktop use), and ultrawide (3440×1440) external monitors via `CGVirtualDisplay` session mirroring — zero admin password, zero reboot, zero system plist edits, stable repeated toggles, and automatic cleanup on unplug or disable. Virtual displays are owned by a lightweight, zero-UI bundled helper (`LuxHiDPIHelper`), so **Virtual HiDPI stays active when you quit Lux** and reconnects seamlessly when you relaunch; if you unplug the monitor, the helper immediately removes the virtual display (so macOS does not rescale the built-in display to match it), keeps the settings, and restores Virtual HiDPI when the same monitor reconnects, even when Lux is not running. Other monitors, including 4K monitors, are not changed. The helper auto-exits cleanly once Virtual HiDPI is disabled (and cleans up gracefully on termination signals such as `kill` or Ctrl-C). Windows on the external monitor are kept on that physical panel (not migrated to the built-in main display) when Virtual HiDPI is enabled, switched, or disabled (best-effort via Accessibility when trusted). Enabled Virtual HiDPI is remembered. After a restart or logout, it is restored when Lux starts, so turn on **Launch at login** to restore it automatically *(note: virtual mirroring disables HDCP/DRM playback while active)*.
- **One-click display arrangement presets:** place external monitors to the left, right, or above the built-in Retina display from the popover — applied through a single CoreGraphics configuration transaction (`CGConfigureDisplayOrigin`), persisted like System Settings, and routed through the Virtual HiDPI mirror master so active virtual sessions stay intact; never moves the built-in panel, skips manually mirrored displays, and hides safely in clamshell or when the built-in display is asleep.
- **Active monitor detection:** defaults to **Mouse** (screen under the cursor), with a one-click toggle to **Focused Window** in the menu bar popover.
- **Fast & zero-idle-bloat:** discovers displays and probes HiDPI modes off the main thread, reads hardware brightness asynchronously, coalesces and fairly paces rapid I2C writes on a serial queue, reuses per-display zero-allocation gamma scratch buffers, and does not poll in the background. The keyboard event tap wakes Lux for each key press. It runs on its own thread, so work in Lux does not delay typing.
- **Native macOS UI (including Liquid Glass):** links against the active macOS SDK so macOS 26+ renders native Liquid Glass sliders, popovers, and HUD (`NSGlassEffectView`), with a filled display icon for the active display, per-display `HiDPI` controls, **Launch at login** (`SMAppService`), and manual refresh.
- **Hotplug & sleep/wake resilient:** automatically re-discovers displays, re-applies software dimming or re-syncs hardware DDC brightness after monitor plug/unplug or wake from sleep.

## Requirements

- **Apple Silicon Mac** (M1 / M2 / M3 / M4 series)
- **macOS 14.0+** (with native Liquid Glass UI on macOS 26+)
- **External monitor** — hardware backlight control via DDC/CI when supported (usually enabled by default on USB-C / DisplayPort / HDMI monitors), or automatic software gamma fallback otherwise
- Xcode (`swift`, `codesign`, `actool`) to build from source and compile `AppIcon.icon`

## Build & Install

```bash
# Build build/Lux.app
make build

# Run unit tests
make test

# Notarize a build that is signed with a Developer ID Application certificate
make notarize NOTARY_PROFILE="<keychain profile>"

# Run a read-only diagnostic check of connected displays, DDC/CI brightness & HiDPI support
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
>
> **Preserving permissions across rebuilds:** `make build` / `make install` automatically signs `Lux.app` with your first valid `Developer ID Application`, `Apple Development`, or local self-signed Code Signing certificate in Keychain (override with `make install SIGN_IDENTITY="..."`). This gives macOS TCC a stable designated requirement so you don't need to re-grant Accessibility after every reinstall. If no certificate is present, it falls back to ad-hoc signing (`-`), which changes `cdhash` on each build and requires re-granting.

## Troubleshooting

Lux logs DDC, helper, and display configuration failures. To read them:

```bash
log show --predicate 'subsystem == "com.phalla.lux"' --last 1h
```

## How It Works

| File | Responsibility |
| --- | --- |
| `Sources/LuxCore/DDCPacket.swift` | Pure DDC/CI `Get`/`Set VCP` packet encoding, stack-buffer hot-path builders, reply checksum validation, and Apple Silicon `dispextN` IORegistry tag parsing. |
| `Sources/LuxCore/BrightnessMath.swift` | Pure brightness stepping/clamping math, perceptual software gamma curve, scale conversion, and screen-edge distance helpers. |
| `Sources/LuxCore/BrightnessKeyDecoder.swift` | Decodes brightness keys from `CGEvent` fields without `NSEvent`, so it is safe on the event tap thread. |
| `Sources/LuxCore/ActiveDisplayResolver.swift` | Pure selection of the active display from the focused window or the cursor position. |
| `Sources/LuxCore/RetryPolicies.swift` | Pure limits for DDC write failures and automatic Virtual HiDPI restores. |
| `Sources/LuxCore/DisplaySystem.swift` | CoreGraphics display list, mode selection, mode changes, and monitor keys shared by `Lux` and `LuxHiDPIHelper`. |
| `Sources/LuxCore/LuxLog.swift` | Loggers for the `com.phalla.lux` subsystem. |
| `Sources/LuxCore/AutoBrightnessPolicy.swift` | Pure non-destructive software auto-brightness routing policy, sync state machine, EDID persistence key builder, and per-monitor offset store. |
| `Sources/LuxCore/HiDPIPolicy.swift` | Pure HiDPI monitor support classification (Native vs. Virtual fallback vs. Disabled), aspect-ratio mode deduplication, Apple Silicon virtual preset generation, and toggle target selection. |
| `Sources/LuxCore/VirtualHiDPIProtocol.swift` | Pure line-framed JSON IPC types, socket/lock path helpers, POSIX Unix-socket framing, `flock` process locks, and graceful signal delivery shared between `Lux` and `LuxHiDPIHelper`. |
| `Sources/LuxCore/VirtualHiDPIParkedSessions.swift` | Pure store for sessions of unplugged monitors: matches each session to its reconnected monitor by EDID key, excludes identical monitors that stayed online, and limits restore attempts. |
| `Sources/LuxCore/VirtualDisplayBridge.swift` | Defensive Objective-C runtime bridge to macOS's private `CGVirtualDisplay` API with upfront capability probing, logical point-size mode descriptors, per-resolution synthetic product IDs, and clean teardown. |
| `Sources/LuxCore/DisplayArrangementPolicy.swift` | Pure built-in-relative display arrangement geometry: left/right/above origin targets, chained multi-monitor layouts, and current-placement classification. |
| `Sources/LuxHiDPIHelper/VirtualHiDPISessionManager.swift` | Owns active `CGVirtualDisplay` mirror sessions inside `LuxHiDPIHelper`, handling readiness waits, retryable mirror commits, in-place mode switches, un-mirroring, restore after monitor reconnect, and clean teardown. |
| `Sources/LuxHiDPIHelper/LuxHiDPIHelperMain.swift` | Standalone zero-UI background helper (`Lux.app/Contents/Helpers/LuxHiDPIHelper`) with peer-UID-verified Unix-socket IPC, immediate virtual display removal on unplug, restore on reconnect, and idle auto-exit so Virtual HiDPI persists when Lux quits. |
| `Sources/Lux/VirtualHiDPIHelperClient.swift` | Detached `posix_spawn` launcher and local Unix-socket IPC client for `LuxHiDPIHelper`. Reports a busy helper separately from a helper that is not running. |
| `Sources/Lux/DisplayServices.swift` | Protocols for DDC, software dimming, and display discovery, so tests can use fakes, and the system implementation of display discovery. |
| `Sources/Lux/BrightnessKeyRoute.swift` | Thread-safe display list that the event tap thread uses to select the target display. |
| `Sources/Lux/FocusedWindowObserver.swift` | `AXObserver` for focus changes and window moves of the frontmost app. Active only in Window mode. |
| `Sources/Lux/WindowRelocationController.swift` | Best-effort Accessibility window relocation between the physical external panel and Lux's Virtual HiDPI master around mirror transitions, preventing macOS from migrating external-monitor windows to the built-in main display on enable, resolution switch, or disable. |
| `Sources/Lux/HiDPIController.swift` | Native CoreGraphics HiDPI mode switcher, helper-backed Virtual HiDPI client & session state cache, physical ↔ virtual display ID resolver, built-in Retina exclusion guard, and cached inspection/native panel-size store. |
| `Sources/Lux/DisplayArrangementController.swift` | Applies arrangement presets via a single CoreGraphics display-configuration transaction (`CGConfigureDisplayOrigin`), resolving Virtual HiDPI mirror masters and refusing to move manually mirrored displays. |
| `Sources/Lux/DDCController.swift` | Discovers external `DCPAVServiceProxy` (`IOAVService`) endpoints, reuses services across refreshes, matches them to `CGDirectDisplayID` via `IODisplayLocation` (`dispextN`), and runs coalesced, fairly paced async I2C reads/writes with failure callbacks. |
| `Sources/Lux/SoftwareBrightness.swift` | Reusable per-display scratch-buffer ColorSync gamma LUT dimming fallback (`CGSetDisplayTransferByTable`) for non-DDC external displays only (built-in Retina gamma tables are never touched), with baseline capture and clean restore on quit. |
| `Sources/Lux/BuiltinBrightness.swift` | Dynamic bindings to macOS `DisplayServices` (built-in brightness) and `CoreDisplay` (display metadata & IORegistry location). |
| `Sources/Lux/DisplayManager.swift` | Tracks online displays, filters Lux-owned virtual displays, runs discovery/HiDPI probing asynchronously off the main thread, caches focused-window AX display lookups, auto-switches between hardware DDC and software gamma fallback, handles hotplug/wake callbacks, schedules async Virtual HiDPI restore, and routes brightness, HiDPI, and display arrangement actions. |
| `Sources/Lux/PerformanceSignposts.swift` | Centralized `os_signpost` intervals for profiling display discovery, HiDPI probes, DDC reads/writes, and gamma application in Instruments. |
| `Sources/Lux/BrightnessKeyTap.swift` | `CGEventTap` on a dedicated thread for `NX_SYSDEFINED` brightness media keys and external keyboard `F14`/`F15` (`107`/`113`, `144`/`145`) keys, with automatic tap recovery and zero-wakeup Accessibility observation. |
| `Sources/Lux/BrightnessHUD.swift` | Non-activating 16-segment HUD panel using `NSGlassEffectView` on macOS 26+ (`NSVisualEffectView` on macOS 14–15) anchored to the active external monitor (works over full-screen apps). |
| `Sources/Lux/PopoverView.swift` | Compact SwiftUI menu bar popover with per-display cards, brightness sliders, a filled display icon for the active display, minimal monochrome `HiDPI` control backed by native `NSMenu` (omitted on built-in Retina, disabled with tooltip on unsupported external monitors), one-click display arrangement preset buttons, unified settings switches, and Launch at Login. |
| `Sources/Lux/DisplayIcon.swift` | Display symbol that has a filled screen while the display is active. |
| `Sources/Lux/LuxApp.swift` | App entry point (including `--check` CLI diagnostics), `flock`-backed single-instance guard, graceful termination-signal handling (`SIGTERM`/`SIGINT`/`SIGHUP`), and menu bar status item + `NSPopoverDelegate`. |
| `Tests/LuxTests/` | Swift Testing suites covering DDC/CI framing and stack-buffer APIs, checksum validation, real Dell reply parsing, `dispext` tag matching, brightness stepping/clamping, software gamma curve, auto-brightness policy, HiDPI support classification & preset generation, Virtual HiDPI helper IPC protocol, parked-session matching and restore limits, display arrangement geometry, media key decoding, `DisplayManager` fallback and restore behavior with fakes, DDC write coalescing, helper connection states, and hot-path performance budgets. |
