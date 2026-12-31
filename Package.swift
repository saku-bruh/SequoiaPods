// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirPodsPro3Sequoia",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "AirPodsPro3Core",
            targets: ["AirPodsPro3Core"]
        ),
        .executable(
            name: "AirPodsPro3Sequoia",
            targets: ["AirPodsPro3SequoiaApp"]
        )
    ],
    targets: [
        .target(
            name: "AirPodsPro3Core",
            path: "Sources/AirPodsPro3Core",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("WidgetKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .executableTarget(
            name: "AirPodsPro3SequoiaApp",
            dependencies: ["AirPodsPro3Core"],
            path: "Sources/AirPodsPro3SequoiaApp",
            exclude: ["Info.plist"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "HardwareTests",
            dependencies: ["AirPodsPro3Core"]
        ),
        .executableTarget(
            name: "AirPodsPro3Tests",
            dependencies: ["AirPodsPro3Core"],
            path: "Tests/AirPodsPro3Tests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
