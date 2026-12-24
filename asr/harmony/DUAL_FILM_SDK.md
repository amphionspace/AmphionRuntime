# Harmony 双分支目标人识别 SDK

本分支从 8cdaf4a3 提取 0.3.46 验证工程中的双分支链路和定稿修复。保留基线的版本号，未并入后续主线改动。合并前需核对新版授权、生命周期与构建配置。

## 调用链

音频输入 → SpeechRecognizeSdk → DualFilmRecognitionSession → V95StreamingSession → libv139

- 预览分支尽快返回 partial，可能临时显示旁人语音。
- 目标人分支用 Sortformer 提供说话人活动信息，经 FiLM、Zipformer 解码和 CAM++ 校验后输出 final。业务保存非空 final。isLast 标记会话末条。
- 目标槽可能混入旁人。定稿前复用局部声纹分数，与同一会话的可靠目标人语音比较。只有连续多组证据一致才过滤。混合句还要求存在停顿、声纹变化和相邻目标人证据。保留未过滤 token 的时间戳，已发布结果不变。

## 接入

使用 zh-CN 或 zh-en，先注册一个目标人并保存注册音频。以下参数与真机测试一致，ids 只含一个有效声纹 ID。

```ts
params.extraParams['enableSpeakerVad'] = true
params.extraParams['parallelSpeakerVad'] = true
params.extraParams['dualFilmSpeakerVad'] = true
params.extraParams['targetSpeakerEndpoints'] = true
params.extraParams['enablePartialResult'] = true
params.extraParams['enableVoiceprintVerification'] = false
params.extraParams['voiceprintIds'] = ids
```

最后的声纹校验开关控制额外的公开评分。目标人分支内部的身份判断仍然生效。

按 [Harmony 工具链](../tools/HARMONY_TOOLCHAIN.md) 准备基础 SDK 依赖和共享资源。AMPHION_KNF_BUILD_ROOT 指向已编译的 sherpa-onnx 目录，包含 lib 和 _deps。AMPHION_V95_MODELS 指向授权的模型目录，构建时 [资源准备脚本](sdk-dingqiao/prepare-v95-assets.cjs) 按 [23 项清单](sdk-dingqiao/v95-models.manifest.json) 核对大小和 SHA-256。模型、录音、声纹模板、授权与签名材料需单独准备。

## 回归

从仓库根目录执行独立的合成数据单测。

```sh
g++ -std=c++17 -O2 -Wall -Wextra -Werror asr/harmony/sdk/src/main/cpp/v139/target_turn_guard_test.cpp -o /tmp/target_turn_guard_test
/tmp/target_turn_guard_test
```

此前在 Kirin 8020 的 0.3.46 验证工程上，三条录音使用跨录音注册和 20 ms 实时送帧。按台本统计，综合 CER 从 15.02% 降至 3.00%。人工标出的旁人定稿由 162 字降至 0，目标人删除数保持 9 字。两人室内和户外定稿逐条不变。未覆盖完整 v12 或发布矩阵，短语音和强重叠仍可能误出。该结果只适用于上述验证工程和样本。
