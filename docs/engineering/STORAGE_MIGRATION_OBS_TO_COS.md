# 对象存储迁移：华为云 OBS → 腾讯云 COS

## 结论

**COS 是唯一可用来源。** 华为云 OBS 桶 `cuhk-anfeiweng-benchmark` 所在账号已欠费：能列目录，下载返回 HTTP 403（`InArrearOrInsufficientBalance`）。仓库里任何写着 `obs://cuhk-anfeiweng-benchmark/...` 的地址都**拉不下来**。

| 内容 | 现在在哪 |
| --- | --- |
| 资产 bundle | COS `amphion-assets-1373259071`，前缀 `amphion-runtime/assets/v1`（见 `tools/assets/README.md`） |
| 测试语料与 catalog | COS `amphion-assets-1373259071`，前缀 `amphion-runtime/test-data/v1`（见 `asr/test-data/README.md`） |
| 179M 警务模型 1.4.0 端侧包 | COS `icefall-checkpoints-1373259071`，见 `asr/tools/demo-model/README.md` 与 `delivery/harmony-dingqiao/delivery/dingqiao_zh_en_model_md5.json` |

对象键在迁移中保持不变，内容逐字节相同，校验值不变。

## 时间线

| 日期 | 事 |
| --- | --- |
| 2026-11-16 | 资产清单默认存储切到 COS，OBS 降为具名存储 `obs-legacy` |
| 2026-11-22 | 测试语料清单与 catalog 归档迁到 COS，对象键不变 |
| 2026-11-24 | 受限 bundle 改为客户端 AES-256-GCM 加密后放 COS，清单不再引用 OBS 对象 |
| 2026-12-02 | 发现 OBS 账号欠费、下载 403；179M 模型 1.4.0 端侧包迁到 COS（AF-295） |
| 2026-12-03 | 两个清单删除 `obs-legacy` 具名存储（已无条目引用，留着只会让人指向取不到的地址） |

## 仓库里还留着 OBS 地址的地方，以及为什么不改

**历史评测报告与交付证据按原样保留**，它们记录的是当时用的是什么，改写就不叫记录了：

- `asr/evaluation/reports/` 下 2026-09 的几份报告：已各加一行指向本文。
- `delivery/harmony-dingqiao/docs/evidence/` 下的证据 JSON（`input-manifest.json`、`source-scope.json` 等）：这些被同目录 `artifact-manifest.json` **按 sha256 绑定**，改动会破坏历史验收绑定，**一律不动**。

要复现这些历史记录里的数据，按上表到 COS 取同名对象。

## 工具侧

`tools/assets/sync.py` 仍支持具名存储（`storages` 字段），只是当前清单不声明任何具名存储。`asr/tools/test_data.py` 与 `asr/tools/eval/storage/obsmin.py` 保留 OBS 代码路径，那是多云能力，不是指向欠费账号的死地址——换一个可用的 OBS 账号仍可使用。
