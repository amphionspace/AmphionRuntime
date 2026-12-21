# Amphion 统一离线 License 签发工具

我方用这套 CLI 生成密钥对、签发离线授权文件（`.lic`），交付给业务方放进 App。ASR 与 TTS 共享同一份 `amphion-license.lic`、同一套 claims 字段和同一套 SN 白名单哈希算法。

## 0. 安装依赖

```bash
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

`openpyxl==3.1.5` 是正式 Excel 输入门禁的一部分：工具据此区分文本、数字、日期和公式单元格。没有该依赖时，正式流程不接受 `.xlsx`。

## 1. 正式商用交付入口

正式设备白名单交付统一使用 `license_delivery.py`，流程固定为 `plan -> issue -> verify -> record`。旧的 `issue_license.py` 保留兼容，但不提供 Excel 输入、风险确认、最终 ZIP 验收和 Git 台账门禁。

先复制并填写 [`license-request.example.json`](license-request.example.json)。申请必须显式声明永久/到期、无限/有限维护期、包名记录、证书绑定和完整源文件摘要；正式流程固定 `deviceBinding=required`。

```bash
.venv/bin/python license_delivery.py plan \
  --request /受控目录/license-request.json \
  --input-dir /受控目录/sn-input \
  --out /受控目录/plan.json

.venv/bin/python license_delivery.py issue \
  --repo "$(git rev-parse --show-toplevel)" \
  --request /受控目录/license-request.json \
  --plan /受控目录/plan.json \
  --input-dir /受控目录/sn-input \
  --operator "<操作者身份>" \
  --acknowledge DUPLICATE_SN \
  --out-dir /受控目录/output

.venv/bin/python license_delivery.py verify \
  --repo "$(git rev-parse --show-toplevel)" \
  --request /受控目录/license-request.json \
  --plan /受控目录/plan.json \
  --input-dir /受控目录/sn-input \
  --zip /受控目录/output/'<deliveryId>'.zip \
  --operator "<验收人身份>" \
  --out-prefix /受控目录/output/'<deliveryId>'.zip

.venv/bin/python license_delivery.py record \
  --repo "$(git rev-parse --show-toplevel)" \
  --plan /受控目录/plan.json \
  --zip /受控目录/output/'<deliveryId>'.zip \
  --issuance /受控目录/output/'<deliveryId>'.issuance.json \
  --verification /受控目录/output/'<deliveryId>'.zip.verification.json \
  --operator "<交付人身份>" \
  --delivered-at YYYY-MM-DD
