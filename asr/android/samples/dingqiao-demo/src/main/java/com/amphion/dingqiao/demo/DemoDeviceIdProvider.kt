package com.amphion.dingqiao.demo

import android.content.Context
import android.os.Build
import android.provider.Settings
import android.util.Log
import com.amphion.dingqiao.LicenseDeviceIdProvider

/**
 * Demo 的设备标识提供器：决定这台机器用什么身份去匹配 license 的设备白名单。
 *
 * 为什么不能只用 SN：`Build.getSerial()` 在 Android 10 起需要 `READ_PRIVILEGED_PHONE_STATE`
 * （signature|privileged），只有系统应用拿得到。BRA-AL00 / Android 12 上实测，普通安装的
 * 应用读 `ro.serialno`、`ro.boot.serialno`、`ro.vendor.serialno` 全部为空。鼎桥现网宿主是系统
 * 应用，所以 SN 这条路在他们那边成立；普通安装的 Demo 包不成立。
 *
 * 所以按优先级取两种身份：
 * 1. **真实 SN**——特权宿主（系统应用）能读到，与鼎桥现网 license 的设备白名单同口径。
 * 2. **ANDROID_ID**——普通安装能读到的稳定设备标识。它按「设备 + 用户 + 应用签名密钥」生成，
 *    重启不变、重装不变；恢复出厂或换签名密钥会变。用它做设备白名单是**真绑定**：换一台机器
 *    这个值就不同，license 不通过。
 *
 * 两种身份都走同一套哈希（`SHA-256(大写去空白(标识) + deviceIdSaltId)`），签发端用
 * `tools/license/issue_license.py --device-id-file` 生成白名单，SDK 侧不保存明文。
 */
object DemoDeviceIdProvider : LicenseDeviceIdProvider {

    const val TAG: String = "AmphionDeviceId"

    /** 本次取到的标识来源，给界面提示用。 */
    @Volatile
    var lastSource: String = ""
        private set

    override fun getDeviceSerial(context: Context): String? {
        privilegedSerial()?.let {
            lastSource = "SN"
            Log.i(TAG, "device identity source=SN value=$it")
            return it
        }
        val androidId = runCatching {
            Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID)
        }.getOrNull()?.takeIf { it.isNotBlank() && !it.equals("9774d56d682e549c", ignoreCase = true) }
        lastSource = if (androidId != null) "ANDROID_ID" else ""
        Log.i(TAG, "device identity source=${lastSource.ifEmpty { "none" }} value=${androidId ?: "-"}")
        return androidId
    }

    /** 系统应用才读得到；普通安装会抛 SecurityException 或返回 unknown。 */
    private fun privilegedSerial(): String? = runCatching {
        @Suppress("DEPRECATION")
        val value = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Build.getSerial() else Build.SERIAL
        value?.takeIf { it.isNotBlank() && !it.equals(Build.UNKNOWN, ignoreCase = true) }
    }.getOrNull()

    /** 界面展示用：标识 + 来源，授权不通过时让使用方把它回传给签发方。 */
    fun describe(context: Context): String {
        val id = getDeviceSerial(context)
        return if (id.isNullOrBlank()) "设备标识不可用" else "$id（来源 $lastSource）"
    }
}
