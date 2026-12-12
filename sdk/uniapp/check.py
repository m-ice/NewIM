#!/usr/bin/env python3
"""Verify and stage the uni-app plugin against the selected native SDK."""

import argparse
from contextlib import contextmanager
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PLUGIN = HERE / "uni_modules" / "newim-session"
UTS = PLUGIN / "utssdk"
ANDROID = UTS / "app-android"
PROBE = HERE / "tests" / "android"
BUNDLE = "io.newim.uniapp.testhost"
UTS_VERSION = "3.0.0-alpha-5030820261124002"


def path_setting(name, default=None):
    value = os.environ.get(name, default)
    if not value or not Path(value).exists():
        raise RuntimeError(f"Set {name} to an existing path")
    return Path(value).resolve()


def run(*args, **options):
    return subprocess.run([str(arg) for arg in args], check=options.pop("check", True),
                          timeout=options.pop("timeout", 180), **options)


def uts_compiler():
    compiler = path_setting("NEWIM_UTS_COMPILER")
    version = json.loads((compiler / "package.json").read_text())["version"]
    if version != UTS_VERSION:
        raise RuntimeError(f"Use UTS compiler {UTS_VERSION}, found {version}")
    return compiler


def android_inputs():
    source = path_setting("NEWIM_ANDROID_SDK_ROOT", ROOT)
    module = source / "sdk" / "android"
    aar = path_setting("NEWIM_ANDROID_AAR", module / "build/outputs/aar/newim-android-release.aar")
    config = json.loads((ANDROID / "config.json").read_text())
    expected = set(config["abis"])
    with ZipFile(aar) as archive:
        natives = {entry.split("/")[1] for entry in archive.namelist()
                   if entry.startswith("jni/") and entry.endswith(".so")}
        with ZipFile(BytesIO(archive.read("classes.jar"))) as classes:
            if "io/newim/android/NewIMSession.class" not in classes.namelist():
                raise RuntimeError("AAR does not contain the Android session")
            metadata = "META-INF/newim-android-sdk.properties"
            if metadata in classes.namelist():
                versions = re.findall(r"^newimSdkVersion=(\S+)$", (module / "gradle.properties").read_text(), re.M)
                if len(versions) != 1:
                    raise RuntimeError("Declare one Android SDK version in gradle.properties")
                if classes.read(metadata) != f"sdk_version={versions[0]}\n".encode():
                    raise RuntimeError("AAR SDK version differs from the Android SDK source")
        if natives != expected:
            raise RuntimeError("AAR ABI set differs from the plugin declaration")
    gradle_file = (module / "build.gradle.kts").read_text()
    dependencies = re.findall(r'^\s*implementation\("([^"]+)"\)', gradle_file, re.M)
    if config["dependencies"] != dependencies:
        raise RuntimeError("Plugin dependencies differ from the Android SDK")
    return source, aar, config


