# PR #218：切换上游 INT8 包后的定向验收

已按用户指定，直接采用上游 `edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz`，不再本地量化。Android / Harmony 默认来源、模型身份门禁和恢复说明已更新，构建提交为 `7dd914494b47cef848b012fb45a502532bceb334`。**仍不满足合入条件：关键内容错误与 Android 2000 ms 冷加载门禁尚未通过。**

## 来源与体积

- 来源：`obs://cuhk-anfeiweng-benchmark/icefall/amphion/zh_en/checkpoints/candidates/police-179m-v1.4/onnx/chunk32-lc256/1.4.0/dist/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz`。
  - 上面是 2026-09-23 当时的地址，按历史原样保留。该对象已于 2026-12-02 迁到 COS：`cos://icefall-checkpoints-1373259071/icefall/amphion/zh_en/checkpoints/candidate/police-179m-v1.4/onnx/chunk32-lc256/1.4.0/dist/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz`（逐字节相同）；OBS 账号欠费，旧地址现在下载返回 403，要复现请用 COS 地址。
- 原包 SHA-256：`0f46f694ee4858f6959b598bd8eb338750b0f1025e39442313db12eb10af36b7`，MD5 与对象 ETag 均为 `8401ebf7af9e2859783342fcf55f4da7`。包内六项文件均通过上游 manifest 的 SHA-256 校验。
- encoder INT8 SHA-256：`04b89ee63a7f850b281db67d9a1aa05fd5112a8c748b8edcb398b744490178b0`。decoder / joiner 保持 FP32，与此前 FP32 源包及上一候选逐字节相同；tokens / BBPE 词表也一致。
- 两端各 9 项资源转换与 manifest 校验通过，模型策略 10 项单测通过。Harmony 签名、四个组件 HAR 的源码/构建身份、自包含 HAR 模型校验及独立客户工程编译通过。
- 实际 SDK-only 预览 ZIP **325,962,247 bytes / 310.8618 MiB**，满足 **320 MiB**；自包含 HAR 326,010,618 bytes。ZIP SHA-256：`b5712c455e1ddc66aefdd2650b0effc3a93cfaa7c6cfe7a5bc55c103b503ec9d`。保留全部既有模型能力、完整公共文档与许可证，未通过删功能缩小体积。

这是 PR 体积预览，不是客户正式发布；未修改既有发布账本或覆盖已分配版本。后续证据提交不改变运行代码及二进制，沿用上述构建提交身份。

## 关键精度复核

复核对象是上一混合尺度 INT8 相对同参数 FP32 的 **41 条已知转错样本**，不是随机样本，也不是总体精度估计。固定同音频 SHA-256、热词权重 1.0、beam 8、1 线程、20 ms 输入、1.2 s 尾静音、相同 ITN 和最终警务规则。V6 仍指新增警务音频。

新上游包恢复 **21 / 41**，另 **20 条仍错**。其中 V6 的 16 条旧失败恢复 12 条；车牌恢复 3 / 14，派出所 1 / 4，其余警务词汇 5 / 7。完整逐条输出和输入哈希见 [配对失败子集](pr218-upstream-int8-20260923/paired-failure-subset.jsonl)。

| 原文（FP32 输出正确） | 上一混合尺度 INT8 | 当前上游 INT8 |
| --- | --- | --- |
| 开启预录 | 开启娱乐 | 开启预录 |
| 把记录仪亮度调到二档 | 把记录仪亮度调到一档 | 把记录仪亮度调到一档 |
| 切换到防抖 | 切换到防毒 | 切换到防毒 |

后两项在原始声学解码结果中已经错误，ITN、术语、车牌及派出所增强均未改变它们。该证据只定位到增强前的解码路径，不能据此断言具体哪一个量化权重是根因。没有添加把合法“一档”强改为“二档”的规则。关键失败触发停止条件，因此本包未扩展到 9,748 条全量评测；上一候选的总体指标不能移用到新包。

## 真机接口与性能

两端均已安装当前包。Android 应用/测试 APK 的设备 SHA-256 与本地一致；JNI 与此前恢复的 canonical 版本相同，没有带入禁止空转的诊断原型。

- **Harmony VYG-AL30 / 6.1.0.135(SP8C00E120R5P7)**：构建安装冒烟通过；`start-write-reload` 3 轮、3 个真实音频输入通过，覆盖初次及卸载后冷加载、`onStart` 内同步写入、继续识别/结束和逐 session 生命周期断言。短观察不足以证明长期无泄漏。
- **Android TECNO KI8 / Android 13**：公开 API 冷准备、模型重载、Runtime 重准备分别 **2383 / 2554 / 2262 ms**，均超过原 **2000 ms** 门禁，结论 **FAIL**。准备后创建 / 暖创建 / Runtime 准备后创建为 218 / 79 / 152 ms；三次实际识别均产生唯一 last 后唯一 complete，接口序列未失败。采样中进程处于 top-app、未被冻结；测试后恢复手机原常亮设置。

接口和内容精度分别报告；加载成功不表示内容正确，接口通过也不表示性能通过。新包的完整发布矩阵尚未执行，不能沿用旧包的 25 模式、27 项/300 轮等完整通过结论。因现有阻断仍成立，本轮不重复完整长跑，也不修改性能阈值。

[证据清单](pr218-upstream-int8-20260923/manifest.json)绑定 22 份脱敏文本文件，保留逐轮结果、回调、内存、hilog、输入映射、APK/HAP/HAR/ZIP 身份及失败现场；没有提交原始 PCM、模型或授权材料。此目录为定向问题验证，不冒充完整发布门禁归档。
