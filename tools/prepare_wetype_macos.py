#!/usr/bin/env python3
"""Prepare the pinned original WeType image for loading in the macOS worker."""

import argparse
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

from macho import read_slices
from vendor_cores import PROFILES, app_archive, copy, extract_core


SEGMENT_64 = 0x19
SYMTAB = 0x02
LOAD_DYLINKER = 0x0E
MAIN = 0x80000028
MOD_INIT_POINTERS = 0x09
INIT_OFFSETS = 0x16
PREFERRED_BASE = 0x100000000


def patch_image(image):
    """Keep the original text, data and dyld fixups in their original places."""
    header = list(struct.unpack_from("<8I", image))
    _, _, _, filetype, count, size, flags, _ = header
    if filetype != 2 or header[0] != 0xFEEDFACF:
        raise ValueError("expected a 64-bit Mach-O executable slice")
    pos = 32
    load_commands = []
    initializers = []
    symbols = {}
    for _ in range(count):
        kind, length = struct.unpack_from("<II", image, pos)
        command = bytearray(image[pos:pos + length])
        pos += length
        if kind in (LOAD_DYLINKER, MAIN):
            continue
        if kind == SEGMENT_64:
            name, address = struct.unpack_from("<16sQ", command, 8)
            if name.rstrip(b"\0") == b"__TEXT" and address != PREFERRED_BASE:
                raise ValueError("unexpected WeType image base")
            section_count, = struct.unpack_from("<I", command, 64)
            for index in range(section_count):
                section = 72 + 80 * index
                section_name, _, _, length, offset = struct.unpack_from("<16s16sQQI", command, section)
                attributes, = struct.unpack_from("<I", command, section + 64)
                section_type = attributes & 0xFF
                if section_type in (MOD_INIT_POINTERS, INIT_OFFSETS):
                    pointer_section = section_type == MOD_INIT_POINTERS
                    format_string = "<Q" if pointer_section else "<I"
                    for value, in struct.iter_unpack(format_string, image[offset:offset + length]):
                        initializers.append(value if pointer_section else PREFERRED_BASE + value)
                    # The probe calls the core's initializers explicitly.
                    struct.pack_into("<I", command, section + 64, attributes & ~0xFF)
                if section_name.rstrip(b"\0") in (b"__objc_nlclslist", b"__objc_nlcatlist"):
                    # Keep the records mapped while omitting the app's +load entry points.
                    command[section:section + 6] = b"__flux"
        if kind == SYMTAB:
            symbol_offset, entries, string_offset, string_size = struct.unpack_from("<4I", command, 8)
            names = image[string_offset:string_offset + string_size]
            for name_offset, kind_flags, _, _, address in struct.iter_unpack(
                "<IBBHQ", image[symbol_offset:symbol_offset + entries * 16]
            ):
                if address and 0 < name_offset < string_size and not kind_flags & 0xE0:
                    end = names.find(b"\0", name_offset)
                    symbols[address] = names[name_offset:end].decode("utf-8", "replace")
        load_commands.append(command)
    if pos != 32 + size:
        raise ValueError("unexpected Mach-O load command length")
    anchors = [symbols.get(value, "") for value in initializers]
    first = anchors.index("__GLOBAL__sub_I_wetap_net.cpp")
    last = anchors.index("__GLOBAL__sub_I_MMKV.cpp")
    while first and anchors[first - 1].startswith("___cxx_global_var_init"):
        first -= 1
    if first >= last:
        raise ValueError("unexpected WeType core initializer order")

    load_area = b"".join(load_commands)
    header[3:7] = [8, len(load_commands), len(load_area), flags & ~0x200000]
    struct.pack_into("<8I", image, 0, *header)
    image[32:32 + size] = load_area.ljust(size, b"\0")
    return initializers[first:last + 1]


def prepare(archive_path, architecture, output):
    if output.exists() or output.is_symlink():
        raise ValueError("provide a new output directory")
    output.parent.mkdir(parents=True, exist_ok=True)
    with app_archive(archive_path, PROFILES["wetype"]) as archive, TemporaryDirectory(
        prefix=".wetype-native-", dir=output.parent
    ) as path:
        directory = Path(path) / "core"
        directory.mkdir(mode=0o700)
        manifest = extract_core("wetype", archive, architecture, directory)
        source = directory / "engine-image.macho"
        image = bytearray(source.read_bytes())
        initializers = patch_image(image)
        bundle = directory / "engine.bundle"
        bundle.write_bytes(image)
        bundle.chmod(0o700)
        source.unlink()
        dictionary_list = directory / "dicts.txt"
        retained = []
        for entry in dictionary_list.read_text(encoding="utf-8").splitlines():
            kind, _, name = entry.split()
            if kind == "524291":
                (directory / "resources" / name).unlink()
            else:
                retained.append(entry)
        dictionary_list.write_text("\n".join(retained) + "\n", encoding="utf-8")
        manifest["engine"] = bundle.name
        manifest["dictionaries"] = [entry.split()[-1] for entry in retained]
        manifest["original_engine_sha256"] = manifest.pop("engine_sha256")
        manifest["requires_compatibility_host"] = False
        (directory / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        (directory / "initializers.json").write_text(
            json.dumps([address - PREFERRED_BASE for address in initializers]) + "\n", encoding="utf-8"
        )
        mapped = set()
        pending = list(manifest["app_link_dependencies"])
        members = set(archive.namelist())
        while pending:
            name = pending.pop()
            if not name.startswith("@rpath/") or name in mapped:
                continue
            relative = Path(name.removeprefix("@rpath/"))
            if relative.is_absolute() or ".." in relative.parts:
                raise ValueError("WeType framework path escapes the bundle")
            target = directory / "Frameworks" / relative
            member = "WeType.app/Contents/Frameworks/" + relative.as_posix()
            if member not in members and len(relative.parts) == 1 and relative.name.startswith("libswift"):
                # The executable's /usr/lib/swift run path resolves the system libraries.
                continue
            copy(archive, member, target)
            mapped.add(name)
            with target.open("rb") as executable:
                for item in read_slices(executable, target.stat().st_size):
                    if item.architecture == architecture:
                        pending.extend(item.dependencies)
        directory.rename(output)


def sign_binaries(directory):
    binaries = [path for path in (directory / "Frameworks").rglob("*") if path.is_file()]
    binaries.append(directory / "engine.bundle")
    for executable in binaries:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(executable)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("architecture", choices=("arm64", "x86_64"))
    parser.add_argument("output", type=Path)
    parser.add_argument("--sign", action="store_true", help="locally sign the module on macOS")
    args = parser.parse_args()
    try:
        prepare(args.archive, args.architecture, args.output)
        if args.sign:
            sign_binaries(args.output)
    except (OSError, ValueError, KeyError, struct.error, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
