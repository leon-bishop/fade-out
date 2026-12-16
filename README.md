# Fade Out

**Fade out the noise.**

Fade Out is a small, native macOS menu bar mixer. Lower one app without changing the others, mute a noisy call, and keep your preferred levels when those apps play again. There is no audio driver, extension, account, or dependency to install.

> Screenshots: menu bar mixer and permission flow coming with the first release.

## Features

- Master and per-app volume controls for launched apps; saved levels take effect when they play audio
- One-click mute, app icons, and per-process system-output routing
- A microphone selector for Bluetooth calls that need a separate Mac input
- Saved levels by bundle ID and optional launch at login
- Built-in secure updates with manual checking, automatic installation, and a website shortcut
- Keyboard and VoiceOver labels, light and dark appearance
- No tap at 100% volume when master and app levels are both unchanged

Requires **macOS 14.2 or later**. Fade Out currently supports output formats that Core Audio exposes as 32-bit floating-point PCM. Some devices or protected audio may be unavailable.

## Install

### Build from source

Open `FadeOut.xcodeproj` itself in Xcode 16 or later, select the `FadeOut App` scheme, and Run. Do not open `Package.swift`; that file contains only the reusable audio core and test harness. For a command-line build:

```sh
xcodebuild -project FadeOut.xcodeproj -scheme "FadeOut App" -configuration Release \
  CODE_SIGNING_ALLOWED=NO build
```

The reusable audio engine is also a Swift package: `swift build` and `swift test` from this directory. The macOS app itself runs from `FadeOut.xcodeproj`. The tests use Swift Testing (Xcode 16+). `swift run FadeOutHarness` checks the DSP path, settings, and app grouping without requesting capture permission. `sh scripts/test_dsp.sh` checks planar/interleaved buffer routing.

### Releases

Download the universal DMG from this repository's Releases page. The release workflow creates the universal app, DMG, and package. Fade Out checks the latest GitHub release directly and installs its universal DMG; no separate update feed is required. Homebrew cask `fade-out` is planned and is not available yet.

Release builds are universal for Apple silicon and Intel. They embed the same designated requirement on every build so macOS can retain privacy approval across updates. They are not Developer ID signed or notarized, so macOS still requires explicit approval on first installation.

## How it works

Core Audio reports processes that are actively running output. When you lower one, Fade Out creates a private process tap, places it in an aggregate device routed to that process's current output, and applies a smooth gain ramp in a C audio callback. The original process output is suppressed only while the tap is being read. Restoring a row and the master to 100% tears the tap down. The app uses HAL property listeners, not a polling loop.

The first adjustment triggers macOS's **System Audio Recording** permission request. Fade Out shows an explanation first. This permission is needed to capture and replay sound from adjusted apps; audio is processed on your Mac and is not recorded to a file or sent anywhere.

## FAQ

**Why is an app missing?** It appears when Core Audio reports active output. Start playback, then check the menu again. Some protected or unusual audio paths may not be tappable.

**Why did an adjustment fail?** Check System Settings → Privacy & Security → Screen & System Audio Recording and allow Fade Out. Quit and reopen after changing permission. A device whose format cannot be safely copied into the aggregate output is rejected with an error in the menu.

**Why does an app's audio route affect its fader?** At 100%, an app stays on its normal system route. Fade Out follows each process's reported output when it taps that app. If the route is unavailable or spans multiple outputs, mixing pauses rather than redirecting audio elsewhere.

**What happens when headphones disconnect or the Mac sleeps?** The app listens for device changes and rebuilds active taps; it stops taps on sleep and recreates them after wake. If a process's route disappears, its tap is removed until a usable route returns.

## Contribute

See [CONTRIBUTING.md](CONTRIBUTING.md), [the architecture notes](docs/ARCHITECTURE.md), and [distribution notes](docs/DISTRIBUTION.md). The project is MIT licensed.

Made by Howl Dev

## Windows

The native Windows companion lives in [`windows/FadeOut.Windows`](windows/FadeOut.Windows). It uses Windows Audio Session APIs through NAudio to control the master endpoint and per-app audio sessions, follows the current default output device, keeps inactive app sessions visible, groups browser processes, remembers app levels, and can run from the system tray.

The Windows workflow publishes a self-contained `win-x64` executable in `FadeOut-Windows-x64.zip`. It requires Windows 10 version 1809 or later and does not require a separate .NET installation.

## Bluetooth calls on macOS

Use the microphone button in either mixer layout to choose the Mac's default
input. This changes input system-wide only when you select a device. Keep
Bluetooth headphones as output and choose a separate USB, webcam, or built-in
mic. Set Discord or Webex input to System Default, or select that mic directly.
If another app opens the headset mic, macOS may still reduce playback quality.
See [Apple's Bluetooth audio guidance](https://support.apple.com/en-ie/102217).

Fade Out follows a process's reported output when available. It releases
mixing if a requested route disappears or a process uses multiple outputs.
During bypass the app's original sound can be audible even with its fader
muted. Use the call app's own controls for privacy.

### Hardware checks before shipping

1. Play stereo audio and adjust two faders. Join a Discord call using a
   separate mic, with Bluetooth selected explicitly in Discord and a different
   Mac default output. Confirm that Discord stays on the headset.
2. Switch to the headset mic and back. Check both channels are audible in
   mono and stereo returns after all apps release the headset mic.
3. Disconnect and reconnect, sleep and wake, and repeat in Webex. Verify
   the macOS output selection, saved gains, and absence of feedback.
4. Return all faders to 100% and quit. Confirm normal playback and no
   remaining Fade Out audio sessions.
