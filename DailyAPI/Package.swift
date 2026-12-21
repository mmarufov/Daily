// swift-tools-version: 6.0
import PackageDescription

/// The typed client for the three Daily endpoints that have a schema.
///
/// This is a package rather than a folder inside the app target for three
/// reasons. The generator's build plugin lives here on its standard path
/// instead of being wired into `project.pbxproj`. `openapi.json` is a plugin
/// input, so it never reaches Copy Bundle Resources and never ships to a
/// reader. And the tests run under `swift test` in seconds with no simulator.
///
/// Generated code is not committed. The plugin regenerates it on every build,
/// which is what turns a backend schema change into a compile error here
/// rather than a decode failure in front of a reader.
let package = Package(
    name: "DailyAPI",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DailyAPI", targets: ["DailyAPI"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", from: "1.13.1"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", from: "1.12.1"),
        .package(url: "https://github.com/apple/swift-openapi-urlsession", from: "1.3.1"),
        // Direct rather than transitive: `BearerAuthMiddleware` imports it, and a
        // module you import has to be a declared dependency or the dynamic product
        // fails to link when Xcode builds this for a test host.
        .package(url: "https://github.com/apple/swift-http-types", from: "1.8.0"),
    ],
    targets: [
        .target(
            name: "DailyAPI",
            dependencies: [
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            plugins: [
                .plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")
            ]
        ),
        .testTarget(
            name: "DailyAPITests",
            dependencies: [
                "DailyAPI",
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ]
        ),
    ]
)
