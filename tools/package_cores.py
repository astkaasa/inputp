#!/usr/bin/env python3
"""Build offline archives from the version-pinned original cores."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile

from macho import read_slices
from prepare_wetype_macos import prepare as prepare_macos_wetype
import vendor_cores


TOOLS = Path(__file__).resolve().parent

MACOS_INSTRUCTIONS = """流式拼音离线安装包

1. 把当前输入法切到 ABC，完整解压这个文件夹。
2. 双击 Install.command。脚本会签名并检查包内的豆包内核，再安装到当前用户的输入法目录。
3. 在「系统设置 → 键盘 → 文本输入 → 编辑 → 添加」下添加「流式拼音」。
4. 从菜单栏选中流式拼音，先用「豆包原版内核」和「全拼」。
   在文本编辑中键入 nihao 后按空格，应提交「你好」。

如果列表里没有流式拼音，注销再登录后重试。包内已带豆包内核，安装时无需下载或编译。
"""

def macos_architectures(executable):
    with executable.open("rb") as binary:
        slices = read_slices(binary, executable.stat().st_size)
    architectures = sorted({item.architecture for item in slices if item.file_type == "executable"})
    if not architectures or not set(architectures) <= {"arm64", "x86_64"}:
        raise ValueError(f"provide an arm64 or x86_64 Mach-O executable for {executable}")
    return architectures


def macos_payload(args, app):
    architectures = macos_architectures(args.app / "Contents/MacOS/FluxPinyin")
    if args.installer and macos_architectures(args.installer) != architectures:
        raise ValueError("the installer and input method must support the same architectures")
    shutil.copytree(args.app, app, symlinks=True)
    vendor = app / "Contents/Resources/Vendor"
    if args.doubao_app:
        source = args.doubao_app / "Contents/Resources/Vendor"
        manifest = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
        if (manifest["archive_sha256"] != vendor_cores.PROFILES["doubao"]["sha256"]
                or manifest["vendor"] != "doubao"
                or manifest["host_architectures"] != architectures):
            raise ValueError("the existing app lacks the pinned Doubao payload for the requested architectures")
        engine = source / "Frameworks" / vendor_cores.DOUBAO_ENGINE
        if vendor_cores.digest(engine) != manifest["engine_sha256"]:
            raise ValueError("the existing Doubao framework does not match its extraction manifest")
        shutil.copytree(source / "Frameworks", vendor / "Frameworks", symlinks=True)
        shutil.copy2(source / "manifest.json", vendor / "manifest.json")
    else:
        manifest = vendor_cores.run("doubao", args.archive, architectures[0], vendor)
        for architecture in architectures[1:]:
            other = vendor_cores.run("doubao", args.archive, architecture, None)
            if other["dependencies"] != manifest["dependencies"]:
                raise ValueError("the Doubao framework dependencies differ across host architectures")
        manifest["host_architectures"] = architectures
        (vendor / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    if args.wetype_archive:
        worker = app / "Contents/MacOS/FluxWeTypeWorker"
        if macos_architectures(worker) != architectures:
            raise ValueError("the WeType worker and input method must support the same architectures")
        macos_wetype_payload(args.wetype_archive, vendor / "WeType", architectures)


def macos_wetype_payload(archive, output, architectures):
    if sys.platform != "darwin":
        raise ValueError("signing the original WeType module and its dependencies requires macOS")
    for index, architecture in enumerate(architectures):
        runtime = output / architecture
        prepare_macos_wetype(archive, architecture, runtime)
        for name in ("dicts.txt", "resources", "Frameworks"):
            resource = runtime / name
            shared = output / name
            if index == 0:
                resource.rename(shared)
            elif resource.is_dir():
                shutil.rmtree(resource)
            else:
                resource.unlink()
            resource.symlink_to(Path("..") / name, target_is_directory=shared.is_dir())
    modules = [output / architecture / "engine.bundle" for architecture in architectures]
    frameworks = [path for path in (output / "Frameworks").rglob("*") if path.is_file()]
    for executable in frameworks + modules:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(executable)], check=True)


def macos(args, root):
    macos_payload(args, root / "FluxPinyin.app")
    installer = root / "Install.command"
    shutil.copy2(TOOLS / "install_macos.sh", installer)
    installer.chmod(0o755)
    (root / "README.txt").write_text(MACOS_INSTRUCTIONS, encoding="utf-8")


def prepare_macos_installer(args, temporary):
    app = temporary / "FluxPinyin.app"
    update = args.reuse_installed_cores
    if update:
        architectures = macos_architectures(args.app / "Contents/MacOS/FluxPinyin")
        if any(macos_architectures(executable) != architectures for executable in (
                args.installer, args.app / "Contents/MacOS/FluxWeTypeWorker")):
            raise ValueError("the updater, host and WeType worker must support the same architectures")
        vendor = args.app / "Contents/Resources/Vendor"
        if vendor.exists() or vendor.is_symlink():
            raise ValueError("build the update from an app without bundled vendor cores")
        shutil.copytree(args.app, app, symlinks=True)
    else:
        macos_payload(args, app)
    name = "Update Flux Pinyin" if update else "Install Flux Pinyin"
    bundle = temporary / f"{name}.app"
    contents = bundle / "Contents"
    executables = contents / "MacOS"
    executables.mkdir(parents=True)
    shutil.copy2(args.installer, executables / "FluxPinyinInstaller")
    resources = contents / "Resources"
    resources.mkdir()
    shutil.copy2(TOOLS / "install_macos.sh", resources / "install_macos.sh")
    with (app / "Contents/Info.plist").open("rb") as source:
        metadata = plistlib.load(source)
    with (contents / "Info.plist").open("wb") as info:
        plistlib.dump({
            "CFBundleIdentifier": "com.astkaasa.FluxPinyin.Updater" if update else "com.astkaasa.FluxPinyin.Installer",
            "CFBundleName": name,
            "CFBundleDisplayName": "更新流式拼音" if update else "安装流式拼音",
            "CFBundleExecutable": "FluxPinyinInstaller",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": metadata["CFBundleShortVersionString"],
            "CFBundleVersion": metadata["CFBundleVersion"],
            "LSMinimumSystemVersion": metadata["LSMinimumSystemVersion"],
            "NSPrincipalClass": "NSApplication",
        }, info)
    payload = resources / ("FluxPinyin-Update.zip" if update else "FluxPinyin.zip")
    return app, bundle, payload


def macos_graphical(args, temporary, output):
    if sys.platform != "darwin":
        raise ValueError("building the signed graphical installer requires macOS")
    app, bundle, payload = prepare_macos_installer(args, temporary)
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", str(app),
                    str(payload)], check=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(bundle)], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", str(bundle)], check=True)
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", str(bundle), str(output)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    mac = modes.add_parser("macos", help="bundle a built Mac host for installation or update")
    mac.add_argument("--app", type=Path, required=True)
    mac.add_argument("--installer", type=Path, help="the built flux-installer binary for a graphical package")
    mac.add_argument("--wetype-archive", type=Path, help="bundle the pinned original WeType for local macOS use")
    doubao = mac.add_mutually_exclusive_group(required=True)
    doubao.add_argument("--archive", type=Path, help="the pinned official Doubao ZIP")
    doubao.add_argument("--doubao-app", type=Path, help="reuse a hash-verified Doubao payload from an earlier installer")
    doubao.add_argument("--reuse-installed-cores", action="store_true",
                        help="build a small graphical update that reuses the current user's installed cores")
    mac.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.reuse_installed_cores and (not args.installer or args.wetype_archive):
        parser.error("--reuse-installed-cores requires --installer and cannot bundle a WeType archive")

    try:
        output = args.out.absolute()
        if output.suffix != ".zip" or output.exists() or output.is_symlink():
            raise ValueError("provide a new .zip output path")
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".flux-package-", dir=output.parent) as directory:
            temporary = Path(directory)
            packed = temporary / "package.zip"
            if args.installer:
                macos_graphical(args, temporary, packed)
            else:
                name = "FluxPinyin-macOS"
                root = temporary / name
                root.mkdir()
                macos(args, root)
                # Zip symlinks as symlinks so the macOS framework layout survives.
                subprocess.run(["zip", "-qry", str(packed), name], cwd=temporary, check=True)
            with zipfile.ZipFile(packed) as archive:
                expanded = sum(item.file_size for item in archive.infolist())
            os.link(packed, output)
        print(f"{output} ({output.stat().st_size} bytes compressed, {expanded} bytes expanded)")
    except (OSError, ValueError, KeyError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
