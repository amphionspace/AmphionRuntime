package com.lits.tts.sdk.internal

import com.lits.tts.sdk.TtsErrorCode
import com.lits.tts.sdk.TtsLicenseStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

class QuotaChainVerifierTest {

    private class SoftKey(val kp: KeyPair = genEcKey()) : QuotaChainVerifier.DeviceKey {
        override fun publicKeySpki(): ByteArray = kp.public.encoded
        override fun sign(challenge: ByteArray): ByteArray =
            Signature.getInstance("SHA256withECDSA").run { initSign(kp.private); update(challenge); sign() }
    }

    private class MemClock(var value: String = "") : LicenseClock {
        override fun read(): String = value
        override fun write(day: String) {
            if (value < day) value = day
        }
    }

    @Test
    fun ttsChainVerifiesAndEnforcesPolicyAndClockWatermark() {
        val rootKp = genEcKey()
        val siteKp = genEcKey()
        val devKey = SoftKey()
        val roots = Base64Codec.encode(rootKp.public.encoded)
        val saltId = "DQ-TTS-SALT-0001"
        val serial = "SNTTS0001"

        val chain = issueChain(
            rootKp = rootKp,
            siteKp = siteKp,
            devKey = devKey,
            serial = serial,
            saltId = saltId,
            features = listOf("ASR", "TTS"),
            expiresAt = "2027-01-10",
            quotaExpiresAt = "2027-01-10",
        )
        val clock = MemClock()
        val ok = LicenseVerifier.verifyQuotaChain(
            text = chain,
            publicKeyB64 = roots,
            pkg = "com.lits.tts.demo",
            serial = serial,
            sdkMajor = 1,
            sdkReleaseDate = "2026-06-23",
            requiredFeature = "TTS",
            nowMillis = utc("2026-12-21"),
            deviceKey = devKey,
            clock = clock,
        )
        assertTrue(ok.errorMessage, ok.ok)
        assertEquals(TtsLicenseStatus.State.LICENSED, ok.status.state)
        assertEquals("quota", ok.status.installTier)
        assertEquals("Q-TTS-001#1", ok.status.licenseId)
        assertEquals(1L, ok.status.quotaSeq)
        assertEquals(5L, ok.status.quotaMaxDevices)
        assertEquals("2026-12-21", clock.value)

        // 时钟回调到过期前，仍被水位拦截为 LICENSE_EXPIRED
        clock.write("2027-01-11")
        val rolledBack = LicenseVerifier.verifyQuotaChain(
            text = chain,
            publicKeyB64 = roots,
            pkg = "com.lits.tts.demo",
            serial = serial,
            sdkMajor = 1,
            sdkReleaseDate = "2026-06-23",
            requiredFeature = "TTS",
            nowMillis = utc("2026-12-21"),
            deviceKey = devKey,
            clock = clock,
        )
        assertFalse(rolledBack.ok)
        assertEquals(TtsErrorCode.LICENSE_EXPIRED, rolledBack.errorCode)

        // 换了设备密钥应报 LICENSE_DEVICE_MISMATCH
        val wrongKey = LicenseVerifier.verifyQuotaChain(
            text = chain,
            publicKeyB64 = roots,
            pkg = "com.lits.tts.demo",
            serial = serial,
            sdkMajor = 1,
            sdkReleaseDate = "2026-06-23",
            requiredFeature = "TTS",
            nowMillis = utc("2026-12-21"),
            deviceKey = SoftKey(),
            clock = MemClock(),
        )
        assertFalse(wrongKey.ok)
        assertEquals(TtsErrorCode.LICENSE_DEVICE_MISMATCH, wrongKey.errorCode)
    }

    @Test
    fun asrOnlyQuotaChainIsRejectedByTts() {
        val rootKp = genEcKey()
        val siteKp = genEcKey()
        val devKey = SoftKey()
        val roots = Base64Codec.encode(rootKp.public.encoded)
        val chain = issueChain(
            rootKp = rootKp,
            siteKp = siteKp,
            devKey = devKey,
            serial = "SNASR0001",
            saltId = "DQ-TTS-SALT-0001",
            features = listOf("ASR"),
            expiresAt = "",
            quotaExpiresAt = "",
        )
        val r = LicenseVerifier.verifyQuotaChain(
            text = chain,
            publicKeyB64 = roots,
            pkg = "com.lits.tts.demo",
            serial = "SNASR0001",
            sdkMajor = 1,
            sdkReleaseDate = "2026-06-23",
            requiredFeature = "TTS",
            nowMillis = utc("2026-12-21"),
            deviceKey = devKey,
            clock = MemClock(),
        )
        assertFalse(r.ok)
        assertEquals(TtsErrorCode.LICENSE_FEATURE_MISSING, r.errorCode)
    }

