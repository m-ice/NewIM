"""Retain license and attribution files from the locked crate archives."""

import hashlib
import json
from pathlib import Path, PurePosixPath
import tarfile
import tomllib


def copy_notices(command, root, target, manifests, destination):
    recorded = {}
    destination.mkdir(parents=True)
    for manifest in manifests:
        metadata = command([
            "cargo", "metadata", "--locked", "--offline", "--format-version", "1",
            "--filter-platform", target, "--manifest-path", manifest,
        ], cwd=root, capture_output=True, text=True)
        lock = tomllib.loads(manifest.with_name("Cargo.lock").read_text())
        checksums = {(item["name"], item["version"]): item.get("checksum") for item in lock["package"]}
        for package in json.loads(metadata.stdout)["packages"]:
            if package["source"] is None:
                continue
            name, version = package["name"], package["version"]
            key = f"{name}-{version}"
            checksum = checksums.get((name, version))
            if key in recorded:
                if recorded[key]["sha256"] != checksum:
                    raise RuntimeError(f"Conflicting checksums for {key}")
                continue
            source = Path(package["manifest_path"]).parent
            archive = source.parents[2] / "cache" / source.parent.name / (key + ".crate")
            if not checksum or hashlib.sha256(archive.read_bytes()).hexdigest() != checksum:
                raise RuntimeError(f"Invalid locked crate archive for {key}")
            files = license_files(archive, key, destination / key, package.get("license_file"))
            recorded[key] = {
                "version": version, "license": package["license"], "sha256": checksum,
                "source": package["source"], "files": files,
            }
    index = json.dumps(recorded, ensure_ascii=False, indent=2, sort_keys=True)
    (destination / "index.json").write_text(index + "\n")


def license_files(archive, prefix, destination, declared):
    files = {}
    with tarfile.open(archive) as bundle:
        for member in bundle:
            name = PurePosixPath(member.name)
            if not member.isfile() or name.parts[0] != prefix or ".." in name.parts:
                continue
            relative = name.relative_to(prefix)
            if (not relative.name.upper().startswith(("LICENSE", "NOTICE", "COPYRIGHT", "COPYING"))
                    and str(relative) != declared):
                continue
            output = destination / relative
            output.parent.mkdir(parents=True, exist_ok=True)
            contents = bundle.extractfile(member).read()
            output.write_bytes(contents)
            files[str(relative)] = hashlib.sha256(contents).hexdigest()
    if not files:
        raise RuntimeError(f"No license notice found for {prefix}")
    return files
