# HarmonyOS 构建与子包操作参考

鼎桥 ASR 的执行顺序以[双端交付流程](../../ASR_DELIVERY_WORKFLOW.md)为准，完整包结构以[默认交付规范](DEFAULT_DELIVERY.md)为准。本文保留平台构建和 ASR+TTS 子包操作，不作为另一份完整发布流程。

## 工程结构

| 目录 | 内容 |
| --- | --- |
| `asr/harmony/` | ASR HAR：`amphion_asr`、`amphion_police`、`amphion_dingqiao` |
| `tts/harmony/` | TTS HAR：`amphion_tts` |
| `delivery/harmony-dingqiao/` | 统一交付聚合层：demo HAP、docs、delivery 脚本 |

## 构建步骤

从干净检出开始，先从受控制品库准备 `asr/tools/demo-model/zhen`、`yueen`、标点、ITN、VAD 和可选
TTS 模型输入。模型文件与哈希按[受控资产说明](../../../tools/assets/README.md)、
[ASR 模型输入说明](../../../asr/tools/demo-model/README.md)和交付模型白名单核对，
不能把旧版 decoder/joiner 的 INT8 文件名当作当前必需输入。这些目录被 Git 忽略；公开 demo 下载脚本不能代替交付模型。
历史加载性能数据见 [`MODEL_LOAD_PERFORMANCE.md`](./MODEL_LOAD_PERFORMANCE.md)，不作为当前模型身份清单。

```bash
# 1) native（AGC2 + ASR/TTS 共用的 sherpa_onnx .so）
bash asr/tools/03_build_agc_native.sh ohos-arm64-v8a
bash asr/tools/04_build_harmony_so.sh
bash asr/tools/05_package_har_libs.sh

# 2) 模型资源
bash asr/tools/08_pack_harmony_assets.sh
bash tts/tools/harmony/pack_harmony_tts_assets.sh
```

`08_pack_harmony_assets.sh` 使用固定 ONNX Runtime 1.16.3 环境并行生成 ARM CPU ORT 模型；
不要手工复制旧 HAP/HAR 中的模型代替该步骤。随后执行：

当前 USB 问题验证只构建并安装一个配置为 `zh-CN`（`ZH_EN`）的 `amphion_asr_demo` HAP，不为
无关语种另建或安装验收 HAP。该约束不删除 HAR 已声明的粤英能力；语种能力变化必须作为独立
交付范围评审，不能在测试组包时静默改变。

```bash
# 构建、签名、校验并安装当前 HAP
HARMONY_SIGNING_CONFIG=.secure/harmony-signing.json \
  delivery/harmony-dingqiao/delivery/build_install_smoke.sh --device '<HDC_TARGET>'

# 10 次独立进程冷加载；产物不进客户包
python3 delivery/harmony-dingqiao/delivery/run_model_load_bench.py \
  --skip-build --device '<HDC_TARGET>' --warmup-runs 2 --iterations 10

# 真实 WAV 生命周期与首轮音频回归
python3 delivery/harmony-dingqiao/delivery/run_device_stress.py \
  --skip-build-install --device '<HDC_TARGET>' --data-dir '<WAV_DIR>' \
  --mode burst --cycles 48 --files 24

# vadBegin 专项：真实起音必须优先于 10 秒首段静音阈值
python3 delivery/harmony-dingqiao/delivery/run_device_stress.py \
  --skip-build-install --device '<HDC_TARGET>' --data-dir '<WAV_DIR>' \
  --mode vad-begin --cycles 3 --files 3
```

针对当前改动的加载基准和压力测试均通过后再执行客户打包。单问题验证只运行能证明根因的
最小用例和直接相邻状态；完整发布矩阵在同一 commit、HAP 和设备上执行一次，已有匹配 artifact
不重复运行。基准身份和当前验收值见
[`MODEL_LOAD_PERFORMANCE.md`](./MODEL_LOAD_PERFORMANCE.md)。

按 [命令行工具链说明](../../../asr/tools/HARMONY_TOOLCHAIN.md) 配置 DevEco CLI、独立 CLT 与 JDK，再在各工程中构建 HAR 与 HAP：

