package com.amphion.asr.internal

import android.util.Base64
import androidx.test.platform.app.InstrumentationRegistry
import com.amphion.asr.AmphionDeviceIdProvider
import com.amphion.asr.AsrErrorCode
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 单文件分组授权（签发端 `dual-base-asr-supplement-v1`）：外层只列双能力存量设备，新增仅 ASR 设备在签名内的
 * 独立签名信封 `asrOnlyGrant`。存量走外层，新增走内层，两组都不中则拒绝；内层只能收窄能力。
 */
class LicenseAsrOnlyGrantDeviceTest {
    private val host = InstrumentationRegistry.getInstrumentation().targetContext
    private val keys = keyPair()
    private val salt = "salt-test"

    private fun keyPair(): KeyPair = KeyPairGenerator.getInstance("EC").apply {
        initialize(ECGenParameterSpec("secp256r1"))
    }.generateKeyPair()
    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
    private fun hash(sn: String) = DeviceLicenseFingerprint.computeFromSerial(sn, salt)
    private fun devices(vararg sn: String) = JSONArray().apply { sn.forEach { put(hash(it)) } }

    private fun envelope(payload: JSONObject, signer: KeyPair = keys): JSONObject {
        val bytes = payload.toString().toByteArray(Charsets.UTF_8)
        val signature = Signature.getInstance("SHA256withECDSA").run {
            initSign(signer.private); update(bytes); sign()
        }
        return JSONObject().put("payload_b64", b64(bytes))
            .put("sig_b64", b64(signature)).put("alg", "SHA256withECDSA")
    }

    private fun claims(id: String, features: List<String>, deviceHashes: JSONArray) = JSONObject().apply {
        put("licenseId", id)
        put("customer", "test")
        put("features", JSONArray(features))
        put("deviceIdHashAlg", "SHA-256")
        put("deviceIdSaltId", salt)
        put("authorizedDeviceHashes", deviceHashes)
        put("expiresAt", "")
        put("maintenanceUntil", "")
        put("sdkMajor", 1)
    }

    private fun asrOnly(edit: JSONObject.() -> Unit = {}) =
        claims("LIC-1-ASR", listOf("ASR"), devices("NEW-1", "NEW-2")).apply(edit)

    private fun grouped(supplement: JSONObject = envelope(asrOnly())): String =
        envelope(claims("LIC-1", listOf("ASR", "TTS"), devices("OLD-1", "OLD-2")).apply {
            put("deviceGrantMode", "dual-base-asr-supplement-v1")
            put("asrOnlyGrant", supplement)
        }).toString()

    private fun verify(license: String, sn: String, feature: String = "ASR") = LicenseVerifier.verify(
        ctx = host, licenseText = license, publicKeyB64 = b64(keys.public.encoded), expiryGraceDays = 0,
        deviceIdProvider = AmphionDeviceIdProvider { sn }, sdkMajor = 1, requiredFeature = feature,
    )

    @Test fun dualGrantDeviceKeepsTheOuterGrant() {
        for (feature in listOf("ASR", "TTS")) {
            val result = verify(grouped(), "old-2", feature)
            assertEquals(AsrErrorCode.OK, result.errorCode)
            assertEquals("LIC-1", result.status.licenseId)
            assertEquals(listOf("ASR", "TTS"), result.status.features)
        }
    }

    @Test fun addedDeviceIsLicensedForAsrOnly() {
        val result = verify(grouped(), "NEW-1")
        assertEquals(AsrErrorCode.OK, result.errorCode)
        assertEquals("LIC-1-ASR", result.status.licenseId)
        assertEquals(listOf("ASR"), result.status.features)
        assertEquals(AsrErrorCode.LICENSE_FEATURE_MISSING, verify(grouped(), "NEW-1", "TTS").errorCode)
    }

    @Test fun deviceInNeitherGroupIsRejected() {
        assertEquals(AsrErrorCode.LICENSE_DEVICE_MISMATCH, verify(grouped(), "OTHER").errorCode)
    }

    @Test fun supplementIsIgnoredWithoutTheGroupedMode() {
        val license = envelope(claims("LIC-1", listOf("ASR", "TTS"), devices("OLD-1")).apply {
            put("asrOnlyGrant", envelope(asrOnly()))
        }).toString()
        assertEquals(AsrErrorCode.LICENSE_DEVICE_MISMATCH, verify(license, "NEW-1").errorCode)
    }

    @Test fun supplementMustCarryItsOwnTrustedSignature() {
        val foreign = envelope(asrOnly(), keyPair())
        assertEquals(AsrErrorCode.LICENSE_SIGNATURE_INVALID, verify(grouped(foreign), "NEW-1").errorCode)
    }

    @Test fun supplementCanOnlyNarrowTheDualGrant() {
        val widened = listOf<JSONObject.() -> Unit>(
            { put("features", JSONArray(listOf("ASR", "TTS"))) },
            { put("licenseId", "LIC-2-ASR") },
            { put("customer", "other") },
            { put("expiresAt", "2099-01-01") },
            { put("deviceIdSaltId", "other-salt") },
            { put("authorizedDeviceHashes", devices("NEW-1", "OLD-1")) },
            { put("authorizedDeviceHashes", JSONArray()) },
            { put("deviceGrantMode", "dual-base-asr-supplement-v1"); put("asrOnlyGrant", envelope(asrOnly())) },
        )
        for (edit in widened) {
            assertEquals(AsrErrorCode.LICENSE_MALFORMED, verify(grouped(envelope(asrOnly(edit))), "NEW-1").errorCode)
        }
    }
}
