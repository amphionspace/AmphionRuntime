# 端侧声纹问题离线复现指南（清单第 6~8 条）

本目录新增两份脱离本机路径的通用离线复现脚本，供训练侧在自有环境下直接用 COS 评测集或内部试录对比基线与候选声纹模型：

| 脚本 | 对应问题 | 说明 |
| --- | --- | --- |
| `voiceprint_verify_probe.py` | 第 6 条（短语音偏低）、第 7 条（非机主报号高分） | 机主识别逐段 + 1.5 s 滑窗余弦打分、可选端侧 2 s/1 s 分段模板、可选 36 条双模型融合规则扫描 |
| `role_identity_probe.py` | 第 8 条（相似声线跨人并入） | 角色身份分配（同时对比 legacy `[0.40, 0.50)` 与现行 12-02 重叠判据），自动输出同人/跨人两两相似度与匈牙利最优映射准确率 |

## 1. 实际部署模型与权重（未微调，FP32，Apache-2.0）

端侧未对这两个声纹模型做过微调，**没有自训 checkpoint**，训练需从阿里 3D-Speaker 上游起点出发：

| 用途 | 端侧文件 | 上游名称（`k2-fsa/sherpa-onnx` `speaker-recongition-models`） | SHA-256 |
| --- | --- | --- | --- |
| 机主识别 | `shared/models/asr/dingqiao/eres2net.onnx` | `3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx` | `1a331345f04805badbb495c775a6ddffcdd1a732567d5ec8b3d5749e3c7a5e4b` |
| 角色身份 | `shared/models/asr/dingqiao/campplus.onnx` | `3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx` | `f682b514c05d947ee3fa91cd6ec6c5c7543479a128373fa29b1faedccd21fd11` |

下载脚本：`bash asr/tools/speaker/00_download_models.sh`。

## 2. 配套评测集（COS 路径，仅内部评测、不进训练）

统一前缀：`anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/`

- 第 6 条（机主短指令 #97，含配套 `near/mid/far` 注册）：`target-speaker/dingqiao-shortcmd-1111@v1-20261208/`
- 第 6 条（机主/旁人交替门禁 #69）：`target-speaker/dingqiao-owner-gate-1202@v1-20261207/`
- 第 6、7 条（客户机主案 #87/#98/#100/#102）：`target-speaker/dingqiao-customer-owner-cases@v1-20261207/`
- 第 7 条（自造易区分 + 难样本）：`target-speaker/dingqiao-edge-owner-synth@v1-20261207/`
- 第 8 条（客户角色案 #29/#35/#36/#77）：`diarization/dingqiao-customer-role-cases@v1-20261207/`
- 第 8 条（自录剧本 VR 采集源）：`diarization/dingqiao-edge-roleplay-selfrec@v1-20261207/`

## 3. 快速复跑示例

```bash
# 拉取 #97 短指令数据集
ab pull anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/target-speaker/dingqiao-shortcmd-1111@v1-20261208/ ./eval_shortcmd

# 复现第 6 条（对比整文件模板 vs 端侧 2s/1s 分段模板）
python3 asr/tools/speaker/voiceprint_verify_probe.py \
  --model eres2net=shared/models/asr/dingqiao/eres2net.onnx \
  --model campplus=shared/models/asr/dingqiao/campplus.onnx \
  --dataset-dir ./eval_shortcmd \
  --segment-templates

# 复现第 8 条（单场 WAV + 发言段，查看同/跨人相似度与角色数）
python3 asr/tools/speaker/role_identity_probe.py \
  --model shared/models/asr/dingqiao/campplus.onnx \
  --wav <meeting.wav> --cap 3 \
  --seg 2.56-10.29:spk1 --seg 11.40-16.77:spk2 --seg 17.32-23.17:spk3
```

更完整的端侧基线与已证伪方案见：`docs/speaker/DUAL_VOICEPRINT_EVAL_20261130.md`、`docs/speaker/SHORT_COMMAND_FINAL_TEMPLATES_ANDROID_20261118.md`、`docs/speaker/OWNER_LEAK_STREAMING_CONFIRM_ISSUE87_20261202.md`、`docs/speaker/ROLE_IDENTITY_FLOOR_ISSUE29_36_20261202.md`。