- `asr/harmony`：`sdk`、`sdk-police`、`sdk-dingqiao`
- `tts/harmony`：`sdk`
- `delivery/harmony-dingqiao`：`amphion_asr_demo`（demo 通过 file: 依赖自动拉起上述 HAR）

推荐使用自动验收入口代替手工构建：

```bash
# 只检查模型、native、license 和已有 HAP
HARMONY_SIGNING_CONFIG=.secure/harmony-signing.json \
  delivery/harmony-dingqiao/delivery/verify_demo_inputs.sh \
  --hap delivery/harmony-dingqiao/samples/dingqiao-demo/entry/build/default/outputs/default/amphion_asr_demo-default-signed.hap

# 构建、检查 HAP、覆盖安装到唯一 USB 设备，并等待页面进入“引擎就绪”
HARMONY_SIGNING_CONFIG=.secure/harmony-signing.json \
  delivery/harmony-dingqiao/delivery/build_install_smoke.sh
```

本地签名文件结构见 `delivery/harmony-dingqiao/delivery/harmony-signing.example.json`，应放在 `.secure/` 下并执行 `chmod 600`。构建脚本把工程复制到系统临时目录后再注入签名配置，仓库内的 `build-profile.json5` 不会接触口令。普通 Demo 运行时固定注入 ODID，因此设备绑定 license 默认读取 `.secure/amphion_asr_demo_device_ids.txt`，该清单必须包含运行时 `deviceInfo.ODID`；正式系统宿主使用 SN 时应通过 `DINGQIAO_DEVICE_ID_FILE` 显式指定另一份清单，两种标识不可混用。license 缺失时，smoke 脚本会从 `.secure/amphion-license-private.pem` 与设备清单本地签发；已有 license 与清单不一致时仍会失败，避免静默改写授权范围。脚本不会输出口令或明文设备标识。

HAP 预检使用 独立 CLT 中的 `hap-sign-tool.jar` 校验应用签名和 profile，并核对 bundle、module、license、arm64 native 库及预期证书链。客户包组装自包含 ASR HAR 后，会在临时宿主中仅声明该 HAR，执行本地安装和 HAP 编译；`docs/checksum.txt` 不包含自身，打包脚本会在替换旧交付目录前执行一次完整 `shasum -c`。

## 客户包结构

```text
dingqiao-harmony-delivery-<version>/
├── har/
│   ├── amphion_dingqiao.har
│   └── amphion_tts.har（仅完整 ASR + TTS 包）
├── demo/
│   └── dingqiao-demo.hap
├── tts-models/（仅完整 ASR + TTS 包）
│   └── amphion-tts/
└── docs/
    ├── DINGQIAO_INTEGRATION.md
    ├── DINGQIAO_LICENSE_SCHEME.md
    ├── 语音识别SDK接口.md
    ├── LICENSE.md
    ├── NOTICE
    ├── PRIVACY.md
    ├── MODEL_LOAD_PERFORMANCE.md
    ├── SDK_LIFECYCLE_PERFORMANCE_20260713.md
    ├── SDK_LIFECYCLE_PERFORMANCE_SUMMARY_20260713.md
    ├── ASR_LIFECYCLE_ASSURANCE_20260716.md
    ├── ASR_LIFECYCLE_ASSURANCE_EVIDENCE_20260716.json
    ├── BUILD_PROVENANCE.json
    ├── CHANGELOG.md
    └── checksum.txt
```

## 打包脚本

```bash
# 默认要求已构建 ASR 与 TTS 产物
bash delivery/harmony-dingqiao/delivery/pack_dingqiao_harmony_customer_delivery.sh

# 本次 ASR SDK + demo 交付，不依赖 TTS 构建产物
bash delivery/harmony-dingqiao/delivery/pack_dingqiao_harmony_customer_delivery.sh --asr-only

# 中英 ASR SDK-only 客户包：不包含 Demo、签名、License、粤英模型或 TTS
bash delivery/harmony-dingqiao/delivery/pack_dingqiao_harmony_customer_delivery.sh \
  --sdk-only build/dingqiao-harmony-asr-sdk-0.2.6-20260716
```

