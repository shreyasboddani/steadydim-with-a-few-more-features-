<p align="center">
  <img src="assets/icon.png" alt="SteadyDim" width="132" />
</p>

<h1 align="center">SteadyDim</h1>

<p align="center"><b>Flicker-free dimming for the OLED MacBook Pro.</b></p>

SteadyDim is a small macOS menu bar app that removes PWM flicker on the PROLED (tandem OLED) MacBook Pro. It keeps the panel at 100% hardware brightness, where it runs steady, and dims the picture in software instead.

## The problem

The tandem OLED display in the latest MacBook Pro dims using pulse width modulation (PWM). Below 100% brightness the panel pulses its own light at about 240 Hz with a deep modulation (independent measurements put it near 56%). A low frequency and a large swing is the combination that triggers eye strain, headaches and fatigue for people sensitive to flicker, even when no flicker is consciously visible. At 100% brightness the panel runs steady, with no pulsing.

## How it works

SteadyDim pins the hardware brightness at 100%, the one setting where the panel does not pulse, and dims the picture in software. On the built-in display it scales the display's colour table, which also dims the mouse pointer; other displays get a black, click-through overlay. You get a darker image while the panel keeps running in its steady state, so the PWM never comes back.

The brightness keys move the software dimming instead of the panel. While SteadyDim is active they are remapped at the HID level (with `hidutil`) to spare keys and caught as ordinary hot keys, so no Accessibility or Input Monitoring permission is needed and macOS shows no "accessing keyboard" indicator. Each press shows the system's own brightness pop-up.

On models with the glowing Apple logo on the lid, the logo normally follows the panel's hardware level, which would leave it at its brightest. SteadyDim sets it to the level stock macOS gives at SteadyDim's brightness, or to a level you choose.

While it dims, SteadyDim also turns off temporal dithering (optional) and auto-brightness, which would fight the pinned panel. Pause, screen lock and Quit hand everything back to stock: hardware level, keys, logo, dithering and auto-brightness. A paused SteadyDim leaves the Mac exactly as stock.

## Mesh Dimming (experimental)

New in 1.1.0. Normal dimming darkens every pixel. Mesh Dimming switches a share of the pixels fully off in a fine pattern and leaves the rest at full strength, so the pixels that stay lit keep being driven hard. Your eye blends the pattern into a dimmer picture.

Turn it on with the MESH DIMMING checkbox in the menu bar panel; the "?" next to it explains the method. It applies to the built-in display at its default resolution, and the pattern moves by one pixel every minute so all pixels share the work.

It is an experiment. The idea comes from camera tests, not a lab measurement, and whether it lowers the flicker that reaches your eyes has not been measured yet. Text loses some sharpness, most at low brightness, and it works best with light themes.

## Features

- Menu bar app with a circular brightness dial
- Brightness keys drive the software dimming, hardware stays at 100%, no permissions needed
- Extra-dim levels below the stock minimum
- The mouse pointer dims with the picture (DIM CURSOR TOO)
- Flicker-free only where you need it: flicker-free at every level by default; optionally, above 50% or 75%, SteadyDim hands the dimming to macOS at the same brightness, which saves power
- Choice of brightness pop-up: the macOS one, a black pill that grows out of the camera area, or the original SteadyDim HUD
- Apple logo on the lid follows SteadyDim's brightness, or a manual level (including off)
- Mesh Dimming, an experimental mode that dims with a fine pixel pattern
- Optional toggle to disable temporal dithering
- Built-in Help panel explaining the fix
- Launch at login
- Light on resources: about 0% CPU and ~35 MB of memory; the timer stops while the screen is asleep or locked
- No sudo, no kernel extensions

## Requirements

- An Apple Silicon MacBook Pro with the PROLED (tandem OLED) display
- Xcode command line tools, for building
- It also runs on other Macs if a different display bothers you, though most non-OLED panels pulse far less, or not at all

## Build and install

```
git clone https://github.com/shreyasboddani/steadydim-with-a-few-more-features-.git
cd steadydim-with-a-few-more-features-/app
bash build.sh
```

`build.sh` compiles the app, signs it, installs it to `/Applications` and launches it. It signs with your Apple Development certificate if you have one (free, from Xcode with an Apple ID), otherwise with a local identity or ad-hoc. No permissions need to be granted.

### Just want the app

The original project publishes a `.dmg` in its [latest release](https://github.com/pjc-dev/steadydim/releases/latest) (without the changes in this fork). Because it is not notarized, the first launch is blocked: open System Settings, go to Privacy and Security, scroll down and click "Open Anyway". That version asks for Accessibility to read the brightness keys.

## Usage

Open SteadyDim from the menu bar. Drag the ring or use the brightness keys to dim. The badge reads ACTIVE while it is running. Under APPLE LOGO, choose FOLLOW SCREEN or MANUAL. Pause hands the display back to stock; Quit restores everything.

## Safety

SteadyDim holds hardware brightness at its maximum and dims the picture. "Maximum" is the panel's brightness setting, not the light it gives off: each pixel emits the same light it would under stock dimming at that level, just steadily instead of in 240 Hz pulses, so there is no added wear. It does not modify firmware or kernel drivers.

Besides public APIs it uses a few private macOS interfaces: DisplayServices (hardware brightness), CoreBrightness (auto-brightness and the logo's brightness table), the framebuffer's dithering property, and the system on-screen display. The logo table and the auto-brightness setting are saved by macOS, so SteadyDim keeps a copy of the stock values and writes them back whenever it hands over, including after a crash on the next launch.

## Notes and caveats

- Power: at 100% hardware the panel runs its supply higher, so lit pixels cost more than under stock dimming at the same brightness. Measured on an M5 Pro with a full white screen: about +1 W at 30 nits and +1.45 W at 160 nits; with a black screen the difference is near zero. Dark themes and the FLICKER-FREE UP TO setting keep the cost low.
- HDR highlights are limited to SDR white while SteadyDim dims. Full HDR at low brightness needs the panel's hardware level turned down, which is what brings the PWM back; pause SteadyDim for HDR content.
- Very dark gradients can show slight banding at the lowest levels, more so with dithering off.
- On other displays the overlay sits on top of the screen, so screenshots and screen recordings capture it as a darkened layer.
- The logo is at least about 12 nits in a dark room (a limit macOS applies on top), except in MANUAL at 0%, which turns it off.
- Mesh Dimming needs the built-in display at its default resolution. At a scaled resolution the app falls back to normal dimming.
- The published flicker measurements were taken on the 14-inch model. The 16-inch panel has not been formally measured, though owners report the same symptoms.

## Credits

Built for the PWM-sensitivity community. Inspired by projects like Stillcolor. PWM measurements referenced from Notebookcheck.

## License

MIT. See [LICENSE](LICENSE).
