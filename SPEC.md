# SteadyOLED: Fused Technical Specification

Synthesized from Gemini 4 Neon live hardware probes on `Mac17,13` (Apple M5 Pro, `Built-in PROLED XDR Display`, macOS 27.3, two external `DELL P2419H` monitors) and Astra 6.3 (`high`) display-pipeline audit of MIT-licensed `pjc-dev/steadydim`.

## Product Goal

A clean, native Swift macOS menu bar app (`SteadyOLED.app`, bundle ID `com.thealexyao.steadyoled`) that mitigates low-frequency PWM flicker on Apple's PROLED XDR MacBook Pro display by pinning **only the built-in panel** at 100% hardware brightness and dimming it in software, while keeping external monitors, screenshots, and OBS captures untouched.

> Note on honesty: Notebookcheck measured 240 Hz PWM (~56% modulation) below 100% brightness and steady output at 100% white, while community waveform tests report residual modulation on dark pixels even at 100%. Frame the app honestly as **PWM mitigation**, not guaranteed total flicker elimination.

## Verified Hardware Facts (`Mac17,13`, macOS 27.3)

- Built-in display: `CGDisplayIsBuiltin == true`, `CGDisplayGammaTableCapacity == 1024`, native `3024x1986`, `IOMobileFramebufferAP` node `IONameMatched == "disp0,t605x"`.
- External monitors: `dispext0,t605x`, `dispext1,t605x` (and empty `dispext2/3`). Must NEVER be touched.
- `CGGetDisplayTransferByTable` / `CGSetDisplayTransferByTable` on built-in `display 1`: succeeds (`err=0`), 1,024 samples, verified readback.
- `DisplayServices.framework` dynamic symbols verified present:
  - `int DisplayServicesGetBrightness(CGDirectDisplayID, float *)`
  - `int DisplayServicesSetBrightness(CGDirectDisplayID, float)`
  - `bool DisplayServicesHasAmbientLightCompensation(CGDirectDisplayID)`
  - `int DisplayServicesAmbientLightCompensationEnabled(CGDirectDisplayID, bool *)`
  - `int DisplayServicesEnableAmbientLightCompensation(CGDirectDisplayID, bool)`
- `/usr/libexec/corebrightnessdiag status-info`: provides `NitsToUserBrightnessTable` and `SnappingSDRLimit` (140). Must be queried asynchronously, never blocking launch.

## Non-Negotiable Architecture Rules

1. **Built-in display isolation everywhere:**
   - Never fall back to `NSScreen.main`. Always resolve exact built-in screen matching `CGDirectDisplayID` (`exactBuiltinScreen`). If built-in display is absent (lid closed / clamshell), show `WAITING FOR BUILT-IN DISPLAY` and touch nothing.
   - Overlay and Mesh windows exist ONLY on the built-in `NSScreen`.
   - HUD appears ONLY on the built-in `NSScreen` (skip HUD if built-in screen unavailable).
   - Temporal dithering (`enableDither`) writes ONLY when **exact single** `IOMobileFramebufferAP` node matches `IONameMatched.hasPrefix("disp0")`. Snapshot original Boolean before writing, verify readback, and restore exact original Boolean on Pause/Quit/Sleep.
   - **NEVER call `CGDisplayRestoreColorSyncSettings()`** (global across all displays). Capture the built-in display's original `(R, G, B)` gamma tables with `CGGetDisplayTransferByTable` using actual returned `sampleCount` and restore ONLY the built-in display's captured tables via `CGSetDisplayTransferByTable`.

2. **Three dimming modes (1-click picker in menu bar):**
   - **`Gamma` (Default):** GPU hardware LUT dimming on built-in display only. Keeps screenshots and OBS display capture clean. Composes attenuation with each captured baseline RGB channel independently (interpolating the captured baseline curve at the attenuated input, never compounding successive writes). Caches `(level, shadowDetail, baselineGeneration)` so unchanged tables are not spammed on every timer tick; verifies readback and flags a `LUT CONFLICT` warning if an external writer overwrites the LUT.
   - **`Overlay` (Compatibility mode):** Click-through black borderless window on built-in screen ONLY (`sharingType = .none`, capped opacity <= 0.96 so screen never goes unrecoverably black). Leaves LUT untouched (zero gamma banding).
   - **`Mesh` (Experimental):** Pixel-exact 1:1 checkerboard/grid mask on built-in screen ONLY + residual built-in overlay. **Require confirmed native resolution match** (`panelPixelSize()` MUST succeed and match `backingScaleFactor * frame`); fail closed to fallback if unknown or scaled. Rotates phase every 60 seconds.

3. **Flash-free activation & immutable restore snapshot:**
   - Before engaging: verify active, built-in, awake, non-mirrored display and verify `DisplayServicesGetBrightness` succeeds. If unreadable, fail closed to `UNAVAILABLE` (never blind-write 1.0 or show green `ACTIVE`).
   - Take an **immutable activation snapshot**: `originalHardwareBrightness`, `originalRGBTables`, `originalAutoBrightness` (if supported), `originalDither` (if modified). Never overwrite `originalHardwareBrightness` with the software dial!
   - **Engage order:** (1) optionally suspend Auto-Brightness and verify, (2) establish software dimming (Gamma/Overlay/Mesh), (3) raise hardware brightness to `1.0` and verify readback. No bright flash!
   - **Release order (Pause, Quit, `willSleepNotification`, `sessionDidResignActiveNotification`, `SIGINT`, `SIGTERM`):** (1) lower hardware brightness back to `snapshot.originalHardwareBrightness`, (2) wait briefly (up to ~350ms or until hardware brightness settles), (3) restore built-in RGB tables / hide overlays, (4) restore `originalAutoBrightness` and `originalDither`.

