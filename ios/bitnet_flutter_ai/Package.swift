// swift-tools-version: 5.9
// Swift Package Manager manifest for the bitnet_flutter_ai iOS plugin.
//
// This mirrors ios/bitnet_flutter_ai.podspec so the plugin builds under BOTH
// toolchains: CocoaPods (legacy) and Swift Package Manager (Flutter's newer
// default). Both consume the SAME sources under Sources/ and the SAME two
// xcframeworks under Frameworks/ — see the podspec for the full rationale on why
// there are two separate backends. Everything has to be inside this folder:
// Flutter reaches it through a symlink, so "../" leads somewhere else.
import PackageDescription

let package = Package(
    name: "bitnet_flutter_ai",
    platforms: [
        .iOS("14.0"),
    ],
    products: [
        .library(name: "bitnet-flutter-ai", targets: ["bitnet_flutter_ai"]),
    ],
    dependencies: [
        // Flutter generates this sibling package (symlinking the Flutter.xcframework
        // as a binary target) at build time, relative to this Package.swift. It
        // provides the `Flutter` module that BitnetFlutterAiPlugin.swift imports.
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
    ],
    targets: [
        // The plugin's registrant (Swift).
        .target(
            name: "bitnet_flutter_ai",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "bitnet_force_link",
                "prism_bridge",
            ]
        ),

        // Keeps the bn_* functions of the static bitnet_bridge archive in the
        // app: Dart looks them up at run time (dlsym), so nothing refers to
        // them at link time, and the linker would leave them out. This target
        // takes their addresses in a __attribute__((used)) array. No
        // -force_load or -ObjC is needed. It is a target of its own because
        // Swift Package Manager does not allow Swift and Objective-C in one.
        .target(
            name: "bitnet_force_link",
            dependencies: ["bitnet_bridge"],
            linkerSettings: [
                // The C++ standard library, for the bridge. Accelerate/BLAS is
                // intentionally NOT linked (CPU-only build; ggml's BLAS
                // backend mishandles the I2_S quant layout).
                .linkedLibrary("c++"),
            ]
        ),

        // STATIC archive (libbitnet_bridge.a) merging bitnet.cpp's llama/ggml.
        // Linked into the app; bn_* retained by the target above and
        // resolved at runtime via DynamicLibrary.process().
        .binaryTarget(
            name: "bitnet_bridge",
            path: "Frameworks/bitnet_bridge.xcframework"
        ),

        // Self-contained DYNAMIC framework (PrismML fork linked static inside)
        // exporting only the bn_* functions. Kept SEPARATE from bitnet because both
        // export the same bn_* names with incompatible ggml copies; Dart opens
        // it by path (DynamicLibrary.open('prism_bridge.framework/prism_bridge')).
        .binaryTarget(
            name: "prism_bridge",
            path: "Frameworks/prism_bridge.xcframework"
        ),
    ]
)