脚本只收集已构建产物，不负责启动各 SDK 的 DevEco 构建。默认完整模式要求 ASR 和 TTS HAR；`--asr-only` 生成 ASR SDK + demo；`--sdk-only` 生成与客户 0.2.4 参考包同形态的中英 SDK-only 包，只保留一个自包含 HAR 和公开文档。SDK-only 组包会逐项拒绝 Demo HAP、License、TTS、粤英模型、未声明文件、版本不一致、模型清单缺项和 checksum 不一致。正式打包默认要求干净工作区；`--allow-dirty` 只用于本地非发布验收，并会在 `BUILD_PROVENANCE.json` 标记。provenance 记录 Git commit/branch、sherpa submodule 与 patch series、模型源哈希、转换器、native 和实际交付产物哈希。自包含 ASR HAR 无法被干净宿主安装或编译、所选模式的 HAR 缺失、signed HAP 无效、HAP/HAR 模型 manifest/native 与本地已验收产物不一致或 HAP 内必需资源缺失时都会直接失败，不再生成残缺交付包。

客户生命周期闭环说明和机器可读证据摘要在组包前统一执行脱敏检查。检查会拒绝本机用户目录、临时目录、内部压力测试 run ID、明文设备标识、硬件型号代码、测试授权标识和私钥材料；正式版本身份仍由 `BUILD_PROVENANCE.json` 与 `checksum.txt` 提供。

声纹模型 `eres2net.onnx` 与 Speaker VAD 动态边界模型
`pyannote-segmentation-3.0.onnx` 已内置在自包含 `amphion_dingqiao.har`，不再作为
`models/` 下的独立客户产物。HAR 验证会逐字节校验这些资源，缺失或内容不一致时打包失败。

## 五目录完整包的构建顺序（必须按此顺序）

`pack_complete_asr_delivery.sh` 产出 `release-sdk/ diagnostics-sdk/ diagnostics-demo/ demo-source/ docs/`
五目录外层包，**demo 源码只在这条链路里**（`git archive` 按提交固定 + 包内公开 HAR）。
它的三个输入（release SDK zip、diagnostics zip、验收报告）之间存在互相覆盖的构建约束，
顺序错了会在不同环节以不同面目失败。2026-12-03 组 0.3.31 时逐个踩过，顺序与原因如下：

```bash
export HARMONY_SIGNING_CONFIG=.secure/harmony-signing-<有效证书>.json
export HARMONY_API23_ES2ABC=$PWD/.cache/harmony-api23-sdk-6.1-release/.../es2abc
export AMPHION_RUNTIME_VERSION=<版本> AMPHION_BUILD_DATE=<日期>
SM=delivery/harmony-dingqiao/delivery/build_install_smoke.sh
PD=delivery/harmony-dingqiao/delivery/pack_diagnostics_sdk.sh

bash $SM --build-only                       # 1 release 签名 HAP：PD 的身份输入
bash $PD                                    # 2 原地构建 diagnostics HAR + 初版 zip
bash $SM --build-mode diagnostics --build-only   # 3 隔离工作区产出签名 diagnostics HAP，
                                            #   并把 build/smoke/build-identity.json 置为 diagnostics
SKIP_BUILD=true INCLUDE_SIGNED_DEMO=true bash $PD   # 4 只组包，不重新构建
# 5 三道门禁：必须 --skip-build-install，不能用 --installed-package
python3 .../run_device_stress.py --mode customer-ptt --cycles 12 --skip-build-install ...
# 6 写验收摘要 + acceptance-manifest.json（按 sha256 绑定三份报告）
bash $SM --build-only                       # 7 重建 release 签名 HAP
bash delivery/harmony-dingqiao/delivery/pack_harmony_asr_customer_delivery.sh   # 8 release SDK zip
bash delivery/harmony-dingqiao/delivery/pack_complete_asr_delivery.sh <输出目录>  # 9 完整包
```

约束与报错对应关系：

