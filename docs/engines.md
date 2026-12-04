# 文字内核与功能范围

流式拼音负责输入会话、标点和原生候选窗，候选内容来自选中的文字内核。相同的拼写在豆包和微信中可以有不同的排序。

## 内核来源

| 版本 | 提取结果 |
| --- | --- |
| 豆包 1.1.2 / 1010204 | `OimeEngine.framework`、3 项链接依赖和框架资源。排除了 ASR 目录、安装器、更新器和设置程序 |
| 微信 3.0.3 / 697 | 原版 Mach-O 主程序的架构切片、全拼与双拼使用的词库和模型。切片字节保持原样，运行时只初始化文本接口 |

豆包在宿主进程内加载。微信的文字入口静态链接在原版 Mach-O 主程序中，打包时会调整模块的装载信息。独立工作进程只初始化文字入口，通过本机管道与宿主通信。

提取工具核对官方 ZIP 的 SHA-256、架构和符号。以下命令可检查指定架构并打印清单，追加 `--out vendor-runtime` 可将组件及 `manifest.json` 写入新目录。[版本、下载地址与校验值](../tools/vendor_cores.py)

```sh
python3 tools/vendor_cores.py wetype /path/to/official-WeType.zip --arch arm64
```

## 当前接入的能力

| 功能 | 豆包 1.1.2 | 微信 3.0.3 |
| --- | --- | --- |
| 全拼、小鹤双拼、常用词句、改码与选词 | 已验证。原版 Framework 本地运行 | 原版文字引擎在本机 macOS 进程运行 |
| 预编辑及候选翻页 | 显示原码，调用内核翻页 | 有分段预编辑时使用内核返回的显示文本，宿主对返回的候选分页 |
| 本地词典和用户状态 | 加载官方词库，给内核提供独立用户目录 | 加载官方词库，原版 worker 使用独立状态目录 |

两者目前都未接入用户词编辑和同步、上屏后联想、云候选、AI、翻译、推荐表情、剪贴板或语音。拼音方案提供全拼和小鹤双拼，没有独立的简拼或模糊音开关，也没有五笔或手写模式。

中文标点、中英切换、提交原码和候选窗交互由宿主提供。词频是否能跨进程保留、简拼和模糊拼音在默认模型下命中哪些词、逐段上屏覆盖哪些情况，仍需独立语料验证。

## 网络和数据

- **豆包**。原版 `OimeEngine.framework` 在 arm64 和 x86_64 都链接 `libime_net_sdk.dylib`，并保留网络接口。宿主把会话 LLM 参数设为 `0`，前文传空，没有接入登录、云候选和云词库界面。仓库提供在网络受限的进程中验证全拼、小鹤和选词的测试。当前正常安装的宿主没有出站拦截，断网可用性不能覆盖闭源依赖在所有条件下的连接行为。[豆包官方隐私政策](https://lf3-cdn-tos.draftstatic.com/obj/ies-hotsoon-draft/wave_ime/ime_privacy_policy.html)
- **微信**。本机工作进程在禁止网络访问的 macOS 沙盒中运行，拼音和候选只通过本机管道传输。宿主接入文字候选和选词。

## 语音调研

流式拼音目前提供文字输入。下表记录官方组件和系统 API 的语音能力，供查阅来源时参考。

| 来源 | 现有证据 | 当前状态 |
| --- | --- | --- |
| 豆包原版 | Framework 保留 ASR 入口。官方包的 `asr/` 有 3 个资源，共约 6.9 MiB。官方产品的隐私政策描述了云端转写和文本优化 | 文本提取明确排除 `asr/`。未接入麦克风和语音调用，现有符号无法证明普通话可完整离线转写 |
| 微信原版 | 两种架构的 Mach-O 都保留开始会话、送 PCM、VAD 和结果等语音接口。官方包有本地 VAD 模型，用于检测说话。WeTypeX 有独立 `voice-service`。微信 Mac 隐私政策注明语音发往腾讯实时处理 | 当前只初始化文字入口。未提取 VAD 资源，语音功能未接入 |
| macOS 本地语音 | macOS 26 可评估 `SpeechAnalyzer` / `SpeechTranscriber`。识别在设备端进行。支持的硬件和语言须运行时检查，缺少的模型可能需要先下载 | 可作为独立语音入口。旧版本可使用系统听写，或评估支持设备端识别的 `SFSpeechRecognizer` |

[豆包语音政策](https://lf3-cdn-tos.draftstatic.com/obj/ies-hotsoon-draft/wave_ime/ime_privacy_policy.html) · [微信 Mac 语音政策](https://wxkeyboardcms-1258476243.file.myqcloud.com/page/article/index/11.html) · [Apple 设备端语音](https://developer.apple.com/videos/play/wwdc2025/277/) · [WeTypeX 语音源码](https://github.com/panxuc/fcitx5-wetypex/blob/7ba3446e789143e9c0cf20f7afdada298acb0d71/src/backend/native_voice.hpp)
