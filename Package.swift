// swift-tools-version: 6.1

import PackageDescription

let package = Package(
    name: "WindNav",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "WindNav", targets: ["WindNav"]),
        .library(name: "WindNavCore", targets: ["WindNavCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/LebJe/TOMLKit.git", exact: "0.5.5")
    ],
    targets: [
        .target(
            name: "WindNavCore",
            dependencies: [
                .product(name: "TOMLKit", package: "TOMLKit")
            ]
        ),
        .executableTarget(
            name: "WindNav",
            dependencies: [
                .target(name: "WindNavCore")
            ]
        ),
        .testTarget(
            name: "WindNavCoreTests",
            dependencies: [
                .target(name: "WindNavCore")
            ]
        ),
        .testTarget(
            name: "WindNavTests",
            dependencies: [
                .target(name: "WindNav"),
                .target(name: "WindNavCore"),
            ]
        ),
    ]
)
