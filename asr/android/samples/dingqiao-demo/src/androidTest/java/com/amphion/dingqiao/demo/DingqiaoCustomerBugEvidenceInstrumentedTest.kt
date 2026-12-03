package com.amphion.dingqiao.demo

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.amphion.dingqiao.SpeakerDiarizationConfig
import com.amphion.dingqiao.SpeakerDiarizationUpdate
import com.amphion.dingqiao.AudioInfo
import com.amphion.dingqiao.CreateEngineParams
import com.amphion.dingqiao.DingqiaoEventCode
import com.amphion.dingqiao.DingqiaoOnlineMode
import com.amphion.dingqiao.LicenseActivationCallback
import com.amphion.dingqiao.LicenseActivationResult
import com.amphion.dingqiao.PrepareRuntimeCallback
import com.amphion.dingqiao.RecognitionListener
import com.amphion.dingqiao.SpeechRecognitionEngine
import com.amphion.dingqiao.SpeechRecognitionResult
import com.amphion.dingqiao.SpeechRecognizeSdk
import com.amphion.dingqiao.StartParams
import com.amphion.dingqiao.VoiceprintRegisterParams
import java.io.File
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Replays the original customer WAV evidence attached to the Feishu bug archive.
 *
 * Assets are supplied only at build time with -PdingqiaoEvalAudioDir and are never checked in.
 * Every case records the public callback timeline and validates the SDK lifecycle contract.
 */
@RunWith(AndroidJUnit4::class)
class DingqiaoCustomerBugEvidenceInstrumentedTest {

    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val targetContext: Context get() = instrumentation.targetContext
    private val testContext: Context get() = instrumentation.context

