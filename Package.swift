// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The app's bundle identifier, fixed when the code is compiled. The app, the
// root helper and `mpm` all take it from here (`AppIdentity`). Someone building
// their own version sets MACPERF_BUNDLE_ID, normally through
// `Scripts/run.sh --bundle-id`; releases never do. It ends up in code signing
// requirements, so only plain reverse-DNS characters are accepted.
var identitySettings: [CSetting] = []
if let bundleID = Context.environment["MACPERF_BUNDLE_ID"], !bundleID.isEmpty {
    let plain = #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#
    guard bundleID.range(of: plain, options: .regularExpression) != nil,
        !bundleID.contains("\n")
    else {
        fatalError("MACPERF_BUNDLE_ID must look like com.example.macperfmonitor")
    }
    identitySettings = [.define("MACPERF_BUNDLE_ID", to: "\"\(bundleID)\"")]
}

let package = Package(
    name: "MacPerfMonitor",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MacPerfMonitorCore", targets: ["MacPerfMonitorCore"]),
        .executable(name: "macperfmonitor-cli", targets: ["macperfmonitor-cli"]),
        .executable(name: "MacPerfMonitor", targets: ["MacPerfMonitor"]),
        .executable(name: "MacPerfMonitorHelper", targets: ["MacPerfMonitorHelper"]),
        .executable(name: "mpm", targets: ["mpm"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        // Thin C shim exposing libproc / mach / sysctl headers and a couple of
        // helpers (Rosetta detection, rusage_info_v6) that are awkward from Swift.
        .target(
            name: "CMacPerfMonitor",
            cSettings: identitySettings
        ),

        // The whole data layer: system readers, models, sampling, persistence,
        // analysis. Builds and runs with no SwiftUI dependency so it is testable
        // headlessly and reusable across the app, menubar, and CLI harness.
        .target(
            name: "MacPerfMonitorCore",
            dependencies: [
                "CMacPerfMonitor",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // M0 data-layer spike + headless diagnostics. Links MacPerfMonitorCore.
        .executableTarget(
            name: "macperfmonitor-cli",
            dependencies: [
                "MacPerfMonitorCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // Shared XPC contract between the app and the privileged helper: the
        // @objc service protocol, the server-side service, the listener
        // delegate, and the client connection. Foundation + MacPerfMonitorCore only,
        // so it carries no SwiftUI and can be tested in process.
        .target(
            name: "MacPerfMonitorIPC",
            dependencies: ["MacPerfMonitorCore", "CMacPerfMonitor"]
        ),

        // The privileged root LaunchDaemon. A thin XPC listener over MacPerfMonitorIPC
        // that reads process data as root for the app. Registered via
        // SMAppService and bundled under Contents/MacOS by Scripts/bundle.sh.
        .executableTarget(
            name: "MacPerfMonitorHelper",
            dependencies: ["MacPerfMonitorIPC", "MacPerfMonitorCore"]
        ),

        // Remote monitoring: keys, pairing, the encrypted connection between two
        // Macs, and the local channel `mpm share` uses. Only the app and `mpm`
        // link it. The privileged helper must never depend on it, so nothing
        // that arrives over the network can reach code that runs as root
        // (Scripts/bundle.sh checks the built helper).
        .target(
            name: "MacPerfMonitorRemote",
            dependencies: ["MacPerfMonitorCore"]
        ),

        // `mpm`: read-only command-line access to the recorded history for AI
        // agents (Claude Code, Codex), and their MCP server (`mpm mcp`). Bundled
        // in Contents/MacOS by Scripts/bundle.sh. Never writes to the database.
        .executableTarget(
            name: "mpm",
            dependencies: ["MacPerfMonitorCore", "MacPerfMonitorIPC", "MacPerfMonitorRemote"]
        ),

        // The SwiftUI app: menubar, windows, views, view models. Built from the
        // command line via SPM and wrapped into a .app bundle by Scripts/bundle.sh.
        // Uses @main in App/MacPerfMonitorApp.swift (there must be no main.swift here).
        .executableTarget(
            name: "MacPerfMonitor",
            dependencies: [
                "MacPerfMonitorCore",
                "MacPerfMonitorIPC",
                "MacPerfMonitorRemote",
                "Sparkle",
            ]
            // No `resources:` for localization. The String Catalog lives at
            // Localizations/Localizable.xcstrings, outside any target, because
            // SwiftPM's native build system copies an .xcstrings verbatim
            // instead of compiling it, and Foundation cannot read a catalog at
            // runtime. Scripts/bundle.sh compiles it into the .app with
            // xcstringstool, which is where the shipped app reads it from.
        ),

        // In-app auto-update for the directly-distributed (non-App-Store) build.
        // Sparkle handles EdDSA-signed appcast updates, the privileged install to
        // /Applications, the atomic swap, and the relaunch. Vendored as a local
        // binary target (ThirdParty/Sparkle.xcframework) rather than a remote SPM
        // dependency so clean builds never depend on a network artifact download.
        // Update by replacing the xcframework + Scripts/sparkle-tools from the
        // matching Sparkle-for-Swift-Package-Manager release.
        .binaryTarget(
            name: "Sparkle",
            path: "ThirdParty/Sparkle.xcframework"
        ),
        .testTarget(
            name: "MacPerfMonitorCoreTests",
            dependencies: [
                "MacPerfMonitorCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        .testTarget(
            name: "MacPerfMonitorIPCTests",
            dependencies: ["MacPerfMonitorIPC", "MacPerfMonitorCore"]
        ),
        .testTarget(
            name: "MacPerfMonitorRemoteTests",
            dependencies: ["MacPerfMonitorRemote", "MacPerfMonitorCore"]
        ),
        .testTarget(
            name: "MacPerfMonitorTests",
            dependencies: ["MacPerfMonitor", "MacPerfMonitorCore", "MacPerfMonitorRemote"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
