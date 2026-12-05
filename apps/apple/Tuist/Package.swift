// swift-tools-version: 6.2
import PackageDescription

#if TUIST
    import struct ProjectDescription.PackageSettings

    // Packages link statically into the apps, so they are never signed on their own;
    // without this an archive asks for a signing certificate for each package target.
    let packageSettings = PackageSettings(
        productTypes: [:],
        baseSettings: .settings(base: ["CODE_SIGNING_ALLOWED": "NO"]),
        targetSettings: [
            // WaterKit is optimized in Debug too. Unoptimized, its stroke detection ran about
            // 40 times slower than in Release (6.5 s against 0.15 s for the 35 min demo kayak
            // on a Mac), so the Debug builds that UI tests and development run showed History's
            // metrics far later than users see them. Release is unchanged; preconditions still
            // run. MadeGoodTests' WaterKitBuildTests checks it.
            "WaterKit": .settings(base: ["SWIFT_OPTIMIZATION_LEVEL": "-O"])
        ]
    )
#endif

// Packages the apps depend on. `tuist install` resolves them; reference products in
// Project.swift with `.external(name:)`.
let package = Package(
    name: "MadeGoodDependencies",
    dependencies: [
        .package(path: "../../../packages/WaterKit"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4"),
        .package(url: "https://github.com/apple/swift-http-types", exact: "1.8.0"),
    ]
)
