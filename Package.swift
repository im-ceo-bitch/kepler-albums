// swift-tools-version: 5.9
import PackageDescription

// Portable logic tests only. Open Albums.xcodeproj to run the iPhone app and Apple SDK tests.
let package = Package(
    name: "AlbumsCoreTests",
    platforms: [.macOS(.v13), .iOS("26.0")],
    targets: [
        .target(name: "Albums", path: "Albums", exclude: [
            "App", "Resources", "Sources", "UI",
            "Viewer/MovieControls.swift", "Viewer/ViewerFilmstrip.swift",
            "Viewer/MediaViewerController.swift", "Viewer/ViewerPage.swift", "Viewer/ViewerTransition.swift",
            "Imaging/FilePreviewOperation.swift", "Imaging/ImagePipeline.swift",
            "Ingest/FileInspector.swift", "Ingest/PhotoBridge.swift",
            "Ingest/ImportSheet.swift", "Ingest/ImportSession.swift",
            "Collections/OrganizeButton.swift", "Collections/PersonalAlbums.swift", "Collections/SelectionGrid.swift"
        ]),
        .testTarget(name: "AlbumsTests", dependencies: ["Albums"], path: "Tests",
                    exclude: ["ImagePipelineTests.swift", "FolderIndexTests.swift", "GalleryInterfaceTests.swift"])
    ]
)
