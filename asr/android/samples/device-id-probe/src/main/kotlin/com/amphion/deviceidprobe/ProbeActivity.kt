package com.amphion.deviceidprobe

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.text.TextUtils
import android.view.Gravity
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import com.amphion.deviceid.DeviceIdentity

/**
 * 设备标识探测：装上打开，屏幕上就是要回传的那一行，带一键复制。
 *
 * 这个包不含 SDK 和模型，只有几百 KB，但**必须与正式包用同一把签名密钥**——ANDROID_ID 按
 * 签名密钥划分，换把 key 读出来就是另一个值（见 [DeviceIdentity]）。
 */
class ProbeActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val result = DeviceIdentity.resolve(this)
        val identity = result.value ?: ""

        val pad = (resources.displayMetrics.density * 20).toInt()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
            setBackgroundColor(Color.WHITE)
        }

        root.addView(label("设备标识（请把下面这一行完整回传）", 15f, bold = true))
        root.addView(
            TextView(this).apply {
                text = if (identity.isEmpty()) "读取失败，请联系技术支持" else identity
                textSize = 26f
                setTypeface(Typeface.MONOSPACE, Typeface.BOLD)
                setTextColor(if (identity.isEmpty()) Color.RED else Color.parseColor("#1A5FD0"))
                setPadding(0, pad / 2, 0, pad / 2)
                setTextIsSelectable(true)
                ellipsize = TextUtils.TruncateAt.END
            },
        )
        root.addView(label("来源：${result.source.name}", 13f))
        root.addView(
            Button(this).apply {
                text = "复制设备标识"
                isEnabled = identity.isNotEmpty()
                setOnClickListener {
                    val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("device-identity", identity))
                    Toast.makeText(this@ProbeActivity, "已复制", Toast.LENGTH_SHORT).show()
                }
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = pad / 2 }
            },
        )
        root.addView(label(deviceInfo(), 13f, topPad = pad))
        root.addView(
            label(
                when (result.source) {
                    DeviceIdentity.Source.SN ->
                        "说明：本机按系统序列号绑定。"
                    DeviceIdentity.Source.ANDROID_ID ->
                        "说明：恢复出厂设置、切换用户或应用分身会改变这个标识，改变后需要重新签发。"
                    DeviceIdentity.Source.INSTALL_ID ->
                        "说明：本机读不到系统标识，已改用安装标识——卸载重装会改变，请勿卸载本应用。"
                    DeviceIdentity.Source.NONE ->
                        "说明：本机三种标识都取不到，请把本页截图发回。"
                },
                12f,
                topPad = pad / 2,
            ),
        )
        setContentView(root)
    }

    private fun label(text: String, size: Float, bold: Boolean = false, topPad: Int = 0) =
        TextView(this).apply {
            this.text = text
            textSize = size
            setTextColor(Color.parseColor("#444444"))
            if (bold) setTypeface(null, Typeface.BOLD)
            setPadding(0, topPad, 0, 0)
            gravity = Gravity.START
            setTextIsSelectable(true)
        }

    private fun deviceInfo(): String = buildString {
        append("机型：").append(Build.MANUFACTURER).append(' ').append(Build.MODEL).append('\n')
        append("系统：Android ").append(Build.VERSION.RELEASE)
            .append("（API ").append(Build.VERSION.SDK_INT).append("）\n")
        append("应用：").append(packageName)
    }
}
