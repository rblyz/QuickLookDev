// swift-tools-version:6.0
// Manifest for the IDE / SourceKit ONLY: it gives the indexer the whole module so symbols resolve
// across files (otherwise the editor reports "Cannot find … in scope"). The real build is still
// qldev.sh (swiftc over src/*.swift, Swift 6 language mode — tools 6.0 defaults to it here too);
// frameworks are auto-linked by import.
import PackageDescription

let package = Package(
    name: "qldev",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "qldev",
            path: "src",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("Quartz"),
            ]
        )
    ]
)
