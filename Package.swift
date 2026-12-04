// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "LL-Parsing",
    platforms: [.macOS(.v11), .iOS(.v14)],
    products: [
        .library(name: "LL-Parsing", targets: ["LL-Parsing"]),
        .executable(name: "ll-parse", targets: ["ll-parse"]),
        .executable(name: "ll-microbenchmark", targets: ["ll-microbenchmark"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.6.2"),
        .package(url: "https://github.com/JohnSundell/ShellOut.git", from: "2.0.0"),
        .package(url: "https://github.com/hakkabon/Grammar.git", .upToNextMinor(from: "0.9.1")),
        .package(url: "https://github.com/hakkabon/Lexer.git", .upToNextMinor(from: "0.12.2")),
        .package(url: "https://github.com/hakkabon/GrammarDiagram.git", .upToNextMinor(from: "0.1.0")),
        .package(url: "https://github.com/hakkabon/TerminalColors.git", .upToNextMinor(from: "0.1.0")),
        .package(url: "https://github.com/hakkabon/Parser.git", .upToNextMinor(from: "0.12.1")),
        .package(url: "https://github.com/hakkabon/Incremental-Parsing.git", .upToNextMinor(from: "0.33.0")),
    ],
    targets: [
        .target(
            name: "LL-Parsing",
            dependencies: [
                .product(name: "Grammar", package: "Grammar"),
                .product(name: "Lexer", package: "Lexer"),
                .product(name: "GrammarDiagram", package: "GrammarDiagram"),
                .product(name: "TerminalColors", package: "TerminalColors"),
                .product(name: "Parser", package: "Parser"),
            ],
            path: "Sources/LL-Parsing"
        ),
        .testTarget(
            name: "LL-ParsingTests",
            dependencies: [
                "LL-Parsing",
                .product(name: "Grammar", package: "Grammar"),
                .product(name: "Lexer", package: "Lexer"),
                .product(name: "Parser", package: "Parser"),
                .product(name: "IncrementalParsing", package: "Incremental-Parsing"),
            ]
        ),
        // Move executable target to its destination when library confirmed working.
        .executableTarget(
            name: "ll-microbenchmark",
            dependencies: [
                "LL-Parsing",
                .product(name: "Parser", package: "Parser"),
            ]
        ),
        .executableTarget(
            name: "ll-parse",
            dependencies: [
                "LL-Parsing",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "ShellOut", package: "shellout"),
                .product(name: "Grammar", package: "Grammar"),
                .product(name: "GrammarDiagram", package: "GrammarDiagram"),
                .product(name: "Parser", package: "Parser"),
            ],
            path: "Sources/parse"
        ),
    ]
)
