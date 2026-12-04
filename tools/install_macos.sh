#!/bin/bash
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
    echo "macOS is required." >&2
    exit 2
fi
install_dir="$HOME/Library/Input Methods"
mkdir -p "$install_dir"
if [[ ${1:-} == --locked ]]; then
    shift
else
    # macOS ships Perl with flock. Keep the descriptor open across exec so
    # Finder, shell installs and install-local all serialize the same swap.
    exec /usr/bin/perl -MFcntl=:DEFAULT,:flock,F_SETFD -e '
        my $path = shift;
        sysopen(my $lock, $path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600) or die "$path: $!";
        flock($lock, LOCK_EX | LOCK_NB) or die "另一个流式拼音安装器正在运行。\n";
        defined fcntl($lock, F_SETFD, 0) or die "fcntl: $!";
        exec "/bin/bash", $ARGV[0], "--locked", @ARGV[1..$#ARGV] or die "exec: $!";
    ' "$install_dir/.flux-pinyin-install.lock" "$0" "$@"
fi
if [[ $# -gt 2 ]]; then
    echo "Usage: make install [DOUBAO_ZIP=/path/to/official-Doubao.zip]" >&2
    exit 2
fi

script_dir=$(cd "$(dirname "$0")" && pwd)
app=${1:-"$script_dir/FluxPinyin.app"}
archive=${2:-}
payload=
update=0
if [[ ${1:-} == --offline-payload || ${1:-} == --update-payload ]]; then
    if [[ $# != 2 || ! -f "$2" ]]; then
        echo "安装器内的离线文件不完整。请重新下载整个安装包。" >&2
        exit 2
    fi
    payload=$2
    archive=
    if [[ $1 == --update-payload ]]; then update=1; fi
elif [[ ! -x "$app/Contents/MacOS/FluxPinyin" ]]; then
    echo "找不到流式拼音宿主。请完整解压安装包。" >&2
    exit 2
fi
if [[ -n "$archive" && ! -f "$archive" ]]; then
    echo "豆包官方安装包不存在：$archive" >&2
    exit 2
fi
repository=$(cd "$script_dir/.." && pwd)
destination="$install_dir/FluxPinyin.app"
staging=$(mktemp -d "$install_dir/.flux-pinyin.XXXXXX")
cleanup() {
    if [[ ( -e "$staging/previous.app" || -L "$staging/previous.app" ) && ! -e "$destination" && ! -L "$destination" ]]; then
        if ! mv "$staging/previous.app" "$destination"; then
            echo "无法恢复原安装。旧版保存在 $staging/previous.app" >&2
            return
        fi
    fi
    rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
staged_app="$staging/FluxPinyin.app"
if [[ -n "$payload" ]]; then
    /usr/bin/ditto -x -k --noqtn "$payload" "$staging"
    app="$staged_app"
fi
new_build=$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist" 2>/dev/null) || new_build=
if [[ ! $new_build =~ ^[0-9]{1,9}$ ]]; then
    echo "安装包缺少有效的版本号。" >&2
    exit 65
fi
if [[ -f "$destination/Contents/Info.plist" ]]; then
    installed_build=$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$destination/Contents/Info.plist" 2>/dev/null) || installed_build=
    if [[ $installed_build =~ ^[0-9]{1,9}$ ]] && (( 10#$new_build < 10#$installed_build )); then
        echo "已安装的流式拼音版本更新，请使用最新版安装包。" >&2
        exit 65
    fi
fi
vendor="$app/Contents/Resources/Vendor"
if [[ $update == 1 ]]; then
    installed_vendor="$destination/Contents/Resources/Vendor"
    if [[ ! -x "$destination/Contents/MacOS/FluxPinyin" || ! -f "$installed_vendor/manifest.json" ||
          ! -f "$installed_vendor/Frameworks/OimeEngine.framework/Versions/A/OimeEngine" ]]; then
        echo "没有找到可复用的流式拼音文字内核。请先使用完整安装包。" >&2
        exit 66
    fi
    if [[ ! -x "$staged_app/Contents/MacOS/FluxPinyin" || -e "$vendor" || -L "$vendor" ]]; then
        echo "更新包内容不完整。请重新下载更新包。" >&2
        exit 66
    fi
    /usr/bin/ditto --noqtn "$installed_vendor" "$vendor"
fi
bundled=0
if [[ -x "$app/Contents/MacOS/FluxPinyin" && -f "$vendor/manifest.json" &&
    -f "$vendor/Frameworks/OimeEngine.framework/Versions/A/OimeEngine" ]]; then
    bundled=1
fi
if [[ $bundled == 1 && -n "$archive" ]]; then
    echo "这个应用已经内置豆包内核，直接运行安装脚本即可。" >&2
    exit 2
fi
if [[ $bundled == 0 && ( $# == 0 || -n "$payload" ) ]]; then
    echo "离线安装包的豆包内核不完整。请重新下载安装包。" >&2
    exit 2
fi
if [[ $bundled == 0 && -z "$archive" ]]; then
    archive="$staging/Doubao.zip"
    url=$(PYTHONPATH="$repository/tools" python3 -c 'from vendor_cores import PROFILES
print(PROFILES["doubao"]["url"])')
    echo "正在下载用于提取内核的豆包官方安装包。"
    curl --fail --location --retry 2 --connect-timeout 15 --max-time 240 -o "$archive" "$url"
fi
if [[ -z "$payload" ]]; then
    /usr/bin/ditto --noqtn "$app" "$staged_app"
fi
if [[ $bundled == 0 ]]; then
    python3 "$repository/tools/vendor_cores.py" doubao "$archive" --arch "$(uname -m)" \
        --out "$staged_app/Contents/Resources/Vendor" >/dev/null
fi
# Some copies retain quarantine on individual members. Clear that attribute
# only on the staging copy, without following symlinks out of the bundle.
/usr/bin/xattr -d -r -s com.apple.quarantine "$staged_app" 2>/dev/null || true
if /usr/bin/xattr -r -s "$staged_app" | grep -E '(^|: )com\.apple\.quarantine$' >/dev/null; then
    echo "安装临时副本仍带有下载隔离标记，未替换旧版。" >&2
    exit 1
fi
wetype="$staged_app/Contents/Resources/Vendor/WeType"
if [[ -e "$wetype" || -L "$wetype" ]]; then
    /usr/bin/codesign --force --sign - "$staged_app/Contents/MacOS/FluxWeTypeWorker"
    if [[ $update == 0 ]]; then
        find "$wetype" -type f \( -path "$wetype/Frameworks/*" -o -name engine.bundle \) \
            -exec /usr/bin/codesign --force --sign - {} +
    fi
fi
/usr/bin/codesign --force --sign - "$staged_app"
/usr/bin/codesign --verify --strict --all-architectures "$staged_app"
check_status=0
"$staged_app/Contents/MacOS/FluxPinyin" --check-doubao || check_status=$?
if [[ $check_status != 0 ]]; then
    echo "安装自检未通过（退出码 $check_status），原有安装未被替换。" >&2
    if [[ $check_status == 137 ]]; then
        echo "macOS 终止了自检。系统版本 $(sw_vers -productVersion)，架构 $(uname -m)。" >&2
        /usr/bin/log show --last 1m --style compact --predicate \
            '(process == "syspolicyd" OR process == "amfid" OR process == "kernel") AND eventMessage CONTAINS[c] "FluxPinyin"' \
            2>/dev/null | tail -8 >&2 || true
    fi
    exit "$check_status"
fi
had_previous=0
if [[ -e "$destination" || -L "$destination" ]]; then
    mv "$destination" "$staging/previous.app"
    had_previous=1
fi
mv "$staged_app" "$destination"
echo "已安装到 $destination"
register_args=(--register)
if [[ $had_previous == 1 ]]; then
    register_args+=(--refresh-host)
fi
if ! "$destination/Contents/MacOS/FluxPinyin" "${register_args[@]}"; then
    echo "请在「系统设置 → 键盘 → 文本输入 → 编辑 → 添加」中添加简体中文下的「流式拼音」。列表里没有时，注销再登录后重试。" >&2
    # The graphical installer displays a successful installation with one
    # remaining step when the system input-source list is still stale.
    if [[ -n "$payload" ]]; then exit 75; fi
fi
