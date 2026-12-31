import ProjectDescription

// The Live Activity / widget appex (Live Activity, RecentGamesWidget, Resume Last Game control)
// ships on iOS and Catalyst. Only iOS includes the Live Activity.
// It used to be OFF because the original pbxproj never embedded it and the appex could not build
// standalone (GameActivityAttributes lives in GameActivity.swift, which the original excluded);
// that file is now a source of the appex, its bundle id follows the per-configuration
// `<app id>.Live-Activity` pattern like the other extensions, and signing is Automatic like theirs
// (`-allowProvisioningUpdates` registers the App ID and App Group on first archive).
let APP_EMBEDS_APPEX = true

// MARK: - Project-level base settings
//
// These flags live in the COMMON XCBuildConfiguration block of the original
// hand-maintained pbxproj — NOT in any xcconfig. They MUST be carried explicitly
// or the C++/ObjC++ bridge files (which #include Dolphin core headers) won't
// compile. Verified against `xcodebuild -showBuildSettings` of the original
// "Release (AppStore)" config: c++20 + libc++.
let projectBase: SettingsDictionary = [
    "CLANG_CXX_LANGUAGE_STANDARD": "c++23",  // 2603: Dolphin headers use std::to_underlying / C++23 string_view,
    "CLANG_CXX_LIBRARY": "libc++",
    // 2603: JitInterface.h now includes MachineContext.h, whose arch guards need the CMake-side
    // architecture macros; the app's ObjC++ bridges include Dolphin headers without CMake.
    "GCC_PREPROCESSOR_DEFINITIONS": "$(inherited) _M_ARM_64=1 _ARCH_64=1",
    "ENABLE_BITCODE": "NO",
    "EXCLUDED_ARCHS": "i386 armv7 x86_64",
    "GCC_C_LANGUAGE_STANDARD": "gnu11",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "CLANG_ENABLE_OBJC_WEAK": "YES",
    "MTL_FAST_MATH": "NO",
]

// MARK: - Configurations
//
// Per the plan: PRODUCT_BUNDLE_IDENTIFIER and CODE_SIGN_ENTITLEMENTS must be set
// per-Configuration here (target-config level), not via Target.bundleId/entitlements,
// because Tuist's single-valued target params emit a target-level setting that
// outranks the [config=...] conditionals in BundleIdentifier.xcconfig.
let dfEnt = "DolphiniOS/DolphiniOS.entitlements"
let appStoreEnt = "DolphiniOS/iCube AppStore.entitlements"
// The App Store entitlements plus the two hardened-runtime JIT keys. Mac only: the iOS
// store binary keeps the file above. Dolphin dual-maps its JIT region on macOS 26
// (LuckNoTXM), which needs allow-unsigned-executable-memory; allow-jit alone is killed
// on the first call into the region (iFly measured this, 2026-11-15).
let appStoreCatalystEnt = "DolphiniOS/iCube AppStore-macCatalyst.entitlements"

func appCfg(_ name: String, debug: Bool, bundleId: String, entitlements: String) -> Configuration {
    let xc: Path = "Project/Config/Presets/\(name).xcconfig"
    var settings: SettingsDictionary = [
        "PRODUCT_BUNDLE_IDENTIFIER": .string(bundleId),
        "CODE_SIGN_ENTITLEMENTS": .string(entitlements),
    ]
    if entitlements == appStoreEnt {
        settings["CODE_SIGN_ENTITLEMENTS[sdk=macosx*]"] = .string(appStoreCatalystEnt)
    }
    return debug
        ? .debug(name: .configuration(name), settings: settings, xcconfig: xc)
        : .release(name: .configuration(name), settings: settings, xcconfig: xc)
}

struct AppConfig {
    let name: String
    let debug: Bool
    let bundleId: String
    let entitlements: String
}

let configTable: [AppConfig] = [
    AppConfig(name: "Debug (Non-Jailbroken)",         debug: true,  bundleId: "com.joemattiello.iCube-debug",            entitlements: dfEnt),
    AppConfig(name: "Debug (Jailbroken)",             debug: true,  bundleId: "com.joemattiello.iCube-debug-jb",         entitlements: dfEnt),
    AppConfig(name: "Debug (AppStore)",               debug: true,  bundleId: "com.joemattiello.iCube",                  entitlements: appStoreEnt),
    AppConfig(name: "Release (Non-Jailbroken)",       debug: false, bundleId: "com.joemattiello.iCube",                  entitlements: dfEnt),
    AppConfig(name: "Release (Beta, Non-Jailbroken)", debug: false, bundleId: "com.joemattiello.iCube-njb-patreon-beta", entitlements: dfEnt),
    AppConfig(name: "Release (Jailbroken)",           debug: false, bundleId: "com.joemattiello.iCube-jb",               entitlements: dfEnt),
    AppConfig(name: "Release (TrollStore)",           debug: false, bundleId: "com.joemattiello.iCube-ts",               entitlements: dfEnt),
    AppConfig(name: "Release (AppStore)",             debug: false, bundleId: "com.joemattiello.iCube",                  entitlements: appStoreEnt),
    AppConfig(name: "Release (Beta, Jailbroken)",     debug: false, bundleId: "com.joemattiello.iCube-patreon-beta-jb",  entitlements: dfEnt),
    AppConfig(name: "Release (Beta, TrollStore)",     debug: false, bundleId: "com.joemattiello.iCube-ts-patreon-beta", entitlements: dfEnt),
]

let appConfigs: [Configuration] = configTable.map {
    appCfg($0.name, debug: $0.debug, bundleId: $0.bundleId, entitlements: $0.entitlements)
}

/// Extension bundle ids are `<app id>.<suffix>` so each of the 8 app ids gets its own
/// extension id (App Store validation requires the prefix match).
func extensionConfigs(suffix: String) -> [Configuration] {
    configTable.map { cfg in
        let settings: SettingsDictionary = ["PRODUCT_BUNDLE_IDENTIFIER": .string("\(cfg.bundleId).\(suffix)")]
        return cfg.debug
            ? .debug(name: .configuration(cfg.name), settings: settings)
            : .release(name: .configuration(cfg.name), settings: settings)
    }
}

// Project-level configs: reuse the same preset xcconfigs (no per-target settings).
// The project needs the full custom config list or Tuist defaults to Debug/Release
// and the target configs won't have a matching project config to inherit from.
func projCfg(_ name: String, debug: Bool) -> Configuration {
    let xc: Path = "Project/Config/Presets/\(name).xcconfig"
    return debug
        ? .debug(name: .configuration(name), settings: [:], xcconfig: xc)
        : .release(name: .configuration(name), settings: [:], xcconfig: xc)
}

let projectConfigs: [Configuration] = [
    projCfg("Debug (Non-Jailbroken)",         debug: true),
    projCfg("Debug (Jailbroken)",             debug: true),
    projCfg("Debug (AppStore)",               debug: true),
    projCfg("Release (Non-Jailbroken)",       debug: false),
    projCfg("Release (Beta, Non-Jailbroken)", debug: false),
    projCfg("Release (Jailbroken)",           debug: false),
    projCfg("Release (TrollStore)",           debug: false),
    projCfg("Release (AppStore)",             debug: false),
    projCfg("Release (Beta, Jailbroken)",     debug: false),
    projCfg("Release (Beta, TrollStore)",     debug: false),
]

// Appex / tests: don't reuse the app's preset xcconfigs (they carry the app's
// bundle-id logic). Plain named configs so scheme config names line up.
func plainCfg(_ name: String, debug: Bool, settings: SettingsDictionary = [:]) -> Configuration {
    debug ? .debug(name: .configuration(name), settings: settings)
          : .release(name: .configuration(name), settings: settings)
}

