# AmphionRuntime

AmphionRuntime 是 Amphion 端侧与服务端语音运行时仓库。仓库按能力纵切组织，当前覆盖 ASR、TTS、鼎桥客户交付工程，以及 ASR WebSocket 服务。底层推理引擎基于 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)。

sherpa-onnx 通过 git submodule 固定上游提交。项目补丁保存在 [third_party/patches/sherpa-amphion](third_party/patches/sherpa-amphion/README.md)，由 `asr/tools/prepare_sherpa_source.sh` 应用到隔离的构建源码目录；不得把仅存在于本机的提交写入 submodule 指针。适合上游的改动仍应回馈上游。

## 仓库布局

```
amphion-runtime/
├── README.md                    # 本文件
├── LICENSE                      # 完整 Apache 2.0 正文
├── NOTICE                       # 第三方依赖声明（含 sherpa-onnx 引用关系）
├── .gitmodules                  # third_party/sherpa-onnx 上游地址
│
├── asr/                         # ASR 能力纵切
│   ├── android/                 # Android ASR SDK（AAR + Sample + police/dingqiao）
│   ├── docs/                    # ASR 跨平台接口契约与维护文档
│   ├── evaluation/              # ASR 车牌、警务术语、声纹评测工装与协议
│   ├── harmony/                 # HarmonyOS ASR HAR（amphion_asr / amphion_police / amphion_dingqiao）
│   ├── ios/                     # iOS SDK（SPM + CocoaPods）
│   ├── server/                  # Linux 原生服务端
│   ├── ws-server/               # Python WebSocket 流式 ASR 服务
│   └── tools/                   # 模型导出 / 量化 / 编译 / 打包 / macOS 环境准备工具
│
├── tts/                         # TTS 能力纵切
│   ├── android/                 # Android TTS SDK（AAR + Sample，独立 Gradle root）
│   ├── docs/                    # TTS 跨平台接口契约与优化报告
│   ├── harmony/                 # HarmonyOS TTS HAR
│   ├── training/                # TTS 训练、推理与模型导出源码（见 training/README.md）
│   └── tools/                   # 模型校验 / license / 交付脚本
│
├── delivery/
│   └── harmony-dingqiao/        # 鼎桥 HarmonyOS ASR+TTS 客户交付聚合层
│
├── third_party/
│   └── sherpa-onnx/             # git submodule，固定上游提交；项目补丁另存
│
├── shared/
│   ├── api-spec/                # 错误码、manifest schema 等三端共享契约
│   ├── regression-set/          # 端到端回归集清单
│   └── docs/                    # 跨端文档（发布流程、dashboard 等）
│
├── docs/                        # 仓库级文档（troubleshooting 等）
├── ci/                          # CI workflow 参考源（实际驱动在 .github/workflows）
└── .github/workflows/           # GitHub Actions 实际入口
```

## 文档组织

先看根 README 了解仓库入口，再按任务进入对应文档：

| 场景 | 入口 |
| --- | --- |
| 文档索引与组织规则 | [docs/README.md](docs/README.md) |
| ASR 跨平台接口契约 | [asr/docs/api/语音识别SDK接口-20260622.md](asr/docs/api/语音识别SDK接口-20260622.md) |
| Android ASR SDK 构建与集成 | [asr/android/README.md](asr/android/README.md) |
| HarmonyOS ASR SDK | [asr/harmony/README.md](asr/harmony/README.md) |
| ASR WebSocket 服务 | [asr/ws-server/README.md](asr/ws-server/README.md) |
| Android TTS SDK | [tts/android/README.md](tts/android/README.md) |
| TTS 跨平台接口契约 | [tts/docs/api/语音合成SDK接口.md](tts/docs/api/语音合成SDK接口.md) |
| HarmonyOS TTS SDK | [tts/harmony/docs/BUILD.md](tts/harmony/docs/BUILD.md) |
| 鼎桥 Android 客户接口契约 | [asr/android/docs/customer/语音识别SDK接口-交付批注版.md](asr/android/docs/customer/语音识别SDK接口-交付批注版.md) |
| 鼎桥 HarmonyOS 交付聚合层 | [delivery/harmony-dingqiao/README.md](delivery/harmony-dingqiao/README.md) |
| 双端鼎桥交付与归档 | [统一交付流程](delivery/ASR_DELIVERY_WORKFLOW.md) |
| Android 子包 ZIP 检查 | [docs/delivery-zip-verification.md](docs/delivery-zip-verification.md) |

