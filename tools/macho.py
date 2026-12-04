"""Read 64-bit Mach-O file types, dependencies and symbols without loading code."""

import struct
from dataclasses import dataclass

ARCHES = {0x01000007: "x86_64", 0x0100000C: "arm64"}
FILE_TYPES = {2: "executable", 6: "dylib", 8: "bundle"}
FAT_FORMATS = {
    b"\xca\xfe\xba\xbe": (">", "IIIII"),
    b"\xca\xfe\xba\xbf": (">", "IIQQII"),
    b"\xbe\xba\xfe\xca": ("<", "IIIII"),
    b"\xbf\xba\xfe\xca": ("<", "IIQQII"),
}
THIN_FORMATS = {b"\xcf\xfa\xed\xfe": "<", b"\xfe\xed\xfa\xcf": ">"}


@dataclass
class Slice:
    architecture: str
    file_type: str
    offset: int
    size: int
    dependencies: tuple
    symbols: tuple


def _read(stream, offset, length):
    stream.seek(offset)
    data = stream.read(length)
    if len(data) != length:
        raise ValueError("truncated Mach-O")
    return data


def _thin(stream, offset, size, read_symbols, expected_cpu=None):
    if size < 32:
        raise ValueError("invalid Mach-O slice size")
    header = _read(stream, offset, 32)
    endian = THIN_FORMATS.get(header[:4])
    if not endian:
        raise ValueError("unsupported Mach-O slice")
    _, cpu, _, file_type, count, commands_size, _, _ = struct.unpack(endian + "8I", header)
    if expected_cpu is not None and cpu != expected_cpu:
        raise ValueError("universal archive architecture differs from slice header")
    if commands_size > min(size - 32, 16 * 1024 * 1024):
        raise ValueError("invalid load commands size")

    commands = _read(stream, offset + 32, commands_size)
    dependencies = []
    symbols = []
    position = 0
    for _ in range(count):
        if position + 8 > len(commands):
            raise ValueError("truncated load command")
        kind, length = struct.unpack_from(endian + "II", commands, position)
        if length < 8 or position + length > len(commands):
            raise ValueError("invalid load command length")
        command = commands[position:position + length]
        # LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB.
        if (kind & 0x7FFFFFFF) in (0xC, 0x18, 0x1F, 0x23) and length >= 24:
            name_offset = struct.unpack_from(endian + "I", command, 8)[0]
            if not 24 <= name_offset < length:
                raise ValueError("invalid dylib path offset")
            dependencies.append(command[name_offset:].split(b"\0", 1)[0].decode("utf-8", "replace"))
        if read_symbols and kind == 2 and length == 24:
            symoff, nsyms, stroff, strsize = struct.unpack_from(endian + "IIII", command, 8)
            if symoff + nsyms * 16 > size or stroff + strsize > size:
                raise ValueError("invalid symbol table bounds")
            table = _read(stream, offset + symoff, nsyms * 16)
            names = _read(stream, offset + stroff, strsize)
            for name_offset, kind, _, _, value in struct.iter_unpack(endian + "IBBHQ", table):
                if not value or kind & 0xE0 or not kind & 0x0E or not 0 < name_offset < strsize:
                    continue
                end = names.find(b"\0", name_offset)
                if end >= 0:
                    symbols.append((names[name_offset:end].decode("utf-8", "replace"), bool(kind & 1)))
        position += length
    return Slice(ARCHES.get(cpu, hex(cpu)), FILE_TYPES.get(file_type, str(file_type)),
                 offset, size, tuple(dependencies), tuple(symbols))


def read_slices(stream, size, read_symbols=False):
    if size < 4:
        return []
    magic = _read(stream, 0, 4)
    if magic in THIN_FORMATS:
        return [_thin(stream, 0, size, read_symbols)]
    if magic not in FAT_FORMATS:
        return []
    endian, layout = FAT_FORMATS[magic]
    count = struct.unpack(endian + "I", _read(stream, 4, 4))[0]
    width = struct.calcsize(endian + layout)
    if not 1 <= count <= 64 or 8 + count * width > size:
        raise ValueError("invalid universal Mach-O header")
    table = _read(stream, 8, count * width)
    slices = []
    for cpu, _, offset, length, *_ in struct.iter_unpack(endian + layout, table):
        if offset < 8 + count * width or length > size - offset:
            raise ValueError("universal Mach-O slice is outside the file")
        slices.append(_thin(stream, offset, length, read_symbols, cpu))
    return slices
