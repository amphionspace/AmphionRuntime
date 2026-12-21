# HarmonyOS / OpenHarmony 工具链

本仓库使用 **DevEco CLI + 独立 Command Line Tools（CLT）**，构建和设备测试不再依赖 DevEco Studio 的安装目录。

## 安装

- 系统 Node.js 22+，用于运行 DevEco CLI。
- `@deveco/deveco-cli@1.3.0-stable`（本次迁移固定版本）。
- 官方 [Command Line Tools](https://developer.huawei.com/consumer/cn/download/command-line-tools-for-hmos) 26.0.0+，按本机系统和 CPU 架构下载、解压。
- 独立 JDK 17；CLT 不提供 Studio 的 JBR。
- native 构建还需要 `bash`、`curl`、`unzip`、Meson 与 Ninja（`asr/tools/ensure_agc_build_tools.sh` 要求 Meson 1.7.0、Ninja 1.11.1.x，版本不符时会在仓库 `.venv` 里自动安装一套，不动系统的），不能使用 Android NDK 代替 OHOS 编译器。
- 首次检出先 `git submodule update --init third_party/sherpa-onnx`。`04_build_harmony_so.sh` 调用的 `build-ohos-arm64-v8a.sh` 是上游 sherpa-onnx v1.13.1 自带的脚本（上游提交 e424cc9e），不是本仓补丁生成。
- 签名材料、license 私钥与设备清单放在 `.secure/`，不进 Git：从受限 bundle `team-secure-state-v6` 与 `harmony-demo-license-v2` 恢复，需要 `amphionkeys` 仓库里的团队密钥，步骤见 [tools/assets/README.md](../../tools/assets/README.md)。没有这些材料时只能走到 `build_install_smoke.sh --prepare-only`。

```bash
npm install -g @deveco/deveco-cli@1.3.0-stable
```

需要账号能力时，在自己的终端运行下面的命令。登录页过期后重新运行 `auth login` 即可打开新的页面，无需等待他人重开：

```bash
devecocli auth login
devecocli auth status
```

CLT 下载使用开发者网站的网页登录。macOS 可随时重开固定下载入口：

```bash
open 'https://developer.huawei.com/consumer/cn/download/command-line-tools-for-hmos'
```

官方下载可能需要登录华为开发者账号。CLT 根目录应包含 `version.txt`、`tool/node/`、`ohpm/`、`hvigor/` 和 `sdk/`。推荐解压到 `~/.local/share/harmony/command-line-tools/`；其他位置通过下面的变量指定。CLI 的要求与工具路径依据 [官方包说明](https://www.npmjs.com/package/@deveco/deveco-cli)。

## 环境变量

在仓库根目录执行（路径换成本机实际位置）：

```bash
export DEVECO_CLI_CLT_PATH="$HOME/.local/share/harmony/command-line-tools"
export JAVA_HOME=/path/to/jdk-17
source asr/tools/harmony_env.sh
bash asr/tools/deveco_cli.sh --version
bash asr/tools/deveco_cli.sh device list
```

macOS 使用 Homebrew 安装独立 JDK 的示例：

```bash
brew install openjdk@17
export JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"
```

`harmony_env.sh` 为构建、签名和设备脚本统一设置 CLT 路径，并清除优先级更高的 `DEVECO_CLI_STUDIO_PATH`，防止 CLI 被旧配置切回 Studio。仓库入口关闭 CLI 遥测。`JAVA_HOME` 使用独立 JDK；本地证书、授权及签名口令仍按原流程从 `.secure/` 读取，不提交到仓库。

可显式覆盖 `DEVECO_SDK_HOME`、`OHOS_SDK_NATIVE_DIR`、`HDC`、`LLVM_NM` 和 `HAP_SIGN_TOOL_JAR`。默认 SDK 为 `$DEVECO_CLI_CLT_PATH/sdk`，native 为其 `default/openharmony/native`。Python 设备脚本也直接读取 `DEVECO_CLI_CLT_PATH`，无需依赖当前终端是否已经 source。

## 日常编译

交付验收还需独立保存 OpenHarmony 6.1 / API 23 SDK 的 `es2abc`。它只检查旧编译器兼容性，不替换日常 CLT，也不从 DevEco Studio 安装目录取工具。0.3.19 与 0.3.20 使用公开 SDK 6.1.0.31 的 macOS 版本验证；解压 SDK 的 ETS 组件后，保留 `ets/build-tools/ets-loader/bin/ark/build-mac/` 目录及其中的动态库。

```bash
export HARMONY_API23_ES2ABC=/path/to/api23/ets/build-tools/ets-loader/bin/ark/build-mac/bin/es2abc
python3 delivery/harmony-dingqiao/delivery/verify_harmony_api23_compiler.py \
  --har /path/to/amphion_dingqiao.har --es2abc "$HARMONY_API23_ES2ABC" \
  --report /path/to/new-api23-report.json
```

组包自动执行上述检查；单独验证冻结 HAR 时使用新的报告路径，旧报告不覆盖。判定条件见[验收门禁](../../docs/engineering/ASR_VALIDATION.md)。这项检查不代表客户 Windows 工程已完整编译通过。

先完成下文的 native 与模型准备，再在对应 Harmony 工程目录调用 CLI。CLI 会执行依赖安装和 Hvigor 构建：

```bash
cd delivery/harmony-dingqiao
../../asr/tools/deveco_cli.sh build --product default --modules amphion_asr_demo@default --build-mode debug
../../asr/tools/deveco_cli.sh build --product default --modules sherpa_onnx@default amphion_asr@default amphion_police@default amphion_dingqiao@default --build-mode release
```

TTS 工程使用 `cd tts/harmony`，再执行 `../../asr/tools/deveco_cli.sh build --modules sdk@default --build-mode release`；宿主模块是 `sample@default`。

正式 USB 验收继续使用 `delivery/harmony-dingqiao/delivery/build_install_smoke.sh`（`--build-mode` 只接受 `debug` 或 `diagnostics`，上面的 `release` 是 CLI 直接构建用的）。注意它成功后会把 4 个 HAR 写回 `asr/harmony/sdk*/build/.../outputs` 与派生 sherpa 树、删除同目录其它 `.har`，并把签名 HAP 写回 `samples/dingqiao-demo/entry/build/`；它用 `cp -cR` 整目录拷贝 `asr/harmony/*`，会把 `build/` 缓存一起带走，改了 ArkTS 后先删 `asr/harmony/*/build` 再跑。该脚本及打包门禁直接调用 **CLT 中的 Hvigor、ohpm、hdc 和签名工具**，保留原有 `--no-daemon`、隔离签名、构建身份核对及 SDK 生命周期断言。CLI 的 `run` 冒烟检查不能代替 SDK 验收。

迁移工具链不修改工程的 `compatibleSdkVersion`、`targetSdkVersion`、模型、签名或交付范围。更换 SDK 后新生成的 HAP/HAR 必须按现有规则重新绑定构建身份和相关验收证据，旧二进制的通过结果不能自动用于新产物。

### 已验证的工具组合（2026-09-20）

macOS ARM64：DevEco CLI `1.3.0-stable`、CLT `26.0.0.821`、Hvigor `6.26.4`、ohpm `26.0.0.630`、CLT Node.js `24.14.1`、独立 JDK `17.0.20.1`。

在隔离工程内执行 `devecocli build --product default --modules amphion_asr_demo@default --build-mode debug`，成功生成中英 signed HAP，并通过现有签名、证书链、授权、模型身份与 native ABI 预检。`devecocli device list` 能识别连接的真机。该记录只证明工具链迁移和构建预检，不代替 SDK 生命周期、识别精度或发布真机矩阵。

## 构建 native

```bash
bash asr/tools/03_build_agc_native.sh ohos-arm64-v8a
bash asr/tools/04_build_harmony_so.sh
bash asr/tools/05_package_har_libs.sh
```

`04_build_harmony_so.sh` 会先从固定提交重建 ONNX Runtime 1.24.3，应用
`third_party/patches/onnxruntime-amphion/` 中的 OHOS 补丁和工作线程等待修复，
再让 sherpa C API 对着这份 ORT 的头文件和库编译（sherpa 补丁 `0041`），脚本最后核对
C API 导入的 `OrtGetApiBase@VERS_*` 与运行库导出版本一致。1.24.3 相对 1.16.3 在 Kirin 9020
上把 ASR 编码中位耗时从约 117 ms 降到约 98 ms，166 条真人 PTT 字错率持平略好。
它保留原有公开 spinning 开关和算子计算分工，缩短没有任务时的空转等待，
并在等待并行任务完成时使用条件通知。完成标志与通知由同一互斥锁保护，
调用方必须等最后一个通知者退出后才能复用或释放状态。
源码取固定提交的 GitHub 归档并核对其内嵌提交号，其余依赖（含 Eigen、主机 protoc）按 1.24.3
自带 `cmake/deps.txt` 下载并核对 sha1；构建参数见 `harmony_onnxruntime_flags.cmake`。
首次构建需要下载依赖，GitHub 访问慢时可设 `AMPHION_GITHUB_MIRROR`（下载地址前缀，校验不变），
后续使用 `third_party/.derived/` 下的构建目录。
输出旁的 `libonnxruntime.provenance.json` 记录源码、补丁、编译器和库哈希；
HAP/HAR 仍须通过原有构建身份与真机门禁。

构建前会使用主机 `c++` 执行 `verify_harmony_ort_completion.py`，从实际补丁源码
提取完成方法与通知代码，检查延迟、倒序完成、撤销、丢唤醒、状态复用与等待 CPU 开销。
该检查隔离完成状态机，不能代替真机线程池、SDK 回调和资源验收。

产物：

```text
third_party/.derived/sherpa-onnx/build-ohos-arm64-v8a/install/lib/libsherpa-onnx-c-api.so
third_party/.derived/sherpa-onnx/build-ohos-arm64-v8a/install/lib/libonnxruntime.so
asr/native/audio-processing/build-ohos-arm64-v8a/libamphion_audio_processing.so
asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/
third_party/.derived/sherpa-onnx/harmony-os/SherpaOnnxHar/sherpa_onnx/src/main/cpp/libs/arm64-v8a/
```

`05_package_har_libs.sh` 会把派生树 `install/lib` 里的 `libsherpa-onnx-c-api.so` 和 `libonnxruntime.so` 一起拷进上面两个目录；两者必须同批构建、一起替换（符号版本不同，只换一个会加载失败）。`install/lib` 的 ONNX Runtime 就是本仓自编版，`libonnxruntime.provenance.json` 记录其哈希，打包后核对 `asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libonnxruntime.so` 的 SHA-256 与 provenance 一致。派生树里这两个 libs 目录不被 git 跟踪，不会触发 `prepare_sherpa_source.sh` 的"tracked modifications"校验。

## 模型预优化与资源打包

```bash
bash asr/tools/08_pack_harmony_assets.sh
```

该脚本不依赖 Android assets，会直接从以下默认目录组装五类模型：

- 中英：`asr/tools/demo-model/amphion-zh-en-police-179m-1.4.0-chunk32-lc256-edge-transducer`（[恢复说明](demo-model/README.md)）
- 粤英：`asr/tools/demo-model/yueen`
- 标点：`asr/tools/punct-model/...-int8`
- ITN：`asr/tools/weitn-fsts-v2`（保留“啊、呃”）
- VAD：`asr/tools/vad-model/silero_vad.onnx`

当前中英模型使用 FP32 `encoder.onnx`、`decoder.onnx` 和 `joiner.onnx`。构建时会并行把
三张图和标点图转换成 ORT FlatBuffer；运行期沿用历史文件名，名称中的 `int8` 不代表当前模型精度：

```text
zh-en/v1/{encoder.int8.ort,decoder.ort,joiner.int8.ort}
punct-zhen/v1/model.int8.ort
```

转换器固定使用 `onnxruntime==1.16.3`、`onnx==1.15.0`、`numpy==1.26.4`、CPU EP、ARM target 和 Fixed
全图优化；ARM target 会禁用 `NchwcTransformer`。脚本会覆盖外部同名环境变量，
防止转换级别被意外降级。首次执行自动创建
`.venv-harmony-ort-1.16.3`，转换结果按源文件 SHA-256 缓存在
`.cache/harmony-ort-1.16.3`。后续模型未变化时直接命中缓存。

粤英、ITN 与 VAD 保持原格式。脚本先在临时目录构建并校验 manifest v2（包含源/输出
SHA-256、格式和转换器信息），通过后才原子替换 Harmony `rawfile` 目录。

自定义模型或复用已有转换环境：

```bash
ZH_EN_DIR=/path/to/zhen \
HARMONY_ORT_PYTHON=/path/to/venv/bin/python \
bash asr/tools/08_pack_harmony_assets.sh
```