文档分层原则：

- 根 `README.md` 只放仓库总览、模块入口和首次构建提示。
- 模块 `README.md` 说明该模块如何构建、运行和集成。
- `docs/` 放跨模块工程经验、排障、交付流程和文档组织说明。
- 客户可见文档放在模块或交付目录的 `docs/customer/` 下；不得暴露内部路径、密钥、私钥、客户 SN 或 `.secure/` 内容。
- 自动生成的报告放在 `reports/` 目录下，默认不作为接口契约来源。

## 快速开始（首次 clone）

```bash
# 一定要带 --recurse-submodules，否则 third_party/sherpa-onnx/ 是空的
git clone --recurse-submodules '<内部 git url>'/amphion-runtime.git
cd amphion-runtime

# 已有仓库忘了 --recurse-submodules：
git submodule update --init --recursive

# 模型与原生二进制不在 Git 里（远程仓库只保留源码）。首次构建前从对象存储恢复：
#   凭据只走环境变量 COS_SecretId / COS_SecretKey（腾讯云 COS），见 tools/assets/README.md
python3 -m pip install cos-python-sdk-v5
python3 tools/assets/sync.py fetch all
```

`fetch all` 恢复当前受维护的全部资产，包括共享 ASR 模型（`shared/models/asr`）、TTS 的 ONNX Runtime /
ICU 原生库与运行时资源；缺少它们时各端构建会在第一步直接报错并提示要拉取的 bundle 名称。

各端编译入口：

| 端 | 入口 | 说明 |
| --- | --- | --- |
| Android ASR | 先 `python3 tools/assets/sync.py fetch asr-shared-models-v1`（`:sdk-police` 与 `:sdk-dingqiao` 的 Gradle 配置会检查 `shared/models/asr` 下的模型，缺失直接失败），再 `bash asr/tools/04_build_android_so.sh arm64-v8a` 然后 `bash asr/tools/05_package_aar_libs.sh` 然后 `cd asr/android && ./gradlew :sdk:assembleRelease` | 详见 [asr/android/README.md](asr/android/README.md) |
| HarmonyOS ASR | `bash asr/tools/04_build_harmony_so.sh` 然后 `bash asr/tools/05_package_har_libs.sh` | 详见 [asr/harmony/README.md](asr/harmony/README.md) |
| Android TTS | `cd tts/android && ./gradlew :sdk:assembleRelease :sample:assembleDebug` | 详见 [tts/android/README.md](tts/android/README.md) |
| HarmonyOS TTS | 先构建共享 native，再在 `tts/harmony/` 使用 DevEco CLI | 详见 [tts/harmony/docs/BUILD.md](tts/harmony/docs/BUILD.md) |
| iOS | `bash asr/ios/build_xcframework.sh` | 详见 [asr/ios/README.md](asr/ios/README.md) |
| ASR Server | `cmake -DSHERPA_ONNX_DIR=...` | 详见 [asr/server/README.md](asr/server/README.md)，需要先在 `third_party/sherpa-onnx` 内做 cxx-api install |
| ASR WebSocket | `uv pip install -e asr/ws-server` 后运行 `python -m amphion_asr_ws` | 详见 [asr/ws-server/README.md](asr/ws-server/README.md) |
| 鼎桥 HarmonyOS 交付 | `bash delivery/harmony-dingqiao/delivery/pack_complete_asr_delivery.sh "${DELIVERY_STAGE:?请先设置本次暂存目录}/packages"` | 先按[交付流程](delivery/ASR_DELIVERY_WORKFLOW.md)设置暂存目录，再见 [Harmony 入口](delivery/harmony-dingqiao/README.md) |

