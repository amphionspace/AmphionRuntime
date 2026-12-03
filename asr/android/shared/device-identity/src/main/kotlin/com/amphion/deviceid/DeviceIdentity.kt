package com.amphion.deviceid

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.provider.Settings
import java.util.UUID

/**
 * 离线 license 设备白名单用的「设备标识」解析。**Demo 与探测包共用这一份源码**
 * （两边 build.gradle.kts 都把 `shared/device-identity/src/main/kotlin` 加进 srcDirs），
 * 保证签发时拿到的标识与运行时校验的标识一定一致。
 *
 * 为什么不是机器 SN：`Build.getSerial()` 自 Android 10 起需要 `READ_PRIVILEGED_PHONE_STATE`
 * （signature|privileged），只有系统应用拿得到。实测 BRA-AL00 / Android 12 与 OnePlus PHK110 /
 * Android 16，普通安装的应用读 `ro.serialno`、`ro.boot.serialno`、`ro.vendor.serialno` 全为空。
 *
 * 取值顺序（第一个可用的即为结果）：
 * 1. [Source.SN]——真实序列号。只有特权宿主（系统应用）拿得到，与鼎桥现网 license 同口径。
 * 2. [Source.ANDROID_ID]——`Settings.Secure.ANDROID_ID`。任何应用免权限可读，自 Android 8 起
 *    按「设备 + 用户 + 应用签名密钥」生成：**同一把签名密钥签出来的不同应用，在同一台机器的
 *    同一用户下读到的值相同**，所以独立的探测包只要用同一把 key 签，读出来的就是正式包要用的值。
 *    重启、覆盖安装都不变；恢复出厂设置、换签名密钥、换用户（含应用分身）会变。
 * 3. [Source.INSTALL_ID]——前两者都拿不到时，首次运行生成一枚 UUID 存在应用私有目录。
 *    **卸载重装或清除数据会变**，所以用到这一档时必须在交付单里注明。
 *
 * 已知坏值一并过滤：部分老设备 ANDROID_ID 恒为 `9774d56d682e549c`，还有全零串。
 */
object DeviceIdentity {

    enum class Source { SN, ANDROID_ID, INSTALL_ID, NONE }

    data class Result(val value: String?, val source: Source) {
        /** 界面与回传用的一行文本。 */
        fun describe(): String = when {
            value.isNullOrBlank() -> "设备标识不可用"
            else -> "$value（来源 ${source.name}）"
        }
    }

    private const val PREFS = "amphion-device-identity"
    private const val KEY_INSTALL_ID = "install-id"
    private const val BROKEN_ANDROID_ID = "9774d56d682e549c"

    fun resolve(context: Context): Result {
        privilegedSerial()?.let { return Result(it, Source.SN) }
        androidId(context)?.let { return Result(it, Source.ANDROID_ID) }
        installId(context)?.let { return Result(it, Source.INSTALL_ID) }
        return Result(null, Source.NONE)
    }

    /** 只有系统应用读得到；普通安装会抛 SecurityException 或返回 unknown。 */
    private fun privilegedSerial(): String? = runCatching {
        @SuppressLint("HardwareIds")
        @Suppress("DEPRECATION")
        val value = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Build.getSerial() else Build.SERIAL
        value?.takeIf { usable(it) && !it.equals(Build.UNKNOWN, ignoreCase = true) }
    }.getOrNull()

    private fun androidId(context: Context): String? = runCatching {
        @SuppressLint("HardwareIds")
        val value = Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID)
        value?.takeIf {
            usable(it) && !it.equals(BROKEN_ANDROID_ID, ignoreCase = true) &&
                it.any { ch -> ch != '0' }
        }
    }.getOrNull()

    /** 兜底：首次运行生成并持久化。卸载重装会变。 */
    private fun installId(context: Context): String? = runCatching {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs.getString(KEY_INSTALL_ID, null)?.takeIf { usable(it) } ?: run {
            val generated = "INST-" + UUID.randomUUID().toString().replace("-", "").take(16)
            prefs.edit().putString(KEY_INSTALL_ID, generated).apply()
            generated
        }
    }.getOrNull()

    private fun usable(value: String): Boolean =
        value.isNotBlank() && !value.equals("null", ignoreCase = true) &&
            !value.equals("unknown", ignoreCase = true)
}
