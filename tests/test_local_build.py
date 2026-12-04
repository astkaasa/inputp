import fcntl
import io
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import install_local as local


def core_files(arch):
    return ("manifest.json", "Frameworks/" + local.vendor_cores.DOUBAO_ENGINE,
            "Frameworks/" + local.vendor_cores.DOUBAO_RESOURCES + "dictionary",
            *(f"WeType/{arch}/{name}" for name in
              ("engine.bundle", "initializers.json", "dicts.txt", "resources/dictionary", "Frameworks/core.dylib")))


class LocalBuildTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.host = self.root / "build.app"
        self.host.mkdir()
        (self.host / "build-marker").write_text("fresh")
        self.target = self.root / "FluxPinyin.app"
        self.donor = self.root / "old-vendor"
        self.run = subprocess.run

    def run_with_ditto(self, args, **kwargs):
        if args[0] == "/usr/bin/ditto" and sys.platform != "darwin":
            shutil.copytree(args[1], args[2], symlinks=True)
            return
        return self.run(args, **kwargs)

    def test_downloaded_full_zip_supplies_only_cores(self):
        folder = self.root / "Downloads"
        folder.mkdir()
        package = folder / "test.zip"
        inner_bytes = io.BytesIO()
        with zipfile.ZipFile(inner_bytes, "w") as inner:
            inner.writestr("FluxPinyin.app/build-marker", "old")
            prefix = f"FluxPinyin.app/{local.VENDOR}/"
            for name in core_files("arm64"):
                inner.writestr(prefix + name, "fixture")
        with zipfile.ZipFile(package, "w") as outer:
            outer.writestr("Install Flux Pinyin.app/Contents/Resources/FluxPinyin.zip", inner_bytes.getvalue())
        with patch.dict(local.FULL_INSTALLERS, arm64={"newer.zip": "unused", package.name: local.vendor_cores.digest(package)}), \
                patch.object(Path, "home", return_value=self.root), patch.object(subprocess, "run", self.run_with_ditto):
            local.prepare_host(self.host, self.target, self.donor, "arm64", None)
        self.assertTrue(local.has_cores(self.target / local.VENDOR, "arm64"))
        self.assertEqual((self.target / "build-marker").read_text(), "fresh")

    def test_installed_dual_core_is_reused_offline(self):
        for name in core_files("x86_64"):
            file = self.donor / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.touch()
        with patch.object(subprocess, "run", self.run_with_ditto):
            local.prepare_host(self.host, self.target, self.donor, "x86_64", None)
        self.assertTrue(local.has_cores(self.target / local.VENDOR, "x86_64"))
        (self.donor / "WeType/x86_64/initializers.json").unlink()
        self.assertFalse(local.has_cores(self.donor, "x86_64"))

    def test_wrong_archive_stops_before_copying(self):
        package = self.root / "wrong.zip"
        package.write_bytes(b"wrong")
        with self.assertRaisesRegex(ValueError, "校验值"):
            local.prepare_host(self.host, self.target, self.donor, "arm64", package)
        self.assertFalse(self.target.exists())

    def test_busy_graphical_installer_blocks_local_install(self):
        directory = self.root / "Library/Input Methods"
        directory.mkdir(parents=True)
        with (directory / ".flux-pinyin-install.lock").open("wb") as locked, \
                patch.object(Path, "home", return_value=self.root), patch.object(sys, "platform", "darwin"), \
                patch.object(local.package_cores, "macos_architectures", return_value=["arm64"]):
            fcntl.flock(locked, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ValueError, "另一个安装器"):
                local.install(self.host, None)