## 与 sherpa-onnx 的关系

- 上游源码：`third_party/sherpa-onnx/`；精确版本以当前 Git gitlink 为准。
- Android / Harmony 需要的项目补丁由 `prepare_sherpa_source.sh` 生成隔离源码；补丁清单、校验和升级步骤见[补丁说明](third_party/patches/sherpa-amphion/README.md)。
- 各平台使用对应构建脚本；升级上游时须核对补丁是否仍需保留及能否应用。
- Server 端通过 `-DSHERPA_ONNX_DIR=<path-to-install>` 链接 sherpa-onnx 的 cxx-api 头文件与库
- Android Kotlin 桥接层：`asr/android/sdk/src/main/java/com/k2fsa/sherpa/onnx/*.kt` 是从上游 `android/SherpaOnnxAar/` 复制过来（保留上游 license header），由 [asr/tools/07_sync_kotlin_from_upstream.sh](asr/tools/07_sync_kotlin_from_upstream.sh) 与 submodule 保持一致

## 升级 sherpa-onnx 版本流程

```bash
cd third_party/sherpa-onnx
git fetch --tags
git checkout <目标 tag>      # 当前锁定 v1.13.1（见 third_party/patches/sherpa-amphion/README.md）
cd ../..
git add third_party/sherpa-onnx
bash asr/tools/07_sync_kotlin_from_upstream.sh   # 同步 Kotlin 桥接文件
# 三端跑回归 -> 提 PR
```

## 占位符

发版前还需要替换的真实信息（公司品牌相关已经固化为 Amphion / com.amphion）：

| 占位 | 含义 | 出现位置 |
| --- | --- | --- |
| your-internal-git | 内部 git 域名 | podspec、Package.swift |
| your-cdn.example.com | xcframework / 模型 CDN 主机 | podspec、Package.swift、asr/tools/*.sh、demo manifest |
| your.git.host | iOS SPM url 示例 | asr/ios/README.md |
| voice@amphion.example | 维护者邮箱（.example 仍是占位） | podspec、Helm Chart |
| REPLACE_ME | xcframework 二进制 sha256 | Package.swift、podspec |

替换步骤参考 [asr/android/README.md](asr/android/README.md) 末尾的"包名 / 坐标占位"小节。

## 版本号

仓库没有单一的整库版本号。ASR、TTS 及各平台交付节奏不同，分别以对应构建配置为准；当前源码中的版本如下：

| 能力 / 平台 | 当前版本 | 权威来源 |
| --- | --- | --- |
| ASR Android | `0.3.13` | [asr/android/gradle.properties](asr/android/gradle.properties) `AMPHION_RUNTIME_VERSION` |
| ASR HarmonyOS | `0.3.31` | [asr/harmony/sdk/oh-package.json5](asr/harmony/sdk/oh-package.json5) `version` |
| ASR iOS 预览版 | `0.3.4-alpha.1` | [asr/ios/AmphionRuntime.podspec](asr/ios/AmphionRuntime.podspec) `s.version` |
| TTS Android | `3.0` | [tts/android/build.gradle.kts](tts/android/build.gradle.kts) `sdkVersion` |
| TTS HarmonyOS | `3.0.0` | [tts/harmony/sdk/oh-package.json5](tts/harmony/sdk/oh-package.json5) `version` |

模型资产使用独立版本。例如 TTS 模型目录中的 `0.1.0` 是模型包版本，不代表 SDK 或仓库版本，不能随 SDK 发版自动修改。版本规则与发版步骤见 [shared/docs/RELEASE_PROCESS.md](shared/docs/RELEASE_PROCESS.md)。
