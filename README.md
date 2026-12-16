# SpotZero

A **zero-polling, 0% idle CPU** native macOS menu bar controller for Spotify (and Apple Music), written in pure Swift & AppKit with zero third-party dependencies.

Built to replace polling-based menu bar players that repeatedly compile/run AppleScripts every second — keeping both the menu bar app and Spotify awake and draining MacBook battery.

## Why SpotZero?

| Metric (Idle) | Typical Polling Menu Bar App | **SpotZero** |
| --- | --- | --- |
| CPU usage | ~0.4% continuous (`OSACompile` every 1s) | **0.0%** |
| Idle wakeups (`IDLEW`) | Continuous | **0** |
| Memory footprint | ~40–50 MB | **~16–29 MB** |
| Dependencies | SwiftUI / Electron / external libs | **None** (native AppKit + `swiftc`) |

## Features

- **100% Event-Driven (Zero Polling)**:
  - Subscribes to macOS `DistributedNotificationCenter` (`com.spotify.client.PlaybackStateChanged` & `com.apple.Music.playerInfo`) and `NSWorkspace` app launch/quit events.
  - Zero timers run while the popover is closed — even while music is playing.
- **Clean Menu Bar Display**:
  - **2-Line Compact** (centered track title & artist) or **Single-Line** mode.
  - Configurable max width, show/hide title, artist, optional play/pause symbol, and hide text when paused.
  - Right-click quick context menu for instant Play/Pause, Next, Previous, and mode toggle.
- **Flanking 6-Playlist Quick Picker (Zero OAuth)**:
  - Displays your **6 most-listened / recent Spotify playlists** (3 on each side of the album cover) with calm greyscale tiles that smoothly crossfade into full color on hover.
  - Reads your local Spotify play history & LevelDB cache (`list_player_play_history` & `primary.ldb`) natively in Swift — works for **both private and public playlists** with real cover mosaics and no Spotify Developer API keys required.
  - Clicking a playlist starts it directly in Spotify without bringing Spotify's window to the front (and launches Spotify hidden in the background if it's closed).
- **Spotify-Only Volume Slider**:
  - Bottom bar features a vector Spotify launcher button, a **Spotify-internal volume slider (`0–100%`)** with mute toggle (never touches macOS system volume), Settings, and Quit.
- **Lazy Popover**:
  - Album art, playlist covers, Spotify volume sync, and the 1-second progress bar timer only run while the popover is open and immediately stop when dismissed.

## Build & Install

Requires macOS 13+ and Xcode Command Line Tools (`swiftc`).

```bash
git clone https://github.com/JakubRasken/spotzero.git
cd spotzero
./build.sh
open -a /Applications/SpotMenuLite.app
```

`build.sh` compiles an optimized native binary (`swiftc -O`), packages `SpotMenuLite.app`, ad-hoc signs it, and copies it into `/Applications`.

> **Permissions:** Menu bar track/artist updates work with zero permissions. The first time you click a playback control, seek, adjust Spotify volume, or launch a playlist, macOS will prompt once to grant Automation access to Spotify.

## Optional: Launch Automatically at Login

Create `~/Library/LaunchAgents/com.local.spotmenulite.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.spotmenulite</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/SpotMenuLite.app/Contents/MacOS/SpotMenuLite</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
```

## License

MIT
