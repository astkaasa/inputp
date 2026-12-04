"""Install a locally built macOS host with both text engines."""
import argparse
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import zipfile

import download_wetype
import package_cores
import vendor_cores


# These complete installers are offline sources for the pinned text engines.
FULL_INSTALLERS = {
    "arm64": {
        "FluxPinyin-0.1.14-macOS-AppleSilicon-Installer.zip": "3483b9e060b92c3edfb8dd93d206b3b1c1583fe8f5bf2de2f13617755624a355",
        "FluxPinyin-0.1.13-macOS-AppleSilicon-Installer.zip": "7187338e96f688f98b6caa9a6843e3b4f98b7baf27f51528769bc26def7cbef8",
    },
    "x86_64": {
        "FluxPinyin-0.1.14-macOS-Intel-Installer.zip": "13ae94885336a18b8338296abdf9af79f292089caccea39cc6b83575ca8060dd",
        "FluxPinyin-0.1.13-macOS-Intel-Installer.zip": "de26060b47a9091c78817ecd8e726790586286648e0cfa5725ae5c9d8c59142b",
    },
}
VENDOR = Path("Contents/Resources/Vendor")


def has_cores(vendor, arch):
    frameworks = vendor / "Frameworks"
    runtime = vendor / "WeType" / arch
    return ((frameworks / vendor_cores.DOUBAO_RESOURCES).is_dir()
            and (runtime / "resources").is_dir()
            and (runtime / "Frameworks").is_dir()
            and all(path.is_file() for path in (
                vendor / "manifest.json", frameworks / vendor_cores.DOUBAO_ENGINE,
                runtime / "engine.bundle", runtime / "initializers.json", runtime / "dicts.txt",
            )))


def prepare_host(host, destination, installed, arch, full_zip):
    installers = FULL_INSTALLERS[arch]
    if full_zip is None and has_cores(installed, arch):
        print("复用当前账户已安装的双内核。", flush=True)
        subprocess.run(["/usr/bin/ditto", host, destination], check=True)
        subprocess.run(["/usr/bin/ditto", installed, destination / VENDOR], check=True)
        return
    if full_zip is None:
        downloads = Path.home() / "Downloads"
        for name in installers:
            if (downloads / name).is_file():
                full_zip = downloads / name
                break
    if full_zip is not None:
        if vendor_cores.digest(full_zip) not in installers.values():
            raise ValueError(f"完整包与此架构的校验值不符，请使用 {next(iter(installers))}")
        print(f"从 {full_zip.name} 提取双内核。", flush=True)
        subprocess.run(["/usr/bin/ditto", host, destination], check=True)
        payload = destination.parent / "cores.zip"
        with zipfile.ZipFile(full_zip) as outer, outer.open("Install Flux Pinyin.app/Contents/Resources/FluxPinyin.zip") as source:
            with payload.open("wb") as output:
                shutil.copyfileobj(source, output)
        subprocess.run(["/usr/bin/unzip", "-qo", payload, f"FluxPinyin.app/{VENDOR}/*"],
                       cwd=destination.parent, check=True)
        return

    print("首次构建，下载并核对豆包和微信的官方安装包。", flush=True)
    doubao = destination.parent / "Doubao.zip"
    wetype = destination.parent / "WeType.zip"
    subprocess.run(["curl", "-fL", "--retry", "2", "--connect-timeout", "15", "--max-time", "300",
                    "-o", doubao, vendor_cores.PROFILES["doubao"]["url"]], check=True)
    download_wetype.download(wetype)
    args = SimpleNamespace(app=host, arch=arch, installer=None, archive=doubao, doubao_app=None,
                           wetype_archive=wetype, reuse_installed_cores=False, strip_wetype_symbols=False,
                           omit_wetype_gpu_model=False, omit_doubao_wubi_stroke=False)
    package_cores.macos_payload(args, destination)


def install(host, full_zip):
    if sys.platform != "darwin":
        raise ValueError("本地安装需要 macOS。")
    slices = package_cores.macos_architectures(host / "Contents/MacOS/FluxPinyin")
    if len(slices) != 1:
        raise ValueError("请用 make install-local 构建本机架构。")
    arch = slices[0]
    directory = Path.home() / "Library/Input Methods"
    directory.mkdir(parents=True, exist_ok=True)
    lock = os.open(directory / ".flux-pinyin-install.lock", os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock, "w") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("另一个安装器正在运行，完成后再试。") from None
        with TemporaryDirectory(prefix="flux-local-") as tmp:
            app = Path(tmp) / "FluxPinyin.app"
            prepare_host(host, app, directory / "FluxPinyin.app" / VENDOR, arch, full_zip)
            if not has_cores(app / VENDOR, arch):
                raise ValueError("缺少本机的豆包或微信内核，无法安装。")
            subprocess.run(["/bin/bash", Path(__file__).with_name("install_macos.sh"), "--locked", app],
                           pass_fds=(handle.fileno(),), check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=Path)
    parser.add_argument("--full-installer", type=Path)
    args = parser.parse_args()
    try:
        install(args.host.resolve(), args.full_installer)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as exc:
        parser.exit(1, f"{exc}\n")
