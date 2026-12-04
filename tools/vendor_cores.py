#!/usr/bin/env python3
"""Extract the text-engine inputs from version-pinned official macOS ZIPs."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import shutil
import stat
import tempfile
import zipfile

from macho import read_slices

PROFILES = {
    "doubao": {
        "version": "1.1.2 (1010204)",
        "sha256": "68b0a205e5bfc79abb59ecf3d32d61d6007895e00464aabcf65b26fc8ab11e6a",
        "url": ("https://lf-wave.doubaocdn.com/obj/doubao-ime/app/macos/"
                "DoubaoImeInstaller_v1010204_release.zip"),
        "nested": "DoubaoImeInstaller_v1010204.app/Contents/Resources/DoubaoIme.zip",
    },
    "wetype": {
        "version": "3.0.3 (697)",
        "sha256": "1b07a07fc2402b7764eac9a3ea27224fca510842a7f4bc1ea972210611a814db",
        "url": "https://download.weread.qq.com/app/wxkb/mac/3.0.3/WeType_3.0.3_697.zip",
    },
}

DOUBAO_ENGINE = "OimeEngine.framework/Versions/A/OimeEngine"
DOUBAO_LIBRARIES = "DoubaoIme.app/Contents/Frameworks/"
DOUBAO_RESOURCES = "OimeEngine.framework/Versions/A/Resources/OimeEngineResources.bundle/"
WETYPE_ENGINE = "WeType.app/Contents/MacOS/WeType"
WETYPE_DICTIONARY = "WeType.app/Contents/Resources/imeData.bundle/"
WETYPE_INPUT_SYMBOLS = (
    "_wxime_initialize", "_wxime_config_dict", "_wxime_create_session",
    "_wxime_reset_session", "_wxime_destroy_session", "_wxime_process_input",
    "_wxime_select_candidate", "_wxime_candidate_next",
)
BUFFER = 1024 * 1024


def stream_digest(stream):
    value = hashlib.sha256()
    for chunk in iter(lambda: stream.read(BUFFER), b""):
        value.update(chunk)
    return value.hexdigest()


def digest(path):
    with path.open("rb") as stream:
        return stream_digest(stream)


@contextmanager
def app_archive(path, profile):
    with path.open("rb") as package:
        if stream_digest(package) != profile["sha256"]:
            raise ValueError(f"{path}: SHA-256 does not match the pinned official package")
        package.seek(0)
        with zipfile.ZipFile(package) as outer:
            if "nested" not in profile:
                yield outer
                return
            with tempfile.TemporaryFile() as nested, outer.open(profile["nested"]) as source:
                shutil.copyfileobj(source, nested, BUFFER)
                with zipfile.ZipFile(nested) as inner:
                    yield inner


def member(archive, name):
    info = archive.getinfo(name)
    if info.is_dir() or stat.S_ISLNK(info.external_attr >> 16):
        raise ValueError(f"expected regular archive member: {name}")
    return info


def inspect(archive, name, architecture, read_symbols=False):
    info = member(archive, name)
    # A seekable temporary file avoids decompressing the whole ZIP member
    # repeatedly while jumping between the Mach-O header and its symbol table.
    with tempfile.TemporaryFile() as binary, archive.open(info) as source:
        shutil.copyfileobj(source, binary, BUFFER)
        candidates = [s for s in read_slices(binary, info.file_size, read_symbols)
                      if s.architecture == architecture]
    if len(candidates) != 1:
        raise ValueError(f"{name}: expected one {architecture} slice")
    return candidates[0]


def copy(archive, name, target, region=None):
    info = member(archive, name)
    target.parent.mkdir(parents=True, exist_ok=True)
    with archive.open(info) as source, target.open("xb") as output:
        if region is None:
            shutil.copyfileobj(source, output, BUFFER)
        else:
            offset, remaining = region
            source.seek(offset)
            while remaining:
                chunk = source.read(min(remaining, BUFFER))
                if not chunk:
                    raise ValueError(f"truncated Mach-O slice: {name}")
                output.write(chunk)
                remaining -= len(chunk)
    if info.external_attr >> 16 & 0o111:
        target.chmod(0o700 if region is None else 0o600)


def doubao_extract(archive, architecture, output):
    engine = inspect(archive, DOUBAO_LIBRARIES + DOUBAO_ENGINE, architecture, True)
    exports = {symbol for symbol, external in engine.symbols if external}
    if engine.file_type != "dylib" or "_OBJC_CLASS_$_ImeEngine" not in exports:
        raise ValueError("OimeEngine is missing its expected Objective-C class")

    # Preserve exact Mach-O bytes, with frameworks in their original layout.
    # dyld resolves their install names through the same Frameworks directory.
    closure = {}
    pending = [(DOUBAO_ENGINE, engine)]
    while pending:
        location, binary = pending.pop()
        if location in closure:
            continue
        closure[location] = binary
        for dependency in binary.dependencies:
            if dependency.startswith(("/System/Library/", "/usr/lib/")):
                continue
            if dependency.startswith("@rpath/"):
                path = dependency[len("@rpath/"):]
            elif dependency.startswith("@loader_path/"):
                path = posixpath.normpath(posixpath.join(posixpath.dirname(location),
                                                        dependency[len("@loader_path/"):]))
            elif dependency.startswith("@executable_path/../Frameworks/"):
                path = dependency[len("@executable_path/../Frameworks/"):]
            else:
                raise ValueError(f"unexpected OimeEngine dependency: {dependency}")
            if PurePosixPath(path).is_absolute() or ".." in PurePosixPath(path).parts:
                raise ValueError(f"dependency escapes Frameworks: {dependency}")
            if path not in closure:
                pending.append((path, inspect(archive, DOUBAO_LIBRARIES + path, architecture)))

    names = set(archive.namelist())
    resources = sorted(name for name in names if name.startswith(DOUBAO_LIBRARIES + DOUBAO_RESOURCES)
                       and "/" not in name[len(DOUBAO_LIBRARIES + DOUBAO_RESOURCES):] and
                       not name.endswith("/"))
    if not resources:
        raise ValueError("OimeEngine resources missing")
    if output:
        framework_root = output / "Frameworks"
        for location in sorted(closure):
            copy(archive, DOUBAO_LIBRARIES + location, framework_root / location)
            path = PurePosixPath(location)
            if len(path.parts) != 4 or path.parts[1:3] != ("Versions", "A"):
                continue
            version = framework_root / path.parent
            plist = str(path.parent / "Resources" / "Info.plist")
            if DOUBAO_LIBRARIES + plist in names:
                copy(archive, DOUBAO_LIBRARIES + plist, framework_root / plist)
            framework = version.parent.parent
            (version.parent / "Current").symlink_to("A", target_is_directory=True)
            (framework / path.name).symlink_to(f"Versions/Current/{path.name}")
            if (version / "Resources").is_dir():
                (framework / "Resources").symlink_to("Versions/Current/Resources", target_is_directory=True)
        for name in resources:
            copy(archive, name, framework_root / name.removeprefix(DOUBAO_LIBRARIES))

    return {
        "engine": "Frameworks/" + DOUBAO_ENGINE,
        "type": engine.file_type,
        "objective_c_entry": "ImeEngine",
        "dependencies": sorted(set(closure) - {DOUBAO_ENGINE}),
        "resources": [PurePosixPath(name).name for name in resources],
        "excluded_resources": ["OimeEngineResources.bundle/asr/"],
    }


def wetype_extract(archive, architecture, output):
    engine = inspect(archive, WETYPE_ENGINE, architecture, True)
    symbols = {symbol for symbol, external in engine.symbols if external}
    if engine.file_type != "executable" or not set(WETYPE_INPUT_SYMBOLS) <= symbols:
        raise ValueError("WeType executable is missing the expected wxime text ABI")

    index = json.loads(archive.read(WETYPE_DICTIONARY + "index.json"))
    dictionaries = [entry for entry in index if not entry["is_cell"] and entry["dict_type"] != 3]
    for entry in dictionaries:
        name = entry["name"]
        if PurePosixPath(name).parts != (name,) or name in (".", ".."):
            raise ValueError(f"invalid WeType dictionary name: {name}")
    if output:
        copy(archive, WETYPE_ENGINE, output / "engine-image.macho", (engine.offset, engine.size))
        (output / "dicts.txt").write_text("".join(
            f"{entry['type']} {entry['version']} {entry['name']}\n" for entry in dictionaries
        ), encoding="utf-8")
        for entry in dictionaries:
            copy(archive, WETYPE_DICTIONARY + entry["name"], output / "resources" / entry["name"])

    return {
        "engine": "engine-image.macho",
        "type": engine.file_type,
        "text_symbols": list(WETYPE_INPUT_SYMBOLS),
        "app_link_dependencies": list(engine.dependencies),
        "dictionaries": [entry["name"] for entry in dictionaries],
        "requires_compatibility_host": True,
    }


def extract_core(vendor, archive, architecture, output):
    profile = PROFILES[vendor]
    extract = {"doubao": doubao_extract, "wetype": wetype_extract}[vendor]
    result = dict(extract(archive, architecture, output), vendor=vendor, version=profile["version"],
                  architecture=architecture, archive_sha256=profile["sha256"])
    if output is not None:
        result["engine_sha256"] = digest(output / result["engine"])
    return result


def run(vendor, package, architecture, output):
    with app_archive(package, PROFILES[vendor]) as archive:
        if output is None:
            return extract_core(vendor, archive, architecture, None)
        output = output.absolute()
        if output.exists() or output.is_symlink():
            raise ValueError(f"output already exists: {output}")
        output.parent.mkdir(exist_ok=True, parents=True)
        with tempfile.TemporaryDirectory(prefix=".prepare-", dir=output.parent) as temp:
            path = Path(temp) / "core"
            path.mkdir(mode=0o700)
            result = extract_core(vendor, archive, architecture, path)
            (path / "manifest.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
            os.rename(path, output)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("vendor", choices=PROFILES)
    parser.add_argument("package", type=Path)
    parser.add_argument("--arch", choices=("arm64", "x86_64"), required=True)
    parser.add_argument("--out", type=Path, help="extract a new directory; omit for inspection")
    args = parser.parse_args()
    try:
        result = run(args.vendor, args.package, args.arch, args.out)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        parser.exit(1, f"{error}\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