```

有 `previousLicenseId` 时，四个涉及 SN 重算的阶段都必须提供旧版完整申请和旧版输入目录；不能用增量 SN 文件直接签发：

```text
--previous-request /受控目录/previous/license-request.json
--previous-input-dir /受控目录/previous/sn-input
```

计划中的每个 warning 都必须用独立的 `--acknowledge <code>` 确认。`--allow-dirty` 只生成 `production=false` 的排查产物，`record` 永远拒绝登记。

客户 ZIP 固定只含六个文件，不含明文 SN、设备哈希全集、源文件、私钥位置或本机绝对路径。验收回执在 ZIP 外生成，因为 ZIP 不能包含自身摘要。Git 台账只保存随机 `snSetId`、数量和产物摘要；原始申请、计划、签发回执、验收回执和正式 ZIP 应保存在组织批准的受控制品域。

### 1.1 单文件分组授权（本地签发，先验证接入）

仅在上期完整快照是 ASR＋TTS、本期无移除且新增只开 ASR 时，显式指定 `policy.features=["ASR","TTS"]`、`policy.newDeviceFeatures=["ASR"]`，并提供同一客户、同一项目、策略未变的 `previousLicenseId` 和原始申请。计划会固定上期快照及两组设备数。上期清单必须与本次申请的双能力分组完全一致；不要把曾多开 TTS 的整包当作基线。

`amphion-license.lic` 仍是一个 ECDSA 签名信封。签名内 `features` 和 `authorizedDeviceHashes` 仅对应原双授权设备。`deviceGrantMode=dual-base-asr-supplement-v1` 表示签名内还包含 `asrOnlyGrant`，它是对新增设备独立签名的标准 ASR 信封，ID 为主 ID 后缀 `-ASR`。两组非空且互斥。禁止展平为同一个白名单。

ASR SDK 自鸿蒙 0.3.36、安卓 0.3.18 起直接读取这种文件：先验外签，本机不在外层名单时再验内签、同策略、组间互斥和 SN 归属，未命中则拒绝；仅 ASR 组设备要求 TTS 时拒绝。更早版本只识别外层设备，新增设备会报 6007：现场设备未全部升级前，可用 `select_license.py` 在部署时按 SN 离线选取当前设备的有效文件。`verify` 仅表示签名与清单核验通过，不等同于已部署或已验证目标机。旧版单组校验工具不适用于全量统计。现场设备未全部升级前不要整包推送，也不要把签发直接登记为现场已交付。

## 2. 一次性生成密钥对

```bash
.venv/bin/python gen_keypair.py --out-private amphion-license-private.pem
```

生产环境建议加口令加密私钥：

```bash
.venv/bin/python gen_keypair.py --out-private amphion-license-private.pem --password "<强口令>"
```

输出的公钥 base64 填进各端构建配置的 `AMPHION_LICENSE_PUBLIC_KEY`。私钥是整套授权体系的信任根，泄露后任何人都能签发有效 license，必须离线保管，严禁进 git、严禁外发。

## 3. 兼容签发入口

```bash
.venv/bin/python issue_license.py \
  --private-key amphion-license-private.pem \
  --customer "ACME Co." \
  --license-id AMP-2026-0001 \
  --device-id-file devices.txt \
  --expires 2027-06-03 \
  --maintenance-until 2027-06-30 \
  --install-tier LE_100K \
  --features ASR,TTS \
  --out amphion-license.lic
```

`features` 只放产品级授权项：`ASR`、`TTS` 或两者。语言、警务增强、热词、声纹、模型名都不是 license feature。

`--application-id` 和 `--bundle-name` 可选，仅写入记录，不作为 Android 端授权边界。设备 SN 白名单使用：

```text
SHA-256(trim(upper(serial)) + deviceIdSaltId)
```

默认 `deviceIdSaltId` 为：

```text
DQ-TIASSISTANT-20260623-69CD375699165832C1D2E9EA77C8BE71
```

## 4. 本地校验

```bash
.venv/bin/python verify_license.py \
  --license amphion-license.lic \
  --public-key-b64 "<构建配置里的公钥>" \
  --device-id SN001 \
  --sdk-major 1 \
  --sdk-release-date 2026-06-23 \
  --required-feature ASR
