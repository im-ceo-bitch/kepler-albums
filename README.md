# Albums

Native iOS photo and video gallery built with Swift.

## Project handoff

Place the reviewed project at the repository root. Inspect the ZIP in a separate directory before merging. Stage only reviewed project files and intentionally licensed design assets. Keep original media, test libraries, diagnostics, signing material and local configuration outside this repository. Review the complete staged diff before pushing.

## Development contract

- Target iPhone with Swift, SwiftUI and UIKit. Use native Apple frameworks and Liquid Glass where available. Keep organization, indexing, thumbnails and classification on device. No mandatory backend or third-party analytics.
- Treat the system Photos library as the source of truth. Originals must remain accessible after removing the app or when a TestFlight build expires.
- Use PhotoKit read/write with a localized NSPhotoLibraryUsageDescription. Handle full, limited, denied, restricted and undecided access. Use NSPhotoLibraryAddUsageDescription only for an independent add-only flow.
- Use the document picker for files and folders, scoped URL access and bookmarks when necessary. Preserve embedded metadata and Live Photo pairs. Use existing albums and observable metadata for source labels. Leave uncertain origins unclassified.
- Use one app identifier and automatic signing. Keep signing credentials outside version control. Enable additional permissions only for implemented features.
- Localize CFBundleDisplayName and CFBundleName in InfoPlist.xcstrings with English fallback. Use short names on the Home Screen in every supported system language.

## Internal distribution

After source review, check privacy declarations, run tests, archive Release, inspect signing and entitlements, validate and select TestFlight Internal Only. Check processing and tester access after upload. Each build expires after 90 days.
