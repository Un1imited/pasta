// swift-tools-version:5.9
import PackageDescription
import Foundation
let rustLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("target/native/libpasta.a").path

let package = Package(
    name: "Pasta",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(name: "RustSearch"),
        .executableTarget(
            name: "Pasta",
            dependencies: ["RustSearch"],
            path: "Sources/Pasta",
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("Vision"), .linkedFramework("ServiceManagement"), .linkedFramework("Carbon"), .unsafeFlags([rustLib])]
        ),
        .testTarget(name: "PastaTests", dependencies: ["Pasta"])
    ]
)
