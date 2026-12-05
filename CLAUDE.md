# imp-rec

Lightweight macOS menu bar screen recorder.

## Build

```bash
xcodebuild -project imp-rec.xcodeproj -scheme imp-rec -configuration Debug build
```

## Run

```bash
open build/Debug/imp-rec.app
# Or open imp-rec.xcodeproj in Xcode and hit Cmd+R
```

## Architecture

- **Menu bar only** — `LSUIElement = true`, no Dock icon, no main window
- **Left-click** status item → toggle recording (start/stop)
- **Right-click** status item → context menu (quit)
- **ScreenCaptureKit** → `AVAssetWriter` (H.264 .mov) → user-selected save folder (persisted via security-scoped bookmark)
- Post-recording popover with video preview and "Reveal in Finder"

## Key files

| File | Purpose |
|------|---------|
| `ImpRecApp.swift` | `@main` entry point |
| `AppDelegate.swift` | `NSStatusItem` setup, click handling, overlay entry, editor window |
| `CaptureSelectionOverlay.swift` | Unified multi-display hover-window & custom region selection overlay |
| `ScreenRecorder.swift` | ScreenCaptureKit capture + AVAssetWriter |
| `WindowCornerMask.swift` | Rounded-corner alpha silhouette extraction and per-frame corner gap fill |
| `RecordingPopoverView.swift` | Post-recording SwiftUI popover |
| `SaveDirectoryStore.swift` | One-time save folder selection and security-scoped bookmark persistence |
