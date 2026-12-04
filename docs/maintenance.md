# 构建、验证和发布

日常开发和发布都以 `main` 为基准。下面的命令从仓库根目录运行。普通安装与升级使用[安装指南](../README.md)。

## 本地构建和安装

在 macOS 13 或以上版本安装 Xcode Command Line Tools 和 Python 3.9 或以上版本。先切换到 ABC，再运行 `make install-local`。这个目标只构建本机架构，把应用装到 `~/Library/Input Methods/FluxPinyin.app`，不需要发布私钥。

脚本优先复用本机完整的双内核。否则先找 `~/Downloads` 中与架构匹配的 0.1.14 或 0.1.13 完整包，再按需从两家官网下载。要手动指定离线包，使用下面的命令。脚本会核对该架构的 SHA-256。[可用的完整包及校验值](../tools/install_local.py)

```sh
make install-local FULL_INSTALLER="/完整路径/安装包.zip"
```

只安装豆包时运行 `make install`。已有对应的官方 ZIP 时，可用 `make install DOUBAO_ZIP=/path/to/Doubao.zip`。已有编译好的宿主时，可直接运行 `./tools/install_macos.sh /path/to/FluxPinyin.app /path/to/Doubao.zip`。[固定版本的豆包官方 ZIP](https://lf-wave.doubaocdn.com/obj/doubao-ime/app/macos/DoubaoImeInstaller_v1010204_release.zip)

## 检查已安装的输入法

```sh
app="$HOME/Library/Input Methods/FluxPinyin.app/Contents/MacOS/FluxPinyin"
"$app" --status
"$app" --check-doubao
"$app" --check-wetype
```

`--status` 报告输入源是否注册、启用和选中。后两条分别检查已安装的内核。安装器在替换旧版前会做豆包自检，微信的选词自检可用上述命令单独运行。

## 运行测试

通用测试运行 `make test`。GitHub Actions 已暂停，工作流文件中保留了恢复触发器用的注释。[工作流配置](../.github/workflows)

在有图形桌面的 Mac 上，构建宿主、检查签名并运行原生候选窗和协议测试。设置下面的环境变量还能让通用测试覆盖 macOS 更新包的验证逻辑。

```sh
make macos-check macos-installer
FLUX_MACOS_UPDATE_CHECK="$PWD/build/flux-candidate-check" make test
build/flux-candidate-check
build/flux-engine-check wetype "$PWD/tests/wetype_protocol_fixture.py"
```

要验证实际安装的输入源，先启用流式拼音，选择中文模式、豆包内核和全拼。桌面测试会打开测试窗口、发送按键并切换拼音方案，检查首键候选、上屏，以及在两个窗口之间切换后能否继续输入。

```sh
make build/flux-inputsource-check
bash tests/run_macos_desktop.sh build/flux-inputsource-check
```

## 打包和发布

发布新版本时，在 `macos/Info.plist` 设置显示版本并递增 `CFBundleVersion`。菜单更新根据构建号判断是否有新版。[版本配置](../macos/Info.plist)

构建发行版时，在本地发布环境设置 `FLUX_UPDATE_DOWNLOAD_URL`，值为用户可直接下载更新 ZIP 的固定 HTTPS 地址。把同一地址用于完整安装包和后续轻量包，菜单才会持续提供更新。留空时，构建的输入法隐藏「检查更新…」。已安装的发行版会继续使用构建时写入的地址。

在 macOS 上运行以下命令可构建图形离线安装包和签名更新包。

```sh
make macos macos-installer BUILD=build/full-universal MACOS_ARCH_FLAGS="-arch arm64 -arch x86_64"
python3 tools/package_cores.py macos --app build/full-universal/FluxPinyin.app \
  --installer build/full-universal/flux-installer \
  --archive /path/to/official-Doubao.zip \
  --wetype-archive /path/to/official-WeType.zip --out build/FluxPinyin-Installer.zip
make macos-update FLUX_UPDATE_SIGNING_KEY=/path/to/release-key.pem
```

完整安装包包含两个文字内核。打包时使用固定版本的官方 ZIP，并为输出选择尚不存在的文件名。验证首次安装时，解压生成的 ZIP，双击「安装流式拼音」即可离线安装到当前账户。[内核版本与来源](engines.md)

把 `build/FluxPinyin-macOS-Update.zip` 部署到配置的地址。匿名下载后运行 `shasum -a 256`，核对结果与构建输出一致。发布私钥由维护者单独保管。独立发行版应将匹配自己签名私钥的 RSA 公钥写入 `macos/Info.plist` 的 `FluxUpdatePublicKey`。

验证升级时，在已配置该地址的旧版输入法菜单中点「检查更新…」。也可以手动解压轻量更新包，双击「更新流式拼音」。更新器会复用本机已安装的文字内核。

## 性能测量

豆包适配器在内存中短暂保存候选用于重复拼写的预览，并在按键间隙用原版内核准备实际选词。微信在同一拼音方案下复用本机工作进程和已初始化的会话。

[macOS 性能工作流](../.github/workflows/performance.yml) 在同一台机器上对比豆包预览关闭和开启。微信用本机 macOS 工作进程重放 [28 条测试语料](../tests/performance.tsv)。默认连续发键，加入 `--interval-ms 25` 可以测有按键间隔的场景。带间隔时，整词耗时统计按键和选词的等待时间之和，排除人为加入的间隔。

```sh
app="$HOME/Library/Input Methods/FluxPinyin.app/Contents"
python3 tools/benchmark_wetype.py --host "$app/MacOS/FluxWeTypeWorker" \
  --runtime "$app/Resources/Vendor/WeType/$(uname -m)" --rounds 8
```

结果包括首次出候选、首轮按键、重复按键、选词及整词耗时，也检查验证词是否按预期上屏。计时包含 Mac 本机管道的往返。候选窗首帧耗时需要另外测量。

实机可以用 `defaults write com.astkaasa.inputmethod.FluxPinyin TraceInput -bool true` 开启 Instruments 的键入计时，在下次启动输入法时生效。`Conversion finished` 标记内核及会话处理完成，`Key to IMK update` 包含预编辑和候选浮层的更新。事件不记录键值或候选文本。用 `defaults delete com.astkaasa.inputmethod.FluxPinyin TraceInput` 关闭。实际候选窗首帧还需结合屏幕观测或系统合成器轨迹单独比较。[Apple Instruments 性能记录](https://developer.apple.com/documentation/os/recording-performance-data)
