# 鸿蒙 ASR 0.3.39 完整候选包验收

**状态：已组装，未发布。** 构建提交 `572ea8fa0aa312871c0df998be8d41fcb16ed8b2`（冻结提交，实际构建日 2026-12-23）。

外层文件：`Amphion-Harmony-ASR-Complete-0.3.39.zip`（`1,950,353,853` 字节），外置 SHA-256 `a7d781ef085d2171598cf512772e64498ac231159fd865f646eff414f81ca359`。五个目录、81 个条目（52 个文件），CRC 全部通过。

## 本版改动

- 数字字母混合热词解码规整与后处理大小写精准还原（#361，双端同改）：`HotwordEncoderNormalizer.ts` + `LexiconMixedTermNormalizer.ts`，支持数字字母混合词、含小数点版本号及写入 `sysGeneralLexicon` 的非预置车牌识别与标准写法还原。

## 本次构建上执行的验收

- 三道真机门禁在包内 Diagnostics 签名 HAP（`84351afb…7e7b8`，从 Diagnostics SDK ZIP 解出安装，versionCode 339，构建身份 `572ea8fa`，设备 `7GK0226326015655`）上一次性全绿通过：
  - `customer-ptt`：12/12 PASS，原生流残留 0，RSS 增长 21.0 MiB，峰值 432.2 MiB。
  - `speaker-vad-turn`：2/2 PASS，原生流残留 0，RSS 峰值 574.1 MiB。
  - `diarization-windows`：4/4 PASS（识别人数 `1/4/4/4`，RTF `0.266–0.273`，原生流残留 0），资源结论按惯例为 **INCONCLUSIVE**（RSS 增长 45.2 MiB、峰值 790.7 MiB、斜率 3.6 MiB/min）。
- 客户 M1～M5（附加用例）4/5（仅 M1 会话结束前无端点，与 0.3.38 逐条完全一致）。
- 公开 HAR：API 23 编译 60 个文件 PASS，干净宿主编译 PASS，脱敏检查 PASS（16 文件、1 HAR）。
- 包内 Demo 源码独立构建 PASS：从最终 ZIP 解出 `demo-source` 构建未签名 HAP（`1b10a18e…d4d9`），本地补入签名与授权后产出已签名 HAP（`cdb5526e…16d2`），真机安装显示“默认中英模型已就绪 · 点击开始识别”，2 轮转写冒烟 PASS（`sdk=PASS memory=PASS emptyFinalRate=0.000`）。

## 沿用的证据及依据

- PR `#361`（`c6f1a17d`，10 条混合热词 A/B 及预置/非预置车牌真机验证、Harmony 契约单测 593/594 通过）在合入 `main` 时验证，本次除版本号、日期与文档外运行时代码未改动。

## 未完成与风险

- 低端机（EC521S）未测；断网与流量观测、完整发版功能矩阵与冻结包上 DER 重测未在本轮执行；本候选包尚未对外发布或远端归档。
