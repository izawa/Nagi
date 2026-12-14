// swift-tools-version: 6.4
// The Nagi app and the effect registration list (SPEC 3.2). The .app is assembled by scripts/build-app.sh.
import PackageDescription

let package = Package(
    name: "NagiApp",
    defaultLocalization: "ja",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "Nagi", targets: ["Nagi"]),
        // The updater (DECISIONS D42): an XPC service, put in Contents/XPCServices by scripts/build-app.sh.
        .executable(name: "NagiUpdater", targets: ["NagiUpdater"]),
        .library(name: "EffectCatalog", targets: ["EffectCatalog"]),
    ],
    // Moss is out of the release until its redesign; `--traits WithMoss` builds it in.
    traits: [.trait(name: "WithMoss")],
    dependencies: [
        .package(path: "../Packages/AppUpdate"),
        .package(path: "../Packages/NagiKit"),
        .package(path: "../Packages/NagiCore"),
        .package(path: "../Packages/Effects/KomorebiEffect"),
        .package(path: "../Packages/Effects/RainEffect"),
        .package(path: "../Packages/Effects/MossEffect"),
        .package(path: "../Packages/Effects/CausticsEffect"),
        .package(path: "../Packages/Effects/FirefliesEffect"),
        .package(path: "../Packages/Effects/GemsEffect"),
        .package(path: "../Packages/Effects/RipplesEffect"),
        .package(path: "../Packages/Effects/DebugEffects"),
    ],
    targets: [
        // Adding an effect: one package, plus one line in EffectCatalog (SPEC 3.2).
        .target(name: "EffectCatalog", dependencies: [
            "NagiKit", "KomorebiEffect", "RainEffect", "CausticsEffect", "FirefliesEffect", "GemsEffect", "RipplesEffect",
            .product(name: "MossEffect", package: "MossEffect", condition: .when(traits: ["WithMoss"])),
        ]),
        .executableTarget(
            name: "Nagi",
            dependencies: ["NagiKit", "NagiCore", "EffectCatalog", "DebugEffects", "AppUpdate", "UpdaterProtocol"],
            resources: [.process("Resources")]
        ),
        .target(name: "UpdaterProtocol", dependencies: ["AppUpdate"]),
        .executableTarget(name: "NagiUpdater", dependencies: ["AppUpdate", "UpdaterProtocol"]),
        .testTarget(name: "NagiTests", dependencies: ["Nagi", "NagiKit", "EffectCatalog"]),
    ]
)
