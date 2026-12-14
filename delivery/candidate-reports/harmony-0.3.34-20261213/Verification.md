# 鼎桥鸿蒙 ASR 0.3.34 完整候选包验收

**状态：已组装，未发布。** 构建提交 `8bb2fb0da910da3ce553b25ff38f271c0a0c8926`，实际构建日 2026-12-13。

外层文件：`Amphion-Harmony-ASR-Complete-0.3.34.zip`（1,950,193,303 字节），外置 SHA-256 `d1e514cb93fd98467e5193ec1fa4d24e22ddace419cd7db3472be9f6330dbf59`。五个目录、81 个文件，CRC 全部通过。

## 本版改动

- 推理运行库 ONNX Runtime 1.16.3 → 1.24.3。
- 识别线程默认绑定性能核（`scheduling.cpuPolicy`，显式 `cpuIds` 优先）。
- 角色分离 Sortformer 改装与安卓逐字节相同的原始 `.onnx`。ORT 1.24.3 拒绝加载 1.16.3 转换的 `spkcache_update.ort`（`/TopK_3`）。修复前同一门禁 4/4 降级为 `MODEL_UNAVAILABLE`，该失败现场保留在暂存目录 scratch 中。

## 门禁与回归

- 三道真机门禁在包内 Diagnostics 签名 HAP 上运行（先安装并确认 versionCode 334）：按键对讲 12/12、机主换人 2/2、长会议角色分离 4/4 PASS。长会议内存结论为 **INCONCLUSIVE**（RSS +49.7 MiB）。
- 公开 HAR：独立 API 23 编译 56 个文件 PASS，干净宿主编译 PASS，脱敏检查 PASS。
- 包内 Demo 源码独立构建 PASS：从最终 ZIP 解出后用 CLT hvigor 构建成功；按客户做法在本地副本补签名配置和授权文件后，签名 HAP 真机安装、显示“默认中英模型已就绪”，2 条识别冒烟 PASS 且文本与回归候选一致。包内按设计不含授权和签名材料。
- 与 main 基线同 Demo 对比：功能矩阵 19/19 和 finish 兼容 2/2 PASS。PTT 166 条错字率 14.24% → 13.53%；普通尾包中位 334 → 263 ms；PTT 尾包 p50 271 → 208 ms；CPU 下降。息屏 16 条 × 2 遍两包均 32/32 complete、文本一致，尾包差异在噪声内（灭屏后进程限于 CPU 0–5，绑核不生效）；首轮因卸载后麦克风权限丢失而冻结，补授权后重跑。详见 `docs/asr/REGRESSION_LATENCY_0.3.34_0.3.16.md`。

## 未完成

- 未从最终 ZIP 解包安装 Diagnostics HAP。
- 低端机未测，是合入前阻断项。
- 角色分离 DER 未重测；未做断网与流量观测；未对外发包或归档。
