#!/usr/bin/env python3
"""Stage the built native SDKs for Flutter app builds."""
import argparse
from io import BytesIO
from pathlib import Path
import plistlib
import re
import shutil
import tomllib
from xml.etree import ElementTree as ET
from zipfile import ZipFile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
ANDROID_SDK_METADATA = "META-INF/newim-android-sdk.properties"


def android_dependencies(build_file):
    gradle = build_file.read_text()
    match = re.search(r"^dependencies\s*\{([^}]+)\}", gradle, re.M)
    if match is None:
        raise ValueError("The Android SDK dependencies block was not found")
    for line in match[1].splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        coordinate = re.fullmatch(r'(?:api|implementation)\("([^":]+):([^":]+):([^":]+)"\)', stripped)
        if coordinate is None:
            raise ValueError(f"Unrecognized Android SDK dependency: {stripped}")
        yield coordinate.groups()


def prepare_android(project):
    artifact = project / "build/outputs/aar/newim-android-release.aar"
    if not artifact.is_file():
        raise FileNotFoundError(f"Build the Android SDK release AAR first: {artifact}")
    plugin_dependencies = android_dependencies(HERE / "android/build.gradle")
    versions = [version for group, name, version in plugin_dependencies
                if (group, name) == ("io.newim", "newim-android")]
    if len(versions) != 1:
        raise ValueError("Declare one NewIM Android dependency in the Flutter plugin")
    version = versions[0]
    with ZipFile(artifact) as aar, ZipFile(BytesIO(aar.read("classes.jar"))) as classes:
        if (ANDROID_SDK_METADATA in classes.namelist() and
                classes.read(ANDROID_SDK_METADATA) != f"sdk_version={version}\n".encode()):
            raise ValueError(f"Android AAR's SDK version differs from the Flutter dependency {version}")
    project_xml = ET.Element("project", xmlns="http://maven.apache.org/POM/4.0.0")
    for name, value in {
        "modelVersion": "4.0.0",
        "groupId": "io.newim",
        "artifactId": "newim-android",
        "version": version,
        "packaging": "aar",
    }.items():
        ET.SubElement(project_xml, name).text = value
    dependencies = ET.SubElement(project_xml, "dependencies")
    for group, name, dependency_version in android_dependencies(project / "build.gradle.kts"):
        dependency = ET.SubElement(dependencies, "dependency")
        ET.SubElement(dependency, "groupId").text = group
        ET.SubElement(dependency, "artifactId").text = name
        ET.SubElement(dependency, "version").text = dependency_version
    directory = HERE / "build/native-repository/io/newim/newim-android" / version
    directory.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(artifact, directory / f"newim-android-{version}.aar")
    ET.indent(project_xml)
    ET.ElementTree(project_xml).write(
        directory / f"newim-android-{version}.pom", encoding="utf-8", xml_declaration=True
    )
    print(directory)


def prepare_ios(project):
    binary = project / "Artifacts/NewIMNative.xcframework"
    descriptor = binary / "Info.plist"
    if not descriptor.is_file():
        raise FileNotFoundError(f"Build the iOS SDK XCFramework first: {binary}")
    directory = HERE / "ios/newim_flutter"
    sources = project / "Sources/NewIMIOS"
    if not sources.is_dir():
        raise FileNotFoundError(f"iOS SDK sources not found: {sources}")
    info = plistlib.loads(descriptor.read_bytes())
    if "NewIMNativeSDKVersion" in info:
        with (ROOT / "Cargo.lock").open("rb") as lockfile:
            packages = tomllib.load(lockfile)["package"]
        versions = [entry["version"] for entry in packages
                    if entry["name"] == "newim-sdk-native" and "source" not in entry]
        if len(versions) != 1:
            raise ValueError("Cargo lockfile must identify one native SDK version")
        if info["NewIMNativeSDKVersion"] != versions[0]:
            raise ValueError(f"iOS XCFramework SDK version differs from the Flutter workspace version {versions[0]}")
    for source, destination in (
        (sources, directory / "Sources" / sources.name),
        (binary, directory / "Artifacts" / binary.name),
    ):
        if destination.exists():
            shutil.rmtree(destination)
        shutil.copytree(source, destination)
    print(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--android-sdk", type=Path, metavar="DIRECTORY")
    parser.add_argument("--ios-sdk", type=Path, metavar="DIRECTORY")
    args = parser.parse_args()
    if not (args.android_sdk or args.ios_sdk):
        parser.error("specify --android-sdk or --ios-sdk")
    if args.android_sdk:
        prepare_android(args.android_sdk)
    if args.ios_sdk:
        prepare_ios(args.ios_sdk)


if __name__ == "__main__":
    main()
