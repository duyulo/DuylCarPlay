// swift-tools-version:5.9
// SPDX-License-Identifier: AGPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "OpenCfMotoKit",
    platforms: [.iOS(.v15), .macOS(.v13)],
    products: [.library(name: "OpenCfMotoCore", targets: ["OpenCfMotoCore"])],
    targets: [
        // CarWithin uses the EasyConn transport and its dependencies.
        .target(name: "OpenCfMotoCore", exclude: [
                "Trips",
                "Nav/Core/NavStrings.swift",
                "Settings/SettingsStore.swift",
                "Settings/SettingsBackup.swift",
                "Dash/DashCamera.swift",
                "Dash/DashFocus.swift",
                "Dash/DashFollowEase.swift",
                "Dash/DashGestures.swift",
                "Dash/DashIcons.swift",
                "Dash/DashInputMapping.swift",
                "Dash/DashIntent.swift",
                "Dash/DashLayout.swift",
                "Dash/DashModel.swift",
                "Dash/DashMusic.swift",
                "Dash/DashPalette.swift",
                "Dash/DashPathSVG.swift",
                "Dash/DashSVGExporter.swift",
                "Dash/DashScene.swift",
                "Dash/DashStrings.swift",
                "Dash/DashTextLayout.swift",
                "Dash/DashUIController.swift",
                "Dash/MapProjection.swift",
                "Dash/MapTileSource.swift",
                "Nav/Follow",
                "Nav/Gpx",
                "Nav/Places",
                "Nav/Ride",
                "Nav/Routing",
                "Nav/Search",
                "Nav/Session"
        ]),
        // Keep the upstream test files alongside the vendored sources.
        // Run the suites for the EasyConn subset linked into CarWithin.
        .testTarget(name: "OpenCfMotoCoreTests", dependencies: ["OpenCfMotoCore"],
            sources: [
                "ClockTimeSyncTests.swift",
                "LinkEndToEndTests.swift",
                "LinkFieldFollowUpTests.swift",
                "LinkHandlerTests.swift",
                "LinkNetworkingTests.swift",
                "LinkPOSIXTransportTests.swift",
                "ProtocolClientInfoTests.swift",
                "Support"
            ], resources: [.copy("Fixtures")]),
    ]
)
