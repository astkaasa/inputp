import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class WeTypeSelectionTest(unittest.TestCase):
    def test_native_preview_resolution(self):
        source = Path(__file__).with_name("wetype_candidates.cpp")
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "check"
            subprocess.run([os.environ.get("CXX", "c++"), "-std=c++17", "-Wall", "-Wextra",
                            "-Werror", source, "-o", binary], check=True)
            subprocess.run([binary], check=True)
