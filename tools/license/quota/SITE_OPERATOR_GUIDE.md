# 4Hz 离线额度证书 · 签发点现场操作手册

本手册面向客户内网环境下的离线授权签发点运维人员。整个激活、换机、对账过程**不需要公网**。

---

## 1. 准备环境与安全要求

1. **运行环境**：Linux / macOS，Python 3.9 及以上，安装依赖：
   ```bash
   python3 -m venv .venv
   .venv/bin/pip install -r requirements.txt
   ```
2. **文件完整性校验**（仅确认传输未损坏，不能替代根公钥信任核对）：
   ```bash
   sha256sum -c SHA256SUMS.txt
   ```
   安装额度证书前，请通过独立可信渠道（如官方 SDK 发布记录或商务交付确认邮件）核对同目录 `TRUSTED_ROOTS.txt` 中两把正式根公钥的 SHA-256 指纹：
   - `47d4656c083b835941285f68ba7d0bbdc55ec3f39bb1976bb8acd26df049d396`
   - `46ed9d0880188f93febc4093fb0478d8363f6e6fd398f041ecbbb3d6bcc56011`
3. **设置签发点私钥口令**（至少 12 个字符，妥善离线保管，不要写进脚本或明文命令历史；空口令、不足 12 位或读取失败时清零并停止）：
   ```bash
   if ! IFS= read -r -s -p "Site passphrase: " AMPHION_SITE_PASSPHRASE || [ "${#AMPHION_SITE_PASSPHRASE}" -lt 12 ]; then
     echo "" >&2
     echo "未读取到至少 12 位的有效口令，已停止；请重试后再执行操作" >&2
     unset AMPHION_SITE_PASSPHRASE
   else
     echo
     export AMPHION_SITE_PASSPHRASE
   fi
   ```
   操作完成后执行 `unset AMPHION_SITE_PASSPHRASE` 清除环境变量。
4. **准备独立见证介质**（`--witness`）：建议把见证文件放在**另一块磁盘或移动介质**上，用于防止签发点整机快照回滚。

> ⚠️ `site-dir` 目录下保存着签发点私钥（`site_key.pem`）与签名日志（`audit.log`），严禁拷贝到其他机器运行，也不要删除或手工编辑。

---

## 2. 第一步：签发点入网（每台签发点只需执行一次）

在将要长期运行签发点的内网服务器上执行：

```bash
.venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
  init --customer "<客户名称>" --hardware-scheme ASCEND_NPU_VDIE_V1
```

- 常用硬件绑定方案：
  - 昇腾 910B 私有化服务器：`ASCEND_NPU_VDIE_V1`（默认）
  - 通用 Linux 服务器（`/etc/machine-id`）：`LINUX_MACHINE_ID_V1`
- 执行后生成 `./site-data/enrollment.json`。把 **`enrollment.json` 离线发给我方**（私钥不会离开本机），用于签发额度证书。

---

## 3. 第二步：安装我方下发的额度证书

收到我方交付的额度证书包（内含 `quota.json`、`TRUSTED_ROOTS.txt`、`README.md`）后，校验包内 `SHA256SUMS.txt`，然后在**同一个签发点**执行 `README.md` 中预填好 `--trusted-root` 的安装命令：

```bash
.venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
  install-quota --quota quota.json \
  --trusted-root "<TRUSTED_ROOTS.txt 中的第1把根公钥>" \
  --trusted-root "<TRUSTED_ROOTS.txt 中的第2把根公钥>"
```

- 一台签发点（一个 `--site-dir`）只能安装一张额度证书。若后续扩容或续期，请新建一个 `--site-dir` 目录重新入网申请。

---

## 4. 第三步：设备激活与查询状态

1. **设备端导出激活请求**：设备端 SDK 调用 `quotaActivationRequest(...)` 生成 `device_req.json`（只含 SN 盐哈希和设备公钥，无明文 SN）。
   > 设备 SN 需符合格式 `^[A-Z0-9]{4,64}$`（大写字母与数字）。
2. **单台激活**：
   ```bash
   .venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
     activate --request device_req.json --out amphion-license.lic
   ```
3. **工厂批量激活**：把待激活请求放入目录，批量签出 `.lic`：
   ```bash
   .venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
     activate-batch --request-dir ./requests --out-dir ./licenses
   ```
   将生成的 `amphion-license.lic` 放到对应设备，交由 SDK 初始化加载。
4. **查看当前额度与序号占用**：
   ```bash
   .venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json status
   ```

---

## 5. 第四步：换机回收（仅当证书 `reassignBudget > 0` 时可用）

1. 先在旧设备上调用 SDK 注销接口生成回执 `receipt.json`（同时销毁设备密钥并删除旧设备上的 `.lic`）。
2. 在签发点执行回收，释放该序号供新设备使用：
   ```bash
   .venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
     deactivate --receipt receipt.json
   ```
3. 若同一台设备仅恢复出厂设置或重装应用、SN 未变，可直接重新导出一份激活请求并调用 `activate`：签发点会沿用原序号，**不额外消耗名额**（旧设备授权因设备密钥已丢失而自动失效）。

---

## 6. 第五步：定期离线对账（必须按合同周期执行）

导出带签发点签名封条的全量审计日志：

```bash
.venv/bin/python site_issuer.py --site-dir ./site-data --witness /mnt/witness/w.json \
  audit-export --out audit-$(date +%Y%m%d).json
```

将 `audit-*.json`（连同约定的现场设备抽检 `amphion-license.lic` 样本）离线带回，交给我方或由企业管理员在企业控制台「**授权管理 → 签发点**」上传对账。超过 30 天未通过核对的签发点，后台会持续提示待对账。

---

## 7. 常见错误码排查

| 错误码 | 原因 | 处理方式 |
|---|---|---|
| `SITE_KEY_LOCKED` | `AMPHION_SITE_PASSPHRASE` 口令错误或私钥文件损坏 | 检查环境变量口令是否与 `init` 时一致 |
| `HARDWARE_MISMATCH` | 签发点目录被挪到了非入网机器，或硬件变更超出容忍阈值 | 回到原入网机器运行；如设备硬件更换，联系我方重新入网 |
| `QUOTA_SIGNATURE_INVALID` | `--trusted-root` 漏传或证书签名与正式根公钥不匹配 | 核对是否已传入 `TRUSTED_ROOTS.txt` 中的全部正式根公钥 |
| `QUOTA_EXHAUSTED` | 已达到证书授权台数上限 $N$ | 如有回收次数先注销闲置设备，或向我方申请新额度证书 |
| `ROLLBACK_SUSPECTED` | `--witness` 见证文件记录的位置高于当前 `audit.log` | 检查是否误还原了签发点快照或用错了见证文件 |
| `LICENSE_DEVICE_MISMATCH`（设备端） | 设备密钥丢失（清数据/重装）或授权拷到了另一台设备 | 重新导出激活请求并重新签发 |
