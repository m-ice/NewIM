"""Build the generated ArkTS plugin and verify its native HAR dependency."""

import hashlib
import json
from pathlib import Path
import runpy
import shutil
import sys
import tarfile
import tempfile
from zipfile import ZipFile

from check import HERE, ROOT, UTS, package_files, path_setting, run, uts_compiler

PLATFORM = UTS / "app-harmony"
PROBE = HERE / "tests/harmony"
DIST = ROOT / "target/newim-uniapp"
SOURCES = ("SessionHost.ets", "SessionMessages.ets", "SessionWorker.ets")
PACKAGE = "@uni_modules/newim-session"
PLUGIN_DIR = "uni_modules/newim-session"
HAR_DEPENDENCY = "./libs/newim.har"
NATIVE_HAR = "package/libs/arm64-v8a/libnewim_harmony.so"
NATIVE_HAP = "libs/arm64-v8a/libnewim_harmony.so"


def harmony_inputs():
    source = path_setting("NEWIM_HARMONY_SDK_ROOT", ROOT) / "sdk/harmony"
    har = path_setting("NEWIM_HARMONY_HAR", source.parents[1] / "target/newim-harmony/dist/newim.har")
    config = json.loads((PLATFORM / "config.json").read_text())
    if config["dependencies"] != {"@newim/harmony": HAR_DEPENDENCY}:
        raise RuntimeError("Plugin HAR path does not match its dependency declaration")
    with tarfile.open(har, "r:gz") as archive:
        metadata = json.load(archive.extractfile("package/oh-package.json5"))
        exports = archive.extractfile("package/Index.d.ets").read().decode()
        names = archive.getnames()
        if (metadata["name"] != "@newim/harmony" or "openNewIMSession" not in exports
                or NATIVE_HAR not in names or "package/ets/modules.abc" not in names
                or not any(name.startswith("package/src/main/resources/rawfile/newim-licenses/") for name in names)):
            raise RuntimeError("Use a complete NewIM Harmony SDK HAR")
        version = json.loads((source / "library/oh-package.json5").read_text())["version"]
        if metadata.get("version") != version:
            raise RuntimeError(f"Harmony HAR version differs from the selected SDK source version {version}")
    return source, har


def harmony_tools(source):
    sys.path.insert(0, str(source))
    try:
        return runpy.run_path(str(source / "check.py"))
    finally:
        sys.path.remove(str(source))


def generate(directory):
    run("node", PROBE / "emit.cjs", uts_compiler(), UTS, directory)


def create_consumer(project, source, har, tools):
    tools["prepare_project"](project, "entry", source / "example/entry")
    app_profile = project / "AppScope/app.json5"
    app = json.loads(app_profile.read_text())
    app["app"]["bundleName"] = "io.newim.uniapp.harmonyprobe"
    app_profile.write_text(json.dumps(app, indent=2))

    profile = project / "build-profile.json5"
    definition = json.loads(profile.read_text())
    definition["modules"].append({"name": "uni_modules__newim_session", "srcPath": "./" + PLUGIN_DIR})
    profile.write_text(json.dumps(definition, indent=2))

    entry = project / "entry"
    name = json.loads((entry / "oh-package.json5").read_text())["name"]
    (entry / "oh-package.json5").write_text(json.dumps({
        "name": name, "version": "0.1.0", "dependencies": {PACKAGE: "file:../" + PLUGIN_DIR},
    }))
    entry_profile = json.loads((source / "library/build-profile.json5").read_text())
    entry_profile["buildOption"] = {"sourceOption": {
        "workers": ["../" + PLUGIN_DIR + "/utssdk/app-harmony/SessionWorker.ets"],
    }}
    (entry / "build-profile.json5").write_text(json.dumps(entry_profile))
    ets = entry / "src/main/ets"
    shutil.rmtree(ets)
    (ets / "pages").mkdir(parents=True)
    shutil.copyfile(PROBE / "ReferenceAbility.ets", ets / "ReferenceAbility.ets")
    shutil.copyfile(PROBE / "Index.ets", ets / "pages/Index.ets")

    plugin = project / PLUGIN_DIR
    native = plugin / "utssdk/app-harmony"
    native.mkdir(parents=True)
    generate(native)
    bridge = native / "Bridge.ets"
    bridge.write_text("import { UTSHarmony } from './TestUTS';\n" + bridge.read_text())
    shutil.copyfile(PROBE / "TestUTS.ets", native / "TestUTS.ets")
    for item in SOURCES:
        shutil.copyfile(PLATFORM / item, native / item)
    (native / "libs").mkdir()
    shutil.copyfile(har, native / HAR_DEPENDENCY)
    (plugin / "Index.ets").write_text(
        "export * from './utssdk/app-harmony/Bridge';\n"
        "export { UTSHarmony } from './utssdk/app-harmony/TestUTS';\n"
    )
    (plugin / "oh-package.json5").write_text(json.dumps({
        "name": PACKAGE, "version": "0.1.0", "main": "Index.ets",
        "dependencies": {"@newim/harmony": "file:./utssdk/app-harmony/libs/newim.har"},
    }))
    manifest = json.loads((PLATFORM / "module.json5").read_text())
    manifest["module"].update(name="uni_modules__newim_session", deviceTypes=["phone"])
    (plugin / "src/main").mkdir(parents=True)
    (plugin / "src/main/module.json5").write_text(json.dumps(manifest))
    for item in ("build-profile.json5", "hvigorfile.ts"):
        shutil.copyfile(source / "library" / item, plugin / item)