| 约束 | 违反时的报错 |
| --- | --- |
| `pack_diagnostics_sdk.sh` 始终要求产物目录里有签名 HAP 作身份输入（与 `INCLUDE_SIGNED_DEMO` 无关） | `missing build identity input: ...-default-signed.hap` |
| 它自己的原地 `assembleHap` 只产 unsigned HAP，会覆盖隔离工作区的签名产物；用 `SKIP_BUILD=true` 跳过 | 同上（签名 HAP 被覆盖） |
| `INCLUDE_SIGNED_DEMO` 默认 false，不设则 diagnostics 包里没有 demo HAP | 组完整包时 `KeyError: ...amphion_asr_demo-diagnostics-signed.hap` |
| diagnostics 构建会使 release 构建身份失效，release 产物必须在其后重建 | `Harmony HAR/HAP build identity is stale; rerun build_install_smoke.sh` |
| 验收报告的 `build_identity` 必须逐字段等于 diagnostics 包的 `tools/build-identity.json`；`--installed-package` 记的是**安装包身份**（bundle_name/fingerprint），结构不同，永不相等 | `acceptance report does not match diagnostics SDK: reports/*.json` |
| 签名只能由 `build_install_smoke.sh` 在隔离工作区注入（仓库 `build-profile.json5` 的 `signingConfigs` 为空；`.secure` 内历史 build-profile 指向他机路径已失效） | 原地构建只得 `-unsigned.hap` |
| 签名材料的叶证书不能过期 | `signing certificate chain contains an expired certificate` |

`SKIP_BUILD` 与 `INCLUDE_SIGNED_DEMO` 都是环境变量，`--help` 不列出。

真机门禁的语料前提：`customer-ptt` 用默认语料即可；`speaker-vad-turn` 需 `--data-dir` +
`--target-speaker-manifest`，且 `--speaker-vad-vad-end-ms` 不得超过夹具尾部静音时长（否则
端点在 finish 前不触发，报 `speaker-vad-turn-missing-endpoint`）；`diarization-windows` 的契约
要求每轮 `speakerDiarizationResults >= 2`，55 s 级语料只产 1 个窗口，必须用 180 s 级会议段
（历史口径：AliMeeting 四人段 + AISHELL-4 段 + 客户会议录音）。

## main 分支复现说明

`main` 合入后可以复现功能一致的鸿蒙应用源码与构建流程；声纹模型随源码入库，但 ASR 大模型、签名、license、HAP/HAR 和 native 构建产物不会入库。干净检出后请先执行：

```bash
git submodule update --init third_party/sherpa-onnx
bash asr/tools/04_build_harmony_so.sh
bash asr/tools/05_package_har_libs.sh
bash asr/tools/08_pack_harmony_assets.sh
```

其中 `04_build_harmony_so.sh` 会通过 `prepare_sherpa_source.sh` 在 `third_party/.derived/` 创建隔离 checkout 并应用 `third_party/patches/sherpa-amphion/` 中的 patch；受 Git 管理的 `third_party/sherpa-onnx` 保持只读。`08_pack_harmony_assets.sh` 默认直接使用 `asr/tools/demo-model/zhen`、`asr/tools/demo-model/yueen` 及标点/ITN/VAD 源文件，并在构建期生成 Harmony 专用 ORT 资产；不再要求先打 Android assets。

构建 signed HAP 还需要本机签名配置；无签名配置时只能生成未签名或调试产物。即使输入相同，HAP 的签名、时间戳和构建元数据也会影响 hash，因此交付验收以功能和清单一致为准，不承诺字节级一致。

## 验收

| 项目 | 预期 |
| --- | --- |
| native 加载 | `libamphion_asr.so`、`libsherpa-onnx-c-api.so`、`libonnxruntime.so` 可加载 |
| 实时识别 | HAP demo 麦克风实时出 partial/final |
| final 增强 | final 走警务增强，中间结果保持 ASR 原文 |
| `vadBegin` | 持续静音只产生一个空 last final 和一次 complete；真实语音先到时产生真实 `SPEECH_BEGIN` 且不触发首段超时 |
| TTS 合成 | demo 输入文本可合成 PCM（`onData` 逐块回调），`SYNTHESIZE_AND_PLAY` 可内置播放 |
| 声纹 | 注册/删除接口可调用，embedding native 接入后返回相似度 |
| license | 接口保留，正式包注入鸿蒙公钥验签 |

故障指纹和现场采集命令见 [`TROUBLESHOOTING.md`](./TROUBLESHOOTING.md)。

## TTS

离线 TTS 为独立 SDK（`amphion_tts`），源码与 API 文档见 `tts/harmony/`。底层使用 `sherpa_onnx.OfflineTts`，模型默认从 `rawfile/amphion-tts/<voiceId>/` 读取，默认 voiceId 为 `kokoro-zh-en`。
