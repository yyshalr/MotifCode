#!/usr/bin/env python3
"""Generate a clean, deterministic MotifCode.xcodeproj supporting Xcode SwiftUI #Preview Canvas."""

import hashlib
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJ = ROOT / "MotifCode.xcodeproj"
SCHEMES = PROJ / "xcshareddata" / "xcschemes"


def uid(seed: str) -> str:
    return hashlib.md5(seed.encode("utf-8")).hexdigest()[:24].upper()


def collect_swift(rel_dir: str):
    d = ROOT / rel_dir
    return sorted(f"{rel_dir}/{p.name}" for p in d.glob("*.swift"))


def generate():
    core_files = collect_swift("Sources/MotifCore")
    app_files = collect_swift("Sources/MotifCodeApp")
    test_files = collect_swift("Tests/MotifCoreTests")

    file_refs = []
    build_files = []

    def add_source(path_str: str, target_tag: str):
        fref = uid(f"FREF:{path_str}")
        bfile = uid(f"BFILE:{target_tag}:{path_str}")
        name = os.path.basename(path_str)
        file_refs.append((fref, name, path_str, "sourcecode.swift"))
        build_files.append((bfile, fref, name, target_tag))
        return fref, bfile

    core_refs = [add_source(p, "core") for p in core_files]
    app_refs = [add_source(p, "app") for p in app_files]
    test_refs = [add_source(p, "test") for p in test_files]

    # Resources
    info_plist_ref = uid("FREF:Resources/Info.plist")
    file_refs.append((info_plist_ref, "Info.plist", "Resources/Info.plist", "text.plist.xml"))
    icns_ref = uid("FREF:Resources/MotifCode.icns")
    icns_build = uid("BFILE:app:Resources/MotifCode.icns")
    file_refs.append((icns_ref, "MotifCode.icns", "Resources/MotifCode.icns", "image.icns"))

    # Product references
    core_prod = uid("PROD:MotifCore.framework")
    app_prod = uid("PROD:MotifCode.app")
    test_prod = uid("PROD:MotifCoreTests.xctest")

    # Link build files for MotifCore.framework
    link_core_app = uid("LINK:app:MotifCore")
    embed_core_app = uid("EMBED:app:MotifCore")
    link_core_test = uid("LINK:test:MotifCore")

    # Groups
    grp_root = uid("GRP:root")
    grp_core = uid("GRP:MotifCore")
    grp_app = uid("GRP:MotifCodeApp")
    grp_test = uid("GRP:MotifCoreTests")
    grp_res = uid("GRP:Resources")
    grp_prods = uid("GRP:Products")

    # Targets
    tgt_core = uid("TGT:MotifCore")
    tgt_app = uid("TGT:MotifCode")
    tgt_test = uid("TGT:MotifCoreTests")

    # Phases
    ph_core_src = uid("PH:core:src")
    ph_app_src = uid("PH:app:src")
    ph_app_fw = uid("PH:app:fw")
    ph_app_res = uid("PH:app:res")
    ph_app_embed = uid("PH:app:embed")
    ph_app_bridge = uid("PH:app:bridge")
    ph_test_src = uid("PH:test:src")
    ph_test_fw = uid("PH:test:fw")

    # Dependencies
    dep_app_core = uid("DEP:app->core")
    proxy_app_core = uid("PROXY:app->core")
    dep_test_core = uid("DEP:test->core")
    proxy_test_core = uid("PROXY:test->core")

    # Configs
    proj_id = uid("PROJ:MotifCode")
    cfg_proj_list = uid("CFGLIST:proj")
    cfg_proj_dbg = uid("CFG:proj:Debug")
    cfg_proj_rel = uid("CFG:proj:Release")

    cfg_core_list = uid("CFGLIST:core")
    cfg_core_dbg = uid("CFG:core:Debug")
    cfg_core_rel = uid("CFG:core:Release")

    cfg_app_list = uid("CFGLIST:app")
    cfg_app_dbg = uid("CFG:app:Debug")
    cfg_app_rel = uid("CFG:app:Release")

    cfg_test_list = uid("CFGLIST:test")
    cfg_test_dbg = uid("CFG:test:Debug")
    cfg_test_rel = uid("CFG:test:Release")

    lines = [
        "// !$*UTF8*$!",
        "{",
        "\tarchiveVersion = 1;",
        "\tclasses = {",
        "\t};",
        "\tobjectVersion = 56;",
        "\tobjects = {",
        "",
        "/* Begin PBXBuildFile section */",
    ]
    for bfile, fref, name, _ in build_files:
        lines.append(f"\t\t{bfile} /* {name} */ = {{isa = PBXBuildFile; fileRef = {fref} /* {name} */; }};")
    lines.append(f"\t\t{icns_build} /* MotifCode.icns */ = {{isa = PBXBuildFile; fileRef = {icns_ref} /* MotifCode.icns */; }};")
    lines.append(f"\t\t{link_core_app} /* MotifCore.framework */ = {{isa = PBXBuildFile; fileRef = {core_prod} /* MotifCore.framework */; }};")
    lines.append(f"\t\t{embed_core_app} /* MotifCore.framework */ = {{isa = PBXBuildFile; fileRef = {core_prod} /* MotifCore.framework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};")
    lines.append(f"\t\t{link_core_test} /* MotifCore.framework */ = {{isa = PBXBuildFile; fileRef = {core_prod} /* MotifCore.framework */; }};")
    lines.append("/* End PBXBuildFile section */")
    lines.append("")

    lines += [
        "/* Begin PBXContainerItemProxy section */",
        f"\t\t{proxy_app_core} = {{isa = PBXContainerItemProxy; containerPortal = {proj_id}; proxyType = 1; remoteGlobalIDString = {tgt_core}; remoteInfo = MotifCore; }};",
        f"\t\t{proxy_test_core} = {{isa = PBXContainerItemProxy; containerPortal = {proj_id}; proxyType = 1; remoteGlobalIDString = {tgt_core}; remoteInfo = MotifCore; }};",
        "/* End PBXContainerItemProxy section */",
        "",
        "/* Begin PBXCopyFilesBuildPhase section */",
        f"\t\t{ph_app_embed} /* Embed Frameworks */ = {{",
        "\t\t\tisa = PBXCopyFilesBuildPhase;",
        "\t\t\tbuildActionMask = 2147483647;",
        "\t\t\tdstPath = \"\";",
        "\t\t\tdstSubfolderSpec = 10;",
        "\t\t\tfiles = (",
        f"\t\t\t\t{embed_core_app} /* MotifCore.framework */,",
        "\t\t\t);",
        "\t\t\tname = \"Embed Frameworks\";",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t};",
        "/* End PBXCopyFilesBuildPhase section */",
        "",
        "/* Begin PBXFileReference section */",
    ]
    for fref, name, path_str, ftype in file_refs:
        lines.append(f"\t\t{fref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; name = \"{name}\"; path = \"{path_str}\"; sourceTree = SOURCE_ROOT; }};")
    lines.append(f"\t\t{core_prod} /* MotifCore.framework */ = {{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = MotifCore.framework; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{app_prod} /* MotifCode.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = MotifCode.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{test_prod} /* MotifCoreTests.xctest */ = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = MotifCoreTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append("/* End PBXFileReference section */")
    lines.append("")

    lines += [
        "/* Begin PBXFrameworksBuildPhase section */",
        f"\t\t{ph_app_fw} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({link_core_app}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        f"\t\t{ph_test_fw} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({link_core_test}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        "/* End PBXFrameworksBuildPhase section */",
        "",
        "/* Begin PBXGroup section */",
        f"\t\t{grp_root} = {{isa = PBXGroup; children = ({grp_core}, {grp_app}, {grp_test}, {grp_res}, {grp_prods}, ); sourceTree = \"<group>\"; }};",
        f"\t\t{grp_core} /* MotifCore */ = {{isa = PBXGroup; children = ({', '.join(f for f, _ in core_refs)}, ); name = MotifCore; sourceTree = \"<group>\"; }};",
        f"\t\t{grp_app} /* MotifCodeApp */ = {{isa = PBXGroup; children = ({', '.join(f for f, _ in app_refs)}, ); name = MotifCodeApp; sourceTree = \"<group>\"; }};",
        f"\t\t{grp_test} /* MotifCoreTests */ = {{isa = PBXGroup; children = ({', '.join(f for f, _ in test_refs)}, ); name = MotifCoreTests; sourceTree = \"<group>\"; }};",
        f"\t\t{grp_res} /* Resources */ = {{isa = PBXGroup; children = ({info_plist_ref}, {icns_ref}, ); name = Resources; sourceTree = \"<group>\"; }};",
        f"\t\t{grp_prods} /* Products */ = {{isa = PBXGroup; children = ({core_prod}, {app_prod}, {test_prod}, ); name = Products; sourceTree = \"<group>\"; }};",
        "/* End PBXGroup section */",
        "",
        "/* Begin PBXNativeTarget section */",
        f"\t\t{tgt_core} /* MotifCore */ = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {cfg_core_list};",
        f"\t\t\tbuildPhases = ({ph_core_src}, );",
        "\t\t\tbuildRules = ();",
        "\t\t\tdependencies = ();",
        "\t\t\tname = MotifCore;",
        "\t\t\tproductName = MotifCore;",
        f"\t\t\tproductReference = {core_prod};",
        "\t\t\tproductType = \"com.apple.product-type.framework\";",
        "\t\t};",
        f"\t\t{tgt_app} /* MotifCode */ = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {cfg_app_list};",
        f"\t\t\tbuildPhases = ({ph_app_src}, {ph_app_fw}, {ph_app_res}, {ph_app_embed}, {ph_app_bridge}, );",
        "\t\t\tbuildRules = ();",
        f"\t\t\tdependencies = ({dep_app_core}, );",
        "\t\t\tname = MotifCode;",
        "\t\t\tproductName = MotifCode;",
        f"\t\t\tproductReference = {app_prod};",
        "\t\t\tproductType = \"com.apple.product-type.application\";",
        "\t\t};",
        f"\t\t{tgt_test} /* MotifCoreTests */ = {{",
        "\t\t\tisa = PBXNativeTarget;",
        f"\t\t\tbuildConfigurationList = {cfg_test_list};",
        f"\t\t\tbuildPhases = ({ph_test_src}, {ph_test_fw}, );",
        "\t\t\tbuildRules = ();",
        f"\t\t\tdependencies = ({dep_test_core}, );",
        "\t\t\tname = MotifCoreTests;",
        "\t\t\tproductName = MotifCoreTests;",
        f"\t\t\tproductReference = {test_prod};",
        "\t\t\tproductType = \"com.apple.product-type.bundle.unit-test\";",
        "\t\t};",
        "/* End PBXNativeTarget section */",
        "",
        "/* Begin PBXProject section */",
        f"\t\t{proj_id} /* Project object */ = {{",
        "\t\t\tisa = PBXProject;",
        "\t\t\tattributes = { BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2720; LastUpgradeCheck = 2720; };",
        f"\t\t\tbuildConfigurationList = {cfg_proj_list};",
        "\t\t\tcompatibilityVersion = \"Xcode 14.0\";",
        "\t\t\tdevelopmentRegion = zh_CN;",
        "\t\t\thasScannedForEncodings = 0;",
        "\t\t\tknownRegions = (en, zh_CN, Base, );",
        f"\t\t\tmainGroup = {grp_root};",
        f"\t\t\tproductRefGroup = {grp_prods};",
        "\t\t\tprojectDirPath = \"\";",
        "\t\t\tprojectRoot = \"\";",
        f"\t\t\ttargets = ({tgt_core}, {tgt_app}, {tgt_test}, );",
        "\t\t};",
        "/* End PBXProject section */",
        "",
        "/* Begin PBXResourcesBuildPhase section */",
        f"\t\t{ph_app_res} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({icns_build}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        "/* End PBXResourcesBuildPhase section */",
        "",
        "/* Begin PBXShellScriptBuildPhase section */",
        f"\t\t{ph_app_bridge} /* Embed SourceBridge and MCP */ = {{",
        "\t\t\tisa = PBXShellScriptBuildPhase;",
        "\t\t\talwaysOutOfDate = 1;",
        "\t\t\tbuildActionMask = 2147483647;",
        "\t\t\tfiles = ();",
        "\t\t\tinputPaths = (",
        '\t\t\t\t"$(SRCROOT)/Tools/embed-bridge.sh",',
        '\t\t\t\t"$(SRCROOT)/Tools/source-bridge",',
        '\t\t\t\t"$(SRCROOT)/Tools/motif-mcp-stdio.mjs",',
        "\t\t\t);",
        '\t\t\tname = "Embed SourceBridge and MCP";',
        "\t\t\toutputPaths = (",
        '\t\t\t\t"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/source-bridge",',
        '\t\t\t\t"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/mcp",',
        "\t\t\t);",
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;",
        "\t\t\tshellPath = /bin/bash;",
        '\t\t\tshellScript = "/bin/bash \\"$SCRIPT_INPUT_FILE_0\\"";',
        "\t\t};",
        "/* End PBXShellScriptBuildPhase section */",
        "",
        "/* Begin PBXSourcesBuildPhase section */",
        f"\t\t{ph_core_src} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(b for _, b in core_refs)}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        f"\t\t{ph_app_src} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(b for _, b in app_refs)}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        f"\t\t{ph_test_src} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(b for _, b in test_refs)}, ); runOnlyForDeploymentPostprocessing = 0; }};",
        "/* End PBXSourcesBuildPhase section */",
        "",
        "/* Begin PBXTargetDependency section */",
        f"\t\t{dep_app_core} = {{isa = PBXTargetDependency; target = {tgt_core}; targetProxy = {proxy_app_core}; }};",
        f"\t\t{dep_test_core} = {{isa = PBXTargetDependency; target = {tgt_core}; targetProxy = {proxy_test_core}; }};",
        "/* End PBXTargetDependency section */",
        "",
        "/* Begin XCBuildConfiguration section */",
    ]

    def cfg_block(cid, name, settings):
        lines.append(f"\t\t{cid} /* {name} */ = {{")
        lines.append("\t\t\tisa = XCBuildConfiguration;")
        lines.append("\t\t\tbuildSettings = {")
        for k, v in settings.items():
            lines.append(f"\t\t\t\t{k} = {v};")
        lines.append("\t\t\t};")
        lines.append(f"\t\t\tname = {name};")
        lines.append("\t\t};")

    common_proj = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "ARCHS": "arm64",
        "CODE_SIGN_IDENTITY": "\"-\"",
        "CODE_SIGN_STYLE": "Manual",
        "COMBINE_HIDPI_IMAGES": "YES",
        "ENABLE_PREVIEWS": "YES",
        "MACOSX_DEPLOYMENT_TARGET": "26.0",
        "SDKROOT": "macosx",
        "SWIFT_VERSION": "6.0",
    }
    cfg_block(cfg_proj_dbg, "Debug", {**common_proj, "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES", "GCC_OPTIMIZATION_LEVEL": "0", "SWIFT_OPTIMIZATION_LEVEL": "\"-Onone\"", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"})
    cfg_block(cfg_proj_rel, "Release", {**common_proj, "DEBUG_INFORMATION_FORMAT": "\"dwarf-with-dsym\"", "SWIFT_OPTIMIZATION_LEVEL": "\"-O\""})

    core_settings = {
        "DEFINES_MODULE": "YES",
        "DYLIB_COMPATIBILITY_VERSION": "1",
        "DYLIB_CURRENT_VERSION": "1",
        "DYLIB_INSTALL_NAME_BASE": "\"@rpath\"",
        "GENERATE_INFOPLIST_FILE": "YES",
        "INSTALL_PATH": "\"$(LOCAL_LIBRARY_DIR)/Frameworks\"",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/../Frameworks @loader_path/Frameworks\"",
        "PRODUCT_BUNDLE_IDENTIFIER": "works.shalr.motif-core",
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
        "SKIP_INSTALL": "YES",
    }
    cfg_block(cfg_core_dbg, "Debug", core_settings)
    cfg_block(cfg_core_rel, "Release", core_settings)

    app_settings = {
        "ENABLE_HARDENED_RUNTIME": "NO",
        "ENABLE_PREVIEWS": "YES",
        "INFOPLIST_FILE": "Resources/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/../Frameworks\"",
        "PRODUCT_BUNDLE_IDENTIFIER": "works.shalr.motif-code",
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
    }
    cfg_block(cfg_app_dbg, "Debug", app_settings)
    cfg_block(cfg_app_rel, "Release", app_settings)

    test_settings = {
        "GENERATE_INFOPLIST_FILE": "YES",
        "LD_RUNPATH_SEARCH_PATHS": "\"$(inherited) @executable_path/../Frameworks @loader_path/../Frameworks\"",
        "PRODUCT_BUNDLE_IDENTIFIER": "works.shalr.motif-core-tests",
        "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
    }
    cfg_block(cfg_test_dbg, "Debug", test_settings)
    cfg_block(cfg_test_rel, "Release", test_settings)

    lines += [
        "/* End XCBuildConfiguration section */",
        "",
        "/* Begin XCConfigurationList section */",
        f"\t\t{cfg_proj_list} = {{isa = XCConfigurationList; buildConfigurations = ({cfg_proj_dbg}, {cfg_proj_rel}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; }};",
        f"\t\t{cfg_core_list} = {{isa = XCConfigurationList; buildConfigurations = ({cfg_core_dbg}, {cfg_core_rel}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; }};",
        f"\t\t{cfg_app_list} = {{isa = XCConfigurationList; buildConfigurations = ({cfg_app_dbg}, {cfg_app_rel}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; }};",
        f"\t\t{cfg_test_list} = {{isa = XCConfigurationList; buildConfigurations = ({cfg_test_dbg}, {cfg_test_rel}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; }};",
        "/* End XCConfigurationList section */",
        "\t};",
        f"\trootObject = {proj_id} /* Project object */;",
        "}",
        "",
    ]

    PROJ.mkdir(parents=True, exist_ok=True)
    SCHEMES.mkdir(parents=True, exist_ok=True)
    (PROJ / "project.pbxproj").write_text("\n".join(lines), encoding="utf-8")

    scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2720" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{tgt_app}" BuildableName="MotifCode.app" BlueprintName="MotifCode" ReferencedContainer="container:MotifCode.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{tgt_test}" BuildableName="MotifCoreTests.xctest" BlueprintName="MotifCoreTests" ReferencedContainer="container:MotifCode.xcodeproj"/>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{tgt_app}" BuildableName="MotifCode.app" BlueprintName="MotifCode" ReferencedContainer="container:MotifCode.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (SCHEMES / "MotifCode.xcscheme").write_text(scheme_xml, encoding="utf-8")
    print(f"Generated {PROJ} ({len(core_files)} core, {len(app_files)} app, {len(test_files)} test files)")


if __name__ == "__main__":
    generate()
