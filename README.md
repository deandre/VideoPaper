# VideoPaper

VideoPaper is a lightweight macOS utility that lets you add your own looping video wallpapers so they appear natively inside **System Settings > Wallpaper** alongside Apple's built-in aerial / motion wallpapers — without requiring administrator privileges.

This fork of [Mcrich-LLC/VideoPaper](https://github.com/Mcrich-LLC/VideoPaper) overhauls the app for reliable, consistent operation on **macOS 26 (Tahoe) and macOS 27+**:

- **macOS 27+ Manifest Compatibility**: Losslessly patches `~/Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json`, supporting non-UUID category IDs (`"dynamic-aerials"`) and preserving Apple's built-in metadata (`combineVariants`, `group`, `variant`, `videoGravity`).
- **Native 10-bit Temporal HEVC Encoding**: Automatically encodes imported `.mp4`, `.mov`, and `.m4v` files via VideoToolbox into **10-bit HEVC (Main 10) with 2 temporal sub-layers (`tscl` / `tsas`)** so wallpapers survive lock/unlock and wake transitions without freezing or turning black.
- **Loop Padding for Short Clips**: Offers **Off / 3 min / 5 min (Recommended)** presets on import to prevent `WallpaperExtensionKit` loop-boundary freezes on short videos.
- **File-Backed Library & Drift Recovery**: Stores your library cleanly in Application Support (replacing SwiftData binary blobs), detects when macOS refreshes `entries.json` after an OS update, and restores custom wallpapers with a 1-click **Re-sync**.
- **Clean Removal & Reliable Restarts**: Removes the `Custom Videos` category when empty (preventing broken tiles in System Settings) and signals running wallpaper extensions individually.

---

## Requirements

- macOS 26.0+ (tested on macOS 27.3, Apple Silicon)
- Xcode 26+ (for building from source)

---

## Building & Testing

```bash
# Run automated unit tests (isolated from live entries.json)
xcodebuild test -project VideoPaper.xcodeproj -scheme VideoPaper -destination 'platform=macOS,arch=arm64'

# Build Release app
xcodebuild -project VideoPaper.xcodeproj -scheme VideoPaper -configuration Release -destination 'platform=macOS,arch=arm64' build
```

---

## Quick Start

1. Launch **VideoPaper**.
2. Drag and drop any `.mp4`, `.mov`, or `.m4v` video (or click **+**).
3. Choose a name and loop-padding preset (**5 min** recommended for short clips) and click **Import**.
4. Click **Wallpaper Settings** in the toolbar and choose your video under **Custom Videos**.
5. If a macOS update ever resets Apple's wallpaper manifest, open VideoPaper and click **Re-sync Now**.

---

## Credits

- Original app by [Mcrich-LLC/VideoPaper](https://github.com/Mcrich-LLC/VideoPaper) (MIT License).
- Temporal HEVC (`tscl` / `tsas`) root-cause research and VideoToolbox encoding technique adapted from [AlexisBCD/macos-custom-video-wallpaper-fix](https://github.com/AlexisBCD/macos-custom-video-wallpaper-fix) (MIT License).
