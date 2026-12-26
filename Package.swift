// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BlueRayPlayer",
    defaultLocalization: "ko",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "BlueRayPlayer", targets: ["BlueRayPlayer"]),
        .library(name: "BlueRayCore", targets: ["BlueRayCore"])
    ],
    targets: [
        .target(
            name: "CMediaBridge",
            path: "Sources/CMediaBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags([
                    "-I/opt/homebrew/opt/libbluray/include",
                    "-I/opt/homebrew/opt/ffmpeg/include"
                ])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L/opt/homebrew/opt/libbluray/lib",
                    "-L/opt/homebrew/opt/ffmpeg/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/opt/libbluray/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/opt/ffmpeg/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/Applications/MakeMKV.app/Contents/lib"
                ]),
                .linkedLibrary("bluray"),
                .linkedLibrary("avformat"),
                .linkedLibrary("avcodec"),
                .linkedLibrary("swscale"),
                .linkedLibrary("swresample"),
                .linkedLibrary("avutil"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .target(
            name: "BlueRayCore",
            dependencies: ["CMediaBridge"],
            path: "Sources/BlueRayCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "BlueRayPlayer",
            dependencies: ["BlueRayCore"],
            path: "Sources/BlueRayPlayer",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "BlueRayCoreTests",
            dependencies: ["BlueRayCore", "CMediaBridge"],
            path: "Tests/BlueRayCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