4. **Auto-Brightness suspension:**
   - Default ON ("Suspend Auto-Brightness while active") when `DisplayServicesHasAmbientLightCompensation` is true and getter succeeds.
   - Snapshot original `Bool`, set `false` and verify readback. Restore exact original `Bool` on release.
   - If unsupported or setter fails, do NOT fight CoreBrightness in a loop; surface a warning + one-click `OPEN DISPLAY SETTINGS` button (`x-apple.systempreferences:com.apple.Displays-Settings.extension`).

5. **Crash & `SIGKILL` recovery helper (`--watchdog` mode in same binary):**
   - When engaging, spawn a child copy of the same executable (`--watchdog`) with a pipe on stdin, sending the serialized JSON activation snapshot (brightness, built-in display ID, original RGB tables, original Auto-Brightness, original dither) plus writing a recovery journal at `~/Library/Application Support/SteadyOLED/recovery.json`.
   - On clean release/pause/quit, send `"CLEAN\n"` over the pipe (and remove the journal) so the watchdog exits without touching anything.
   - If the main app dies unexpectedly (`SIGKILL` / crash), the pipe hits EOF without `"CLEAN"`, so the watchdog immediately restores hardware brightness -> waits 350ms -> restores built-in RGB LUT, Auto-Brightness, and dither, then cleans up the journal and exits.
   - Also check for a stale recovery journal on next launch if both processes somehow died.

6. **Event tap, dial, and UX polish:**
   - Brightness keys (`F1`/`F2`, NX_KEYTYPE_BRIGHTNESS_UP=2 / DOWN=3): pass `Control+brightness` through for external displays. Do NOT auto-prompt Accessibility at launch and do NOT run `tccutil reset` in `build.sh`. Provide a user-initiated `GRANT ACCESS` button in the panel.
   - Never run file I/O or slow display operations directly inside `tapCallback`: dispatch step updates cleanly to main queue async.
   - Never allow 0% black lockout when key capture is off (clamp to lowest step `1/16`, and even with keys keep minimum visible floor `>= 0.03` or `1/16` unless intentional).
   - Circular dial: fix bottom dead-zone wraparound by clamping to nearest endpoint (`0` or `1`) with drag hysteresis.
   - Compact dark menu bar popover:
     - Header: `STEADYOLED`, `?` Help view (honest PWM mitigation explanation + MIT credit to `pjc-dev/steadydim`), status badge (`ACTIVE`, `PAUSED`, `WAITING`, `CONFLICT`, `UNAVAILABLE`).
     - Circular brightness dial (`%` + `EST. NITS`), quick mode segmented picker (`GAMMA` / `OVERLAY` / `MESH`), and subtle Shadow Detail slider when in `GAMMA` mode.
     - Status section: `BUILT-IN PROLED`, `PANEL DRIVE`, `AUTO-BRIGHTNESS`, `KEY CAPTURE`.
     - Controls: `Suspend Auto-Brightness` toggle, `Disable Dithering (built-in)` toggle (default OFF, advanced), `Launch at Login` (`SMAppService.mainApp`, no silent LaunchAgent fallback), `Pause / Resume`, `Quit & Restore`.
   - Cut all dead filming/calibration/Metal/EDR test-window bloat (`TestView`, `EDRPatch`, `calRunning`, `proofRunning`) and remove temporary file debug logging.

## Project Structure & Packaging (`~/projects/steady-oled/`)

Use a clean Swift Package Manager project (`Package.swift`, macOS 13+ target, Swift 5/6) with:
- `Sources/SteadyOLEDCore/` — pure testable core library (gamma LUT composition & non-compounding math, nits/brightness curve model, dial angle/hysteresis clamping, mesh mask & native resolution validation, recovery snapshot JSON codec).
- `Sources/SteadyOLED/` — macOS app target (DisplayServices / IOKit / CoreGraphics hardware controller, Watchdog helper mode, DimOverlay/MeshOverlay built-in-only windows, EventTap, SwiftUI menu bar UI, procedural app icon renderer `--render-icon`).
- `Tests/SteadyOLEDCoreTests/` — real `XCTest` unit tests covering gamma composition, non-compounding restoration, dial dead-zone clamping, mesh step & native-res fail-closed logic, and recovery snapshot serialization.
- `scripts/build.sh` — compiles release binary via `swift build -c release`, generates `.icns` via `--render-icon` + `iconutil`, bundles `build/stage/SteadyOLED.app` with proper `Info.plist` (`LSUIElement = true`, `com.thealexyao.steadyoled`), ad-hoc signs with `codesign --force -s -`, and supports `--install` flag to install to `/Applications/SteadyOLED.app` (without `tccutil reset` and without auto-launching unless `--launch` is passed).
- `README.md` — concise, honest documentation with MIT attribution to `pjc-dev/steadydim`.
