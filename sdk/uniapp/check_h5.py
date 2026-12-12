"""Build and run the H5 host against a verified NewIM Web SDK package."""

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import sys
import tempfile
import tomllib

from check import HERE, PLUGIN, ROOT, UTS, UTS_VERSION, package_files, path_setting, run

WEB = UTS / "web"
PROBE = HERE / "tests" / "h5"
HOSTS = ("uni-app", "uni-app-x")
H5_TOOLS = ROOT / "target/newim-uniapp/h5-tools"
ENTRY = "sdk/web/src/client.mjs"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def web_inputs():
    root = path_setting("NEWIM_WEB_SDK_PACKAGE")
    manifest = root / "manifest.json"
    body = json.loads(manifest.read_bytes())
    if body.get("schema") != 1 or body.get("target") != "wasm32-unknown-unknown" or body.get("entry") != ENTRY:
        raise RuntimeError("Invalid NewIM Web package manifest")
    files = body["files"]
    if not {ENTRY, "sdk/web/src/worker.mjs", "sdk/web/src/newim_web.wasm",
            "sdk/web/THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md"} <= files.keys():
        raise RuntimeError("NewIM Web package lacks required files")
    entries = [(manifest, "manifest.json")]
    for name, expected in files.items():
        relative = PurePosixPath(name)
        if relative.is_absolute() or ".." in relative.parts or "\\" in name or str(relative) != name:
            raise RuntimeError("Invalid relative path in Web package")
        item = root.joinpath(*relative.parts)
        if (not item.resolve().is_relative_to(root) or not item.is_file() or
                item.stat().st_size != expected["bytes"] or digest(item) != expected["sha256"]):
            raise RuntimeError(f"Web package digest mismatch: {name}")
        entries.append((item, name))
    if "sdk_version" in body:
        lockfile = "sdk/web/wasm/Cargo.lock"
        if lockfile not in files:
            raise RuntimeError("Versioned Web package lacks its Cargo lockfile")
        with (root / lockfile).open("rb") as stream:
            packages = tomllib.load(stream)["package"]
        versions = [entry["version"] for entry in packages
                    if entry["name"] == "newim-sdk-web" and "source" not in entry]
        if versions != [body["sdk_version"]]:
            raise RuntimeError("Web SDK version differs from the packaged Cargo lockfile")
    print("Input Web SDK manifest SHA-256", digest(manifest), flush=True)
    return entries


def compile_host(work, flavor, assets):
    tools = path_setting("NEWIM_UNI_H5_TOOLS", H5_TOOLS)
    node = path_setting("NEWIM_H5_NODE", shutil.which("node"))
    modules = tools / "node_modules"
    plugin = modules / "@dcloudio/vite-plugin-uni"
    metadata = json.loads((plugin / "package.json").read_bytes())
    if metadata["version"] != UTS_VERSION:
        raise RuntimeError(f"Use H5 tools {UTS_VERSION}")
    shutil.copyfile(tools / "package.json", work / "package.json")
    (work / "node_modules").symlink_to(modules, target_is_directory=True)
    shutil.copyfile(PROBE / "vite.config.cjs", work / "vite.config.cjs")
    shutil.copyfile(PROBE / "tsconfig.json", work / "tsconfig.json")
    source = work / "src"
    page = source / "pages/index"
    page.mkdir(parents=True)
    shutil.copytree(PLUGIN, source / "uni_modules" / PLUGIN.name)
    shutil.copyfile(PROBE / "fixture.mjs", source / "fixture.mjs")

    app_x = flavor == "uni-app-x"
    extension = "uvue" if app_x else "vue"
    main = "main.uts" if app_x else "main.js"
    (work / "index.html").write_text((PROBE / "index.html").read_text().replace("main.js", main))
    manifest = {"name": "NewIM 检查", "appid": "__UNI__NEWIM", "versionName": "0.1.0", "versionCode": "1",
                "uniStatistics": {"enable": False}}
    if app_x:
        manifest["uni-app-x"] = {}
    (source / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    (source / "pages.json").write_text(json.dumps({"pages": [{"path": "pages/index/index"}]}))
    (source / f"App.{extension}").write_text("<script>export default {}</script>\n")
    page_source = (PROBE / "page.vue").read_text()
    (page / f"index.{extension}").write_text(page_source.replace("__LANG__", "uts" if app_x else "ts"))
    entry = (PROBE / "main.mjs").read_text().replace("App.vue", f"App.{extension}")
    (source / main).write_text(entry)
    for item, name in assets:
        destination = source / "static/newim-web" / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(item, destination)

    print(f"Building {flavor} H5 with DCloud {metadata['version']}", flush=True)
    run(node, plugin / "bin/uni.js", "build", "-p", "h5", cwd=work, timeout=180)
    dist = work / "dist/build/h5"
    for original, name in assets:
        staged = dist / "static/newim-web" / name
        if not staged.is_file() or digest(staged) != digest(original):
            raise RuntimeError(f"H5 build did not preserve the Web SDK file: {name}")
    return dist


def contract():
    assets = web_inputs()
    for flavor in HOSTS:
        with tempfile.TemporaryDirectory(prefix="newim-uni-h5-") as directory:
            compile_host(Path(directory).resolve(), flavor, assets)


def order(firefox=None):
    sdk = path_setting("NEWIM_WEB_SDK_ROOT")
    assets = web_inputs()
    if firefox is None:
        setup = "from check import find_chrome; from gateway_check import browser_gateway as gateway; browser = find_chrome(); "
        browser_args = ()
    else:
        setup = "from gateway_check import firefox_bidi_gateway as gateway; browser = Path(sys.argv[3]); "
        browser_args = (firefox.resolve(strict=True),)
    for flavor in HOSTS:
        with tempfile.TemporaryDirectory(prefix="newim-uni-h5-") as directory:
            dist = compile_host(Path(directory).resolve(), flavor, assets)
            env = dict(os.environ, PYTHONPATH=str(sdk / "sdk/web"), NEWIM_WEB_SDK_ROOT=str(sdk))
            run(sys.executable, "-B", "-c",
                "from pathlib import Path; import sys; " + setup +
                "gateway(browser, assets=Path(sys.argv[1]), runner=Path(sys.argv[2]))",
                dist, PROBE / "order.mjs", *browser_args, cwd=sdk, env=env, timeout=180)


def package():
    entries = [(item, "web/" + item.name) for item in (WEB / "index.uts", WEB / "session.mjs")]
    package_files("web", entries, static_files=[(item, "newim-web/" + name) for item, name in web_inputs()])
