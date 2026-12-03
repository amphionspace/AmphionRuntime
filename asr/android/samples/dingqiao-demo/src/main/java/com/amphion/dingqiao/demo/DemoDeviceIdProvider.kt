package com.amphion.dingqiao.demo

import android.content.Context
import android.util.Log
import com.amphion.deviceid.DeviceIdentity
import com.amphion.dingqiao.LicenseDeviceIdProvider

/**
 * Demo 侧的设备标识提供器：解析逻辑在 [DeviceIdentity]，与独立探测包
 * （`samples/device-id-probe`）共用同一份源码，保证签发时读到的标识与运行时校验的一致。
 *
 * 两者必须用同一把签名密钥构建——ANDROID_ID 按签名密钥划分。
 */
object DemoDeviceIdProvider : LicenseDeviceIdProvider {

    const val TAG: String = "AmphionDeviceId"

    override fun getDeviceSerial(context: Context): String? {
        val result = DeviceIdentity.resolve(context)
        Log.i(TAG, "device identity source=${result.source.name} value=${result.value ?: "-"}")
        return result.value
    }

    fun describe(context: Context): String = DeviceIdentity.resolve(context).describe()
}
