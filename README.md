# VideoPaper

VideoPaper is a macOS app that adds your own looping videos to System Settings > Wallpaper under Custom Videos and optionally plays them continuously on your desktop across connected displays, without administrator privileges.

This fork of [Mcrich-LLC/VideoPaper](https://github.com/Mcrich-LLC/VideoPaper) targets macOS 26 (Tahoe) and macOS 27+.

## What it does

- Patches `~/Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json` while keeping Apple's built-in categories and metadata intact. On macOS 27+, it sets the `com.apple.wallpaper.aerial` local manifest override so custom wallpapers appear in System Settings, detects manifest resets after OS updates, and removes the Custom Videos category cleanly when empty.
- Encodes `.mp4`, `.mov`, and `.m4v` files through VideoToolbox into 10-bit HEVC (Main 10) with two temporal sub-layers (`tscl` and `tsas`), skipping re-encoding when a file already matches. Loop padding presets (`Off (Original)`, `3 min`, `5 min (Recommended)`) keep short clips from freezing at loop boundaries.
- Plays any imported wallpaper continuously on the desktop via a borderless, click-through window behind desktop icons and widgets. Control playback from the menu bar (`Play on Desktop`, `Pause Desktop Playback` / `Resume Desktop Playback`, `Stop Live Desktop`) or the inspector. Closing the main window keeps the app running in the menu bar and leaves desktop playback active.
- Pauses desktop playback automatically on screen lock, sleep, Low Power Mode (`Pause in Low Power Mode`, on by default), or battery power (`Pause on Battery`, off by default), and includes a `Launch at Login` toggle backed by `~/Library/LaunchAgents/com.deandre.VideoPaper.login.plist`.
- Imports directly from YouTube URLs using `yt-dlp` and `ffmpeg`, with quality caps (`1080p`, `1440p`, `4K (2160p)`), an option to keep downloaded sources in `~/VideoPaper/sources/`, and cookie authentication through installed browsers (including Helium profiles via macOS Keychain) or a `cookies.txt` file (auto-loaded from `~/VideoPaper/cookies.txt` if present).
- Provides a visual video trimmer with filmstrip thumbnails, draggable start and end handles, and `Recommended` / `Full Video` presets. Local imports scan for dark lead-in and lead-out frames with a live preview; YouTube imports load storyboard previews and use YouTube's Most Replayed heatmap when available.
- Detects and crops baked-in black pillarbox or letterbox bars on import (`Auto-crop black bars`), with a one-click `Crop Black Bars` action in the inspector for already-imported wallpapers.
- Stores library metadata, encoded videos, thumbnails, kept sources, and manifest backups under `~/VideoPaper/`.

## Requirements

- macOS 26.0 or later (tested on macOS 27.3 on Apple Silicon).
- Xcode 26 or later to build from source. Ad-hoc signing is preconfigured, so no Apple Developer account is needed.
- Optional for YouTube import: `yt-dlp` and `ffmpeg` (`brew install yt-dlp ffmpeg`; non-Homebrew `yt-dlp` installs also need a JavaScript runtime such as `deno` on `PATH`).

When using browser cookies for YouTube downloads, Chromium browsers and Helium will prompt for macOS Keychain access (click Always Allow). Safari cookies require granting VideoPaper Full Disk Access in System Settings > Privacy & Security. Using a `cookies.txt` file requires neither permission.

## Quick start

1. Launch VideoPaper.
2. Drag and drop a `.mp4`, `.mov`, or `.m4v` video onto the window, or open the `+` menu and choose Import Video File or Import from YouTube.
3. Adjust the trim handles if needed, choose a loop-padding preset (`5 min (Recommended)` works well for short clips), and click Import (or Download & Import for YouTube).
4. Click Wallpaper Settings in the toolbar and pick your video under Custom Videos, or choose Play on Desktop in the inspector or menu bar for continuous desktop playback.
5. If a macOS update resets Apple's wallpaper manifest, click Re-sync Now in the banner (or Re-sync in the toolbar).

## Building and testing

```bash
# Run unit tests (isolated from live entries.json)
xcodebuild test -project VideoPaper.xcodeproj -scheme VideoPaper -destination 'platform=macOS'

# Build Release app to build/Build/Products/Release/VideoPaper.app
xcodebuild -project VideoPaper.xcodeproj -scheme VideoPaper -configuration Release -destination 'platform=macOS' -derivedDataPath build build
```

Copy `build/Build/Products/Release/VideoPaper.app` to `/Applications` before enabling Launch at Login so the LaunchAgent points to a stable path.

## Credits

- Original app by [Mcrich-LLC/VideoPaper](https://github.com/Mcrich-LLC/VideoPaper) (MIT License).
- Temporal HEVC (`tscl` / `tsas`) research and VideoToolbox encoding approach adapted from [AlexisBCD/macos-custom-video-wallpaper-fix](https://github.com/AlexisBCD/macos-custom-video-wallpaper-fix) (MIT License).
