# 声纹评估用例与说话人标注

这两份清单原来只存在于 `~/amphion-evidence/20261130-dual-voiceprint/` 的一次性脚本内部，12-08 抽出来
独立存放，供声纹模型评估复用（端侧模型问题清单第 6~8 条）。

| 文件 | 给谁用 | 标注是什么 |
| --- | --- | --- |
| `owner_verify_cases.json` | `../verify_eval.py`（第 6、7 条，机主识别） | 每个用例的机主段 / 非机主段时间区间（秒，相对音频开头） |
| `identity_chunk_cases.json` | `../identity_chunk_sim.py`（第 8 条，角色身份） | 每个用例的 `[起, 止, 说话人]` 真值，或指向 RTTM；外加该用例的 `maxSpeakers` 上限 |

每份音频都记了 test-eval 的数据集、样本 id、数据集内文件名与 sha256 前 12 位。`registered: false`
的条目不在任何已发布数据集里，脚本会按 `local_hint` 回落到端侧证据目录。

**已知的登记缺口**（12-08 核对，待补登记）：

- #102 的 43.38 s 客户录音未登记——已发布的 `own-issue100-102` 里 `case.wav` 是 #100 的 64.44 s 那份。
- 1111 批的三份注册样本（近 / 中 / 远）未登记，而 `issue97_okok`、`issue87_1110`、`issue98_abca`
  三个用例都用它；第 6 条那组分数只靠已发布数据集复不出来。
- `issue29_1118`、`issue36_meeting`、`dq_257`、`dq_816` 未登记；`ali2/3/4` 是 AISHELL-4 公开集，不需要登记。
- `identity_chunk_sim.py` 还需要同名的 `.npy`（Sortformer 逐帧后验，真机回放产出），不在任何数据集里，
  18 个合计约 1.4 MB，需要时单独给。
