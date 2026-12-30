#!/usr/bin/env python3
"""使用稳定的对象标识生成 Xcode 工程与共享方案。"""
import hashlib
import json
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "MemosWatch.xcodeproj"
SCHEMES = PROJECT / "xcshareddata/xcschemes"
SCHEMES.mkdir(parents=True, exist_ok=True)
IOS, WATCH, WIDGET = "MemosWatchIOS", "MemosWatchApp", "MemosWatchWidgets"
BUNDLES = {IOS: "$(MEMOSWATCH_BUNDLE_PREFIX)", WATCH: "$(MEMOSWATCH_BUNDLE_PREFIX).watchkitapp",
           WIDGET: "$(MEMOSWATCH_BUNDLE_PREFIX).watchkitapp.widgets"}
objects = {}


def uid(key):
    return hashlib.sha256(key.encode()).hexdigest()[:24].upper()


def add(key, kind, **fields):
    ref = uid(key)
    assert ref not in objects
    objects[ref] = dict(isa=kind, **fields)
    return ref


def configs(name, settings, base_config=None):
    entries = []
    for mode in ("Debug", "Release"):
        debug = mode == "Debug"
        values = settings.copy()
        if name == "Project":
            values.update(SWIFT_OPTIMIZATION_LEVEL="-Onone" if debug else "-O",
                          SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG" if debug else "",
                          DEBUG_INFORMATION_FORMAT="dwarf" if debug else "dwarf-with-dsym",
                          ONLY_ACTIVE_ARCH="YES" if debug else "NO")
        fields = dict(name=mode, buildSettings=values)
        if base_config is not None:
            fields["baseConfigurationReference"] = base_config
        entries.append(add(name + mode, "XCBuildConfiguration", **fields))
    return add(name + "Configs", "XCConfigurationList", buildConfigurations=entries,
               defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


def phase(target, kind, files, **fields):
    return add(target + kind, "PBX" + kind + "BuildPhase", buildActionMask=2147483647,
               files=files, runOnlyForDeploymentPostprocessing=0, **fields)


base_xcconfig = add("Config/Base.xcconfig", "PBXFileReference", sourceTree="<group>",
                    path="Config/Base.xcconfig", lastKnownFileType="text.xcconfig")
package = add("Package", "XCLocalSwiftPackageReference", relativePath="Packages/MemosWatchCore")
products, groups, targets = {}, [], {}
for name in (WIDGET, WATCH, IOS):
    widget, phone = name == WIDGET, name == IOS
    product = name + (".appex" if widget else ".app")
    products[name] = add(product, "PBXFileReference", path=product, sourceTree="BUILT_PRODUCTS_DIR",
                         explicitFileType="wrapper.app-extension" if widget else "wrapper.application",
                         includeInIndex=0)
    folder = ROOT / "Apps" / name
    sources, resources, refs = [], [], []
    for path in sorted(folder.rglob("*.swift")) + [folder / "Info.plist"]:
        ref = add(str(path.relative_to(ROOT)), "PBXFileReference", sourceTree="<group>",
                  path=str(path.relative_to(folder)),
                  lastKnownFileType="sourcecode.swift" if path.suffix == ".swift" else "text.plist.xml")
        refs.append(ref)
        if path.suffix == ".swift":
            sources.append(add("Build" + ref, "PBXBuildFile", fileRef=ref))
    if name == WATCH:
        theme = add("SharedTheme", "PBXFileReference", sourceTree="<group>",
                    path="../MemosWatchIOS/Theme/MemosTheme.swift", lastKnownFileType="sourcecode.swift")
        refs.append(theme)
        sources.append(add("Build" + theme, "PBXBuildFile", fileRef=theme))
    if phone:
        # 应用图标集不提供按名称读取的图片，界面复用同一张原图。
        icon = uid("Apps/MemosWatchApp/AppIcon1024.png")
        resources.append(add("PhoneIcon", "PBXBuildFile", fileRef=icon))
    assets = folder / "Assets.xcassets"
    if assets.exists():
        aref = add(str(assets.relative_to(ROOT)), "PBXFileReference", sourceTree="<group>",
                   path="Assets.xcassets", lastKnownFileType="folder.assetcatalog")
        refs.append(aref)
        resources.append(add("Res" + aref, "PBXBuildFile", fileRef=aref))
    for png in sorted(folder.glob("*.png")):
        pref = add(str(png.relative_to(ROOT)), "PBXFileReference", sourceTree="<group>",
                   path=png.name, lastKnownFileType="image.png")
        refs.append(pref)
        resources.append(add("Res" + pref, "PBXBuildFile", fileRef=pref))
    groups.append(add(name + "Group", "PBXGroup", children=refs, path="Apps/" + name, sourceTree="<group>"))
    libs, packages, deps = [], [], []
    if not widget:
        core = add(name + "Core", "XCSwiftPackageProductDependency", package=package, productName="MemosWatchCore")
        packages.append(core)
        libs.append(add(name + "Link", "PBXBuildFile", productRef=core))
    phases = [phase(name, "Sources", sources), phase(name, "Frameworks", libs), phase(name, "Resources", resources)]
    if not widget:
        child = WATCH if phone else WIDGET
        proxy = add(name + "Proxy", "PBXContainerItemProxy", containerPortal=uid("Project"),
                    proxyType=1, remoteGlobalIDString=targets[child], remoteInfo=child)
        deps.append(add(name + "Dep", "PBXTargetDependency", target=targets[child], targetProxy=proxy))
        embed_attrs = ["RemoveHeadersOnCopy"] if phone else ["RemoveHeadersOnCopy", "CodeSignOnCopy"]
        embed = add(name + "Embed", "PBXBuildFile", fileRef=products[child],
                    settings={"ATTRIBUTES": embed_attrs})
        phases.append(phase(name, "CopyFiles", [embed],
                            name="Embed Watch Content" if phone else "Embed App Extensions",
                            dstPath="$(CONTENTS_FOLDER_PATH)/Watch" if phone else "",
                            dstSubfolderSpec=16 if phone else 13))
    settings = dict(PRODUCT_BUNDLE_IDENTIFIER=BUNDLES[name], PRODUCT_NAME="$(TARGET_NAME)",
                    INFOPLIST_FILE="Apps/" + name + "/Info.plist", CODE_SIGN_STYLE="Automatic",
                    DEVELOPMENT_TEAM="$(MEMOSWATCH_DEVELOPMENT_TEAM)", TARGETED_DEVICE_FAMILY="1" if phone else "4",
                    SDKROOT="iphoneos" if phone else "watchos",
                    SUPPORTED_PLATFORMS="iphoneos iphonesimulator" if phone else "watchos watchsimulator",
                    SKIP_INSTALL="NO" if phone else "YES",
                    LD_RUNPATH_SEARCH_PATHS=["$(inherited)", "@executable_path/Frameworks"])
    if assets.exists():
        settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
    if phone:
        settings.update(IPHONEOS_DEPLOYMENT_TARGET="17.0", SUPPORTS_MACCATALYST="NO")
    else:
        settings.update(WATCHOS_DEPLOYMENT_TARGET="10.0")
    if widget:
        settings.update(APPLICATION_EXTENSION_API_ONLY="YES")
        settings["LD_RUNPATH_SEARCH_PATHS"].extend([
            "@executable_path/../../Frameworks",
            "@executable_path/../../../../Frameworks",
        ])
    targets[name] = add(name, "PBXNativeTarget", name=name, productName=name, productReference=products[name],
                        productType="com.apple.product-type." + ("app-extension" if widget else "application"),
                        buildConfigurationList=configs(name, settings), buildPhases=phases, buildRules=[],
                        dependencies=deps, packageProductDependencies=packages)

products_group = add("Products", "PBXGroup", name="Products", children=list(products.values()), sourceTree="<group>")
main = add("Main", "PBXGroup", children=[base_xcconfig] + groups + [products_group], sourceTree="<group>")
shared = configs("Project", dict(SWIFT_VERSION="6.0", CLANG_ENABLE_MODULES="YES", CLANG_ENABLE_OBJC_ARC="YES",
                                MARKETING_VERSION="1.0", CURRENT_PROJECT_VERSION="4"),
                 base_config=base_xcconfig)
project = add("Project", "PBXProject", attributes=dict(LastUpgradeCheck="1630", BuildIndependentTargetsInParallel="YES"),
              buildConfigurationList=shared, compatibilityVersion="Xcode 15.0", developmentRegion="zh-Hans",
              knownRegions=["zh-Hans", "Base"], mainGroup=main, productRefGroup=products_group,
              projectDirPath="", projectRoot="", packageReferences=[package], targets=list(reversed(targets.values())))


def pbx(value, level=0):
    if isinstance(value, dict):
        indent = "\t" * level
        return "{\n" + "".join(f"{indent}\t{k} = {pbx(v, level+1)};\n" for k, v in value.items()) + indent + "}"
    if isinstance(value, list):
        return "(" + ", ".join(pbx(v, level) for v in value) + ")"
    if isinstance(value, str) and value in objects:
        return value
    return json.dumps(value)


data = dict(archiveVersion=1, classes={}, objectVersion=60, objects=objects, rootObject=project)
(PROJECT / "project.pbxproj").write_text("// !$*UTF8*$!\n" + pbx(data) + "\n")
for name in (IOS, WATCH):
    scheme = ET.Element("Scheme", LastUpgradeVersion="1630", version="1.7")
    build = ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entry = ET.SubElement(ET.SubElement(build, "BuildActionEntries"), "BuildActionEntry",
                          buildForTesting="YES", buildForRunning="YES", buildForProfiling="YES",
                          buildForArchiving="YES", buildForAnalyzing="YES")
    reference = dict(BuildableIdentifier="primary", BlueprintIdentifier=targets[name], BuildableName=name + ".app",
                     BlueprintName=name, ReferencedContainer="container:MemosWatch.xcodeproj")
    ET.SubElement(entry, "BuildableReference", **reference)
    ET.SubElement(scheme, "TestAction", buildConfiguration="Debug")
    for action, mode in (("LaunchAction", "Debug"), ("ProfileAction", "Release")):
        run = ET.SubElement(scheme, action, buildConfiguration=mode, useCustomWorkingDirectory="NO")
        runnable = ET.SubElement(run, "BuildableProductRunnable", runnableDebuggingMode="0")
        ET.SubElement(runnable, "BuildableReference", **reference)
    ET.SubElement(scheme, "AnalyzeAction", buildConfiguration="Debug")
    ET.SubElement(scheme, "ArchiveAction", buildConfiguration="Release", revealArchiveInOrganizer="YES")
    ET.indent(scheme)
    ET.ElementTree(scheme).write(SCHEMES / (name + ".xcscheme"), encoding="UTF-8", xml_declaration=True)
