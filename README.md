# SteadyOLED

A macOS menu bar app that reduces PWM flicker on the built-in PROLED XDR display of a MacBook Pro.

Below 100% brightness this panel dims by pulsing its light. Notebookcheck measured about 240 Hz with roughly 56% modulation, and steady white at 100%. SteadyOLED holds the built-in panel at 100% and darkens the picture in software instead.

**This is mitigation, not a cure.** Community waveform tests still show some modulation on dark pixels at 100%. If your eyes still hurt, trust them.

External displays are never touched.

## Dimming modes

| Mode | How it dims | Good to know |
|---|---|---|
| **Gamma** (default) | Rewrites the built-in display's color table, starting from the table that was there before | Screenshots and recordings keep normal brightness. Dark gradients can band. |
| **Overlay** | A black, click-through window on the built-in screen, at most 96% opaque | Leaves the color table alone. The window asks to be left out of captures, but some capture tools on recent macOS versions may still record it. |
| **Mesh** (experimental) | Switches some pixels fully off in a fine pattern that shifts every minute, plus a light overlay | Needs the native resolution and falls back to Overlay without it. Text gets softer. Whether it reduces flicker has not been measured. |

In Gamma mode, **Shadow Detail** sets how dark tones are treated. Low values keep exact light ratios. High values keep dark tones apart.

If another app keeps replacing the color table, SteadyOLED stops competing, shows `CONFLICT` and dims with the overlay until you press Retry.

## Build and install

You need an Apple silicon Mac with macOS 13 or later, and Xcode or its command line tools.

```sh
swift test
scripts/build.sh                      # builds build/stage/SteadyOLED.app
scripts/build.sh --install            # also copies it to /Applications
scripts/build.sh --install --launch   # also starts it
```

To use the brightness keys, open the panel and press **GRANT ACCESS**. The app never asks on its own. Option+Shift moves in quarter steps. Control+brightness keys still go to macOS for external displays.

**Full blackout:** with the brightness keys enabled, press `F1` once more at the lowest step to turn the built-in panel `OFF` (0%). It gives off no light while the Mac, external displays and any running agents carry on, which suits dark rooms and overnight runs. `F2` brings the picture back at the lowest step. The dial, Pause and Quit bring it back too. The energy settings still decide when the Mac sleeps.

**Sleep Displays:** the button in the panel turns all displays off while the Mac stays awake on AC power (your energy settings still apply). Move the mouse or press a key to wake them, and SteadyOLED picks up where it left off.

The app is signed ad hoc, so macOS may forget the Accessibility permission after an update. If the keys stop working, remove SteadyOLED under Privacy & Security > Accessibility and add it again.

## What it changes, and how it puts it back

Before changing anything, SteadyOLED records the built-in display's brightness, its color table, and Auto-Brightness and dithering if it is about to change them.

- **Turning on:** Auto-Brightness off, software dimming on and verified, then the panel to 100%.
- **Turning off:** panel back to its original brightness, a 350 ms wait, a check that it really is down, then the color table, Auto-Brightness and dithering.

This order avoids a bright flash. If the panel does not come down, the dimming stays up and SteadyOLED tries again. A color table that another app has written since is left alone. The display is restored on Pause, Quit, sleep, display sleep, user switching, `SIGINT` and `SIGTERM`.

**If the app crashes or is force quit,** a small helper process notices and restores the same settings. You may see a brief flash first, because macOS drops a dead app's dimming right away. If the helper is killed too, the next launch restores from `~/Library/Application Support/SteadyOLED/recovery.json`.

The dial never goes below the lowest key step. Only `F1` can turn the panel off, and only while the app has the brightness keys. If it loses them, the picture returns within about a second. `OFF` is never saved, and it ends when the display sleeps, so the screen always comes back visible.

SteadyOLED uses Apple's private `DisplayServices` framework and an undocumented display driver property for dithering. A macOS update can break either. If a value cannot be read, the app says `UNAVAILABLE` and changes nothing.

## Code

- `Sources/SteadyOLEDCore`: brightness curve, color table maths, dial, mesh, recovery snapshot and the restore sequence. No AppKit.
- `Sources/SteadyOLED`: hardware access, controller, crash helper, overlays, key capture and UI.
- `Tests`: the maths, plus the real controller and crash helper running against a simulated panel. The tests never change your display.

## Credit

Derived in part from [SteadyDim](https://github.com/pjc-dev/steadydim) by pjc-dev, which found this approach and supplied the brightness model, the mesh patterns and the look of the panel. MIT licensed. See [LICENSE](LICENSE). Maintained by [Alex Yao](https://www.alexyao.me).