```

TTS 包验收时把 `--required-feature` 改成 `TTS`。

端到端闭环自测：

```bash
bash selftest.sh
```

## 5. `.lic` 文件结构

信封：

```json
{
  "payload_b64": "<base64(UTF-8 JSON of claims)>",
  "alg": "SHA256withECDSA",
  "sig_b64": "<base64(DER ECDSA-P256 signature over decoded payload bytes)>"
}
```

签名覆盖 payload 解码后的原始字节，SDK 端不重新序列化，避免不同 JSON 序列化方式导致验签不一致。

payload claims 字段：

| 字段 | 含义 | 必填 |
| --- | --- | --- |
| applicationBindingMode | 新 SDK：`none`/`record-only` 不限制，`allowlist` 多包白名单，`bound` 单包绑定；旧授权缺省时保留原平台语义 | 新签发必填 |
| applicationId | Android 宿主包名记录，也是兼容单包字段 | 否 |
| applicationIds | Android applicationId 白名单，`allowlist` 时最多 50 个 | 否 |
| bundleName | HarmonyOS bundleName 记录，也是兼容单包字段 | 否 |
| bundleNames | HarmonyOS bundleName 白名单，`allowlist` 时最多 50 个 | 否 |
| certSha256 | 兼容字段，绑定签名证书 SHA-256 | 否 |
| signingCertDigest | 绑定签名证书 SHA-256 | 否 |
| customer | 客户名 | 否 |
| deviceIdHashAlg | 设备哈希算法，目前固定 SHA-256 | 否 |
| deviceIdSaltId | 设备 SN 哈希盐编号 | 否 |
| authorizedDeviceHashes | 授权设备哈希列表 | 否 |
| licenseId | 授权编号 | 否 |
| issuedAt | 签发日期 yyyy-MM-dd | 否 |
| expiresAt | 到期日期 yyyy-MM-dd，空表示永久 | 否 |
| maintenanceUntil | 可升级维护期 yyyy-MM-dd，空表示不限制 | 否 |
| installTier | 装机量档位标识 | 否 |
| features | 产品级授权能力列表，仅允许 ASR、TTS | 否 |
| sdkMajor | 兼容 SDK 大版本 | 否 |

新 SDK 按签名中的显式策略校验：`none` 和 `record-only` 不限制包名，`bound` 校验单包，`allowlist` 校验对应平台的多包名单。没有策略字段的旧授权保留原平台语义：ASR/Harmony TTS 不按包名绑定，Android TTS 对非空 `applicationId`（或回退的 `bundleName`）仍绑定。

兼容旧 SDK 的不绑定应用共用授权仍须选择 `policy.applicationRecord.mode=none`，并将 `applicationId` 和 `bundleName` **同时留空**。旧 Android TTS 不认识显式 `record-only`，会继续按非空应用标识绑定；旧 ASR 也不会执行新增的 `allowlist`。因此验证报告中的策略名称不能替代 SDK 版本验收，宿主标识可另记受控交付记录。

## 6. 测试专用构建（测试签名公钥）

测试环境签发 Worker 的签名公钥不在正式信任集里，设备会拒绝测试环境签出的授权（例如离线额度证书）。要在设备上验证，只能用**测试专用构建**：正式信任集保持不变，在其后追加 `test_trust_keys.json` 里登记的测试公钥（目前只有国内测试 `cn-test-formal-v1`，SPKI SHA-256 `68f5e388…ecd4`）。测试专用构建不得外发。

- 安卓（ASR、TTS）：构建时加 `-PAMPHION_LICENSE_TEST_TRUST=cn-test-formal-v1`。产物 `BuildConfig.LICENSE_TEST_TRUST` 记录追加的 ID，ASR 版本号带 `-testtrust`。不加属性时产物与正式构建一致；`AMPHION_LICENSE_PUBLIC_KEY` 本身含测试公钥时构建直接失败。
- 鸿蒙（ASR、TTS）：ArkTS 常量没有构建开关，在临时 worktree（非 `main`、非 `release/*`）里执行 `python3 tools/license/trust_guard.py harmony-apply --key cn-test-formal-v1`，构建 HAR/HAP 后 `harmony-revert`，改动不要提交。
- 护栏：`python3 tools/license/trust_guard.py check-sources` 检查四处源码信任集；`check-artifact <AAR/APK/HAR/HAP/ZIP>` 检查产物（含嵌套压缩包）；两者发现测试公钥时退出码 1。`license_delivery.py` 读取内置信任集时也会拒绝测试公钥。
- 新增测试公钥：只登记公钥（`openssl pkey -pubout -outform DER | base64`）和指纹，私钥不离开签发环境。

## 7. 旧入口兼容

`asr/tools/license/` 下的通用 Python 脚本保留为兼容包装器，实际执行这里的共享工具。TTS 交付分支应直接复用 `tools/license/`，不要再复制一套签发逻辑。
