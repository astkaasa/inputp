import io
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))

from macho import read_slices
from vendor_cores import app_archive, member


def thin(cpu, file_type):
    name = b"@rpath/Example.dylib\0"
    load = struct.pack("<6I", 12, 24 + len(name), 24, 0, 0, 0) + name
    header = struct.pack("<8I", 0xFEEDFACF, cpu, 0, file_type, 1, len(load), 0, 0)
    return header + load


class MachOTests(unittest.TestCase):
    def test_extract_universal_slice_types_and_dependencies(self):
        intel = thin(0x01000007, 2)
        arm = thin(0x0100000C, 6)
        start = 48
        data = (struct.pack(">12I", 0xCAFEBABE, 2,
                            0x01000007, 0, start, len(intel), 0,
                            0x0100000C, 0, start + len(intel), len(arm), 0)
                + intel + arm)
        slices = read_slices(io.BytesIO(data), len(data))
        self.assertEqual([(item.architecture, item.file_type) for item in slices],
                         [("x86_64", "executable"), ("arm64", "dylib")])
        self.assertEqual(slices[1].dependencies, ("@rpath/Example.dylib",))
        self.assertEqual(data[slices[1].offset:slices[1].offset + slices[1].size], arm)

    def test_reject_slice_outside_file(self):
        data = struct.pack(">7I", 0xCAFEBABE, 1, 0x0100000C, 0, 1024, 200, 0)
        with self.assertRaises(ValueError):
            read_slices(io.BytesIO(data), len(data))

    def test_check_archive_digest_before_unpacking(self):
        with tempfile.TemporaryDirectory() as location:
            archive = Path(location) / "unknown.zip"
            archive.write_bytes(b"anything")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                with app_archive(archive, {"sha256": "0" * 64}):
                    self.fail("An unverified archive was opened")

    def test_reject_zip_symlink_as_file(self):
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, "w") as archive:
            link = zipfile.ZipInfo("link")
            link.external_attr = 0o120777 << 16
            archive.writestr(link, "/unexpected")
        with zipfile.ZipFile(stream) as archive:
            with self.assertRaises(ValueError):
                member(archive, "link")


if __name__ == "__main__":
    unittest.main()
