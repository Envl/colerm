// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Colerm",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "ColermApp",
            targets: ["ColermApp"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/Lakr233/libghostty-spm.git",
            exact: "2.2.2026111701"
        ),
        .package(
            url: "https://github.com/sparkle-project/Sparkle.git",
            exact: "2.10.1"
        )
    ],
    targets: [
        .executableTarget(
            name: "ColermApp",
            dependencies: [
                .product(name: "GhosttyKit", package: "libghostty-spm"),
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/ColermApp",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-rpath",
                    "-Xlinker", "@executable_path/../Frameworks"
                ])
            ]
        ),
        .testTarget(
            name: "ColermAppTests",
            dependencies: ["ColermApp"],
            path: "Tests/ColermAppTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
