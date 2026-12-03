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

装任意一版 Demo，主界面状态栏第二行就是「设备标识：xxxxxxxx（来源 ANDROID_ID）」。授权不通过时也照样显示，使用方把这一行回传即可。有 adb 时也可以直接取：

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

1. 发 `外部-第1步-探测包.apk`（不绑设备、**2026-12-10 到期**）。他们装上能直接用，同时把主界面的「设备标识」回传。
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
