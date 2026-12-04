import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "macos/Info.plist"


class UpdateConfigurationTests(unittest.TestCase):
    def test_switching_channels_in_one_build_directory(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "FluxPinyin.app/Contents/Info.plist"
            command = [sys.executable, ROOT / "tools/configure_update.py", TEMPLATE, output]

            def build(url, check=True):
                return subprocess.run(command, env=dict(os.environ, FLUX_UPDATE_DOWNLOAD_URL=url),
                                      capture_output=True, check=check)

            plain = plistlib.loads(TEMPLATE.read_bytes())
            self.assertNotIn("FluxUpdateDownloadURL", plain)
            build("")
            self.assertEqual(output.read_bytes(), TEMPLATE.read_bytes())

            for url in ["https://example.invalid/first.zip?file=one&v=two", "https://example.invalid/next.zip"]:
                build(url)
                self.assertEqual(plistlib.loads(output.read_bytes()), dict(plain, FluxUpdateDownloadURL=url))

            timestamp = output.stat().st_mtime_ns
            build(url)
            self.assertEqual(output.stat().st_mtime_ns, timestamp)
            for invalid in ["http://example.invalid/file.zip", "https:///file.zip", "https://user@example.invalid/file"]:
                self.assertNotEqual(build(invalid, check=False).returncode, 0)
                self.assertEqual(output.stat().st_mtime_ns, timestamp)

            build("")
            self.assertEqual(output.read_bytes(), TEMPLATE.read_bytes())
