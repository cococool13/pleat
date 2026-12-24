// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PleatCore",
    platforms: [.macOS("26.0")],
    products: [.library(name: "PleatCore", type: .static, targets: ["PleatCore"])],
    targets: [
        .target(
            name: "CPleat",
            // pinflate.c includes deflate_decompress.c.
            exclude: ["libdeflate/COPYING", "libdeflate/deflate_decompress.c"],
            cSettings: [.headerSearchPath("."), .unsafeFlags(["-O3", "-Wno-shorten-64-to-32"]), .define("NDEBUG")],
            linkerSettings: [.linkedLibrary("z")]
        ),
        // Loaded on first use, because it brings half a megabyte of other libraries.
        .target(name: "CArchive", linkerSettings: [.unsafeFlags(["-Xlinker", "-delay-larchive"])]),
        .target(
            name: "PleatCore", dependencies: ["CPleat", "CArchive"],
            swiftSettings: [.unsafeFlags(["-Xfrontend", "-disable-implicit-string-processing-module-import"])]
        ),
        .executableTarget(
            name: "pleat", dependencies: ["PleatCore"], linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip_dylibs"])]
        ),
        .testTarget(name: "PleatCoreTests", dependencies: ["PleatCore", "CPleat"]),
    ]
)
