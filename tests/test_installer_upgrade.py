import fcntl
import os
from pathlib import Path
import plistlib
import re
import shlex
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


INSTALLER = Path(__file__).resolve().parents[1] / "tools" / "install_macos.sh"


class InstallerUpgradeTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.home = self.root / "home"
        self.destination = self.home / "Library/Input Methods/FluxPinyin.app"
        self.incoming = self.root / "incoming"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub("uname", "echo Darwin")
        self.stub("xattr", "exit 0")
        self.stub("codesign", "exit 0")
        self.stub("ditto", """if [[ $1 == -x ]]; then
  cp -a "${@: -2:1}/FluxPinyin.app" "${@: -1}/"
else
  cp -a "${@: -2:1}" "${@: -1}"
fi""")
        self.stub("plutil", f"exec {shlex.quote(sys.executable)} -c " + shlex.quote(
            "import plistlib, sys; print(plistlib.load(open(sys.argv[1], 'rb'))['CFBundleVersion'])"
        ) + ' "${@: -1}"')
        self.script = self.root / "install_macos.sh"
        text = INSTALLER.read_text()
        self.script.write_text(re.sub(r"/usr/bin/(ditto|xattr|codesign|plutil)\b",
                                      lambda match: shlex.quote(str(self.bin / match[1])), text))

    def stub(self, name, script):
        self.write_executable(self.bin / name, script)

    @staticmethod
    def write_executable(path, script):
        path.write_text("#!/bin/bash\n" + script + "\n")
        path.chmod(0o700)

    def app(self, path, build, installed=False):
        contents = path / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        self.write_executable(contents / "MacOS/FluxPinyin", """
echo "$*" >> "$HOME/host-calls"
case "$1" in
    --register|--check-doubao) exit 0 ;;
    *) exit 1 ;;
esac""")
        self.write_executable(contents / "MacOS/FluxWeTypeWorker", 'echo worker >> "$HOME/host-calls"; exit 1')
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": build}))
        if installed:
            vendor = contents / "Resources/Vendor"
            engine = vendor / "Frameworks/OimeEngine.framework/Versions/A/OimeEngine"
            engine.parent.mkdir(parents=True)
            (vendor / "manifest.json").write_text("{}")
            (vendor / "WeType").mkdir()
            engine.write_text("test core")

    def run_installer(self, *arguments):
        env = dict(os.environ, HOME=str(self.home), PATH=f"{self.bin}:{os.environ['PATH']}")
        return subprocess.run(["/bin/bash", str(self.script), *arguments],
                              capture_output=True, text=True, env=env)

    def install_payload(self, mode):
        payload = self.root / "payload.zip"
        payload.touch()
        # Substitute the synthetic app for the archive at the extraction call.
        script = self.script.read_text().replace('"$payload" "$staging"',
                                                f'{shlex.quote(str(self.incoming))} "$staging"')
        self.script.write_text(script)
        return self.run_installer(mode, str(payload))

    def update(self, installed, incoming):
        self.app(self.destination, installed, installed=True)
        self.app(self.incoming / "FluxPinyin.app", incoming)
        return self.install_payload("--update-payload")

    def assert_host_calls(self, register):
        self.assertEqual((self.home / "host-calls").read_text().splitlines(), ["--check-doubao", register])

    def test_direct_installer_respects_existing_install_lock(self):
        self.app(self.destination, "17", installed=True)
        self.app(self.incoming, "19", installed=True)
        with (self.destination.parent / ".flux-pinyin-install.lock").open("wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_installer(self.incoming)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("另一个", result.stderr)
        info = plistlib.loads((self.destination / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleVersion"], "17")

    def test_full_install_and_reinstall_skip_wetype_probe(self):
        self.app(self.incoming / "FluxPinyin.app", "15", installed=True)
        for register in ("--register", "--register --refresh-host"):
            with self.subTest(register=register):
                result = self.install_payload("--offline-payload")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assert_host_calls(register)
                (self.home / "host-calls").unlink()

    def test_invalid_first_install_stops_before_running_host(self):
        self.app(self.incoming / "FluxPinyin.app", "invalid", installed=True)
        result = self.install_payload("--offline-payload")
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertFalse(self.destination.exists())
        self.assertFalse((self.home / "host-calls").exists())

    def test_install_from_local_build_skips_wetype_probe(self):
        app = self.incoming / "FluxPinyin.app"
        self.app(app, "15", installed=True)
        result = self.run_installer(str(app))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_host_calls("--register")

    def test_input_connection_names_match_the_bundle_identifiers(self):
        for path in ("macos/Info.plist", "tests/CandidateCheck-Info.plist"):
            with self.subTest(path=path):
                info = plistlib.loads((INSTALLER.parents[1] / path).read_bytes())
                self.assertEqual(info["InputMethodConnectionName"], info["CFBundleIdentifier"] + "_Connection")

    def installed_build(self):
        return plistlib.loads((self.destination / "Contents/Info.plist").read_bytes())["CFBundleVersion"]

    def test_older_updater_leaves_newer_installation_intact(self):
        result = self.update("13", "12")
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(self.installed_build(), "13")

    def test_supported_upgrade_reuses_the_existing_core(self):
        result = self.update("09", "13")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.installed_build(), "13")
        self.assert_host_calls("--register --refresh-host")
        engine = self.destination / "Contents/Resources/Vendor/Frameworks/OimeEngine.framework/Versions/A/OimeEngine"
        self.assertEqual(engine.read_text(), "test core")
