# Kepler Albums

Native iOS photo and video gallery built with Swift.

## Albums 1.0 (4) · iPhone · iOS 26+

Browse Photos or a folder in Files. The album dashboard opens first. There is no automatic import, server upload or original-file deletion. The UI supports Russian and English. The Home Screen label is localized in 61 variants.

- Block 04 anchors grid resizing to one photo, supports edge scrolling during selection and restores a zoomed view on rotation.
- Full-screen pages take priority over prefetching. Inactive metadata indexes can be released under memory pressure.
- Import checks consider alternate names within each exact duplicate group and stop stalled resource comparisons. Review uncovered or unavailable items before saving.

[Using the gallery](Documentation/Albums-04.md) · [Device & simulator checks](Documentation/Build-and-QA.md) · [Internal release on Mac](Documentation/Internal-Release.md)

Open Albums.xcodeproj in Xcode 26 or newer. Select the Albums scheme. The iOS check workflow tests with synthetic files and builds an unsigned Release. No signing or distribution keys are used in CI. For domain logic on Linux run `swift test -j 3`.

## Block 03 · Timeline, memories and search

- Albums opens first. The native tab bar also offers a chronological Library, Memories and a dedicated Search control.
- Browse by year, month or day. Search in English or Russian by date, type, collection and local file name. A folder's file dates can differ from capture dates.
- Rediscover anniversaries and highlights. The 90-day collection relies on genuine local viewing dates. Tracking can be paused and the on-device history erased separately.
- The Swift flower respects Reduce Motion. The Home Screen artwork remains static.

[User guide](Documentation/Albums-03.md) · [Build and tests](Documentation/Build-and-QA.md)

## Block 02 · Personal albums and import into Photos

- Select by tapping or swiping. Create and pin local albums for each source. Source suggestions depend on observed folder or album membership.
- Review a folder or a selection before adding copies to Photos. Inspect skipped files, Live Photo pairs, duplicate candidates and available space. A separate confirmation starts the write. Source files remain in place.
- Existing Photos matches require the same name and identical accessible original bytes. Renamed, hidden or inaccessible copies can be missed. iCloud Photos can sync new assets if enabled.
- Use disposable test media for device validation before writing to a personal library.

[Import guide and limitations](Documentation/Albums-02.md) · [Build and tests](Documentation/Build-and-QA.md)

## Block 01 · Native photo browser

The first version browses a Photos library or a folder selected in Files. It does not import or delete originals. The app label is localized as Albums / Альбомы.

- [Features and limits](Documentation/Albums-01.md)
- [Build and tests](Documentation/Build-and-QA.md)

## Project handoff

Use the repository root as the Xcode project directory. Stage only reviewed project files and intentionally licensed design assets. Keep original media, test libraries, diagnostics, signing material and local configuration outside this repository. Review the complete staged diff before pushing.

## Development contract

- Target iPhone with Swift, SwiftUI and UIKit. Use native Apple frameworks and Liquid Glass where available. Keep organization, indexing, thumbnails and classification on device. No mandatory backend or third-party analytics.
- Treat the system Photos library as the source of truth. Originals must remain accessible after removing the app or when a TestFlight build expires.
- Use PhotoKit read/write with a localized NSPhotoLibraryUsageDescription. Handle full, limited, denied, restricted and undecided access. Use NSPhotoLibraryAddUsageDescription only for an independent add-only flow.
- Use the document picker for files and folders, scoped URL access and bookmarks when necessary. Preserve embedded metadata and Live Photo pairs. Use existing albums and observable metadata for source labels. Leave uncertain origins unclassified.
- Use one app identifier and automatic signing. Keep signing credentials outside version control. Enable additional permissions only for implemented features.
- Localize CFBundleDisplayName and CFBundleName in InfoPlist.xcstrings with English fallback. Use short names on the Home Screen in every supported system language.

## Internal distribution

After source review, check privacy declarations, run tests, archive Release, inspect signing and entitlements, validate and select TestFlight Internal Only. Check processing and tester access after upload. Each build expires after 90 days.