def contract():
    source, har = harmony_inputs()
    tools = harmony_tools(source)
    toolchain = tools["Toolchain"]()
    toolchain.verify()
    DIST.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="newim-uniapp-harmony-") as temp:
        project = Path(temp).resolve() / "consumer"
        create_consumer(project, source, har, tools)
        toolchain.assemble(project, "assembleHap", "entry")
        hap, = (project / "entry/build/default/outputs/default").glob("*-unsigned.hap")
        abc = project / "modules.abc"
        with ZipFile(hap) as archive, tarfile.open(har, "r:gz") as native:
            if archive.read(NATIVE_HAP) != native.extractfile(NATIVE_HAR).read():
                raise RuntimeError("The HAP did not preserve the NewIM native bridge")
            module = json.loads(archive.read("module.json"))["module"]
            permissions = {item["name"] for item in module["requestPermissions"]}
            required = {"ohos.permission.INTERNET", "ohos.permission.GET_NETWORK_INFO"}
            if not required.issubset(permissions):
                raise RuntimeError("The HAP is missing the NewIM network permissions")
            abc.write_bytes(archive.read("ets/modules.abc"))
        assembly = project / "modules.pa"
        run(toolchain.sdk / "default/openharmony/toolchains/ark_disasm", abc, assembly)
        output = assembly.read_bytes()
        for name in ("Bridge", "SessionHost", "SessionWorker", "SessionMessages"):
            record = f".record &@uni_modules.newim-session.utssdk.app-harmony.{name}&"
            if record.encode() not in output:
                raise RuntimeError(f"The consumer bytecode is missing {name}")
        shutil.copyfile(hap, DIST / "newim-session-harmony-reference.hap")
    print("UTS Harmony sources and the relative Worker compiled into the consumer HAP")


def package():
    _, har = harmony_inputs()
    print("Input Harmony HAR SHA-256", hashlib.sha256(har.read_bytes()).hexdigest())
    entries = [(PLATFORM / name, "app-harmony/" + name)
               for name in ("config.json", "module.json5", "index.uts", *SOURCES)]
    package_files("harmony", [*entries, (har, "app-harmony/libs/newim.har")])


def order():
    source, _ = harmony_inputs()
    toolchain = harmony_tools(source)["Toolchain"]()
    compiler = toolchain.sdk / "default/openharmony/ets/build-tools/ets-loader/node_modules/typescript"
    with tempfile.TemporaryDirectory(prefix="newim-uniapp-harmony-order-") as temp:
        directory = Path(temp)
        generate(directory)
        for name in SOURCES:
            shutil.copyfile(PLATFORM / name, directory / name)
        run(toolchain.node / "bin/node", PROBE / "order.cjs", directory, compiler, timeout=30)
