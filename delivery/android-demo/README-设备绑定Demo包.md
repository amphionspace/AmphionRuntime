# 设备绑定 Demo 包：签发、打包、验证

目标：**装上即用**（使用方不做任何授权操作），且**换台机器就失效**。

## 为什么绑的不是 SN

`Build.getSerial()` 在 Android 10 起需要 `READ_PRIVILEGED_PHONE_STATE`（signature|privileged），只有系统应用拿得到。两台机器实测，普通安装的应用读 SN 全部为空：

| 设备 | 系统 | adb shell（特权） | 应用自身（`run-as`） |
| --- | --- | --- | --- |
| BRA-AL00 | Android 12 | `ro.serialno` 有值 | `ro.serialno` / `ro.boot.serialno` / `ro.vendor.serialno` 全空 |
| OnePlus PHK110 | Android 16 | 有值 | 同上为空 |

鼎桥现网能按 SN 绑定，是因为他们的宿主是系统应用。普通安装的 Demo 包做不到，所以统一改用 **ANDROID_ID**：按「设备 + 用户 + 应用签名密钥」生成，重启不变、重装不变，恢复出厂或换签名密钥会变。换一台机器这个值就不同，license 不通过——**这是真绑定，不是把标识写死在包里**。

取标识的优先级见 `DemoDeviceIdProvider`：先试真 SN（特权宿主可用，与鼎桥现网同口径），读不到再用 ANDROID_ID。两者走同一套哈希 `SHA-256(大写去空白(标识) + deviceIdSaltId)`。

## 怎么拿到目标机的设备标识

**发独立探测包 `samples/device-id-probe`（约 1.5 MB，不含 SDK 与模型）**，打开第一屏就是那一行，带一键复制。使用方的操作说明见 `delivery/demo-device-bound-<日期>/给客户-如何获取设备标识.md`。

探测包必须与正式包**用同一把签名密钥**：ANDROID_ID 按「设备 + 用户 + 应用签名密钥」划分，同一把 key 签出来的不同应用读到的值相同，换把 key 就是另一个值。已实测：BRA-AL00 上探测包与 484 MB 的 Demo 都读到 `4ea00b3014285e21`。

解析逻辑是两边共用的一份源码 `asr/android/shared/device-identity/.../DeviceIdentity.kt`（两个模块的 `sourceSets` 都把它加进来），取值顺序：真实 SN（特权宿主）→ ANDROID_ID → 安装标识（前两者都取不到时生成并持久化，卸载重装会变）。

Demo 自己也照常显示：主界面状态栏那一行，进界面立刻显示，不等模型加载。有 adb 时也可以直接取：

```
adb shell run-as com.amphion.dingqiao.demo cat files/device-identity.txt
```

## 打包

```
# 正式包：绑定设备，默认三个月有效期
delivery/android-demo/build_device_bound_apk.sh <设备标识> <产物名> [yyyy-MM-dd] [登记备注]

# 探测包：不绑设备，只用来读标识，必须给短有效期
delivery/android-demo/build_device_bound_apk.sh --cert-only <产物名> <yyyy-MM-dd> [备注]
```

脚本会签发 license、临时换进 `src/main/assets/amphion-license.lic`、构建、把 APK 复制到 `delivery/demo-device-bound-<日期>/`，然后**把 assets 还原**（该文件是 gitignore 的本地基线，不要直接改）。基线备份在 `.secure/license-deliveries/demo-baseline/`。

license 同时绑我方 release 签名证书 `8d9de5c7…`，换签名也不通过。

## 外部人员：两步

他们的机器没有特权读 SN，我方也拿不到他们的 ANDROID_ID，所以必须两步：

1. 发 `设备标识探测.apk`（1.5 MB）+ `给客户-如何获取设备标识.md`，他们回传一行标识。
2. 用那个标识跑正式打包，发第二个包。装上即用，换机失效。

登记：设备编号 `09001000000369` 与回传的 ANDROID_ID 一一对应记在交付台账里；这个 SN 现在只是登记用的编号，不再是绑定键。

## 已验证（2026-12-03）

| 步骤 | 机器 | 结果 |
| --- | --- | --- |
| 读设备标识 | OnePlus PHK110 / Android 16 | `0c662faee29a309c（来源 ANDROID_ID）` |
| 装 BRA-AL00 的包 | OnePlus PHK110 | 「引擎初始化失败 1002200033 code=6007: INVALID」+ 显示本机标识 —— **换机确实失效** |
| 装本机绑定的包 | OnePlus PHK110 | 「默认中英模型已就绪」——**装上即用** |
| 实跑识别 | OnePlus PHK110 | 回放一条 55 s 两人对话，6 条非空 final，文字正常 |
| 同样三步 | BRA-AL00 / Android 12 | 结果一致 |

## 注意

- androidTest 载体必须和应用一样注入 `DemoDeviceIdProvider`，否则设备白名单判 `device SN unavailable`，报 `6007 INVALID`。本轮已修 `DqSupport.kt`、`DqRuntimeFastLoadInstrumentedTest.kt`、`DingqiaoCustomerBugEvidenceInstrumentedTest.kt`。
- OnePlus 这类开了多用户/应用分身的机器，`adb install` 要加 `--user 0`，否则报 `Failure [-99]`。
- ANDROID_ID 恢复出厂设置会变，换包需重签。
