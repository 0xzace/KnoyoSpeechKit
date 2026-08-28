// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "KnoyoSpeechKit",
    platforms: [
        .iOS(.v26)
    ],
    products: [
        .library(
            name: "KnoyoSpeechKit",
            targets: ["KnoyoSpeechKit"]
        )
    ],
    targets: [
        .target(
            name: "KnoyoSpeechKit",
            path: "Sources/KnoyoSpeechKit",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AVFAudio"),
                .linkedFramework("Speech")
            ]
        ),
        .testTarget(
            name: "KnoyoSpeechKitTests",
            dependencies: ["KnoyoSpeechKit"],
            path: "Tests/KnoyoSpeechKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
