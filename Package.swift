// swift-tools-version:5.9
//
// Swift Package Manager manifest for APIObservabilityKit.
//
// Why this file exists: it lets an app (or an AI coding agent following the
// dashboard's AI setup guide) add the SDK with File > Add Package Dependencies,
// instead of building an xcframework and embedding it by hand. The Xcode project
// and scripts/build-xcframework.sh keep working exactly as before.
//
// The whole repository is checked out by Xcode, so the build scripts are found at
// ${BUILD_DIR%/Build/*}/SourcePackages/checkouts/<repo folder>/scripts/run-dsym-upload

import PackageDescription

let package = Package(
    name: "APIObservabilityKit",
    platforms: [
        // Same minimum as the framework target in APIObservabilityKit.xcodeproj.
        .iOS("17.6")
    ],
    products: [
        .library(name: "APIObservabilityKit", targets: ["APIObservabilityKit"])
    ],
    targets: [
        .target(
            name: "APIObservabilityKit",
            path: "APIObservabilityKit",
            swiftSettings: [
                // Matches SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY in the Xcode project.
                .enableUpcomingFeature("MemberImportVisibility")
            ]
        )
    ],
    // The Xcode project builds the SDK in Swift 5 mode (SWIFT_VERSION = 5.0).
    swiftLanguageVersions: [.v5]
)
