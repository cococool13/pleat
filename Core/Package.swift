// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PleatCore",
    platforms: [.macOS("26.0")],
    products: [.library(name: "PleatCore", type: .static, targets: ["PleatCore"])],
    targets: [
        .target(
            name: "CPleat",
            // Compiled through pinflate.c and pdeflate.c, which include them.
            exclude: [
                "libdeflate/COPYING", "libdeflate/deflate_compress.c", "libdeflate/deflate_decompress.c",
            ],
            cSettings: [.headerSearchPath("."), .unsafeFlags(["-O3", "-Wno-shorten-64-to-32"]), .define("NDEBUG")],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(name: "CArchive", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "PleatCore", dependencies: ["CPleat", "CArchive"]),
        .executableTarget(name: "pleat", dependencies: ["PleatCore"]),
        .testTarget(name: "PleatCoreTests", dependencies: ["PleatCore", "CPleat"]),
    ]
)