    @Test
    fun bug02_customerLongAudio_preservesTailAndContinuousResults() {
        val writer = EvidenceWriter(targetContext, "bug02")
        prepare(writer)
        val engine = createEngine()
        try {
            val cases = listOf(
                Triple("bug02/A01.wav", "56", true),
                Triple("bug02/A02.wav", "1234567", true),
                Triple("bug02/A21.wav", "", false),
                Triple("bug02/A31_boundary.wav", "123456789", false),
            )
            val outcomes = cases.map { (asset, expected, tailAssertion) ->
                val outcome = decode(
                    engine = engine,
                    asset = asset,
                    frameSleepMs = runnerLong("frameSleepMs", 0L),
                    startExtra = longMeetingParams(maxAudioDurationMs = 300_000),
                    writer = writer,
                )
                val normalized = normalizeDigits(outcome.finalText)
                val expectedHit = expected.isEmpty() || normalized.contains(expected)
                writer.append(
                    "assertion",
                    mapOf(
                        "asset" to asset,
                        "expected" to expected,
                        "expectedHit" to expectedHit,
                        "tailAssertion" to tailAssertion,
                        "normalizedText" to normalized,
                    ),
                )
                assertLifecycle(outcome, asset)
                assertTrue("$asset must produce non-empty final text", outcome.finalText.isNotBlank())
                if (tailAssertion) {
                    assertTrue("$asset missing documented tail '$expected': ${outcome.finalText}", expectedHit)
                }
                outcome
            }
            writer.append(
                "long-mode-boundary",
                mapOf(
                    "asset" to cases.last().first,
                    "publicFinalCount" to outcomes.last().finals.size,
                    "terminalFinalCount" to outcomes.last().finals.count { it.isLast },
                    "periodicRule3PublicFinalExpected" to false,
                ),
            )
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun bug08_remoteSourceAndSnr_recordsComparableEvidence() {
        val writer = EvidenceWriter(targetContext, "bug08")
        prepare(writer)
        val engine = createEngine()
        try {
            val direct = listOf(
                "bug08/A03_2m_oblique.wav",
                "bug08/A04_2m_front.wav",
                "bug08/A08_voice_communication.wav",
                "bug08/A09_mic.wav",
            ).map { asset ->
                decode(engine, asset, 0, standardParams(), writer).also {
                    assertLifecycle(it, asset)
                }
            }
            val a03Hash = assetSha256("bug08/A03_2m_oblique.wav")
            val a04Hash = assetSha256("bug08/A04_2m_front.wav")
            writer.append(
                "source-comparison",
                mapOf(
                    "a03Sha256" to a03Hash,
                    "a04Sha256" to a04Hash,
                    "byteIdentical" to (a03Hash == a04Hash),
                    "voiceCommunicationText" to direct[2].finalText,
                    "micText" to direct[3].finalText,
                ),
            )

            val snrAssets = wavAssets("bug08_snr").sorted()
            assertEquals("expected the eight customer SNR samples", 8, snrAssets.size)
            var hits = 0
            for (asset in snrAssets) {
                val outcome = decode(engine, asset, 0, standardParams(), writer)
                assertLifecycle(outcome, asset)
                val hit = normalizeDigits(outcome.finalText).contains("你好1234")
                if (hit) hits += 1
                writer.append("snr-assertion", mapOf("asset" to asset, "expected" to "你好1234", "hit" to hit))
            }
            writer.append(
                "summary",
                mapOf("snrHits" to hits, "snrTotal" to snrAssets.size, "snrAccuracy" to hits.toDouble() / snrAssets.size),
            )
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun bug09PoliceCorpus_meetsCustomerExactMatchTarget() {
        val writer = EvidenceWriter(targetContext, "bug09-police")
        prepare(writer)
        val engine = createEngine()
        try {
            val assets = wavAssets("bug09_a14").sorted()
            assertTrue("customer police corpus must not be empty", assets.isNotEmpty())
            var lifecyclePass = 0
            var exactHits = 0
            for (asset in assets) {
                val expected = asset.substringBefore("/pcm/").substringAfterLast('/')
                val outcome = decode(engine, asset, 0, standardParams(police = true), writer)
                val lifecycleOk = lifecycleErrors(outcome).isEmpty()
                if (lifecycleOk) lifecyclePass += 1
                val hit = normalizeText(outcome.finalText).contains(normalizeText(expected))
                if (hit) exactHits += 1
                writer.append(
                    "police-assertion",
                    mapOf(
                        "asset" to asset,
                        "expected" to expected,
                        "hit" to hit,
                        "lifecycleOk" to lifecycleOk,
                        "text" to outcome.finalText,
                    ),
                )
            }
            val accuracy = exactHits.toDouble() / assets.size
            writer.append(
                "summary",
                mapOf(
                    "total" to assets.size,
                    "exactHits" to exactHits,
                    "exactAccuracy" to accuracy,
                    "lifecyclePass" to lifecyclePass,
                    "customerTarget" to 0.98,
                ),
            )
            assertEquals("all police cases must satisfy lifecycle", assets.size, lifecyclePass)
            assertTrue("customer police exact-match target is 98%, actual=$accuracy", accuracy >= 0.98)
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun bug10Hotwords_originalNamesAreRecognized() {
        val writer = EvidenceWriter(targetContext, "bug10-hotwords")
        prepare(writer)
        val hotwords = listOf("余祈根", "梅隆煜", "文赋成")
        val engine = createEngine(hotwords)
        try {
            val failures = mutableListOf<String>()
            val cases = listOf(
                "hotword/A05_yuqigen.wav" to "余祈根",
                "hotword/A32_wenfucheng.wav" to "文赋成",
            )
            for ((asset, expected) in cases) {
                val outcome = decode(engine, asset, 0, standardParams(), writer)
                val lifecycle = lifecycleErrors(outcome)
                val hit = normalizeText(outcome.finalText).contains(expected)
                writer.append(
                    "hotword-assertion",
                    mapOf(
                        "asset" to asset,
                        "expected" to expected,
                        "hit" to hit,
                        "lifecycleErrors" to JSONArray(lifecycle),
                    ),
                )
                if (lifecycle.isNotEmpty()) failures += "$asset lifecycle=$lifecycle"
                if (!hit) failures += "$asset missing '$expected': ${outcome.finalText}"
            }
            assertTrue("customer hotword failures: $failures", failures.isEmpty())
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun pttImmediateFinish_matchesDelayedCustomerSample() {
        val writer = EvidenceWriter(targetContext, "ptt-immediate")
        prepare(writer)
        val engine = createEngine()
        try {
            val immediate = decode(engine, "ptt/A10_immediate.wav", 0, pttParams(), writer)
            val delayed = decode(engine, "ptt/A11_delayed.wav", 0, pttParams(), writer)
            assertLifecycle(immediate, "PTT immediate")
            assertLifecycle(delayed, "PTT delayed")
            assertTrue("immediate PTT final must be non-empty", immediate.finalText.isNotBlank())
            assertTrue("delayed PTT final must be non-empty", delayed.finalText.isNotBlank())
            val equal = normalizeText(immediate.finalText) == normalizeText(delayed.finalText)
            writer.append(
                "comparison",
                mapOf(
                    "immediateText" to immediate.finalText,
                    "delayedText" to delayed.finalText,
                    "normalizedEqual" to equal,
                ),
            )
            assertTrue("immediate and delayed PTT samples must produce the same text", equal)
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun bug05Bug07Bug11_voiceprintAndSpeakerVadUseCustomerEvidence() {
        val writer = EvidenceWriter(targetContext, "voiceprint-speaker-vad")
        prepare(writer)
        val enrollmentAsset = "bug05/机主/enrollment_near.wav"
        val enrollmentPath = stageAsset(testContext, targetContext, enrollmentAsset, "customer_bug/enrollment_near.wav")
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(listOf(enrollmentPath), AudioInfo()),
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        writer.append("voiceprint-registration", mapOf("asset" to enrollmentAsset, "voiceprintId" to voiceprintId))

        val engine = createEngine()
        try {
            val failures = mutableListOf<String>()
            val cases = listOf("bug05/C1.wav", "bug05/C2.wav", "bug05/C3.wav")
            for (asset in cases) {
                val outcome = decode(
                    engine,
                    asset,
                    runnerLong("voiceprintFrameSleepMs", 0L),
                    voiceprintParams(voiceprintId),
                    writer,
                )
                val lifecycle = lifecycleErrors(outcome)
                val nonEmpty = outcome.finals.filter { it.text.isNotBlank() }
                val allScored = nonEmpty.all { it.speakerSimilarity != null }
                val leakedOtherSpeaker = normalizeText(outcome.finalText).contains("你好")
                writer.append(
                    "voiceprint-assertion",
                    mapOf(
                        "asset" to asset,
                        "allNonEmptyFinalsScored" to allScored,
                        "leakedOtherSpeaker" to leakedOtherSpeaker,
                        "lifecycleErrors" to JSONArray(lifecycle),
                    ),
                )
                if (lifecycle.isNotEmpty()) failures += "$asset lifecycle=$lifecycle"
                if (!allScored) failures += "$asset has a non-empty final without speakerSimilarity"
                if (leakedOtherSpeaker) failures += "$asset leaked the documented other-speaker phrase"
            }
            assertTrue("customer voiceprint/Speaker VAD failures: $failures", failures.isEmpty())
        } finally {
            engine.shutdown()
        }
    }

    @Test
    fun bug01_finishShutdownRelicense_survivesMoreThanOneHourOfAcceptedPcm() {
        runFinishShutdownRelicense(
            caseName = "bug01-release-race-over-one-hour",
            asset = "long_meeting/customer_20260820.wav",
            repeatCount = 2,
            minimumAcceptedDurationMs = 3_600_000,
        )
    }

    @Test
    fun bug01_finishShutdownRelicense_recoversAfterValidCustomerPcm() {
        runFinishShutdownRelicense(
            caseName = "bug01-release-race-valid-pcm",
            asset = "bug02/A31_boundary.wav",
            repeatCount = 1,
            minimumAcceptedDurationMs = 240_000,
        )
    }

    private fun runFinishShutdownRelicense(
        caseName: String,
        asset: String,
        repeatCount: Int,
        minimumAcceptedDurationMs: Long,
    ) {
        val writer = EvidenceWriter(targetContext, caseName)
        prepare(writer)
        val engine = createEngine()
        val pcm = readAssetPcm(testContext, asset)
        val acceptedBytes = AtomicLong(0)
        val listener = TimelineListener(acceptedBytes)
        engine.setListener(listener)
        val sessionId = "bug01-${System.currentTimeMillis()}"
        engine.startListening(StartParams(sessionId, AudioInfo(), longMeetingParams(8_000_000)))
        assertTrue("BUG-01 session failed to start: ${listener.errors}", listener.started.await(30, TimeUnit.SECONDS))

        val frameSleepMs = runnerLong("bug01FrameSleepMs", 0L)
        repeat(repeatCount) {
            feedPcm(engine, sessionId, pcm, frameSleepMs, acceptedBytes, listener)
        }
        val acceptedDurationMs = acceptedBytes.get() / 32
        assertTrue(
            "derived stress input must exceed ${minimumAcceptedDurationMs}ms",
            acceptedDurationMs > minimumAcceptedDurationMs,
        )
        val lastBeforeFinish = listener.finals.count { it.isLast }
        engine.finish(sessionId)
        engine.shutdown()
        relicenseAndPrepare(writer)
        val completed = listener.complete.await(240, TimeUnit.SECONDS)
        val outcome = listener.outcome(asset, completed, lastBeforeFinish)
        writer.append(
            "derived-input",
            mapOf(
                "sourceAsset" to asset,
                "sourceSha256" to assetSha256(asset),
                "repeatCount" to repeatCount,
                "acceptedDurationMs" to acceptedDurationMs,
                "frameSleepMs" to frameSleepMs,
            ),
        )
        writer.append("decode", outcome.toMap())
        assertLifecycle(outcome, "BUG-01 finish/shutdown/relicense")

        val recoveryEngine = createEngine()
        try {
            val recovery = decode(
                recoveryEngine,
                "ptt/A10_immediate.wav",
                0,
                pttParams(),
                writer,
            )
            assertLifecycle(recovery, "BUG-01 recovery session")
            assertTrue("Runtime replacement must recover for the next session", recovery.finalText.isNotBlank())
        } finally {
            recoveryEngine.shutdown()
        }
    }

    @Test
    fun longMeetingPaced_hasNoCustomerReportedFortySecondResultStall() {
        val writer = EvidenceWriter(targetContext, "long-meeting-paced")
        prepare(writer)
        val engine = createEngine()
        try {
            val outcome = decode(
                engine,
                "long_meeting/customer_20260820.wav",
                DQ_FRAME_MS,
                longMeetingParams(18_000_000),
                writer,
                completeTimeoutSeconds = 180,
            )
            assertLifecycle(outcome, "paced long meeting")
            assertTrue("paced long meeting must produce text after 35m17s",
                outcome.finals.any { it.text.isNotBlank() && it.audioMsAtCallback >= 2_117_000 })
            assertTrue(
                "paced long meeting reproduced a >=40s VAD-active result stall: ${outcome.maxVadActiveTextGapMs}ms",
                outcome.maxVadActiveTextGapMs < 40_000,
            )
        } finally {
            engine.shutdown()
        }
    }

    /**
     * 0.3.26 复测：客户报的「数字被识别成遣或整段变空」。
     *
     * 七个用例与鸿蒙 0.3.26 的同一夹具逐条对应（录音、热词表、判据都相同），便于两端对照。
     * 每例先不带热词解一遍作基线，再带热词解一遍。`qf-06` 是我方构造的七字前缀最坏情况探针，
     * 热词前六字与录音里的话一字不差，鸿蒙上修复后仍丢 5 位数字；它只记录证据、不参与断言。
     */
    @Test
    fun bug12HotwordDigits_customerListDoesNotSwallowThePhoneNumber() {
        val writer = EvidenceWriter(targetContext, "bug12-hotword-digits")
        prepare(writer)
        val digits = "13112345678"
        val customerList = listOf(
            "遣返", "谴责", "和光", "鼎桥", "银色", "金色", "灰色", "白色", "黑色", "橙色",
            "紫色", "黄色", "粉色", "绿色", "蓝色", "红色", "黄昏", "清晨", "冬天", "秋天",
            "夏天", "春天", "假期", "周末", "午夜", "黎明", "深夜", "傍晚", "下午", "中午",
            "早晨", "干旱", "高温", "寒潮", "冰雹", "阵雨", "暴雨", "台风", "雾霾", "闪电",
            "打雷", "大风", "雪天", "雨天", "阴天", "晴天", "布控", "乖乖", "李总哦", "张总",
            "文赋成", "王奥玉", "余祈根",
        )
        val cases = listOf(
            Triple("qf-01-with-53words", "hotword-qf/with.wav", customerList),
            Triple("qf-02-without-minus-qf", "hotword-qf/without.wav", customerList.filterNot { it == "遣返" }),
            Triple("qf-03-without-53words", "hotword-qf/without.wav", customerList),
            Triple("qf-04-with-qf-only", "hotword-qf/with.wav", listOf("遣返")),
            Triple("qf-05-with-shiqf", "hotword-qf/with.wav", listOf("是遣返")),
            Triple("qf-06-with-prefix-qf", "hotword-qf/with.wav", listOf("新手机号是遣返")),
            Triple("qf-07-without-prefix-qf", "hotword-qf/without.wav", listOf("手机号是遣返")),
        )
        val probeCases = setOf("qf-06-with-prefix-qf")
        val failures = mutableListOf<String>()
        val baseline = createEngine()
        try {
            for ((id, asset, hotwords) in cases) {
                val baselineText = decode(baseline, asset, 0, standardParams(), writer).finalText
                val engine = createEngine(hotwords)
                val outcome = try {
                    decode(engine, asset, 0, standardParams(), writer)
                } finally {
                    engine.shutdown()
                }
                val lifecycle = lifecycleErrors(outcome)
                val text = outcome.finalText
                val digitsKept = text.contains(digits)
                val hijacked = text.contains("遣")
                writer.append(
                    "hotword-digit-assertion",
                    mapOf(
                        "case" to id,
                        "asset" to asset,
                        "hotwordCount" to hotwords.size,
                        "baselineText" to baselineText,
                        "hotwordText" to text,
                        "digitsKept" to digitsKept,
                        "hijacked" to hijacked,
                        "probeOnly" to (id in probeCases),
                        "lifecycleErrors" to JSONArray(lifecycle),
                    ),
                )
                if (lifecycle.isNotEmpty()) failures += "$id lifecycle=$lifecycle"
                // 基线必须认得出这串数字，否则这条用例判不了热词
                if (!baselineText.contains(digits)) failures += "$id baseline lost the digits: $baselineText"
                if (id in probeCases) continue
                if (!digitsKept) failures += "$id lost the digits: $text"
                if (hijacked) failures += "$id hijacked a digit into 遣: $text"
            }
            assertTrue("hotword digit failures: $failures", failures.isEmpty())
        } finally {
            baseline.shutdown()
        }
    }

    /**
     * 0.3.26 复测：客户报的「机主停止说话瞬间非机主接上，非机主首句被录入」。
     *
     * 夹具与鸿蒙 0.3.26 的同一份（aishell3 构造，三条注册 + 六例「机主一段后无间隙接另一人
     * 1.4~1.6 s」）。判据是归属而非识别准确率：机主的话在、非机主的话不在、非空 final 条数为 1。
     * 被拒绝的那段应发空 final，非机主文字不进调用方。
     */
    @Test
    fun bug13OwnerHandoff_doesNotRecordTheNextSpeakersFirstUtterance() {
        val writer = EvidenceWriter(targetContext, "bug13-owner-handoff")
        prepare(writer)
        val enrollmentPaths = (0..2).map { index ->
            val asset = "speaker-turn/enroll-%02d.wav".format(index)
            stageAsset(testContext, targetContext, asset, "owner_handoff/enroll-%02d.wav".format(index))
        }
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(enrollmentPaths, AudioInfo()),
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        writer.append(
            "voiceprint-registration",
            mapOf("enrollments" to enrollmentPaths.size, "voiceprintId" to voiceprintId),
        )

        // required 取机主那半段单独解码的结果，forbidden 取非机主那半段的，都避开数字并控制在 2~3 字，
        // 以躲开设备侧的标点插入与 ITN 改写。
        // forbidden 给的是同音异写的全部变体：夹具里的写法取自主机解码，设备侧可能写成别的同音字
        // （实测「永洪」在这台机子上解成「永红」，只钉一种写法会漏判真实泄露）。
        val cases = listOf(
            Triple("turn-00", "而目", listOf("香木", "香墓", "香慕")),
            Triple("turn-01", "昆仑", listOf("满园", "满圆")),
            Triple("turn-02", "对于", listOf("永洪", "永红", "药店")),
            Triple("turn-03", "祥和", listOf("大臣", "大陈")),
            Triple("turn-04", "搜狐", listOf("周杰")),
            Triple("turn-05", "首死", listOf("金莎", "金沙")),
        )
        val engine = createEngine()
        try {
            val failures = mutableListOf<String>()
            for ((index, case) in cases.withIndex()) {
                val (id, required, forbiddenVariants) = case
                val asset = "speaker-turn/turn-%02d.wav".format(index)
                val outcome = decode(
                    engine,
                    asset,
                    runnerLong("ownerHandoffFrameSleepMs", 0L),
                    voiceprintParams(voiceprintId),
                    writer,
                )
                val lifecycle = lifecycleErrors(outcome)
                val published = normalizeText(outcome.finalText)
                val nonEmpty = outcome.finals.filter { it.text.isNotBlank() }
                val ownerKept = published.contains(normalizeText(required))
                val leaked = forbiddenVariants.filter { published.contains(normalizeText(it)) }
                val otherLeaked = leaked.isNotEmpty()
                writer.append(
                    "owner-handoff-assertion",
                    mapOf(
                        "case" to id,
                        "asset" to asset,
                        "required" to required,
                        "forbidden" to JSONArray(forbiddenVariants),
                        "leakedVariants" to JSONArray(leaked),
                        "ownerKept" to ownerKept,
                        "otherLeaked" to otherLeaked,
                        "nonEmptyFinals" to nonEmpty.size,
                        "publishedText" to outcome.finalText,
                        "lifecycleErrors" to JSONArray(lifecycle),
                    ),
                )
                if (lifecycle.isNotEmpty()) failures += "$id lifecycle=$lifecycle"
                if (!ownerKept) failures += "$id dropped the owner text '$required': ${outcome.finalText}"
                if (otherLeaked) failures += "$id leaked the next speaker $leaked: ${outcome.finalText}"
                if (nonEmpty.size != 1) failures += "$id published ${nonEmpty.size} non-empty finals, expected 1"
            }
            assertTrue("owner handoff failures: $failures", failures.isEmpty())
        } finally {
            engine.shutdown()
        }
    }

    /**
     * 缺陷 #87：机主识别开启、Speaker VAD 关闭时，机主刚停、非机主无缝接话，非机主语音必须被拦截。
     *
     * 与 bug13 用同一组夹具：turn-XX 内部两段之间只有 0.5~0.8 s 停顿，小于 vadEnd，本来就不会出端点，
     * 两段会进同一条 utterance；区别只在参数——这里 [enableSpeakerVad] 关掉，只剩机主识别。
     */
    @Test
    fun bug87_targetOnlyVoiceprint_blocksSpeakerSwitchWithoutPause() {
        val writer = EvidenceWriter(targetContext, "bug87-target-only-switch")
        prepare(writer)
        val enrollmentPaths = (0..2).map { index ->
            val asset = "speaker-turn/enroll-%02d.wav".format(index)
            stageAsset(testContext, targetContext, asset, "bug87/enroll-%02d.wav".format(index))
        }
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(enrollmentPaths, AudioInfo()),
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        writer.append(
            "voiceprint-registration",
            mapOf("enrollments" to enrollmentPaths.size, "voiceprintId" to voiceprintId),
        )
        val cases = listOf(
            Triple("turn-00", "而目", listOf("香木", "香墓", "香慕")),
            Triple("turn-01", "昆仑", listOf("满园", "满圆")),
            Triple("turn-02", "对于", listOf("永洪", "永红", "药店")),
            Triple("turn-03", "祥和", listOf("大臣", "大陈")),
            Triple("turn-04", "搜狐", listOf("周杰")),
            Triple("turn-05", "首死", listOf("金莎", "金沙")),
        )
        val targetOnly = voiceprintParams(voiceprintId).toMutableMap().apply {
            put("enableSpeakerVad", false)
        }
        val engine = createEngine()
        try {
            val failures = mutableListOf<String>()
            for (index in cases.indices) {
                val (id, required, forbiddenVariants) = cases[index]
                val asset = "speaker-turn/turn-%02d.wav".format(index)
                val outcome = decode(
                    engine,
                    asset,
                    runnerLong("ownerHandoffFrameSleepMs", 0L),
                    targetOnly,
                    writer,
                )
                val lifecycle = lifecycleErrors(outcome)
                val published = normalizeText(outcome.finalText)
                val nonEmpty = outcome.finals.filter { it.text.isNotBlank() }
                val ownerKept = published.contains(normalizeText(required))
                val leaked = forbiddenVariants.filter { published.contains(normalizeText(it)) }
                val otherLeaked = leaked.isNotEmpty()
                writer.append(
                    "bug87-assertion",
                    mapOf(
                        "case" to id,
                        "asset" to asset,
                        "required" to required,
                        "forbidden" to JSONArray(forbiddenVariants),
                        "leakedVariants" to JSONArray(leaked),
                        "ownerKept" to ownerKept,
                        "otherLeaked" to otherLeaked,
                        "nonEmptyFinals" to nonEmpty.size,
                        "lifecycleErrors" to JSONArray(lifecycle),
                    ),
                )
                if (lifecycle.isNotEmpty()) failures += "$id lifecycle=$lifecycle"
                if (!ownerKept) failures += "$id dropped the owner text '$required'"
                if (otherLeaked) failures += "$id leaked the next speaker $leaked"
                if (nonEmpty.size != 1) failures += "$id published ${nonEmpty.size} non-empty finals, expected 1"
            }
            assertTrue("target-only speaker switch failures: $failures", failures.isEmpty())
        } finally {
            engine.shutdown()
        }
    }

    /**
     * 缺陷 #77：单人录音、角色分离已开启时，角色编号应从角色1（speakerIndex=0）开始。
     * 现场表现为全部内容落到"其他角色"（speakerIndex=-1）。
     * 只记录每句的 speakerIndex 与角色更新，不打印识别文本。
     */
    @Test
    fun bug77SingleSpeaker_diarizationAssignsFirstRole() {
        val path = InstrumentationRegistry.getArguments().getString("bug77Wav")
        org.junit.Assume.assumeTrue("需要 bug77Wav", !path.isNullOrBlank())
        val writer = EvidenceWriter(targetContext, "bug77-single-speaker")
        prepare(writer)
        val pcm = DqWav.read16kMonoPcm("bug77", File(path!!).readBytes())
        val threads_sleep_ms = 20L
        val finals = Collections.synchronizedList(mutableListOf<Triple<Int, Int, Int>>())
        val updates = Collections.synchronizedList(mutableListOf<Pair<String, Int>>())
        val errors = Collections.synchronizedList(mutableListOf<String>())
        val complete = CountDownLatch(1)
        val engine = createEngine()
        engine.setListener(object : RecognitionListener {
            override fun onResult(sessionId: String, result: SpeechRecognitionResult) {
                if (result.isFinal) {
                    finals += Triple(result.result.length, result.speakerIndex, result.beginTime ?: -1)
                }
            }

            override fun onSpeakerDiarizationUpdate(sessionId: String, update: SpeakerDiarizationUpdate) {
                updates += (update.utteranceId) to update.speakerIndex
            }

            override fun onComplete(sessionId: String, eventMessage: String) {
                complete.countDown()
            }

            override fun onError(sessionId: String, errorCode: Int, errorMessage: String) {
                errors += errorCode.toString()
            }
        })
        val sessionId = "bug77-${System.nanoTime()}"
        try {
            engine.startListening(
                StartParams(
                    sessionId = sessionId,
                    audioInfo = AudioInfo(),
                    extraParams = mapOf("recognizerMode" to "long", "vadEnd" to 800),
                    speakerDiarization = SpeakerDiarizationConfig(maxSpeakers = 4),
                ),
            )
            var offset = 0
            while (offset < pcm.size) {
                val size = minOf(DQ_FRAME, pcm.size - offset)
                val frame = ByteArray(DQ_FRAME)
                System.arraycopy(pcm, offset, frame, 0, size)
                engine.writeAudio(sessionId, frame)
                offset += size
                // 现场是实时喂入：角色分离的增量结果才来得及在句子 final 之前到达。
                // 全速喂会把"timing 问题"误判成"角色分配问题"。
                Thread.sleep(threads_sleep_ms)
            }
            engine.finish(sessionId)
            complete.await(90, TimeUnit.SECONDS)
        } finally {
            engine.shutdown()
        }
        val indexes = finals.map { it.second }
        writer.append(
            "bug77",
            mapOf(
                "finals" to finals.size,
                "textLengths" to JSONArray(finals.map { it.first }),
                "speakerIndexes" to JSONArray(indexes),
                "distinctIndexes" to JSONArray(indexes.distinct()),
                "negativeCount" to indexes.count { it < 0 },
                "updates" to updates.size,
                "updateIndexes" to JSONArray(updates.map { it.second }),
                "errors" to JSONArray(errors.toList()),
            ),
        )
        assertTrue("角色分离应给出非负角色编号，实际=$indexes", indexes.isNotEmpty() && indexes.all { it >= 0 })
        assertTrue("单人录音应从角色1（0）开始，实际=$indexes", indexes.first() == 0)
    }

    private fun prepare(writer: EvidenceWriter) {
        targetContext.startActivity(
            Intent(targetContext, DeviceTestKeepAliveActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        SystemClock.sleep(500)
        writer.append(
            "environment",
            mapOf(
                "model" to Build.MODEL,
                "manufacturer" to Build.MANUFACTURER,
                "android" to Build.VERSION.RELEASE,
                "sdk" to Build.VERSION.SDK_INT,
                "fingerprint" to Build.FINGERPRINT,
            ),
        )
        writer.append("prepare-stage", mapOf("stage" to "before-init"))
        SpeechRecognizeSdk.init(targetContext, DemoDeviceIdProvider)
        writer.append("prepare-stage", mapOf("stage" to "after-init"))
        SpeechRecognizeSdk.setWorkPath(
            File(targetContext.getExternalFilesDir(null), "customer_bug_work").absolutePath,
        )

        val licensePath = stageRuntimeLicense(targetContext)
        val licenseDone = CountDownLatch(1)
        var licenseResultCode: Int? = null
        var licenseError: String? = null
        writer.append("prepare-stage", mapOf("stage" to "before-setLicense"))
        SpeechRecognizeSdk.setLicense(licensePath, object : LicenseActivationCallback {
            override fun onResult(result: LicenseActivationResult) {
                licenseResultCode = result.errorCode
                writer.append(
                    "prepare-stage",
                    mapOf("stage" to "license-result", "errorCode" to result.errorCode),
                )
                licenseDone.countDown()
            }

            override fun onError(errorCode: Int, errorMessage: String) {
                licenseError = "$errorCode $errorMessage"
                writer.append(
                    "prepare-stage",
                    mapOf("stage" to "license-error", "error" to licenseError),
                )
                licenseDone.countDown()
            }
        })
        writer.append("prepare-stage", mapOf("stage" to "after-setLicense-call"))
        check(licenseDone.await(20, TimeUnit.SECONDS)) { "setLicense callback timed out" }
        check(licenseError == null) { "setLicense failed: $licenseError" }
        check(licenseResultCode == 0) { "setLicense returned errorCode=$licenseResultCode" }

        val runtimeDone = CountDownLatch(1)
        var runtimeError: String? = null
        writer.append("prepare-stage", mapOf("stage" to "before-prepareRuntime"))
        SpeechRecognizeSdk.prepareRuntime(object : PrepareRuntimeCallback {
            override fun onReady() {
                writer.append("prepare-stage", mapOf("stage" to "runtime-ready"))
                runtimeDone.countDown()
            }

            override fun onError(errorCode: Int, errorMessage: String) {
                runtimeError = "$errorCode $errorMessage"
                writer.append(
                    "prepare-stage",
                    mapOf("stage" to "runtime-error", "error" to runtimeError),
                )
                runtimeDone.countDown()
            }
        })
        writer.append("prepare-stage", mapOf("stage" to "after-prepareRuntime-call"))
        check(runtimeDone.await(20, TimeUnit.SECONDS)) { "prepareRuntime callback timed out" }
        check(runtimeError == null) { "prepareRuntime failed: $runtimeError" }
        writer.append("prepare-stage", mapOf("stage" to "prepare-complete"))
    }

    private fun createEngine(hotwords: List<String> = emptyList()): SpeechRecognitionEngine {
        val extra = mutableMapOf<String, Any>("disablePrepack" to true)
        if (hotwords.isNotEmpty()) extra["sysGeneralLexicon"] = hotwords
        return SpeechRecognizeSdk.createEngine(
            CreateEngineParams("zh-CN", DingqiaoOnlineMode.OFFLINE, extra),
        )
    }

    private fun decode(
        engine: SpeechRecognitionEngine,
        asset: String,
        frameSleepMs: Long,
        startExtra: Map<String, Any>,
        writer: EvidenceWriter,
        completeTimeoutSeconds: Long = 90,
    ): DecodeOutcome {
        awaitIdle(engine, 60_000)
        val pcm = readAssetPcm(testContext, asset)
        val acceptedBytes = AtomicLong(0)
        val listener = TimelineListener(acceptedBytes)
        engine.setListener(listener)
        val sessionId = "customer-${asset.hashCode().toUInt().toString(16)}-${System.nanoTime()}"
        val startedAt = SystemClock.elapsedRealtime()
        engine.startListening(StartParams(sessionId, AudioInfo(), startExtra))
        val started = listener.started.await(30, TimeUnit.SECONDS)
        if (!started) {
            runCatching { engine.cancel(sessionId) }
            val outcome = listener.outcome(asset, false, listener.finals.count { it.isLast })
            writer.append("decode", outcome.toMap() + mapOf("startTimeout" to true))
            return outcome
        }
        feedPcm(engine, sessionId, pcm, frameSleepMs, acceptedBytes, listener)
        val lastBeforeFinish = listener.finals.count { it.isLast }
        engine.finish(sessionId)
        val completed = listener.complete.await(completeTimeoutSeconds, TimeUnit.SECONDS)
        awaitIdle(engine, TimeUnit.SECONDS.toMillis(completeTimeoutSeconds))
        val outcome = listener.outcome(asset, completed, lastBeforeFinish)
        writer.append(
            "decode",
            outcome.toMap() + mapOf(
                "sourceSha256" to assetSha256(asset),
                "wallMs" to (SystemClock.elapsedRealtime() - startedAt),
                "frameSleepMs" to frameSleepMs,
            ),
        )
        return outcome
    }

    /** decode() 的文件版：从设备上的 wav 读 PCM，用于客户现场原始录音。 */
    /**
     * 缺陷 #87 的现场录音复现：用客户录音里机主那句做注册，再整段喂入；
     * 开"仅机主识别"后，机主句之后的非机主语音必须被截掉。
     * 断言不打印任何文本：过滤结果必须是不过滤结果的真前缀且更短。
     */
    @Test
    fun bug87CustomerAudio_targetOnlyBlocksTheFollowingSpeaker() {
        val args = InstrumentationRegistry.getArguments()
        val enrollPath = args.getString("bug87EnrollWav")
        val casePath = args.getString("bug87CaseWav")
        org.junit.Assume.assumeTrue("需要 bug87EnrollWav / bug87CaseWav",
            !enrollPath.isNullOrBlank() && !casePath.isNullOrBlank())
        val writer = EvidenceWriter(targetContext, "bug87-customer-audio")
        prepare(writer)
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(listOf(enrollPath!!), AudioInfo()),
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        // 与生产默认一致：long 模式、不加 vadBegin（该参数会让首段语音被吞掉）。
        val base = mapOf<String, Any>(
            "recognizerMode" to "long", "enablePartialResult" to true,
            "enablePoliceEnhancement" to true, "vadEnd" to 800,
        )
        val targetOnly = base + mapOf<String, Any>(
            "enableVoiceprintVerification" to true, "enableSpeakerVad" to false,
            "voiceprintIds" to listOf(voiceprintId),
        )
        val engine = createEngine()
        try {
            val unfiltered = decodeFile(engine, "bug87-unfiltered", casePath!!, 0L, base, writer)
            val filtered = decodeFile(engine, "bug87-target-only", casePath, 0L, targetOnly, writer)
            fun norm(text: String) = text.filter { it.isLetterOrDigit() }
            val reference = norm(unfiltered.finalText)
            val kept = norm(filtered.finalText)
            val prefix = reference.startsWith(kept)
            val rejectedFinals = filtered.finals.size - filtered.finals.count { it.text.isNotBlank() }
            writer.append(
                "bug87-customer-assertion",
                mapOf(
                    "referenceChars" to reference.length,
                    "keptChars" to kept.length,
                    "prefixOfReference" to prefix,
                    "nonEmptyFinals" to filtered.finals.count { it.text.isNotBlank() },
                    "emptyFinals" to rejectedFinals,
                ),
            )
            assertTrue("filtered output must be a prefix of the unfiltered output", prefix)
            assertTrue("filtered output must drop the following speaker", kept.isNotEmpty() && kept.length < reference.length)
        } finally {
            engine.shutdown()
        }
    }

    /**
     * 缺陷 #97：机主开启、PTT 输入约 1 秒的"OKOK"时转写为空。
     * 三份注册样本（近/中/远）注册后回放同一段录音，验证多模板取最大能让短指令落到机主。
     * 只记录长度与相似度，不打印识别原文。
     */
    @Test
    fun bug97ShortPtt_ownerCommandIsTranscribedWithTemplateScoring() {
        val args = InstrumentationRegistry.getArguments()
        val casePath = args.getString("bug97CaseWav")
        val enrollPaths = listOf("bug97EnrollA", "bug97EnrollB", "bug97EnrollC")
            .mapNotNull { args.getString(it) }
        org.junit.Assume.assumeTrue("需要 bug97CaseWav 与三份注册样本", !casePath.isNullOrBlank() && enrollPaths.size == 3)
        val writer = EvidenceWriter(targetContext, "bug97-ptt")
        prepare(writer)
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(enrollPaths, AudioInfo()),
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        writer.append("bug97-registration", mapOf("samples" to enrollPaths.size))
        val engine = createEngine()
        val outcome = try {
            // 用 long 模式：short 模式配 vadBegin 会让干净前缀重解码拿不到证据（#87 同一坑）。
            decodeFile(
                engine,
                "bug97",
                casePath!!,
                0L,
                voiceprintParams(voiceprintId) + mapOf("recognizerMode" to "long"),
                writer,
            )
        } finally {
            engine.shutdown()
        }
        val published = normalizeText(outcome.finalText)
        writer.append(
            "bug97-result",
            mapOf(
                "finals" to outcome.finals.size,
                "publishedLength" to published.length,
                "containsOk" to published.contains("ok"),
                "speakerSimilarities" to JSONArray(
                    outcome.finals.mapNotNull { it.speakerSimilarity?.toDouble() },
                ),
                "lifecycle" to lifecycleErrors(outcome).size,
            ),
        )
        org.junit.Assert.assertEquals("会话不应有生命周期错误", emptyList<String>(), lifecycleErrors(outcome))
        org.junit.Assert.assertTrue("机主的短指令必须被转写，实际长度=${published.length}", published.isNotEmpty())
    }

    /**
     * 缺陷 #100：安卓机主识别，按"机主 → 非机主 → 机主"说话，机主第二次发言丢失。
     * 客户附件是调用方落盘的 SDK 输入（16 kHz 单声道）与三份注册样本，经 instrumentation 参数给出：
     * bug100CaseWav、bug100EnrollA/B/C；可选 bug100SpeakerVad（默认 false）、bug100VadEnd（默认 1600，
     * 客户生产值）、bug100FrameSleepMs（默认 20，实时）、bug100OwnerTexts（逗号分隔，机主必须发布的片段）、
     * bug100OtherTexts（逗号分隔，非机主不得发布的片段）。
     * 先不过滤跑一遍作为参照，再开机主识别跑一遍；断言只输出计数，不打印原文。
     */
    @Test
    fun bug100OwnerReturn_secondOwnerUtteranceIsPublished() {
        val args = InstrumentationRegistry.getArguments()
        val casePath = args.getString("bug100CaseWav")
        val enrollPaths = listOf("bug100EnrollA", "bug100EnrollB", "bug100EnrollC")
            .mapNotNull { args.getString(it) }
        org.junit.Assume.assumeTrue(
            "需要 bug100CaseWav 与三份注册样本",
            !casePath.isNullOrBlank() && enrollPaths.size == 3,
        )
        val speakerVad = args.getString("bug100SpeakerVad")?.toBoolean() ?: false
        val vadEnd = args.getString("bug100VadEnd")?.toIntOrNull() ?: 1_600
        val frameSleepMs = runnerLong("bug100FrameSleepMs", 20L)
        fun textList(name: String) = args.getString(name).orEmpty()
            .split(',').map { it.trim() }.filter { it.isNotEmpty() }
        val ownerTexts = textList("bug100OwnerTexts")
        val otherTexts = textList("bug100OtherTexts")
        val writer = EvidenceWriter(
            targetContext,
            "bug100-owner-return-" + if (speakerVad) "speaker-vad" else "target-only",
        )
        prepare(writer)
        val registration = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(enrollPaths, AudioInfo()),
        )
        writer.append(
            "bug100-registration",
            mapOf(
                "samples" to enrollPaths.size, "status" to registration.status,
                "message" to registration.message, "idCount" to registration.voiceprintId.size,
                "speakerVad" to speakerVad, "vadEnd" to vadEnd, "frameSleepMs" to frameSleepMs,
            ),
        )
        assertEquals(
            "声纹注册失败: ${registration.status} ${registration.message}",
            1, registration.voiceprintId.size,
        )
        val voiceprintId = registration.voiceprintId.keys.single()
        // 客户 App 的生产参数：long 模式、vadEnd=1600、不加 vadBegin。
        val base = mapOf<String, Any>(
            "recognizerMode" to "long", "enablePartialResult" to true,
            "enablePoliceEnhancement" to true, "vadEnd" to vadEnd,
        )
        val owner = base + mapOf<String, Any>(
            "enableVoiceprintVerification" to true, "enableSpeakerVad" to speakerVad,
            "voiceprintIds" to listOf(voiceprintId),
        )
        val engine = createEngine()
        val (reference, filtered) = try {
            val reference = decodeFile(engine, "bug100-unfiltered", casePath!!, frameSleepMs, base, writer)
            val filtered = decodeFile(engine, "bug100-owner", casePath, frameSleepMs, owner, writer)
            reference to filtered
        } finally {
            engine.shutdown()
        }
        val published = normalizeText(filtered.finalText)
        val missingOwner = ownerTexts.filter { !published.contains(normalizeText(it)) }
        val leakedOther = otherTexts.filter { published.contains(normalizeText(it)) }
        writer.append(
            "bug100-assertion",
            mapOf(
                "referenceFinals" to reference.finals.count { it.text.isNotBlank() },
                "referenceChars" to normalizeText(reference.finalText).length,
                "publishedFinals" to filtered.finals.count { it.text.isNotBlank() },
                "rejectedFinals" to filtered.finals.count { it.text.isBlank() },
                "publishedChars" to published.length,
                "similarities" to JSONArray(
                    filtered.finals.map { it.speakerSimilarity?.toDouble() ?: JSONObject.NULL },
                ),
                "missingOwnerTexts" to missingOwner.size,
                "leakedOtherTexts" to leakedOther.size,
                "lifecycle" to JSONArray(lifecycleErrors(filtered)),
            ),
        )
        assertEquals("会话不应有生命周期错误", emptyList<String>(), lifecycleErrors(filtered))
        assertTrue("机主发言缺失 ${missingOwner.size} 段", missingOwner.isEmpty())
        assertTrue("非机主发言泄漏 ${leakedOther.size} 段", leakedOther.isEmpty())
    }

    /**
     * 缺陷 #92（鸿蒙报，两端同规则）：真人声之后的普通底噪里反复转写出"嗯"。
     * bug92CaseWavs 为逗号分隔的设备文件路径（每条 = 约 5 s 真人声 + 长底噪），long 模式、vadEnd=1600。
     * 断言：7 s 之后不得出现只含填充词的非空 final；前 7 s 的真人声照常发布。
     */
    @Test
    fun bug92NoiseTail_fillerWithoutVadIsNotPublished() {
        val args = InstrumentationRegistry.getArguments()
        val casePaths = args.getString("bug92CaseWavs").orEmpty()
            .split(',').map { it.trim() }.filter { it.isNotEmpty() }
        org.junit.Assume.assumeTrue("需要 bug92CaseWavs", casePaths.isNotEmpty())
        val writer = EvidenceWriter(targetContext, "bug92-noise-tail")
        prepare(writer)
        val base = mapOf<String, Any>(
            "recognizerMode" to "long", "enablePartialResult" to true,
            "enablePoliceEnhancement" to true, "vadEnd" to 1_600,
        )
        val fillers = "嗯呃额啊哦噢喔唔诶欸哎唉呀哼嘶"
        fun fillerOnly(text: String): Boolean {
            val core = text.filter { !it.isWhitespace() && it.isLetterOrDigit() }
            return core.isNotEmpty() && core.length <= 4 && core.all { fillers.indexOf(it) >= 0 }
        }
        val engine = createEngine()
        val failures = mutableListOf<String>()
        try {
            casePaths.forEachIndexed { index, path ->
                val outcome = decodeFile(engine, "bug92-$index", path, runnerLong("bug92FrameSleepMs", 20L), base, writer)
                val nonEmpty = outcome.finals.filter { it.text.isNotBlank() }
                val early = nonEmpty.filter { (it.beginTime ?: 0) < 7_000 }
                val lateFillers = nonEmpty.filter { (it.beginTime ?: 0) >= 7_000 && fillerOnly(it.text) }
                val lateOther = nonEmpty.filter { (it.beginTime ?: 0) >= 7_000 && !fillerOnly(it.text) }
                writer.append(
                    "bug92-assertion",
                    mapOf(
                        "case" to index, "nonEmptyFinals" to nonEmpty.size, "earlyFinals" to early.size,
                        "lateFillerFinals" to lateFillers.size, "lateOtherFinals" to lateOther.size,
                        "lifecycle" to JSONArray(lifecycleErrors(outcome)),
                    ),
                )
                if (lifecycleErrors(outcome).isNotEmpty()) failures += "case $index lifecycle=${lifecycleErrors(outcome)}"
                if (early.isEmpty()) failures += "case $index lost the real speech before 7 s"
                if (lateFillers.isNotEmpty()) failures += "case $index published ${lateFillers.size} filler-only finals in the noise tail"
            }
        } finally {
            engine.shutdown()
        }
        assertTrue("bug92 failures: $failures", failures.isEmpty())
    }

    private fun decodeFile(
        engine: SpeechRecognitionEngine,
        label: String,
        path: String,
        frameSleepMs: Long,
        startExtra: Map<String, Any>,
        writer: EvidenceWriter,
        completeTimeoutSeconds: Long = 90,
    ): DecodeOutcome {
        awaitIdle(engine, 60_000)
        val bytes = File(path).readBytes()
        val pcm = DqWav.read16kMonoPcm(label, bytes)
        val acceptedBytes = AtomicLong(0)
        val listener = TimelineListener(acceptedBytes)
        engine.setListener(listener)
        val sessionId = "evidence-${label.hashCode().toUInt().toString(16)}-${System.nanoTime()}"
        val startedAt = SystemClock.elapsedRealtime()
        engine.startListening(StartParams(sessionId, AudioInfo(), startExtra))
        val started = listener.started.await(30, TimeUnit.SECONDS)
        if (!started) {
            runCatching { engine.cancel(sessionId) }
            return listener.outcome(label, false, listener.finals.count { it.isLast })
        }
        feedPcm(engine, sessionId, pcm, frameSleepMs, acceptedBytes, listener)
        val lastBeforeFinish = listener.finals.count { it.isLast }
        engine.finish(sessionId)
        val completed = listener.complete.await(completeTimeoutSeconds, TimeUnit.SECONDS)
        awaitIdle(engine, TimeUnit.SECONDS.toMillis(completeTimeoutSeconds))
        val outcome = listener.outcome(label, completed, lastBeforeFinish)
        writer.append(
            "decode-file",
            outcome.toMap() + mapOf("sourceBytes" to bytes.size, "sourceSha256" to sha256(bytes),
                "wallMs" to (SystemClock.elapsedRealtime() - startedAt), "frameSleepMs" to frameSleepMs),
        )
        return outcome
    }

    private fun sha256(bytes: ByteArray): String =
        java.security.MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }

    private fun feedPcm(
        engine: SpeechRecognitionEngine,
        sessionId: String,
        pcm: ByteArray,
        frameSleepMs: Long,
        acceptedBytes: AtomicLong,
        listener: TimelineListener,
    ) {
        var offset = 0
        var frames = 0
        while (offset < pcm.size) {
            val size = minOf(DQ_FRAME, pcm.size - offset)
            val frame = ByteArray(DQ_FRAME)
            System.arraycopy(pcm, offset, frame, 0, size)
            engine.writeAudio(sessionId, frame)
            acceptedBytes.addAndGet(DQ_FRAME.toLong())
            offset += size
            frames += 1
            if (frames % 50 == 0) listener.observeFeedProgress()
            if (frameSleepMs > 0) Thread.sleep(frameSleepMs)
        }
        listener.observeFeedProgress()
    }

    private fun relicenseAndPrepare(writer: EvidenceWriter) {
        val licensePath = stageRuntimeLicense(targetContext, "customer_bug/relicense.lic")
        val licenseDone = CountDownLatch(1)
        var licenseError: String? = null
        SpeechRecognizeSdk.setLicense(licensePath, object : LicenseActivationCallback {
            override fun onResult(result: LicenseActivationResult) {
                if (result.errorCode != 0) licenseError = "${result.errorCode}:${result.errorMessage}"
                licenseDone.countDown()
            }

            override fun onError(errorCode: Int, errorMessage: String) {
                licenseError = "$errorCode:$errorMessage"
                licenseDone.countDown()
            }
        })
        assertTrue("relicense timed out", licenseDone.await(240, TimeUnit.SECONDS))
        assertTrue("relicense failed: $licenseError", licenseError == null)

        val runtimeDone = CountDownLatch(1)
        var runtimeError: String? = null
        SpeechRecognizeSdk.prepareRuntime(object : PrepareRuntimeCallback {
            override fun onReady() = runtimeDone.countDown()
            override fun onError(errorCode: Int, errorMessage: String) {
                runtimeError = "$errorCode:$errorMessage"
                runtimeDone.countDown()
            }
        })
        assertTrue("prepareRuntime after relicense timed out", runtimeDone.await(240, TimeUnit.SECONDS))
        assertTrue("prepareRuntime after relicense failed: $runtimeError", runtimeError == null)
        writer.append("runtime-recovery", mapOf("licenseError" to licenseError, "runtimeError" to runtimeError))
    }

    private fun standardParams(police: Boolean = true): Map<String, Any> = mapOf(
        "recognizerMode" to "short",
        "enablePartialResult" to true,
        "enablePoliceEnhancement" to police,
        "maxAudioDuration" to 300_000,
        "endpointMaxUtteranceMs" to 60_000,
        "vadEnd" to 1_500,
    )

    private fun pttParams(): Map<String, Any> = mapOf(
        "recognizerMode" to "short",
        "enablePartialResult" to true,
        "enablePoliceEnhancement" to true,
        "maxAudioDuration" to 62_000,
        "endpointMaxUtteranceMs" to 20_000,
        "enableContinuousRecognition" to true,
        "vadEnd" to 1_600,
    )

    private fun longMeetingParams(maxAudioDurationMs: Int): Map<String, Any> = mapOf(
        "recognizerMode" to "long",
        "enablePartialResult" to true,
        "enablePoliceEnhancement" to true,
        "maxAudioDuration" to maxAudioDurationMs,
        "endpointMaxUtteranceMs" to 60_000,
        "enableContinuousRecognition" to false,
        "vadEnd" to 1_500,
    )

    private fun voiceprintParams(voiceprintId: String): Map<String, Any> = mapOf(
        "recognizerMode" to "short",
        "enablePartialResult" to true,
        "enablePoliceEnhancement" to true,
        "enableVoiceprintVerification" to true,
        "enableSpeakerVad" to true,
        "voiceprintIds" to listOf(voiceprintId),
        "speakerVadThreshold" to 0.35,
        "speakerVadWindowMs" to 1_500,
        "speakerVadHopMs" to 500,
        "speakerVadConsecutiveBelow" to 2,
        "vadBegin" to 1_000,
        "vadEnd" to 1_600,
        "maxAudioDuration" to 62_000,
        "endpointMaxUtteranceMs" to 20_000,
    )

    private fun assertLifecycle(outcome: DecodeOutcome, label: String) {
        val errors = lifecycleErrors(outcome)
        assertTrue("$label lifecycle failures: $errors", errors.isEmpty())
    }

    private fun lifecycleErrors(outcome: DecodeOutcome): List<String> = buildList {
        if (!outcome.completed) add("missing complete")
        if (outcome.errors.isNotEmpty()) add("errors=${outcome.errors}")
        if (outcome.lastBeforeFinish != 0) add("lastBeforeFinish=${outcome.lastBeforeFinish}")
        if (outcome.finals.count { it.isLast } != 1) add("lastCount=${outcome.finals.count { it.isLast }}")
        if (outcome.completeCount != 1) add("completeCount=${outcome.completeCount}")
        val lastIndex = outcome.trace.indexOfFirst { it.kind == "final" && it.isLast }
        val completeIndex = outcome.trace.indexOfFirst { it.kind == "complete" }
        if (lastIndex < 0 || completeIndex <= lastIndex) add("last/complete order invalid")
    }

    private fun wavAssets(path: String): List<String> {
        val children = testContext.assets.list(path).orEmpty()
        if (children.isEmpty()) return if (path.endsWith(".wav", true)) listOf(path) else emptyList()
        return children.flatMap { child -> wavAssets(if (path.isBlank()) child else "$path/$child") }
    }

    private fun assetSha256(asset: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        testContext.assets.open(asset).use { input ->
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                if (count > 0) digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun runnerLong(name: String, fallback: Long): Long =
        InstrumentationRegistry.getArguments().getString(name)?.toLongOrNull() ?: fallback

    private fun normalizeText(value: String): String = value.lowercase()
        .replace(Regex("[\\s，。！？、；：,.!?;:'\"“”‘’（）()【】\\[\\]_-]"), "")

    private fun normalizeDigits(value: String): String {
        var normalized = normalizeText(value)
        mapOf(
            "零" to "0", "〇" to "0", "一" to "1", "幺" to "1", "二" to "2",
            "两" to "2", "三" to "3", "四" to "4", "五" to "5", "六" to "6",
            "七" to "7", "八" to "8", "九" to "9",
        ).forEach { (from, to) -> normalized = normalized.replace(from, to) }
        return normalized
    }

    private data class FinalEvidence(
        val text: String,
        val isLast: Boolean,
        val beginTime: Int?,
        val endTime: Int?,
        val speakerSimilarity: Float?,
        val audioMsAtCallback: Long,
        val wallMs: Long,
    ) {
        fun toJson(): JSONObject = JSONObject()
            .put("text", text)
            .put("isLast", isLast)
            .put("beginTime", beginTime)
            .put("endTime", endTime)
            .put("speakerSimilarity", speakerSimilarity)
            .put("audioMsAtCallback", audioMsAtCallback)
            .put("wallMs", wallMs)
    }

    private data class TraceEvidence(
        val kind: String,
        val isLast: Boolean,
        val audioMsAtCallback: Long,
        val wallMs: Long,
    ) {
        fun toJson(): JSONObject = JSONObject()
            .put("kind", kind)
            .put("isLast", isLast)
            .put("audioMsAtCallback", audioMsAtCallback)
            .put("wallMs", wallMs)
    }

    private data class DecodeOutcome(
        val asset: String,
        val completed: Boolean,
        val completeCount: Int,
        val lastBeforeFinish: Int,
        val finals: List<FinalEvidence>,
        val errors: List<String>,
        val trace: List<TraceEvidence>,
        val maxVadActiveTextGapMs: Long,
    ) {
        val finalText: String get() = finals.filter { it.text.isNotBlank() }.joinToString("") { it.text }

        fun toMap(): Map<String, Any?> = mapOf(
            "asset" to asset,
            "completed" to completed,
            "completeCount" to completeCount,
            "lastBeforeFinish" to lastBeforeFinish,
            "finalText" to finalText,
            "finals" to JSONArray(finals.map { it.toJson() }),
            "errors" to JSONArray(errors),
            "trace" to JSONArray(trace.map { it.toJson() }),
            "maxVadActiveTextGapMs" to maxVadActiveTextGapMs,
        )
    }

    private class TimelineListener(private val acceptedBytes: AtomicLong) : RecognitionListener {
        val started = CountDownLatch(1)
        val complete = CountDownLatch(1)
        val finals: MutableList<FinalEvidence> = Collections.synchronizedList(mutableListOf())
        val errors: MutableList<String> = Collections.synchronizedList(mutableListOf())
        val trace: MutableList<TraceEvidence> = Collections.synchronizedList(mutableListOf())
        private val startedWallMs = SystemClock.elapsedRealtime()

        @Volatile private var completeCount = 0
        @Volatile private var vadActive = false
        @Volatile private var firstSpeechAudioMs = -1L
        @Volatile private var lastNonEmptyTextAudioMs = -1L
        @Volatile private var maxVadActiveTextGapMs = 0L

        override fun onStart(sessionId: String, eventMessage: String) {
            addTrace("start")
            started.countDown()
        }

        override fun onEvent(sessionId: String, eventCode: Int, eventMessage: String) {
            when (eventCode) {
                DingqiaoEventCode.SPEECH_BEGIN -> {
                    vadActive = true
                    if (firstSpeechAudioMs < 0) firstSpeechAudioMs = audioMs()
                }
                DingqiaoEventCode.SPEECH_END -> vadActive = false
            }
            addTrace("event:$eventCode")
        }

        override fun onResult(sessionId: String, result: SpeechRecognitionResult) {
            val audioMs = audioMs()
            if (result.result.isNotBlank()) lastNonEmptyTextAudioMs = audioMs
            if (result.isFinal) {
                finals += FinalEvidence(
                    text = result.result,
                    isLast = result.isLast,
                    beginTime = result.beginTime,
                    endTime = result.endTime,
                    speakerSimilarity = result.speakerSimilarity,
                    audioMsAtCallback = audioMs,
                    wallMs = wallMs(),
                )
                addTrace("final", result.isLast)
            } else {
                addTrace("partial")
            }
        }

        override fun onComplete(sessionId: String, eventMessage: String) {
            completeCount += 1
            addTrace("complete")
            complete.countDown()
        }

        override fun onError(sessionId: String, errorCode: Int, errorMessage: String) {
            errors += "$errorCode:$errorMessage"
            addTrace("error:$errorCode")
            complete.countDown()
        }

        fun observeFeedProgress() {
            if (!vadActive) return
            val anchor = maxOf(firstSpeechAudioMs, lastNonEmptyTextAudioMs)
            if (anchor >= 0) maxVadActiveTextGapMs = maxOf(maxVadActiveTextGapMs, audioMs() - anchor)
        }

        fun outcome(asset: String, completed: Boolean, lastBeforeFinish: Int): DecodeOutcome = DecodeOutcome(
            asset = asset,
            completed = completed,
            completeCount = completeCount,
            lastBeforeFinish = lastBeforeFinish,
            finals = synchronized(finals) { finals.toList() },
            errors = synchronized(errors) { errors.toList() },
            trace = synchronized(trace) { trace.toList() },
            maxVadActiveTextGapMs = maxVadActiveTextGapMs,
        )

        private fun addTrace(kind: String, isLast: Boolean = false) {
            trace += TraceEvidence(kind, isLast, audioMs(), wallMs())
        }

        private fun audioMs(): Long = acceptedBytes.get() / 32
        private fun wallMs(): Long = SystemClock.elapsedRealtime() - startedWallMs
    }

    private class EvidenceWriter(context: Context, caseName: String) {
        val file = File(context.filesDir, "customer_bug_gate/$caseName.jsonl").apply {
            parentFile?.mkdirs()
            writeText("", Charsets.UTF_8)
        }

        @Synchronized
        fun append(type: String, fields: Map<String, Any?>) {
            val obj = JSONObject().put("type", type).put("ts", System.currentTimeMillis())
            fields.forEach { (key, value) -> obj.put(key, value ?: JSONObject.NULL) }
            file.appendText(obj.toString() + "\n", Charsets.UTF_8)
        }
    }
}