// Same 10 config names/debug-ness as the project, no preset xcconfig.
let secondaryConfigs: [Configuration] = [
    plainCfg("Debug (Non-Jailbroken)",         debug: true),
    plainCfg("Debug (Jailbroken)",             debug: true),
    plainCfg("Debug (AppStore)",               debug: true),
    plainCfg("Release (Non-Jailbroken)",       debug: false),
    plainCfg("Release (Beta, Non-Jailbroken)", debug: false),
    plainCfg("Release (Jailbroken)",           debug: false),
    plainCfg("Release (TrollStore)",           debug: false),
    plainCfg("Release (AppStore)",             debug: false),
    plainCfg("Release (Beta, Jailbroken)",     debug: false),
    plainCfg("Release (Beta, TrollStore)",     debug: false),
]

// MARK: - Scripts (pre-compile; core build MUST precede Sources)

let preScripts: [TargetScript] = [
    // Guards against ButtonType.h (C++ source of truth) and TCButtonType.swift (Swift mirror)
    // drifting numerically apart -- see the script's header comment for the history (audit
    // defect #17, commit b32af2a26e). Runs first and fails fast, before the ~6 minute core
    // build, on a plain system python3 (no venv dependency).
    .pre(
        script: #"""
        python3 "$SRCROOT/Project/Scripts/check_button_types.py" || { echo "error: ButtonType.h (C++) and TCButtonType.swift (Swift) have drifted -- see the drift linter output above"; exit 1; }
        """#,
        name: "Check Button Type Drift",
        inputPaths: [
            "$(SRCROOT)/../../Core/InputCommon/ControllerInterface/iOS/ButtonType.h",
            "$(SRCROOT)/DolphiniOS/UI/Emulation/TouchController/TCButtonType.swift",
        ],
        basedOnDependencyAnalysis: false
    ),
    .pre(
        path: "Project/Scripts/SetUpPython.sh",
        name: "Setup Python",
        basedOnDependencyAnalysis: false
    ),
    .pre(
        script: """
        set -euo pipefail
        SCRIPT="$PROJECT_DIR/../../../BuildiOSXCFramework.py"
        slice=""
        case "${PLATFORM_NAME}" in
          iphoneos)          platform="OS64";           slice="PVlibDolphin-ios" ;;
          iphonesimulator)   platform="SIMULATORARM64"; slice="PVlibDolphin-ios-sim" ;;
          appletvos)         platform="TVOS";           slice="PVlibDolphin-tvos" ;;
          appletvsimulator)  platform="SIMULATOR_TVOS"; slice="PVlibDolphin-tvos-sim" ;;
          macosx)
            if [[ "${SUPPORTS_MACCATALYST:-}" == "YES" || "${EFFECTIVE_PLATFORM_NAME:-}" == "-maccatalyst" ]]; then
              platform="MAC_CATALYST"; slice="PVlibDolphin-maccatalyst"
            else
              echo "Error: macOS (non-Catalyst) is not supported by this script."; exit 1
            fi ;;
          *) echo "Error: Unsupported PLATFORM_NAME: ${PLATFORM_NAME}"; exit 1 ;;
        esac
        # CI jobs that build every slice up front (build.yml, testflight.yml, release.yml) set
        # DOL_SKIP_CORE_BUILD=1: rebuilding here repeated the configure and the core's link once per
        # archive. The fresh slice below is still synced into the build products.
        prebuilt="$PROJECT_DIR/../../../build/xcframework/${slice}.framework"
        # The "iCube (UI)" scheme asks for the same skip through a marker file its build pre-action
        # writes (a scheme cannot pass an environment variable to a build phase). See `coreSkipMarker`.
        skip_core="${DOL_SKIP_CORE_BUILD:-}"
        if [[ -f "$PROJECT_DIR/Derived/.skip-core-build" ]]; then skip_core="1"; fi
        if [[ "${skip_core}" == "1" && -n "${slice}" && -d "${prebuilt}" ]]; then
          echo "Skipping the core build: using the prebuilt ${slice}.framework"
          # Never silently: say so when the core's sources are newer than the slice being linked.
          # Two minutes of slack, because a fresh checkout stamps every file within the same moment.
          slice_time=$(( $(/usr/bin/stat -f %m "${prebuilt}/${slice}") + 120 ))
          newer=$(/usr/bin/find "$PROJECT_DIR/../../Core" \\( -name '*.cpp' -o -name '*.h' -o -name '*.mm' \\) \
            -newermt "$(/bin/date -r "${slice_time}" '+%Y-%m-%d %H:%M:%S')" -print -quit)
          if [[ -n "${newer}" ]]; then
            echo "warning: Source/Core changed after ${slice}.framework was built (Source/Core/${newer##*/Core/}); this build links the older core. Build the iCube (NJB) scheme, or run BuildiOSXCFramework.py -p ${platform}, to refresh it."
          fi
        else
          echo "Building PVlibDolphin for platform: ${platform} (CONFIGURATION=${CONFIGURATION})"
          /usr/bin/python3 "${SCRIPT}" -p "${platform}" -v
        fi
        # Xcode's ProcessXCFramework step copies the slice into BUILT_PRODUCTS_DIR BEFORE this phase
        # has rebuilt it, so the first app build after any core change would link and embed the
        # PREVIOUS core (undefined new symbols at best, a silently stale engine at worst). Put the
        # slice that was just built where the linker and the embed step will look for it.
        fresh="$PROJECT_DIR/../../../build/xcframework/${slice}.framework"
        if [[ -n "${slice}" && -d "${fresh}" && -n "${BUILT_PRODUCTS_DIR:-}" ]]; then
          mkdir -p "${BUILT_PRODUCTS_DIR}/${slice}.framework"
          /usr/bin/rsync -a --delete "${fresh}/" "${BUILT_PRODUCTS_DIR}/${slice}.framework/"
          echo "Synced fresh ${slice}.framework into ${BUILT_PRODUCTS_DIR}"
        fi
        """,
        name: "Build Dolphin Core",
        outputPaths: [
            "$(SRCROOT)/../../../build/xcframework/PVlibDolphin-ios-sim.framework",
            "$(SRCROOT)/../../../build/xcframework/PVlibDolphin-ios.framework",
            "$(SRCROOT)/../../../build/xcframework/PVlibDolphin-tvos.framework",
            "$(SRCROOT)/../../../build/xcframework/PVlibDolphin-tvos-sim.framework",
        ],
        basedOnDependencyAnalysis: false
    ),
    .pre(
        path: "Project/Scripts/UpdateStoryboardStrings.sh",
        name: "Update Storyboard Strings",
        basedOnDependencyAnalysis: false
    ),
    .pre(
        path: "Project/Scripts/UpdateCoreStrings.sh",
        name: "Update Core Strings",
        inputPaths: ["$(PROJECT_DIR)/../../../Languages/po/en.po"],
        outputPaths: ["$(DERIVED_FILE_DIR)/UpdateCoreStrings_dummy.txt"]
    ),
    .pre(
        path: "Project/Scripts/TransferCoreStringsToStoryboard.sh",
        name: "Transfer Core Strings to Storyboard Strings",
        basedOnDependencyAnalysis: false
    ),
    // Download (once; cached by sha256 in ~/Library/Caches/PVLookupDatabases) and verify the
    // PVLookup databases pinned in databases.lock.json, before the resources phase copies
    // Common/Resources/LookupDatabases into the app.
    .pre(
        script: """
        /bin/bash "${SRCROOT}/Scripts/fetch-lookup-databases.sh" "${SRCROOT}/databases.lock.json" "${SRCROOT}/Common/Resources/LookupDatabases"
        """,
        name: "Fetch Lookup Databases",
        basedOnDependencyAnalysis: false
    ),
]

// MARK: - Sentry dSYM upload (post-compile)
//
// Replicates the "Upload Debug Symbols to Sentry" run-script phase the Sentry installer added to
// the gitignored iCube.xcodeproj. sentry-cli auto-discovers the gitignored Source/iOS/App/.sentryclirc
// (which holds the auth token) from the working dir at build time — the token never lives here.
// SENTRY_ORG/SENTRY_PROJECT are inline as the installer wrote them. The `if which sentry-cli` guard
// makes it a no-op (warning only) when sentry-cli isn't installed or upload fails, so it never
// breaks a build (e.g. CI without sentry-cli or network).
let uploadDsymScript: TargetScript = .post(
    script: """
    # This script is responsible for uploading debug symbols and source context for Sentry.
    if [[ "${CONFIGURATION:-}" == Debug* && "${ICUBE_FAST_DEV:-}" == "1" ]]; then
      echo "note: fast DEV skips symbol upload; archive/release upload remains enabled"
      exit 0
    fi
    if [[ "$(uname -m)" == arm64 ]]; then
      export PATH="/opt/homebrew/bin:$PATH"
    fi

    if which sentry-cli >/dev/null; then
      export SENTRY_ORG=provenance-emu
      export SENTRY_PROJECT=icube
      ERROR=$(sentry-cli debug-files upload --include-sources "$DWARF_DSYM_FOLDER_PATH" 2>&1 >/dev/null)
      if [ ! $? -eq 0 ]; then
        echo "warning: sentry-cli - $ERROR"
      fi
    else
      echo "warning: sentry-cli not installed, download from https://github.com/getsentry/sentry-cli/releases"
    fi
    """,
    name: "Upload Debug Symbols to Sentry",
    inputPaths: [
        "${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}/Contents/Resources/DWARF/${TARGET_NAME}",
    ],
    basedOnDependencyAnalysis: false
)

// Mac only. UIKit quits a Mac Catalyst app that supports a single scene when its window closes.
// Allowing more than one scene is what lets it stay in the menu bar and keep sharing the library
// (MacDesktopController still keeps it to one window). The built Info.plist is edited rather than
// the checked-in one so iOS and tvOS ship exactly the plist they shipped before.
let macOutliveWindowScript: TargetScript = .post(
    script: """
    if [[ "${IS_MACCATALYST:-NO}" != "YES" ]]; then
      exit 0
    fi
    /usr/libexec/PlistBuddy -c "Set :UIApplicationSceneManifest:UIApplicationSupportsMultipleScenes true" "${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"
    """,
    name: "Mac: let the app outlive its window",
    inputPaths: ["$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)"],
    basedOnDependencyAnalysis: false
)

// MARK: - iCube app target

let iCube = Target.target(
    name: "iCube",
    destinations: [.iPhone, .iPad, .appleTv, .macWithiPadDesign, .macCatalyst, .appleVisionWithiPadDesign],
    product: .app,
    bundleId: "com.joemattiello.iCube", // placeholder; real per-config ids set in appConfigs
    deploymentTargets: .multiplatform(iOS: "17.0", tvOS: "17.0"),
    infoPlist: .file(path: "DolphiniOS/Info.plist"),
    sources: [
        // The legacy ObjC/UIKit settings view controllers under Common/UI/Settings/ are the
        // iOS-only settings UI. They use UIKit APIs that are unavailable on tvOS (UISlider,
        // UISwitch, UIStepper, UITableViewStyleInsetGrouped, touch APIs). The live tvOS settings
        // UI is SwiftUI (SettingsRootView.swift / TVRootView). These ObjC sources are not used on
        // tvOS, so exclude the ObjC sources (*.m/*.mm) from the tvOS build and re-add them
        // iOS/Catalyst-only (see the Common globs below). We keep the *.swift and *.h files
        // unconditional: the SwiftUI settings views live under that dir, and the headers must
        // stay on the bridging header path.
        .glob("DolphiniOS/**/*.{swift,h}"),
        .glob("DolphiniOS/**/*.{m,mm}"),
        // NOTE: GameActivity.swift (Common/Swift/Activity) defines GameActivityManager, used by
        // the app (ControllerExtensions, EmulationScreen, PauseMenuView, PauseGestureTracker).
        // In the original pbxproj it is a membershipEXCEPTION on the appex's "Activity" synchronized
        // folder — i.e. EXCLUDED from the appex, kept in the app. So it stays in the app glob.
        .glob("Common/**/*.{swift,h}"),
        .glob("Shared/Snapshot/**/*.swift"),
        // PGOFlush.c (the iCube PGO profile-flush shim) is the only plain C source in the app.
        // The {m,mm} globs below don't match *.c, so include it explicitly. Unconditional: the
        // shim must build on both iOS and tvOS (its weak __llvm_profile_* refs no-op on a
        // non-instrumented shipping core, so this never changes normal-build behavior).
        .glob("Common/**/*.c"),
        .glob(
            "Common/**/*.{m,mm}",
            excluding: ["Common/UI/Settings/**/*.{m,mm}"]
        ),
        .glob(
            "Common/UI/Settings/**/*.{m,mm}",
            compilationCondition: .when([.ios, .catalyst])
        ),
    ],
    resources: [
        "DolphiniOS/Assets.xcassets",
        "Common/Assets.xcassets",
        "Common/DolphinAssets.xcassets",
        // Display face for chrome (design spec §1). Flat in the bundle so UIAppFonts names resolve.
        "Common/Resources/Fonts/*.ttf",
        "Common/Resources/Fonts/OFL.txt",
        // Preserve the original credited skin archive and license notice for offline opt-in.
        .folderReference(path: "Common/Resources/BundledSkins"),
        .folderReference(path: "DolphiniOS/Resources/DefaultSkins"),
        // These are iOS UIKit xibs/storyboards (touch controller, boot notices, JIT-wait) with an
        // iPhone/iPad-only targeted device family — ibtool rejects them for tvOS ("iOS xibs do not
        // support target device type tv"). tvOS uses the SwiftUI UI, not these, so include them on
        // iOS/Catalyst only and keep them out of the tvOS build.
        .glob(pattern: "DolphiniOS/**/*.storyboard", inclusionCondition: .when([.ios, .catalyst])),
        .glob(pattern: "DolphiniOS/**/*.xib", inclusionCondition: .when([.ios, .catalyst])),
        "DolphiniOS/**/*.strings",
        "DolphiniOS/Base.lproj/**",
        "DolphiniOS/en.lproj/**",
        "DolphiniOS/ja.lproj/**",
        // The "Core" strings table (DOLCoreLocalizedString + the L(...) helper). Without it no
        // translation resolves at runtime and ja.lproj is inert.
        "Common/UI/Localization/en.lproj/**",
        "Common/UI/Localization/ja.lproj/**",
        "Project/Assets/DefaultPreferences.plist",
        "Project/Assets/Logger.ini",
        // Required-reason API declarations for the app itself (extensions ship their own).
        "DolphiniOS/PrivacyInfo.xcprivacy",
        "Project/Assets/cacert.pem",
        // GameBanana game id <-> Dolphin game ids for the online mod browser (Tools/mods/gen_mod_game_table.py).
        "Common/Mods/Browser/ModGameTable.json",
        // StikDebug JIT broker script handed off at runtime via the stikdebug:// URL scheme
        // (StikDebugLauncher.swift). Bundled flat so Bundle.main.url(forResource:"icube") resolves.
        "Project/Assets/icube.js",
        .folderReference(path: "../../../Data/Sys"),
        .folderReference(path: "Project/Assets/compiled_shaders"),
        .folderReference(path: "Common/Resources/WikiContent"),
        // Lookup databases, fetched by the "Fetch Lookup Databases" phase (gitignored contents).
        // LookupDatabaseSetup points PVLookup at this folder at launch.
        .folderReference(path: "Common/Resources/LookupDatabases"),
    ],
    entitlements: nil, // per-config via CODE_SIGN_ENTITLEMENTS in appConfigs
    scripts: preScripts + [uploadDsymScript, macOutliveWindowScript],
    dependencies: [
        .xcframework(path: "../../../build/xcframework/PVlibDolphin.xcframework"),
        // Dolphin loads the Vulkan ICD dynamically on iOS. tvOS uses native Metal.
        .package(product: "MoltenVK", type: .runtime, condition: .when([.ios])),
        .package(product: "PVWebServer"),
        // PVContinuity now supplies only the library model types the Emulation Server and RomM
        // paths share (entries, pull progress, the trust store file format). Nearby sharing,
        // pairing and continue run on ContinuityKit 2 (Continuity v2, `_pvcontinuity._tcp`).
        .package(product: "PVContinuity"),
        .package(product: "ContinuityKit"),
        // A nearby Continuity v2 peer as one more PVRemoteLibrary source.
        .package(product: "ContinuityRemoteLibrary"),
        .package(product: "EmulatorContentClient"),
        .package(product: "RomMClient"),
        // One model of a game on a server, a RomM share or a nearby device, and the cover cache
        // every remote library shares.
        .package(product: "PVRemoteLibrary"),
        .package(product: "PVHelp"),
        .package(product: "PVOnboarding"),
        .package(product: "PVOnboardingCore"),
        // Synthesized extended gamepad for pads the system exposes without one.
        .package(product: "GamepadKit"),
        .package(product: "PVSlangRuntime"),
        .package(product: "PVJITLinks"),
        .package(product: "PVLiveContainer"),
        .package(product: "PVLogging"),
        .package(product: "MacDesktopRules"),
        // Streaming IPS/BPS/UPS/PPF/xdelta3 patcher behind the disc patching flow.
        .package(product: "PVInterfaceStyles"),
        .package(product: "PVControllerFocus"),
        .package(product: "PVLoadingViews"),
        .package(product: "PVArchivingFormats"),
        .package(product: "PVPatchEngine"),
        // WS-5 CloudKit sync. PVCloudSync depends on PVSyncRules (the shared
        // "what may leave the device" allow-list, also consumed by WS-4), so
        // both are listed in `packages:` below. If WS-4 lands a PVSyncRules
        // entry too, keep ONE — a duplicate `.local(path:)` fails generation.
        .package(product: "PVSyncRules"),
        .package(product: "PVCloudSync"),
        .package(product: "PVSignedCloudEntitlements"),
        .package(product: "PVLibraryMetadata"),
        .package(product: "PVLibrarySnapshot"),
        .package(product: "PVHashing"),
        // SystemIdentifier for GameCube and Wii, and the metadata/artwork lookup keyed on it
        // (libretrodb by game ID). See databases.lock.json and the "Fetch Lookup Databases" phase.
        .package(product: "PVSystems"),
        .package(product: "PVLookup"),
        .package(product: "Zip"),
        // Shared skin models, catalog, installation and format 2 rendering.
        .package(product: "SkinKitCore", condition: .when([.ios, .catalyst])),
        .package(product: "SkinCatalogKit", condition: .when([.ios, .catalyst])),
        .package(product: "SkinKitManager", condition: .when([.ios, .catalyst])),
        .package(product: "SkinKitUI", condition: .when([.ios, .catalyst])),
        .package(product: "SkinKit2Core", condition: .when([.ios, .catalyst])),
        .package(product: "SkinKit2Render", condition: .when([.ios, .catalyst])),
        // The TV drawn around the game picture and the pause menu's TV switcher (SkinKit docs/bezels.md).
        .package(product: "SkinKitBezels"),
        .package(product: "SkinKitBezelsUI"),
        .package(product: "SkinKitWidgets"),
        // PLzmaSDK, through a local package: see Source/iOS/PLzmaShim/Package.swift.
        .package(product: "PLzmaShim"),
        // RAR and RAR5 extraction: the RAR-reading subset of libarchive, see Source/iOS/RarArchive/Package.swift.
        .package(product: "RarArchive"),
        .package(product: "SWCompression"),
        .package(product: "UICollectionViewLeftAlignedLayout"),
        .package(product: "AltKit"),
        .package(product: "Sentry"),
        .sdk(name: "ReplayKit", type: .framework),
        .sdk(name: "AVFoundation", type: .framework),
        .sdk(name: "UniformTypeIdentifiers", type: .framework),
        .sdk(name: "MetalKit", type: .framework),
        .sdk(name: "GameController", type: .framework),
        // App Intents (LaunchGameIntent etc.) — without an explicit AppIntents.framework
        // dependency, Xcode's appintentsmetadataprocessor skips extraction entirely ("No
        // AppIntents.framework dependency found"), silently leaving Shortcuts/Siri phrases
        // unregistered even though the intents compile fine. Available iOS/tvOS 16+.
        .sdk(name: "AppIntents", type: .framework),
        // CoreMotion is iOS-only: the framework does not exist in the tvOS SDK (ld fails with
        // "framework 'CoreMotion' not found"). All source uses are already #if canImport(CoreMotion)
        // gated, so nothing references it on tvOS — only this link line pulls it in. Gate to
        // iOS/Catalyst to match the MoltenVK pattern above and keep iOS linking unchanged.
        .sdk(name: "CoreMotion", type: .framework, condition: .when([.ios, .catalyst])),
        // WidgetKit for `EcosystemSurfaceRefresher`'s `WidgetCenter.reloadTimelines(ofKind:)` call
        // after every snapshot write. iOS/Catalyst only — RecentGamesWidget doesn't exist on tvOS.
        .sdk(name: "WidgetKit", type: .framework, condition: .when([.ios, .catalyst])),
    ] + (APP_EMBEDS_APPEX ? [
        .target(name: "LiveActivityExtension", condition: .when([.ios, .catalyst])),
        // Embed the widget's binary frameworks in the containing app's Frameworks directory.
        .package(product: "PVWidgets", type: .runtime, condition: .when([.ios, .catalyst])),
    ] : [])
      + [.target(name: "iCubeTopShelf", condition: .when([.tvos]))]
      + [.target(name: "iCubeSpotlight", condition: .when([.catalyst]))]
      + [.target(name: "iCubeThumbnail", condition: .when([.ios, .catalyst]))]
      + [.target(name: "iCubeQuickLookPreview", condition: .when([.ios, .catalyst]))],
    settings: .settings(
        base: projectBase.merging([
            "ARCHS": "arm64",
            "EXCLUDED_ARCHS": "x86_64",
            "ONLY_ACTIVE_ARCH": "NO",
            "CODE_SIGN_STYLE": "Automatic",
            // The Mac default is "Sign to Run Locally", which Xcode refuses for a target whose
            // entitlements need a provisioning profile (iCloud, app group): the Mac archive failed on it.
            "CODE_SIGN_IDENTITY[sdk=macosx*]": "Apple Development",
            "ENABLE_HARDENED_RUNTIME": "YES",
            "ENABLE_STRICT_OBJC_MSGSEND": "NO",
            "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
            "GENERATE_INFOPLIST_FILE": "YES",
            "INFOPLIST_FILE": "DolphiniOS/Info.plist",
            "INFOPLIST_FILE[sdk=appletv*]": "DolphiniOS/Info-TV.plist",
            "INFOPLIST_KEY_GCSupportsControllerUserInteraction": "YES",
            "INFOPLIST_KEY_GCSupportsGameMode": "YES",
            // Xcode warns that Game Mode eligibility will require this key; GCSupportsGameMode is the older name.
            "INFOPLIST_KEY_LSSupportsGameMode": "YES",
            "INFOPLIST_KEY_LSApplicationCategoryType": "public.app-category.entertainment",
            "INFOPLIST_KEY_LSSupportsOpeningDocumentsInPlace": "YES",
            "INFOPLIST_KEY_NSLocalNetworkUsageDescription": "iCube uses your local network to discover DSU controllers, to share your library with nearby devices, and to hand a game off to another device. Transfers between devices are not encrypted.",
            "INFOPLIST_KEY_NSPhotoLibraryAddUsageDescription": "Used to save gameplay clips you record with Instant Replay.",
            "INFOPLIST_KEY_NSSupportsLiveActivities": "YES",
            "INFOPLIST_KEY_NSSupportsLiveActivitiesFrequentUpdates": "YES",
            "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents": "YES",
            "INFOPLIST_KEY_UILaunchStoryboardName": "LaunchScreen",
            // Main.storyboard deleted (dead — AppDelegate sets config.storyboard = nil and roots
            // SwiftUI via UIHostingController). Empty on all platforms; tvOS already shipped empty.
            "INFOPLIST_KEY_UIMainStoryboardFile": "",
            "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad": "UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight",
            "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone": "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight",
            "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
            // The bridging header imports basename-only headers (AudioSessionManager.h etc.)
            // scattered across Common/ and DolphiniOS/ subdirs. The original pbxproj resolved
            // these via the target header map built from synchronized-folder .h membership;
            // Tuist's source globs don't populate that map identically, so add the subtrees to
            // the quote-include search path. $(inherited) is load-bearing: it keeps
            // Common.xcconfig's Core/** + Library paths (target base outranks the xcconfig).
            "USER_HEADER_SEARCH_PATHS": ["$(inherited)", "$(SRCROOT)/Common/**", "$(SRCROOT)/DolphiniOS/**"],
            "MARKETING_VERSION": "1.0.0",
            "CURRENT_PROJECT_VERSION": "13",
            // Literal name (not $(TARGET_NAME)): Tuist resolves PRODUCT_NAME at generate time;
            // scheme-specific home-screen labels stay on DOL_APP_DISPLAY_NAME in preset xcconfigs.
            "PRODUCT_NAME": "iCube",
            "SUPPORTS_MACCATALYST": "YES",
            "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD": "YES",
            "SWIFT_VERSION": "5.0",
            "SWIFT_OBJC_INTEROP_MODE": "objc",
            "SWIFT_EMIT_LOC_STRINGS": "YES",
            // A `= .shared` default on a @MainActor type's init is evaluated on the main actor, not in the
            // (nonisolated) caller: one setting instead of an optional-parameter workaround per init.
            "SWIFT_UPCOMING_FEATURE_ISOLATED_DEFAULT_VALUES": "YES",
            "TARGETED_DEVICE_FAMILY": "1,2,3,6",
            "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
            "ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS": "YES",
            "ASSETCATALOG_COMPILER_APPICON_NAME": "$(DOL_APP_ICON_ASSET_NAME)",
            "ASSETCATALOG_COMPILER_APPICON_NAME[sdk=appletv*]": "$(DOL_APP_ICON_ASSET_NAME_TV)",
            // Tuist's .recommended defaults inject the MORE-SPECIFIC appletvos*/appletvsimulator* keys
            // pointing at the stock "App Icon & Top Shelf Image" name, which outranks the appletv*
            // override above and makes actool look for an asset that doesn't exist (ours is
            // "tvOS Icons") — App Store then rejects with missing CFBundlePrimaryIcon + Top Shelf Image
            // Wide. Pin the specific keys to our real brandassets so every tvOS SDK variant agrees.
            "ASSETCATALOG_COMPILER_APPICON_NAME[sdk=appletvos*]": "$(DOL_APP_ICON_ASSET_NAME_TV)",
            "ASSETCATALOG_COMPILER_APPICON_NAME[sdk=appletvsimulator*]": "$(DOL_APP_ICON_ASSET_NAME_TV)",
            "LLVM_LTO[config=Release (AppStore)]": "YES_THIN",
            "LLVM_LTO[config=Release (Beta, Jailbroken)]": "YES_THIN",
            "LLVM_LTO[config=Release (Beta, Non-Jailbroken)]": "YES_THIN",
            "LLVM_LTO[config=Release (Beta, TrollStore)]": "YES_THIN",
            "LLVM_LTO[config=Release (Jailbroken)]": "YES_THIN",
            "LLVM_LTO[config=Release (Non-Jailbroken)]": "YES_THIN",
            "LLVM_LTO[config=Release (TrollStore)]": "YES_THIN",

        ]),
        configurations: appConfigs,
        defaultSettings: .recommended(excluding: ["ASSETCATALOG_COMPILER_LAUNCHIMAGE_NAME"])
    )
)

// MARK: - Live Activity appex

// Signed with the shared extension entitlements (sandbox + App Group), like the other extensions.
let liveActivity = Target.target(
    name: "LiveActivityExtension",
    destinations: [.iPhone, .iPad, .macCatalyst],
    product: .appExtension,
    bundleId: "com.joemattiello.iCube.Live-Activity", // placeholder; real per-config ids in extensionConfigs
    // 17.0 like the app: it starts the Live Activity on iOS 17. The Resume Last Game control is
    // `@available(iOS 18.0, *)` and is added to the bundle behind `if #available`.
    deploymentTargets: .multiplatform(iOS: "17.0"),
    infoPlist: .file(path: "Live Activity/Info.plist"),
    sources: [
        .glob("Live Activity/**/*.swift"),
        .glob("Shared/Snapshot/**/*.swift"),
        // GameActivityAttributes, referenced by Live_ActivityLiveActivity.swift, is defined only in
        // GameActivity.swift. That file only needs Foundation + ActivityKit (no bridging header, no
        // app-only types), so it compiles standalone into the appex same as it does into the app.
        // NOTE: the original pbxproj EXCLUDED it (membershipException); this is a deliberate deviation.
        .glob("Common/Swift/Activity/GameActivity.swift"),
        // The Resume Last Game control's intent must exist in both the app and the extension.
        // It needs only AppIntents + PVLibrarySnapshot + Shared/Snapshot (pending-launch key and
        // the pure `ResumeLastGame` decision), none of the app's bridging-header code.
        .glob("Common/AppIntents/ResumeLastGameIntent.swift"),
    ],
    resources: ["Live Activity/LiveActivityAssets.xcassets", "Live Activity/PrivacyInfo.xcprivacy"],
    entitlements: .file(path: "Project/Entitlements/Extension.entitlements"),
    dependencies: [
        .sdk(name: "SwiftUI", type: .framework),
        .sdk(name: "WidgetKit", type: .framework),
        .sdk(name: "AppIntents", type: .framework),
        // The game list widget reads the App Group snapshot directly (ICubeWidgetDataSource).
        .package(product: "PVLibrarySnapshot"),
        .package(product: "PVHashing"),
        // Draws the game list widget (grid, list, single game) and its edit-screen options.
        .package(product: "PVWidgets"),
    ],
    settings: .settings(
        base: [
            "SKIP_INSTALL": "YES",
            "CLANG_CXX_LANGUAGE_STANDARD": "gnu++23",
            "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
            "TARGETED_DEVICE_FAMILY": "1,2",
            "SWIFT_VERSION": "5.0",
            "CODE_SIGN_STYLE": "Automatic",
            "DEVELOPMENT_TEAM": "S32Z3HMYVQ",
            "CODE_SIGN_IDENTITY[sdk=macosx*]": "Apple Development",
            "ASSETCATALOG_COMPILER_WIDGET_BACKGROUND_COLOR_NAME": "WidgetBackground",
            "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
            "INFOPLIST_FILE": "Live Activity/Info.plist",
            // Same literals as the app and the other extensions; the release pipeline overrides
            // CURRENT_PROJECT_VERSION for the whole workspace, so they stay in step.
            "MARKETING_VERSION": "1.0.0",
            "CURRENT_PROJECT_VERSION": "13",
            "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@executable_path/../../Frameworks"],
            "LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]": ["$(inherited)", "@executable_path/../../../../Frameworks"],
            // The appex must NOT inherit the app's ObjC bridging header (it pulls in
            // AudioSessionManager.h and the whole Dolphin core header tree). GameActivity.swift
            // only needs Foundation + ActivityKit.
            "SWIFT_OBJC_BRIDGING_HEADER": "",
            "SWIFT_OBJC_INTEROP_MODE": "objc",
            // Same fix as `extensionTarget()` below, same reason: without this, Tuist doesn't
            // merge in CFBundleIdentifier/CFBundleExecutable, so ValidateEmbeddedBinary fails and
            // the AppIntentsSSUTraining phase can't parse the Info.plist.
            "GENERATE_INFOPLIST_FILE": "YES",
        ],
        configurations: extensionConfigs(suffix: "Live-Activity")
    )
)

// MARK: - Unit tests

let iCubeTests = Target.target(
    name: "iCubeTests",
    destinations: [.iPhone, .iPad],
    product: .unitTests,
    bundleId: "com.joemattiello.iCubeTests",
    deploymentTargets: .multiplatform(iOS: "17.0"),
    infoPlist: .default,
    sources: ["DolphiniOSTests/**/*.swift", "DolphiniOSTests/**/*.mm"],
    // A folder reference (not a glob) keeps `Skins/<name>.deltaskin/` intact inside the test bundle.
    resources: [
        .folderReference(path: "DolphiniOSTests/Fixtures/Skins"),
        .folderReference(path: "DolphiniOSTests/Fixtures/MetalOutput"),
        // Recorded GameBanana API responses for GameBananaDecodingTests.
        .folderReference(path: "DolphiniOSTests/Fixtures/GameBanana"),
        // Hand-written rows in the Dolphin Depot API's shape for HomebrewDecodingTests.
        .folderReference(path: "DolphiniOSTests/Fixtures/Homebrew"),
    ],
    dependencies: [
        .target(name: "iCube"),
        .package(product: "ContinuityKit"),
        // Hardware-free audio regressions exercise the packaged CoreAudio DSP directly.
        .xcframework(path: "../../../build/xcframework/PVlibDolphin.xcframework"),
        // `.target(name: "iCube")` alone doesn't make a package the app links importable here —
        // AppIntentsTests needs `LibrarySnapshot`/`LibrarySnapshotGame` fixtures directly.
        .package(product: "PVLibrarySnapshot"),
        .package(product: "PVHashing"),
        // RemoteLibrarySourceTests reads `LibraryGame` values and drives the shared cover cache.
        .package(product: "PVRemoteLibrary"),
        .package(product: "PVHelp"),
        .package(product: "PVOnboarding"),
        .package(product: "PVOnboardingCore"),
        .package(product: "GamepadKit"),
        .package(product: "PVSlangRuntime"),
        .package(product: "PVJITLinks"),
        .package(product: "PVLiveContainer"),
        .package(product: "PVLogging"),
        .package(product: "MacDesktopRules"),
        // Cloud safety tests exercise the coordinator with real scanner/index types.
        .package(product: "PVCloudSync"),
        .package(product: "PVSignedCloudEntitlements"),
        .package(product: "PVLibraryMetadata"),
        .package(product: "PVSyncRules"),
        // GameLookupTests builds `ROMMetadata` values and checks `SystemIdentifier` mappings.
        .package(product: "PVSystems"),
        .package(product: "PVLookup"),
        // SkinLibraryTests zips the skin fixture with `Zip.zipFiles`.
        .package(product: "Zip"),
        // The skin tests decode catalog entries and drive the store installer directly.
        .package(product: "SkinKitCore"),
        .package(product: "SkinCatalogKit"),
        .package(product: "SkinKitManager"),
        // SkinStoreHostTests reads the host iCube hands the shared catalog browser.
        .package(product: "SkinKitUI"),
        .package(product: "SkinKit2Core"),
        .package(product: "SkinKit2Render"),
        // GameplayBezelTests builds `GameplayBezelPlacement.Inputs` and `BezelNavigationCommand` values.
        .package(product: "SkinKitBezels"),
        .package(product: "SkinKitBezelsUI"),
        .package(product: "SkinKitWidgets"),
    ],
    settings: .settings(
        base: [
            // Runtime audio regressions use the same C++23 core headers as the app.
            "CLANG_CXX_LANGUAGE_STANDARD": "gnu++23",
            "SWIFT_VERSION": "5.0",
            "SWIFT_UPCOMING_FEATURE_ISOLATED_DEFAULT_VALUES": "YES",
            // The test target uses `@testable import iCube` and doesn't need its own
            // ObjC bridging header, so clear it (see the identical fix on the
            // LiveActivityExtension target above). That alone isn't sufficient though:
            // with SWIFT_ENABLE_EXPLICIT_MODULES, `@testable import iCube` makes the
            // Swift explicit-module dependency scanner re-resolve iCube's OWN bridging
            // header (Common/Swift/BridgingHeader.h) using iCubeTests' Clang search
            // paths, not iCube's — so iCubeTests also needs iCube's
            // USER_HEADER_SEARCH_PATHS (quote-includes like "AudioSessionManager.h"
            // resolve via Common/** and DolphiniOS/**) or the scan fails with
            // "'AudioSessionManager.h' file not found" even though iCubeTests itself
            // never imports that header directly.
            "SWIFT_OBJC_BRIDGING_HEADER": "",
            "USER_HEADER_SEARCH_PATHS": ["$(inherited)", "$(SRCROOT)/Common/**", "$(SRCROOT)/DolphiniOS/**", "$(SRCROOT)/../../Core", "$(SRCROOT)/../Library"],
        ],
        configurations: secondaryConfigs
    )
)

// MARK: - App extensions (Top Shelf, Quick Look)
//
// Tuist 4.x rejects a tvOS-only extension dependency on a multiplatform app, so the
// Top Shelf target is declared for iOS+tvOS and only EMBEDDED on tvOS via `.when`.
// The extensions use PVLibrarySnapshot and PVHashing for snapshot metadata. They must
// never inherit the app's bridging header or the Dolphin core.
let extensionEntitlements: Path = "Project/Entitlements/Extension.entitlements"

func extensionTarget(
    name: String,
    suffix: String,
    destinations: Destinations,
    deploymentTargets: DeploymentTargets,
    infoPlist: InfoPlist,
    sources: SourceFilesList,
    resources: ResourceFileElements? = nil,
    deviceFamily: String,
    frameworks: [String]
) -> Target {
    Target.target(
        name: name,
        destinations: destinations,
        product: .appExtension,
        bundleId: "com.joemattiello.iCube.\(suffix)", // placeholder; real per-config ids in extensionConfigs
        deploymentTargets: deploymentTargets,
        infoPlist: infoPlist,
        sources: .init(globs: sources.globs + [.glob("Shared/Snapshot/**/*.swift")]),
        resources: resources,
        entitlements: .file(path: extensionEntitlements),
        dependencies: [.package(product: "PVLibrarySnapshot"), .package(product: "PVHashing")] + frameworks.map { .sdk(name: $0, type: .framework) },
        settings: .settings(
            base: [
                "SKIP_INSTALL": "YES",
                "SWIFT_VERSION": "5.0",
                "SWIFT_OBJC_BRIDGING_HEADER": "",
                "SWIFT_OBJC_INTEROP_MODE": "objc",
                "CODE_SIGN_STYLE": "Automatic",
                // The Mac default is "Sign to Run Locally", which Xcode refuses for a target whose
                // entitlements need a provisioning profile (iCloud, app group): the Mac archive failed on it.
                "CODE_SIGN_IDENTITY[sdk=macosx*]": "Apple Development",
                "DEVELOPMENT_TEAM": "S32Z3HMYVQ",
                "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
                "TARGETED_DEVICE_FAMILY": .string(deviceFamily),
                "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@executable_path/../../Frameworks"],
                "LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]": ["$(inherited)", "@executable_path/../../../../Frameworks"],
                "MARKETING_VERSION": "1.0.0",
                "CURRENT_PROJECT_VERSION": "13",
                // DEVIATION from brief: without this, Tuist does NOT merge the partial
                // Info.plist with generated CFBundleIdentifier/CFBundleExecutable/etc:
                // it copies the .file() plist as-is (INFOPLIST_FILE alone, no
                // GENERATE_INFOPLIST_FILE). The app target only gets the merge because
                // its `defaultSettings: .recommended(...)` implies it; extension targets
                // here use the settings() default, which does not. Without this the
                // built appex's CFBundleIdentifier is nil and ValidateEmbeddedBinary fails
                // ("Embedded binary's bundle identifier is not prefixed with the parent
                // app's bundle identifier"). Confirmed empirically 2026-09-24.
                "GENERATE_INFOPLIST_FILE": "YES",
            ],
            configurations: extensionConfigs(suffix: suffix)
        )
    )
}

let topShelf = extensionTarget(
    name: "iCubeTopShelf",
    suffix: "topshelf",
    destinations: [.iPhone, .iPad, .appleTv],
    deploymentTargets: .multiplatform(iOS: "17.0", tvOS: "17.0"),
    infoPlist: .file(path: "../Extensions/iCubeTopShelf/Info.plist"),
    sources: ["../Extensions/iCubeTopShelf/**/*.swift"],
    resources: ["../Extensions/iCubeTopShelf/PrivacyInfo.xcprivacy"],
    deviceFamily: "1,2,3",
    // TVServices does not exist on the iOS slice; the source imports it under
    // `#if os(tvOS)` and Xcode auto-links Swift-imported frameworks, so link nothing here.
    frameworks: []
)

let spotlight = extensionTarget(
    name: "iCubeSpotlight",
    suffix: "spotlight",
    destinations: [.iPhone, .iPad, .macCatalyst],
    deploymentTargets: .multiplatform(iOS: "17.0"),
    infoPlist: .file(path: "../Extensions/iCubeSpotlight/Info.plist"),
    sources: ["../Extensions/iCubeSpotlight/**/*.swift", "Common/Services/SpotlightSnapshotIndexer.swift"],
    resources: ["../Extensions/iCubeSpotlight/PrivacyInfo.xcprivacy"],
    deviceFamily: "1,2",
    frameworks: ["CoreSpotlight"]
)

let thumbnail = extensionTarget(
    name: "iCubeThumbnail",
    suffix: "thumbnail",
    destinations: [.iPhone, .iPad, .macCatalyst],
    deploymentTargets: .multiplatform(iOS: "17.0"),
    infoPlist: .file(path: "../Extensions/iCubeThumbnail/Info.plist"),
    sources: ["../Extensions/iCubeThumbnail/**/*.swift"],
    resources: ["../Extensions/iCubeThumbnail/PrivacyInfo.xcprivacy"],
    deviceFamily: "1,2",
    frameworks: ["QuickLookThumbnailing"]
)

let preview = extensionTarget(
    name: "iCubeQuickLookPreview",
    suffix: "preview",
    destinations: [.iPhone, .iPad, .macCatalyst],
    deploymentTargets: .multiplatform(iOS: "17.0"),
    infoPlist: .file(path: "../Extensions/iCubeQuickLookPreview/Info.plist"),
    sources: [
        "../Extensions/iCubeQuickLookPreview/**/*.swift",
        "../Extensions/iCubeThumbnail/PlaceholderRenderer.swift",
    ],
    resources: ["../Extensions/iCubeQuickLookPreview/PrivacyInfo.xcprivacy"],
    deviceFamily: "1,2",
    frameworks: ["QuickLook"]
)

// MARK: - Schemes

let appStoreEnvVars: [String: EnvironmentVariable] = [ : ]

// The "iCube (UI)" scheme never rebuilds the Dolphin core: for work on screens, menus and their tests,
// where the core has not changed and its configure + link is most of an incremental build. A scheme
// cannot hand a build phase an environment variable, so its build pre-action writes a marker file the
// "Build Dolphin Core" phase reads, and its post-action removes it. Every other scheme removes the
// marker before it builds, so a cancelled UI build can never leave them linking a stale core.
let coreSkipMarker = "\"$PROJECT_DIR/Derived/.skip-core-build\""

func coreSkipAction(skip: Bool) -> ExecutionAction {
    .executionAction(
        title: skip ? "Skip the Dolphin core build" : "Build the Dolphin core as usual",
        scriptText: skip
            ? "mkdir -p \"$PROJECT_DIR/Derived\" && touch \(coreSkipMarker)"
            : "rm -f \(coreSkipMarker)",
        target: "iCube"
    )
}

/// Builds the app the usual way: with the core rebuilt when its sources changed.
func appBuildAction() -> BuildAction {
    .buildAction(targets: ["iCube"], preActions: [coreSkipAction(skip: false)])
}

let schemes: [Scheme] = [
    .scheme(
        name: "iCube (AppStore)",
        shared: true,
        buildAction: appBuildAction(),
        testAction: .targets(["iCubeTests"], configuration: .configuration("Debug (AppStore)")),
        runAction: .runAction(
            configuration: .configuration("Release (AppStore)"),
            arguments: .arguments(environmentVariables: appStoreEnvVars)
        ),
        archiveAction: .archiveAction(configuration: .configuration("Release (AppStore)")),
        profileAction: .profileAction(configuration: .configuration("Release (AppStore)")),
        analyzeAction: .analyzeAction(configuration: .configuration("Debug (AppStore)"))
    ),
    .scheme(
        name: "iCube (NJB)",
        shared: true,
        buildAction: appBuildAction(),
        testAction: .targets(["iCubeTests"], configuration: .configuration("Debug (Non-Jailbroken)")),
        // LLDB init file generated by SetUpPython.sh (absolute path): installs the TXM JIT
        // bless hook (dolphin_jit_lldb.py) so Xcode's LLDB authorizes the JIT region on iOS 26.
        runAction: .runAction(configuration: .configuration("Release (Non-Jailbroken)"), customLLDBInitFile: "Derived/lldbinit"),
        archiveAction: .archiveAction(configuration: .configuration("Release (Non-Jailbroken)")),
        profileAction: .profileAction(configuration: .configuration("Release (Non-Jailbroken)")),
        analyzeAction: .analyzeAction(configuration: .configuration("Debug (Non-Jailbroken)"))
    ),
    .scheme(
        name: "iCube (JB)",
        shared: true,
        buildAction: appBuildAction(),
        testAction: .targets(["iCubeTests"], configuration: .configuration("Debug (Jailbroken)")),
        // LLDB init file generated by SetUpPython.sh (absolute path): installs the TXM JIT
        // bless hook (dolphin_jit_lldb.py) so Xcode's LLDB authorizes the JIT region on iOS 26.
        runAction: .runAction(configuration: .configuration("Release (Jailbroken)"), customLLDBInitFile: "Derived/lldbinit"),
        archiveAction: .archiveAction(configuration: .configuration("Release (Jailbroken)")),
        profileAction: .profileAction(configuration: .configuration("Release (Jailbroken)")),
        analyzeAction: .analyzeAction(configuration: .configuration("Debug (Jailbroken)"))
    ),
    // Fast loop for UI work: Debug everywhere (the other schemes run Release), the core never
    // rebuilt, and the DEBUG screen previews one checkbox away in the scheme's arguments
    // (`TVRootView`). `make ui` / `make test-ui ONLY=<TestClass>` build it from the shell.
    .scheme(
        name: "iCube (UI)",
        shared: true,
        buildAction: .buildAction(
            targets: ["iCube"],
            preActions: [coreSkipAction(skip: true)],
            postActions: [coreSkipAction(skip: false)]
        ),
        testAction: .targets(["iCubeTests"], configuration: .configuration("Debug (Non-Jailbroken)")),
        runAction: .runAction(
            configuration: .configuration("Debug (Non-Jailbroken)"),
            arguments: .arguments(launchArguments: [
                .launchArgument(name: "-ICubeSettingsPreview controllers", isEnabled: false),
                .launchArgument(name: "-ICubePausePreview", isEnabled: false),
                .launchArgument(name: "-ICubePlayControlsPreview", isEnabled: false),
            ])
        ),
        analyzeAction: .analyzeAction(configuration: .configuration("Debug (Non-Jailbroken)"))
    ),
    .scheme(
        name: "Live ActivityExtension",
        shared: true,
        buildAction: .buildAction(targets: ["LiveActivityExtension"]),
        runAction: .runAction(configuration: .configuration("Release (Non-Jailbroken)")),
        archiveAction: .archiveAction(configuration: .configuration("Release (Non-Jailbroken)"))
    ),
]

// MARK: - Project

let project = Project(
    name: "iCube",
    options: .options(
        defaultKnownRegions: ["en", "Base", "ja"],
        developmentRegion: "en",
        // The original project does not use Tuist's synthesized resource/string accessors;
        // its .strings files produced invalid Swift (TuistStrings+ICube.swift syntax error).
        disableBundleAccessors: true,
        disableSynthesizedResourceAccessors: true
    ),
    packages: [
        // Shared packages are maintained and tested in their own repositories.
        // One package, two products: EmulatorContentClient and RomMClient (clients/swift and
        // clients/romm-swift there). The RomM client used to be a vendored snapshot under
        // Externals/RomMClient, kept only until the server repo published it as a product.
        .remote(url: "https://github.com/Provenance-Emu/emulator-content-server.git", requirement: .exact("0.1.16")),
        .remote(url: "https://github.com/Provenance-Emu/PVWebServer.git", requirement: .upToNextMajor(from: "1.3.6")),
        .remote(url: "https://github.com/Provenance-Emu/ContinuityKit.git", requirement: .exact("2.0.3")),
        .remote(url: "https://github.com/Provenance-Emu/PVContinuity.git", requirement: .upToNextMajor(from: "1.0.4")),
        // Shared with Provenance and iFly; 0.x: a minor may break. Resolves to prebuilt frameworks.
        .remote(url: "https://github.com/Provenance-Emu/PVRemoteLibrary.git", requirement: .exact("0.3.8")),
        .remote(url: "https://github.com/Provenance-Emu/PVSyncRules.git", requirement: .exact("1.0.7")),
        .remote(url: "https://github.com/Provenance-Emu/PVOnboarding.git", requirement: .exact("1.0.0")),
        .remote(url: "https://github.com/Provenance-Emu/PVHelp.git", requirement: .upToNextMajor(from: "1.0.3")),
        // Shared with Provenance and iFly; iCube's choices are in
        // Common/Swift/Controllers/PhysicalProfile/ICubePhysicalProfile.swift.
        .remote(url: "https://github.com/Provenance-Emu/PVSlangRuntime.git", requirement: .exact("1.1.0")), // Verified source 6887b108e27c55476e2966e0c5b1403075e004c9
        .remote(url: "https://github.com/Provenance-Emu/GamepadKit.git", requirement: .exact("0.4.2")),
        .remote(url: "https://github.com/Provenance-Emu/PVHashing.git", requirement: .exact("1.0.1")),
        .remote(url: "https://github.com/Provenance-Emu/PVJIT.git", requirement: .exact("1.2.1")),
        .remote(url: "https://github.com/Provenance-Emu/PVLogging.git", requirement: .exact("1.0.1")),
        // What closing the last Mac window does (menu bar, Dock icon, first-close prompt). Shared
        // with Provenance, iFly and the Drobo apps; iCube's settings are in Common/Mac/DesktopPresence.swift.
        // Pinned to a commit until the repo has a tagged release.
        .remote(url: "https://github.com/Provenance-Emu/MacDesktopKit.git", requirement: .revision("92ba750c111106dce663c995a84ec6b26e544e42")),
        .remote(url: "https://github.com/Provenance-Emu/PVLibrarySnapshot.git", requirement: .exact("1.2.0")),
        // SystemIdentifier and per-system metadata, and game metadata + artwork lookup keyed on it.
        // Shared with Provenance and iFly; both resolve to prebuilt frameworks. PVLookup ships no
        // database bytes: see databases.lock.json and the "Fetch Lookup Databases" phase. Its
        // SQLite.swift and ZIPFoundation come from Provenance-Emu/PVDependencies, like SkinKit's.
        .remote(url: "https://github.com/Provenance-Emu/PVSystems.git", requirement: .upToNextMajor(from: "1.0.5")),
        .remote(url: "https://github.com/Provenance-Emu/PVLookup.git", requirement: .exact("1.2.3")),
        // Keep the transitive SQLite and ZIPFoundation binaries on the symbol-bearing release.
        .remote(url: "https://github.com/Provenance-Emu/PVDependencies.git", requirement: .exact("1.0.2")),
        // Home screen game list widgets, shared with Provenance and iFly. 0.x: a minor may break.
        .remote(url: "https://github.com/Provenance-Emu/PVWidgets.git", requirement: .exact("0.1.5")),
        // Keep this wrapper local: Xcode rejects PLzmaSDK unsafe build flags
        // across a remote package boundary (see PLzmaShim/Package.swift).
        .local(path: "../PLzmaShim"),
        .local(path: "../RarArchive"),
        // PVSyncRules is declared once above and shared by PVContinuity (WS-4)
        // and PVCloudSync (WS-5); a duplicate .local(path:) fails tuist generate.
        .remote(url: "https://github.com/Provenance-Emu/PVCloudSync.git", requirement: .exact("1.2.0")),
        // Streaming patch engine shared with iFly and Provenance. Change it in that repo, tag a
        // release, then bump the version here; there is no local copy to edit.
        .remote(url: "https://github.com/Provenance-Emu/PVMoltenVK.git", requirement: .exact("1.4.2")),
        .remote(url: "https://github.com/Provenance-Emu/PVPresentation.git", requirement: .exact("1.0.0")),
        .remote(url: "https://github.com/Provenance-Emu/PVArchivingFormats.git", requirement: .exact("1.0.0")),
        .remote(url: "https://github.com/Provenance-Emu/PVPatchEngine.git", requirement: .exact("1.0.5")),
        .remote(url: "https://github.com/marmelroy/Zip.git", requirement: .upToNextMajor(from: "2.1.2")),
        // 0.8.0 is the first release that resolves to prebuilt frameworks (ZIPFoundation comes
        // with it, from Provenance-Emu/PVDependencies).
        .remote(url: "https://github.com/Provenance-Emu/SkinKit.git", requirement: .revision("5842d4f04da9dadcba08d4baeccc48f9ccd4fb23")),
        .remote(url: "https://github.com/tsolomko/SWCompression.git", requirement: .upToNextMajor(from: "4.9.0")),
        .remote(url: "https://github.com/OatmealDome/UICollectionViewLeftAlignedLayout", requirement: .upToNextMajor(from: "1.0.0")),
        .remote(url: "https://github.com/rileytestut/AltKit.git", requirement: .upToNextMajor(from: "0.0.2")),
        // Sentry crash/error reporting (added via the Sentry installer; replicated here so it
        // survives `tuist generate`, which regenerates the gitignored iCube.xcodeproj). Pinned to
        // the resolved major; Package.resolved had 8.58.3 (installer floor was 8.0.0).
        // Floor 9.29.2 (ICUBE-A6): 9.29.1's static binary drops the `isMetricKitEvent` category
        // unless the app links with -ObjC, and SentryClient.prepareEvent calls it, so every
        // MetricKit diagnostic crashed the app. CI resolves fresh (Package.resolved is
        // gitignored), so the floor is what keeps 9.29.1 out.
        // Floor 9.32.0: EmulationPerfSessionRecorder uses the options-based Application Metrics API
        // (`SentrySDK.metrics.distribution(_:value:options:)`), which first shipped in 9.32.0.
        .remote(url: "https://github.com/getsentry/sentry-cocoa", requirement: .exact("9.38.0")),
    ],
    settings: .settings(
        base: projectBase,
        configurations: projectConfigs,
        defaultSettings: .recommended
    ),
    targets: [iCube, liveActivity, iCubeTests, topShelf, thumbnail, preview, spotlight],
    schemes: schemes
)
