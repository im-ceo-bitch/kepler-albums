# Kepler Albums

## Albums 1.0 (5) · iPhone · iOS 26+

The app opens the system Photos library directly. Grant full access to browse the available photos, videos and albums. With limited access, only the items allowed by iOS are visible. Hidden items are excluded. Albums no longer asks users to pick a source, browse Files, import media or track viewing dates.

- Albums opens first. All Items, pinned albums, system albums, personal albums and media types share one grid of covers. Open All Items for the full timeline, date picker and selection by tap or drag. Memories and Search remain separate tabs.
- Swipe between photos and videos in one viewer. Tap to show or hide controls. Double tap or pinch still photos to zoom. The thumbnail strip jumps between items. Pull down to return to the grid.
- Local movies play inline and start muted on opening the viewer. The sound preference lasts for that viewer session. Use the playback bar to pause, scrub or replay. Tap Play to request an offloaded movie from iCloud.
- Use the heart and trash controls in the viewer or on a selection. **Delete from Photos** changes the system library and may sync to other devices through iCloud Photos. **Remove from album** only changes membership in a personal Albums collection.
- A cancelled system request leaves the selection intact. Unavailable or read-only items block the batch. The app never attempts a partial deletion or retries a write automatically.
- Changes from Photos refresh the catalog automatically. Indexing reads metadata. When viewing an offloaded item, PhotoKit can retrieve media from iCloud. No mandatory app server or third-party analytics.
- The interface is available in English and Russian. Earlier block guides describe historical builds. The current acceptance scenarios are in [Build and QA](Documentation/Build-and-QA.md).

## Development and distribution

Use the repository root as the Xcode project directory. Open Albums.xcodeproj in Xcode 26 or newer and select the Albums scheme. The simulator tests use synthetic media. CI also builds an unsigned Release. Run portable tests with `swift test -j 3`.

The app uses SwiftUI, UIKit and PhotoKit read/write access. Preserve localized permission descriptions, the existing bundle identifier, automatic signing and Home Screen localizations. Keep personal media, test libraries, diagnostics, signing material and local configuration outside version control. Only use disposable fixtures for destructive device tests.

[Internal release on Mac](Documentation/Internal-Release.md) covers signing, validation and distribution. A passing workflow does not publish a build to TestFlight.
