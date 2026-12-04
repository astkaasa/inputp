import hashlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import download_wetype as downloader


class DownloadTests(unittest.TestCase):
    def test_concurrent_file_survives_download(self):
        with tempfile.TemporaryDirectory() as directory:
            destination = Path(directory) / "WeType.zip"

            def finish_part(_url, _start, _end, path):
                destination.write_bytes(b"previous download")
                path.write_bytes(b"abc")
                return path

            profile = {"url": "unused", "sha256": hashlib.sha256(b"abc").hexdigest()}
            with patch.dict(downloader.PROFILES, wetype=profile), patch.object(downloader, "SIZE", 3), \
                    patch.object(downloader, "fetch_part", side_effect=finish_part), self.assertRaises(FileExistsError):
                downloader.download(destination)
            self.assertEqual(destination.read_bytes(), b"previous download")
