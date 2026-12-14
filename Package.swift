// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "macrdp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "macrdp-probe", targets: ["macrdp-probe"]),
    ],
    targets: [
        .executableTarget(
            name: "macrdp-probe",
            path: "Sources/macrdp-probe",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
            ]
        ),
    ]
)