    @Test
    fun strictJsonAndActivationDeactivationRoundTrip() {
        for (bad in listOf("""{"a":1,"a":2}""", """{"a":1.5}""", """{"a":NaN}""", """{"a":1} trailing""", """{"a":01}""")) {
            val rejected = try { StrictJson.parse(bad); false } catch (_: StrictJson.JsonError) { true }
            assertTrue(bad, rejected)
        }
        val devKey = SoftKey()
        val req = QuotaChainVerifier.activationRequest(
            serial = "sn1234",
            saltId = "DQ-TTS-SALT-0001",
            platform = "android_arm64",
            bundleName = "com.lits.tts.demo",
            today = "2026-12-21",
            key = devKey,
            b64e = Base64Codec::encode,
        )
        assertFalse(req.contains("SN1234"))
        assertFalse(req.contains("sn1234"))

        val rootKp = genEcKey()
        val siteKp = genEcKey()
        val chain = issueChain(rootKp, siteKp, devKey, "SN1234", "DQ-TTS-SALT-0001", listOf("TTS"), "", "")
        val receipt = QuotaChainVerifier.deactivationReceipt(
            chain, "2026-12-21", devKey, Base64Codec::decode, Base64Codec::encode,
        )
        @Suppress("UNCHECKED_CAST")
        val env = StrictJson.parse(receipt) as Map<String, Any?>
        @Suppress("UNCHECKED_CAST")
        val claims = StrictJson.parse(String(Base64Codec.decode(env["payload_b64"] as String), Charsets.UTF_8)) as Map<String, Any?>
        assertEquals("amphion.deactivation-receipt.v1", claims["type"])
        assertEquals(1L, claims["seq"])
    }

    private fun issueChain(
        rootKp: KeyPair,
        siteKp: KeyPair,
        devKey: SoftKey,
        serial: String,
        saltId: String,
        features: List<String>,
        expiresAt: String,
        quotaExpiresAt: String,
    ): String {
        val siteSpkiB64 = Base64Codec.encode(siteKp.public.encoded)
        val siteKeyId = sha256Hex(siteKp.public.encoded)
        val enrollSha = sha256Hex("enroll".toByteArray(Charsets.UTF_8))
        val featJson = features.joinToString(",") { "\"$it\"" }
        val quotaPayload = """{"type":"amphion.quota.v1","quotaId":"Q-TTS-001","customer":"Demo","projectId":"PRJ-1","issuedAt":"2026-12-01","issueNotAfter":"2026-12-31","licenseExpiresAt":"$quotaExpiresAt","maxDevices":5,"features":[$featJson],"sdkMajor":1,"maintenanceUntil":"2027-12-31","deviceIdSaltId":"$saltId","applicationBindingMode":"none","bundleNames":[],"applicationIds":[],"site":{"siteId":"SITE-1","publicKey":"$siteSpkiB64","keyId":"$siteKeyId","hardware":[],"minHardwarePresent":0},"enrollmentSha256":"$enrollSha","reassignment":{"mode":"capped","budget":1}}"""
        val quotaPayloadBytes = quotaPayload.toByteArray(Charsets.UTF_8)
        val quotaEnv = signEnvelope(quotaPayloadBytes, rootKp.private)
        val qSha = sha256Hex(quotaPayloadBytes)
        val snHash = sha256Hex((serial.trim().uppercase(Locale.ROOT) + saltId).toByteArray(Charsets.UTF_8))
        val devPubHash = sha256Hex(devKey.publicKeySpki())
        val devPayload = """{"type":"amphion.device-license.v1","licenseId":"Q-TTS-001-1","quotaId":"Q-TTS-001","quotaSha256":"$qSha","siteKeyId":"$siteKeyId","seq":1,"snHash":"$snHash","deviceIdSaltId":"$saltId","devicePublicKeySha256":"$devPubHash","features":[$featJson],"licenseExpiresAt":"$expiresAt","issuedAt":"2026-12-21","logIndex":0,"logPrevHash":"${"0".repeat(64)}"}"""
        val devEnv = signEnvelope(devPayload.toByteArray(Charsets.UTF_8), siteKp.private)
        return """{"format":"amphion.quota-chain.v1","quota":$quotaEnv,"device":$devEnv}"""
    }

    private fun signEnvelope(payload: ByteArray, priv: PrivateKey): String {
        val sig = Signature.getInstance("SHA256withECDSA").run { initSign(priv); update(payload); sign() }
        return """{"payload_b64":"${Base64Codec.encode(payload)}","alg":"SHA256withECDSA","sig_b64":"${Base64Codec.encode(sig)}"}"""
    }

    private fun sha256Hex(b: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { String.format(Locale.ROOT, "%02X", it) }

    private fun utc(day: String): Long = SimpleDateFormat("yyyy-MM-dd", Locale.ROOT)
        .apply { timeZone = TimeZone.getTimeZone("UTC") }.parse(day)!!.time

    companion object {
        private fun genEcKey(): KeyPair = KeyPairGenerator.getInstance("EC")
            .apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
    }
}
