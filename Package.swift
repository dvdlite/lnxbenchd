// swift-tools-version: 6.0
import PackageDescription

/// tree-sitter grammars for code colors (D-008), fetched by
/// `scripts/grammars.py` (`make grammars`) into Sources/Grammars/, which
/// isn't in git. Name, then the folders holding each language's parser.
let grammars: [(name: String, sources: [String], exclude: [String])] = [
    ("bash", ["src"], []), ("c", ["src"], []), ("css", ["src"], []), ("dockerfile", ["src"], []),
    ("go", ["src"], []), ("gomod", ["src"], []), ("html", ["src"], []), ("javascript", ["src"], []),
    ("json", ["src"], []), ("markdown", ["tree-sitter-markdown/src"], []), ("python", ["src"], []),
    ("rust", ["src"], []), ("sql", ["src"], []), ("swift", ["src"], []), ("toml", ["src"], []),
    ("typescript", ["typescript/src", "tsx/src"], []),
    // Included by the scanner, not built on its own.
    ("yaml", ["src"], ["src/schema.core.c"]),
]

let package = Package(
    name: "lnxbenchd",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "lnxbenchd", targets: ["lnxbenchd"]),
        .library(name: "BenchCore", targets: ["BenchCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.17.2"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.8.1"),
        .package(url: "https://github.com/dduan/TOMLDecoder.git", from: "0.4.5"),
        // Already pulled in by Hummingbird; named so lnxbenchd can import them.
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        .package(url: "https://github.com/hummingbird-project/swift-websocket.git", from: "1.0.0"),
        .package(url: "https://github.com/fwcd/swift-qrcode-generator.git", from: "2.0.2"),
        // Parsing code for its colors, as upstream's Mac app does.
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter", from: "0.25.0"),
    ],
    targets: [
        // Copied from upstream Workbench's BenchKit; see Sources/BenchCore/UPSTREAM.md.
        .target(
            name: "BenchCore",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")],
            exclude: ["UPSTREAM.md"]
        ),
        // Code colors: tree-sitter with the grammars below. See D-008.
        .target(
            name: "BenchSyntax",
            dependencies: [
                "BenchCore",
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            ] + grammars.map { .target(name: "Grammar_\($0.name)") }
        ),
        // lnxbenchd's own code: the server, devices and config, without the CLI.
        .target(
            name: "BenchServer",
            dependencies: [
                "BenchCore",
                "BenchSyntax",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "TOMLDecoder", package: "TOMLDecoder"),
                .product(name: "QRCodeGenerator", package: "swift-qrcode-generator"),
            ],
            exclude: ["Upstream/UPSTREAM.md"]
        ),
        .executableTarget(
            name: "lnxbenchd",
            dependencies: [
                "BenchServer",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "BenchCoreTests",
            dependencies: [
                "BenchCore",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            // Read from the source folder at test time (Golden.swift).
            exclude: ["Fixtures", "Goldens", "UPSTREAM.md"]
        ),
        .testTarget(
            name: "BenchServerTests",
            dependencies: [
                "BenchServer",
                "BenchCore",
                "BenchSyntax",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "HummingbirdWSTesting", package: "hummingbird-websocket"),
                .product(name: "WSClient", package: "swift-websocket"),
                .product(name: "QRCodeGenerator", package: "swift-qrcode-generator"),
                .product(name: "NIOCore", package: "swift-nio"),
            ],
            // Read from the source folder at test time.
            exclude: ["Goldens", "fake-claude.py"]
        ),
    ]
        + grammars.map { grammar in
            .target(
                name: "Grammar_\(grammar.name)",
                path: "Sources/Grammars/\(grammar.name)",
                exclude: grammar.exclude,
                sources: grammar.sources,
                publicHeadersPath: "include",
                cSettings: grammar.sources.map { .headerSearchPath($0) }
            )
        }
)
