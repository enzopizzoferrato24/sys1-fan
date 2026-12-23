// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "sys1-fan",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "Sys1FanCore", targets: ["Sys1FanCore"]),
        .executable(name: "sys1-fan", targets: ["sys1-fan"]),
        .executable(name: "Sys1FanMenu", targets: ["Sys1FanMenu"])
    ],
    targets: [
        .target(
            name: "Sys1FanCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "sys1-fan",
            dependencies: ["Sys1FanCore"]
        ),
        .executableTarget(
            name: "Sys1FanMenu",
            dependencies: ["Sys1FanCore"],
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .testTarget(
            name: "Sys1FanCoreTests",
            dependencies: ["Sys1FanCore"]
        )
    ]
)
