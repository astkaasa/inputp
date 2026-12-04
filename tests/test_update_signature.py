import base64
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from sign_update import PREFIX, sign_update


class UpdateSignatureTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.key = self.root / "test.pem"
        subprocess.run(["openssl", "genrsa", "-out", str(self.key), "2048"], check=True, stderr=subprocess.DEVNULL)
        self.der = subprocess.check_output(["openssl", "rsa", "-in", str(self.key), "-RSAPublicKey_out",
                                            "-outform", "DER"], stderr=subprocess.DEVNULL)
        self.source = self.root / "unsigned.zip"
        with zipfile.ZipFile(self.source, "w") as archive:
            archive.writestr("Update Flux Pinyin.app/test", "test payload")
        self.signed = self.root / "FluxPinyin-macOS-Update.zip"

    def test_archive_signature_and_finder_compatibility(self):
        sign_update(self.source, self.signed, self.key, self.der)
        with zipfile.ZipFile(self.signed) as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual(archive.read("Update Flux Pinyin.app/test"), b"test payload")
            comment = archive.comment
        self.assertTrue(comment.startswith(PREFIX))
        signature = self.root / "signature"
        signature.write_bytes(base64.b64decode(comment[len(PREFIX):], validate=True))
        pem = self.root / "public.pem"
        subprocess.run(["openssl", "rsa", "-in", str(self.key), "-pubout", "-out", str(pem)],
                       check=True, stderr=subprocess.DEVNULL)
        original = self.source.read_bytes()
        verify = ["openssl", "dgst", "-sha256", "-verify", str(pem), "-signature", str(signature)]
        self.assertEqual(subprocess.run(verify, input=original, capture_output=True).returncode, 0)
        self.assertNotEqual(subprocess.run(verify, input=original + b"!", capture_output=True).returncode, 0)
        checker = os.environ.get("FLUX_MACOS_UPDATE_CHECK")
        if checker:
            public = self.root / "public.der"
            public.write_bytes(self.der)
            signed = self.signed.read_bytes()
            payload = signed.index(b"test payload")
            for expected, data in [(0, signed), (1, original), (1, signed[:-1]),
                                   (1, signed[:payload] + b"!" + signed[payload+1:]),
                                   (1, signed[:-10] + b"@" + signed[-9:])]:
                self.signed.write_bytes(data)
                self.assertEqual(subprocess.run([checker, "--verify-update", self.signed, public]).returncode, expected)

    def test_wrong_key_preserves_previous_release(self):
        self.signed.write_bytes(b"previous")
        with self.assertRaisesRegex(ValueError, "public key"):
            sign_update(self.source, self.signed, self.key, b"other key")
        self.assertEqual(self.signed.read_bytes(), b"previous")
