# EdgeSlide

A lightweight, native macOS menu bar app that turns the very edges and corners of your MacBook trackpad into customizable controls—without moving the cursor.

## Features

- **Edge Slide Gestures**: Slide a single finger along the left, right, top, or bottom edge for:
  - Screen brightness & system volume
  - Video seeking (`←` / `→` in QuickTime, IINA, VLC, mpv, or optionally all apps including browsers)
  - Browser tab switching, back/forward history, and page up/down
  - Play/pause, mute/unmute, and track switching
  - **Open app** — launch or bring any `.app` to the front from any edge or corner
- **Custom Detection Zones**: Set independent start/end ranges (e.g., upper half of the right edge only) and slide directions (`Both`, `Reversed`, `Up / right only`, `Down / left only`) per edge and per profile.
- **Cursor Locking**: Suppresses pointer movement and stray clicks while performing edge gestures or corner taps.
- **Bottom Music Flicks**: Quickly flick right or left along the bottom edge to skip or go back a track while Apple Music or Spotify is playing, while slower slides still run your bottom edge action.
- **Corner Double & Triple Taps**: Assign actions (including **Open app**, Play/pause, Mute/unmute, or Next track) to double and triple taps on all four corners.
- **Automatic Lightroom Profile**: Automatically switches to Adobe Lightroom controls when Lightroom is frontmost:
  - Zoom (`⌘ −` / `⌘ +`)
  - Position-based 0–5 star ratings
  - Flag status (`⌘ ↓` / `⌘ ↑`)
  - Previous/next photo navigation
- **Haptic Feedback & Live Trackpad Preview**: Adjustable haptic strength (`Light`, `Strong`, `Max burst`), an interactive live trackpad tester inside Settings, and hold `Shift` anytime to bypass gestures.
- **Optional Guitar & Tabs Integrations**: Hidden by default. Enable **Settings → Optional Integrations → Guitar & Tabs integrations** to reveal actions for Tabs & Chords (`⌥⌘T` to search Ultimate Guitar for the current song, `⌥⌘P` to play an open Ultimate Guitar tab in Apple Music) and launching Tonebridge, with inline descriptions of each action.

## Build & Run

Requires macOS with Xcode Command Line Tools (`clang`, `swiftc`) and a built-in Force Touch / multitouch trackpad.

```zsh
./build.sh
open EdgeSlide.app
```

### Accessibility Permission & Code Signing

EdgeSlide requires **System Settings → Privacy & Security → Accessibility** to lock the cursor and send media/shortcut events.

`build.sh` automatically signs `EdgeSlide.app` with your local `Developer ID Application` or `Apple Development` certificate if one is present in Keychain (or you can specify `SIGN_IDENTITY="..." ./build.sh`). Using a real certificate keeps the designated requirement stable across rebuilds so macOS preserves your Accessibility permission instead of asking you to re-allow it after every build. If no certificate is found, `build.sh` falls back to ad-hoc signing (`-`).

## Project Structure

- `Touch.h` / `Touch.c` — Lightweight C bridge to macOS `MultitouchSupport.framework`
- `Gesture.swift` — Edge slide recognizer, corner multi-tap state machine, zones, actions, and preferences model
- `main.swift` — Menu bar controller, pointer lock event tap, action dispatcher, and SwiftUI Settings interface
- `Info.plist` — App bundle metadata (`LSUIElement` menu bar app)
- `build.sh` — Single-command compile and codesign script