def create_consumer(project, aar, config, pem=None):
    main = project / "src/main"
    kotlin = main / "java"
    tests = project / "src/androidTest/java"
    raw = main / "res/raw"
    xml = main / "res/xml"
    for directory in (kotlin, tests, raw, xml, project / "libs"):
        directory.mkdir(parents=True)
    for item in (*ANDROID.glob("*.kt"), PROBE / "TestHost.kt", PROBE / "TestUTS.kt"):
        shutil.copyfile(item, kotlin / item.name)
    shutil.copyfile(PROBE / "AdapterCheck.kt", tests / "AdapterCheck.kt")
    manifest = (PROBE / "AndroidManifest.xml").read_text()
    permissions = (ANDROID / "AndroidManifest.xml").read_text().splitlines()[1:-1]
    (main / "AndroidManifest.xml").write_text(manifest.replace("    <application", "\n".join(permissions) + "\n    <application"))
    shutil.copyfile(PROBE / "settings.gradle.kts", project / "settings.gradle.kts")
    shutil.copyfile(aar, project / "libs/newim-android.aar")

    text = (PROBE / "build.gradle.kts").read_text()
    dependencies = "\n".join(f"    implementation({json.dumps(item)})" for item in config["dependencies"])
    text = text.replace("    // The runner inserts the same Maven coordinates declared by the plugin.", dependencies)
    (project / "build.gradle.kts").write_text(text)
    (project / "gradle.properties").write_text("android.useAndroidX=true\n")
    sdk = path_setting("ANDROID_SDK_ROOT", os.environ.get("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
    (project / "local.properties").write_text(f"sdk.dir={sdk}\n")

    trust = ""
    if pem:
        (raw / "test_root.pem").write_text(pem)
        trust = '<debug-overrides><trust-anchors><certificates src="@raw/test_root"/></trust-anchors></debug-overrides>'
    (xml / "newim_test_network.xml").write_text(
        '<network-security-config><base-config cleartextTrafficPermitted="false"/>'
        + trust + '</network-security-config>\n'
    )
    run("node", PROBE / "emit.cjs", uts_compiler(), UTS, kotlin)


def compile_consumer(project, source):
    android = source / "sdk/android"
    cache = source / "target/newim-android-tools/home"
    env = os.environ.copy()
    if cache.is_dir():
        env.setdefault("GRADLE_USER_HOME", str(cache))
    run(android / "gradlew", "-p", project, "--no-daemon", "assembleDebug", "assembleDebugAndroidTest",
        cwd=android, env=env, timeout=300)


def contract():
    source, aar, config = android_inputs()
    with tempfile.TemporaryDirectory(prefix="newim-uniapp-android-") as directory:
        project = Path(directory)
        create_consumer(project, aar, config)
        compile_consumer(project, source)
    print("UTS Android sources and generated Kotlin compiled against the Android AAR")


@contextmanager
def test_device():
    sdk = path_setting("ANDROID_SDK_ROOT", os.environ.get("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
    adb = [sdk / "platform-tools/adb"]
    serial = os.environ.get("ANDROID_SERIAL")
    if not serial:
        devices = run(*adb, "devices", capture_output=True, text=True).stdout.splitlines()[1:]
        emulators = [line.split()[0] for line in devices if line.startswith("emulator-") and line.split()[1:] == ["device"]]
        if len(emulators) != 1:
            raise RuntimeError("Start one Android emulator or set ANDROID_SERIAL")
        serial = emulators[0]
    adb.extend(["-s", serial])
    if run(*adb, "shell", "getprop", "ro.kernel.qemu", capture_output=True, text=True).stdout.strip() != "1":
        raise RuntimeError("The Android probe requires a dedicated emulator")
    for bundle in (BUNDLE, BUNDLE + ".test"):
        state = run(*adb, "shell", "pm", "path", bundle, capture_output=True, text=True, check=False)
        if state.stdout.startswith("package:"):
            raise RuntimeError("A NewIM probe bundle is already installed")
        if state.stdout or state.stderr or state.returncode not in (0, 1):
            raise RuntimeError("ADB could not check the test package")
    yield adb


@contextmanager
def gateway_setup():
    fixtures = path_setting("NEWIM_GATEWAY_FIXTURE_ROOT", ROOT) / "sdk/harmony"
    if not (fixtures / "device_fixture.py").is_file():
        raise RuntimeError("Use NEWIM_GATEWAY_FIXTURE_ROOT to locate the existing device gateway fixture")
    sys.path.insert(0, str(fixtures))
    from device_fixture import gateway_fixture, PRIMARY, SECONDARY, PEER, ROOM, OTHER_ROOM

    with gateway_fixture() as fixture:
        paging_room = "harmony_paging_room"
        fixture.create_room(PRIMARY, paging_room)
        fixture.friend(fixture.credentials[SECONDARY], "applications", {
            "requestId": "uniapp_other_application", "peerId": PRIMARY,
        })
        port = fixture.device.port

        def account(user, room):
            data = fixture.credentials[user]
            return {"account": data["account"], "bearer": data["bearer"],
                    "expiry": str(data["expiresAtMs"]), "room": room}

        setup = {"origin": f"https://127.0.0.1:{port}", "first": account(PRIMARY, ROOM),
                 "second": account(SECONDARY, OTHER_ROOM), "pagingRoom": paging_room,
                 "peer": fixture.credentials[PEER]["bearer"]}
        yield fixture.pem, port, setup


def order():
    source, aar, config = android_inputs()
    with test_device() as adb, tempfile.TemporaryDirectory(prefix="newim-uniapp-order-") as directory, gateway_setup() as (pem, port, setup):
        project = Path(directory)
        create_consumer(project, aar, config, pem)
        compile_consumer(project, source)
        target = f"tcp:{port}"
        run(*adb, "reverse", "--no-rebind", target, target)
        installed = []
        try:
            outputs = project / "build/outputs/apk"
            for bundle, apk in ((BUNDLE, outputs / "debug"),
                                (BUNDLE + ".test", outputs / "androidTest/debug")):
                artifact, = apk.glob("*.apk")
                run(*adb, "install", "-t", artifact, timeout=60)
                installed.append(bundle)

            writer = f"run-as {BUNDLE} sh -c 'umask 077; mkdir -p files; cat > files/newim-fixture.json'"
            configuration = json.dumps(setup).encode()
            run(*adb, "shell", "-T", writer, input=configuration, timeout=20)
            staged = run(*adb, "exec-out", "run-as", BUNDLE, "cat", "files/newim-fixture.json",
                         capture_output=True, timeout=20).stdout
            if staged != configuration:
                raise RuntimeError("Android probe configuration differs after staging")
            result = run(*adb, "shell", "am", "instrument", "-w", "-r",
                         f"{BUNDLE}.test/{BUNDLE}.AdapterCheck", capture_output=True, timeout=160).stdout
            for bearer in setup["first"]["bearer"], setup["second"]["bearer"], setup["peer"]:
                result = result.replace(bearer.encode(), b"[redacted]")
            print(result.decode(errors="replace"), end="")
            if b"INSTRUMENTATION_CODE: -1" not in result or b"NewIM UTS Android bridge order passed" not in result:
                raise RuntimeError("Android bridge order probe failed")
        finally:
            try:
                for bundle in reversed(installed):
                    run(*adb, "uninstall", bundle, timeout=30)
            finally:
                run(*adb, "reverse", "--remove", target, timeout=15)


def package_files(platform, files, *, static_files=()):
    path = ROOT / f"target/newim-uniapp/newim-session-{platform}-candidate.zip"
    path.parent.mkdir(parents=True, exist_ok=True)
    entries = [
        (item, Path("uni_modules") / item.relative_to(PLUGIN.parent))
        for item in (PLUGIN / "package.json", PLUGIN / "index.d.ts", UTS / "interface.uts")
    ]
    entries.extend((item, Path("uni_modules/newim-session/utssdk") / name) for item, name in files)
    entries.extend((item, Path("static") / name) for item, name in static_files)
    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        staging = Path(directory) / path.name
        with ZipFile(staging, "w") as archive:
            # Checkout times and umasks must not change the package digest.
            for item, name in sorted(entries, key=lambda entry: entry[1].as_posix()):
                entry = ZipInfo(name.as_posix(), date_time=(1980, 1, 1, 0, 0, 0))
                entry.create_system = 3
                entry.external_attr = 0o100644 << 16
                entry.compress_type = ZIP_DEFLATED
                entry.file_size = item.stat().st_size
                with item.open("rb") as source, archive.open(entry, "w") as output:
                    shutil.copyfileobj(source, output)
        digest = hashlib.sha256(staging.read_bytes()).hexdigest()
        staging.replace(path)
    print(path, digest)


def package():
    _, aar, _ = android_inputs()
    android_files = ("AndroidManifest.xml", "config.json", "index.uts", "CredentialRequests.kt", "NewIMAndroid.kt")
    entries = [(ANDROID / name, "app-android/" + name) for name in android_files]
    print("Input Android AAR SHA-256", hashlib.sha256(aar.read_bytes()).hexdigest())
    package_files("android", [*entries, (aar, "app-android/libs/newim-android.aar")])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = {"contract": contract, "order": order, "package": package}
    parser.add_argument("check", choices=checks)
    parser.add_argument("--platform", choices=["android", "ios", "harmony", "web"], required=True)
    browser = parser.add_mutually_exclusive_group()
    browser.add_argument("--firefox", type=Path, help="run the Web host order check in Firefox")
    browser.add_argument("--safari", action="store_true", help="run the Web host order check in an iOS Safari simulator")
    args = parser.parse_args()
    if (args.firefox is not None or args.safari) and (args.platform, args.check) != ("web", "order"):
        parser.error("--firefox and --safari apply only to order --platform web")
    if args.platform == "android":
        checks[args.check]()
    elif args.platform == "ios":
        import check_ios
        getattr(check_ios, args.check)()
    elif args.platform == "harmony":
        import check_harmony
        getattr(check_harmony, args.check)()
    elif args.safari:
        from check_safari import order as safari_order
        safari_order()
    else:
        import check_h5
        if args.check == "order":
            check_h5.order(args.firefox)
        else:
            getattr(check_h5, args.check)()


if __name__ == "__main__":
    main()
