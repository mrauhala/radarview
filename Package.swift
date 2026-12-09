// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RadarView",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "RadarView", targets: ["RadarView"]),
        .library(name: "RadarCore", targets: ["RadarCore"]),
        .library(name: "RadarData", targets: ["RadarData"]),
        .library(name: "RadarRender", targets: ["RadarRender"]),
    ],
    targets: [
        .systemLibrary(name: "CHDF5", pkgConfig: "hdf5", providers: [.brew(["hdf5"])]),
        .systemLibrary(name: "CDeflate", pkgConfig: "libdeflate", providers: [.brew(["libdeflate"])]),
        // libbz2 from the macOS SDK (no pkg-config, no Homebrew): NEXRAD Level II records are bzip2 streams.
        .systemLibrary(name: "CBZip2"),

        // The shared data model and beam geometry. Stable contract between all other targets.
        .target(name: "RadarModel", swiftSettings: [.swiftLanguageMode(.v6)]),
        // ODIM and NEXRAD Level II readers and derived products. No UI, no GPU. Re-exports RadarModel.
        .target(
            name: "RadarCore",
            dependencies: ["RadarModel", "CHDF5", "CDeflate", "CBZip2"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Data sources (FMI S3, MeteoGate, DMI, DWD, local), download cache, live feeds, virtual-volume
        // assembly, basemap data. Reads and merges downloaded files with RadarCore's ODIM reader.
        .target(
            name: "RadarData",
            dependencies: ["RadarModel", "RadarCore"],
            resources: [.copy("Resources")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Metal renderer. SwiftPM compiles Shaders/*.metal into default.metallib in the resource bundle.
        .target(
            name: "RadarRender",
            dependencies: ["RadarModel"],
            resources: [.process("Shaders")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // MCP (M7): Model Context Protocol server core (JSON-RPC framing, sessions, tool registry, schemas,
        // output-path policy, Unix-socket transport). No dependencies; the tools themselves live in RadarView/MCP.
        .target(name: "RadarMCP", swiftSettings: [.swiftLanguageMode(.v6)]),
        // AppKit application. MainActor by default; loading and decoding run in detached tasks.
        .executableTarget(
            name: "RadarView",
            dependencies: ["RadarModel", "RadarCore", "RadarData", "RadarRender", "RadarMCP"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "basemap-tool",
            dependencies: [],
            path: "Tools/basemap-tool",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        .testTarget(name: "RadarModelTests", dependencies: ["RadarModel"]),
        .testTarget(name: "RadarCoreTests", dependencies: ["RadarCore"]),
        .testTarget(name: "RadarDataTests", dependencies: ["RadarData"]),
        .testTarget(name: "RadarRenderTests", dependencies: ["RadarRender", "RadarModel"]),
        .testTarget(name: "RadarMCPTests", dependencies: ["RadarMCP"]),
        // The app's own logic (analysis scheduling and grading, settings), by `@testable import` of the executable.
        .testTarget(
            name: "RadarViewTests",
            dependencies: ["RadarView"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(MainActor.self)]
        ),
    ]
)
