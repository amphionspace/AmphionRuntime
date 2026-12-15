package com.amphion.dingqiao

import com.amphion.asr.AsrErrorCode
import com.amphion.asr.AsrLanguage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class RejectedFinalLifecycleTest {

    @Test
    fun nonLastRejectedFinal_doesNotCompleteSession() {
        assertFalse(RejectedFinalLifecycle.completesSession(false))
    }

    @Test
    fun lastRejectedFinal_completesSession() {
        assertTrue(RejectedFinalLifecycle.completesSession(true))
    }
}

class VoiceprintRegistrationContractTest {

    @Test
    fun invalidSampleCountReturnsHarmonyCompatibleResult() {
        val result = SpeechRecognizeSdk.registerVoiceprint(VoiceprintRegisterParams())

        assertEquals(DingqiaoErrorCode.VOICEPRINT_SAMPLE_COUNT, result.status)
        assertTrue(result.message.contains("sample count"))
        assertTrue(result.voiceprintId.isEmpty())
    }

    @Test
    fun invalidAudioInfoReturnsResultInsteadOfThrowing() {
        val result = SpeechRecognizeSdk.registerVoiceprint(
            VoiceprintRegisterParams(
                samplePaths = listOf("missing.wav"),
                audioInfo = AudioInfo(sampleRate = 8_000),
            ),
        )

        assertEquals(DingqiaoErrorCode.VOICEPRINT_REGISTER_FAILED, result.status)
        assertTrue(result.message.contains("sampleRate"))
    }

    @Test
    fun licenseFailuresUseHarmonyCompatiblePublicErrors() {
        for (source in listOf(
            AsrErrorCode.LICENSE_MALFORMED,
            AsrErrorCode.LICENSE_SIGNATURE_INVALID,
            AsrErrorCode.LICENSE_SDK_MAJOR_MISMATCH,
            AsrErrorCode.LICENSE_FEATURE_MISSING,
        )) {
            assertEquals(
                DingqiaoErrorCode.LICENSE_INVALID,
                SpeechRecognizeSdk.mapLicenseErrorCode(source),
            )
        }
        for (source in listOf(
            AsrErrorCode.LICENSE_EXPIRED,
            AsrErrorCode.LICENSE_MAINTENANCE_EXPIRED,
        )) {
            assertEquals(
                DingqiaoErrorCode.LICENSE_EXPIRED,
                SpeechRecognizeSdk.mapLicenseErrorCode(source),
            )
        }
        for (source in listOf(
            AsrErrorCode.LICENSE_APP_MISMATCH,
            AsrErrorCode.LICENSE_CERT_MISMATCH,
            AsrErrorCode.LICENSE_DEVICE_MISMATCH,
        )) {
            assertEquals(
                DingqiaoErrorCode.LICENSE_DEVICE_MISMATCH,
                SpeechRecognizeSdk.mapLicenseErrorCode(source),
            )
        }
    }
}

class DingqiaoEngineConfigTest {

    @Test
    fun mapLanguage_zhCn() {
        assertEquals(AsrLanguage.ZH_EN, DingqiaoEngineConfig.mapLanguage("zh-CN"))
        assertEquals(AsrLanguage.ZH_EN, DingqiaoEngineConfig.mapLanguage("ZH-EN"))
    }

    @Test
    fun buildAsrConfig_includesPoliceHotwords() {
        val config = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("sysGeneralLexicon" to listOf("盘查")),
            ),
            speakerModelPath = null,
        )
        assertTrue(config.hotwords.isNotEmpty())
        // 调用方热词带逐词加权分进池；与预置词重名时只保留带分的那一条。
        assertTrue(config.hotwords.contains("盘查 :3.0"))
        assertFalse(config.hotwords.contains("盘查"))
    }

    @Test
    fun sysGeneralLexiconAcceptsHarmonyCompatibleDelimitedString() {
        val values = DingqiaoEngineConfig.sysGeneralLexicon(
            CreateEngineParams("zh-CN", extraParams = mapOf("sysGeneralLexicon" to "张三, 李四\n王五，赵六")),
        )
        assertEquals(listOf("张三", "李四", "王五", "赵六"), values)
    }

    @Test
    fun sysGeneralLexiconStripsTabAndToneMarkedPinyinColumns() {
        val fromText = DingqiaoEngineConfig.sysGeneralLexicon(
            CreateEngineParams(
                "zh-CN",
                extraParams = mapOf(
                    "sysGeneralLexicon" to "倪凯\tní kāi\r\n刘洋\tliú yáng\t\r\n李楠 lǐ nán\n\tignored\nAndroid Auto\n警务 5G\n华为 mate",
                ),
            ),
        )
        assertEquals(listOf("倪凯", "刘洋", "李楠", "Android Auto", "警务 5G", "华为 mate"), fromText)

        val fromList = DingqiaoEngineConfig.sysGeneralLexicon(
            CreateEngineParams(
                "zh-CN",
                extraParams = mapOf(
                    "sysGeneralLexicon" to listOf("倪凯\tní kāi", "刘洋\tliú yáng\t", "蓝妮 lán nī", "  \t only-col2", "OK Google"),
                ),
            ),
        )
        assertEquals(listOf("倪凯", "刘洋", "蓝妮", "OK Google"), fromList)
    }

    @Test
    fun buildAsrConfig_usesTwoRecognizerThreads() {
        val config = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
            ),
            speakerModelPath = null,
        )

        assertEquals(2, config.numThreads)
    }

    @Test
    fun buildAsrConfig_voiceprintVerificationIsScoreOnly() {
        val model = File.createTempFile("dingqiao-speaker", ".onnx")
        try {
            val config = DingqiaoEngineConfig.buildAsrConfig(
                CreateEngineParams(language = "zh-CN", online = DingqiaoOnlineMode.OFFLINE),
                speakerModelPath = model.absolutePath,
            )

            assertEquals(-1.0f, config.targetSpeaker?.threshold)
            assertEquals(0f, config.targetSpeaker?.minSegSec)
        } finally {
            model.delete()
        }
    }

    @Test
    fun buildAsrConfig_disablesPrepackByDefaultAndAllowsExplicitFallback() {
        val defaultConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(language = "zh-CN", online = DingqiaoOnlineMode.OFFLINE),
            speakerModelPath = null,
        )
        val fallbackConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("disablePrepack" to false),
            ),
            speakerModelPath = null,
        )

        assertTrue(defaultConfig.disablePrepack)
        assertFalse(fallbackConfig.disablePrepack)
    }

    @Test
    fun buildAsrConfig_invalidDisablePrepackValuesKeepDefault() {
        val invalidValues = listOf(Double.NaN, Any())

        invalidValues.forEach { value ->
            val config = DingqiaoEngineConfig.buildAsrConfig(
                CreateEngineParams(
                    language = "zh-CN",
                    online = DingqiaoOnlineMode.OFFLINE,
                    extraParams = mapOf("disablePrepack" to value),
                ),
                speakerModelPath = null,
            )

            assertTrue("invalid disablePrepack=$value must keep the true default", config.disablePrepack)
        }
    }

    @Test
    fun buildAsrConfig_usesCalibratedPoliceWeight() {
        val config = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(language = "zh-CN", online = DingqiaoOnlineMode.OFFLINE),
            speakerModelPath = null,
        )
        // 全局分只管预置池；没有调用方热词时池里不应出现任何逐词加权标注。
        assertEquals(1.0f, config.hotwordsScore)
        assertTrue(config.hotwords.isNotEmpty())
        assertTrue(config.hotwords.none { it.contains(" :") })
    }

    @Test
    fun buildAsrConfig_readsVadEndFromStartParams() {
        val config = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
            ),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "s1",
                audioInfo = AudioInfo(),
                extraParams = mapOf("vadEnd" to 1500),
            ),
        )

        assertEquals(1500, config.vadConfig.activeEndpointSilenceMs)
    }

    @Test
    fun buildAsrConfig_appliesEndpointMaxUtteranceOnlyToShortMode() {
        val shortConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("recognizerMode" to "short"),
            ),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "s1",
                audioInfo = AudioInfo(),
                extraParams = mapOf("endpointMaxUtteranceMs" to "60000"),
            ),
        )
        val longConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("recognizerMode" to "long"),
            ),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "s2",
                audioInfo = AudioInfo(),
                extraParams = mapOf("endpointMaxUtteranceMs" to "60000"),
            ),
        )
        val defaultConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(language = "zh-CN", online = DingqiaoOnlineMode.OFFLINE),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "s3",
                audioInfo = AudioInfo(),
                extraParams = mapOf("endpointMaxUtteranceMs" to "60000"),
            ),
        )
        val continuousConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(language = "zh-CN", online = DingqiaoOnlineMode.OFFLINE),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "continuous",
                audioInfo = AudioInfo(),
                extraParams = mapOf(
                    "enableContinuousRecognition" to true,
                    "endpointMaxUtteranceMs" to "60000",
                ),
            ),
        )
        val sessionOverrideConfig = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("recognizerMode" to "long"),
            ),
            speakerModelPath = null,
            startParams = StartParams(
                sessionId = "s4",
                audioInfo = AudioInfo(),
                extraParams = mapOf(
                    "recognizerMode" to "short",
                    "enableContinuousRecognition" to true,
                    "endpointMaxUtteranceMs" to "60000",
                ),
            ),
        )

        assertEquals(60f, shortConfig.endpointRules.rule3MinUtteranceLengthSec)
        assertEquals(-1f, longConfig.endpointRules.rule3MinUtteranceLengthSec)
        assertEquals(60f, defaultConfig.endpointRules.rule3MinUtteranceLengthSec)
        assertEquals(-1f, continuousConfig.endpointRules.rule3MinUtteranceLengthSec)
        assertEquals(60f, sessionOverrideConfig.endpointRules.rule3MinUtteranceLengthSec)
    }

    @Test
    fun endpointMaxUtteranceUsesHarmonyCompatibleDefaults() {
        assertEquals(20f, DingqiaoEngineConfig.endpointMaxUtteranceSec(StartParams("default", AudioInfo())))
        assertEquals(
            20f,
            DingqiaoEngineConfig.endpointMaxUtteranceSec(
                StartParams("invalid", AudioInfo(), mapOf("endpointMaxUtteranceMs" to Double.NaN)),
            ),
        )
        assertEquals(
            20f,
            DingqiaoEngineConfig.endpointMaxUtteranceSec(
                StartParams("non-positive", AudioInfo(), mapOf("endpointMaxUtteranceMs" to 0)),
            ),
        )
        assertEquals(
            60f,
            DingqiaoEngineConfig.endpointMaxUtteranceSec(
                StartParams("custom", AudioInfo(), mapOf("endpointMaxUtteranceMs" to 60_000)),
            ),
        )
    }

    @Test
    fun buildAsrConfig_ignoresCreateEngineVadEnd() {
        val config = DingqiaoEngineConfig.buildAsrConfig(
            CreateEngineParams(
                language = "zh-CN",
                online = DingqiaoOnlineMode.OFFLINE,
                extraParams = mapOf("vadEnd" to 1500),
            ),
            speakerModelPath = null,
        )

        assertEquals(800, config.vadConfig.activeEndpointSilenceMs)
    }

    @Test
    fun buildAsrConfig_acceptsDocumentedRecognizerModes() {
        for (mode in listOf("short", "long")) {
            DingqiaoEngineConfig.buildAsrConfig(
                CreateEngineParams(
                    language = "zh-CN",
                    extraParams = mapOf("recognizerMode" to mode),
                ),
                speakerModelPath = null,
            )
        }

        val rejected = runCatching {
            DingqiaoEngineConfig.buildAsrConfig(
                CreateEngineParams(
                    language = "zh-CN",
                    extraParams = mapOf("recognizerMode" to "invalid"),
                ),
                speakerModelPath = null,
            )
        }
        assertTrue(rejected.isFailure)

        val rejectedSessionOverride = runCatching {
            DingqiaoEngineConfig.buildAsrConfig(
                CreateEngineParams(language = "zh-CN"),
                speakerModelPath = null,
                startParams = StartParams(
                    "s1",
                    AudioInfo(),
                    mapOf("recognizerMode" to "invalid"),
                ),
            )
        }
        assertTrue(rejectedSessionOverride.isFailure)
    }

    @Test
    fun buildAsrConfig_usesValueEqualityForReuse() {
        val createParams = CreateEngineParams(
            language = "zh-CN",
            online = DingqiaoOnlineMode.OFFLINE,
            extraParams = mapOf("sysGeneralLexicon" to listOf("盘查")),
        )
        val startParams = StartParams(
            sessionId = "s1",
            audioInfo = AudioInfo(),
            extraParams = mapOf("vadEnd" to 800),
        )

        val first = DingqiaoEngineConfig.buildAsrConfig(createParams, speakerModelPath = null, startParams)
        val second = DingqiaoEngineConfig.buildAsrConfig(createParams, speakerModelPath = null, startParams)
        val changed = DingqiaoEngineConfig.buildAsrConfig(
            createParams,
            speakerModelPath = null,
            startParams = startParams.copy(extraParams = mapOf("vadEnd" to 1500)),
        )

        assertEquals(first, second)
        assertEquals(first.hashCode(), second.hashCode())
        assertTrue(first != changed)
    }

    @Test
    fun buildSessionConfig_readsVadEndAndSpeakerVad() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                sessionId = "s1",
                audioInfo = AudioInfo(),
                extraParams = mapOf(
                    "vadEnd" to 1500,
                    "speakerVadWindowMs" to 1200,
                    "speakerVadHopMs" to 400,
                    "speakerVadThreshold" to 0.5,
                    "speakerVadConsecutiveBelow" to 3,
                ),
            ),
            speakerModelPath = "/tmp/eres2net.onnx",
        )
        assertEquals(1500, sc.endpointSilenceMs)
        val sv = sc.speakerVad!!
        assertEquals(1.2f, sv.winSec, 1e-6f)
        assertEquals(0.4f, sv.hopSec, 1e-6f)
        assertEquals(0.5f, sv.threshold, 1e-6f)
        assertEquals(3, sv.consecutiveBelow)
    }

    @Test
    fun buildSessionConfig_partialPreviewDefaultsOnAndFollowsPartialResult() {
        fun preview(extra: Map<String, Any>) =
            DingqiaoEngineConfig.buildSessionConfig(StartParams("s1", AudioInfo(), extra), speakerModelPath = null)
                .partialPreview
        assertEquals(true, preview(emptyMap()))
        assertEquals(false, preview(mapOf("enablePartialPreview" to false)))
        // 关闭中间结果时预览没有出口，不应再占 CPU。
        assertEquals(false, preview(mapOf("enablePartialResult" to false)))
        assertEquals(false, preview(mapOf("enablePartialResult" to false, "enablePartialPreview" to true)))
    }

    @Test
    fun buildSessionConfig_noSpeakerModelDropsSpeakerVad() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams("s1", AudioInfo(), mapOf("vadEnd" to 800)),
            speakerModelPath = null,
        )
        assertEquals(800, sc.endpointSilenceMs)
        assertEquals(null, sc.speakerVad)
    }

    @Test
    fun buildSessionConfig_usesDefaultsWhenAbsent() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams("s1", AudioInfo(), emptyMap()),
            speakerModelPath = "/tmp/eres2net.onnx",
        )
        assertEquals(800, sc.endpointSilenceMs)
        assertEquals(0.35f, sc.speakerVad!!.threshold, 1e-6f)
        assertEquals(1.5f, sc.speakerVad!!.winSec, 1e-6f)
        assertEquals(0.5f, sc.speakerVad!!.hopSec, 1e-6f)
        assertEquals(2, sc.speakerVad!!.consecutiveBelow)
    }

    @Test
    fun speakerVadEnablementRequiresDocumentedBooleanType() {
        assertTrue(
            DingqiaoEngineConfig.enableSpeakerVad(
                StartParams("enabled", AudioInfo(), mapOf("enableSpeakerVad" to true)),
            ),
        )
        for (invalid in listOf("true", "1", 1)) {
            assertFalse(
                "enableSpeakerVad=$invalid must not bypass the cross-platform boolean contract",
                DingqiaoEngineConfig.enableSpeakerVad(
                    StartParams("invalid", AudioInfo(), mapOf("enableSpeakerVad" to invalid)),
                ),
            )
        }
    }

    @Test
    fun policeEnhancement_defaultsOnAndCanBeDisabledPerSession() {
        val defaults = StartParams("default", AudioInfo(), emptyMap())
        val disabled = StartParams(
            "disabled",
            AudioInfo(),
            mapOf("enablePoliceEnhancement" to false),
        )
        val invalid = StartParams(
            "invalid",
            AudioInfo(),
            mapOf("enablePoliceEnhancement" to "false"),
        )

        assertTrue(DingqiaoEngineConfig.enablePoliceEnhancement(defaults))
        assertFalse(DingqiaoEngineConfig.enablePoliceEnhancement(disabled))
        assertTrue(DingqiaoEngineConfig.enablePoliceEnhancement(invalid))
    }

    @Test
    fun vadEndMs_clampsToDocumentRange() {
        val low = DingqiaoEngineConfig.vadEndMs(
            StartParams("s1", AudioInfo(), mapOf("vadEnd" to 100)),
        )
        val high = DingqiaoEngineConfig.vadEndMs(
            StartParams("s1", AudioInfo(), mapOf("vadEnd" to 20_000)),
        )

        assertEquals(500, low)
        assertEquals(10_000, high)
    }

    @Test
    fun vadBeginMs_isOptInAndClampsToDocumentRange() {
        assertNull(DingqiaoEngineConfig.vadBeginMs(StartParams("s1", AudioInfo())))
        assertNull(
            DingqiaoEngineConfig.vadBeginMs(
                StartParams("s1", AudioInfo(), mapOf("vadBegin" to "invalid")),
            ),
        )
        assertEquals(
            500,
            DingqiaoEngineConfig.vadBeginMs(
                StartParams("s1", AudioInfo(), mapOf("vadBegin" to 100)),
            ),
        )
        assertEquals(
            10_000,
            DingqiaoEngineConfig.vadBeginMs(
                StartParams("s1", AudioInfo(), mapOf("vadBegin" to "20000")),
            ),
        )
        assertEquals(
            501,
            DingqiaoEngineConfig.vadBeginMs(
                StartParams("s1", AudioInfo(), mapOf("vadBegin" to 500.6)),
            ),
        )
    }

    @Test
    fun buildSessionConfig_carriesVadBeginWithoutRebuildingEngine() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams("s1", AudioInfo(), mapOf("vadBegin" to 2_000, "vadEnd" to 900)),
            speakerModelPath = null,
        )

        assertEquals(2_000, sc.initialSilenceTimeoutMs)
        assertEquals(900, sc.endpointSilenceMs)
    }

    @Test
    fun buildSessionConfig_voiceprintKeepsVadBeginWithoutSdkDurationGrace() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                "s1",
                AudioInfo(),
                mapOf(
                    "vadBegin" to 1_000,
                    "enableVoiceprintVerification" to true,
                    "voiceprintIds" to listOf("vp-1"),
                ),
            ),
            speakerModelPath = "/tmp/eres2net.onnx",
        )
        assertEquals(1_000, sc.initialSilenceTimeoutMs)
        assertEquals(0, sc.initialSilenceConfirmationGraceMs)
    }

    @Test
    fun buildSessionConfig_plainAsrKeepsRequestedVadBegin() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams("s1", AudioInfo(), mapOf("vadBegin" to 1_000)),
            speakerModelPath = "/tmp/eres2net.onnx",
        )

        assertEquals(1_000, sc.initialSilenceTimeoutMs)
        assertNull(sc.initialSilenceConfirmationGraceMs)
    }

    @Test
    fun buildSessionConfig_withoutSpeakerCapabilityDropsConfirmationGrace() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                "s1",
                AudioInfo(),
                mapOf("vadBegin" to 1_000, "enableVoiceprintVerification" to true),
            ),
            speakerModelPath = null,
        )

        assertEquals(1_000, sc.initialSilenceTimeoutMs)
        assertNull(sc.initialSilenceConfirmationGraceMs)
    }

    @Test
    fun buildSessionConfig_voiceprintIdsKeepZeroConfirmationGraceForOnStartEnablement() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                "s1",
                AudioInfo(),
                mapOf(
                    "vadBegin" to 1_000,
                    "voiceprintIds" to listOf("vp-1"),
                ),
            ),
            speakerModelPath = "/tmp/eres2net.onnx",
            voiceprintCapabilityProvisioned = true,
        )

        assertEquals(1_000, sc.initialSilenceTimeoutMs)
        assertEquals(0, sc.initialSilenceConfirmationGraceMs)
    }

    @Test
    fun buildSessionConfig_unvalidatedVoiceprintIdsDoNotReserveConfirmationGrace() {
        val sc = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                "s1",
                AudioInfo(),
                mapOf("vadBegin" to 1_000, "voiceprintIds" to listOf("missing")),
            ),
            speakerModelPath = "/tmp/eres2net.onnx",
        )

        assertNull(sc.initialSilenceConfirmationGraceMs)
    }

    @Test
    fun audioFrameBytes_acceptsDocumentedFrameSizeOnly() {
        assertTrue(DingqiaoEngineConfig.isSupportedAudioFrameBytes(640))
        assertTrue(!DingqiaoEngineConfig.isSupportedAudioFrameBytes(1280))
        assertTrue(!DingqiaoEngineConfig.isSupportedAudioFrameBytes(960))
    }

    @Test
    fun maxAudioDuration_isOptInFiniteAndCapped() {
        assertEquals(
            0L,
            DingqiaoEngineConfig.maxAudioDurationMs(StartParams("s1", AudioInfo())),
        )
        assertEquals(
            0L,
            DingqiaoEngineConfig.maxAudioDurationMs(StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to 0))),
        )
        assertEquals(
            5_000L,
            DingqiaoEngineConfig.maxAudioDurationMs(StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to "5000"))),
        )
        assertEquals(
            60_000L,
            DingqiaoEngineConfig.maxAudioDurationMs(StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to 60_000))),
        )
        assertEquals(
            0L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to Double.POSITIVE_INFINITY)),
            ),
        )
        assertEquals(
            1_001L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams("rounded", AudioInfo(), mapOf("maxAudioDuration" to 1000.6)),
            ),
        )
        assertEquals(
            0L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to Double.NaN)),
            ),
        )
        assertEquals(
            28_800_000L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams("s1", AudioInfo(), mapOf("maxAudioDuration" to 99_999_999)),
            ),
        )
    }

    @Test
    fun continuousRecognition_disablesOnlyTheSessionDurationCap() {
        assertEquals(
            0L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams(
                    "s1",
                    AudioInfo(),
                    mapOf("maxAudioDuration" to 8_000, "enableContinuousRecognition" to true),
                ),
            ),
        )
        assertEquals(
            8_000L,
            DingqiaoEngineConfig.maxAudioDurationMs(
                StartParams(
                    "s1",
                    AudioInfo(),
                    mapOf("maxAudioDuration" to 8_000, "enableContinuousRecognition" to "true"),
                ),
            ),
        )
    }

    @Test
    fun nonFiniteSessionNumbersFallBackToDocumentedDefaults() {
        val config = DingqiaoEngineConfig.buildSessionConfig(
            StartParams(
                "s1",
                AudioInfo(),
                mapOf(
                    "vadEnd" to Double.NaN,
                    "speakerVadThreshold" to Float.NaN,
                    "speakerVadWindowMs" to Double.POSITIVE_INFINITY,
                    "speakerVadHopMs" to "NaN",
                    "speakerVadConsecutiveBelow" to Double.NEGATIVE_INFINITY,
                ),
            ),
            speakerModelPath = "/tmp/eres2net.onnx",
        )

        assertEquals(800, config.endpointSilenceMs)
        assertEquals(0.35f, config.speakerVad?.threshold)
        assertEquals(1.5f, config.speakerVad?.winSec)
        assertEquals(0.5f, config.speakerVad?.hopSec)
        assertEquals(2, config.speakerVad?.consecutiveBelow)
    }

    @Test
    fun recognitionMode_acceptsExternalStreamOnly() {
        DingqiaoEngineConfig.validateRecognitionMode(StartParams("s1", AudioInfo()))
        DingqiaoEngineConfig.validateRecognitionMode(
            StartParams("s1", AudioInfo(), mapOf("recognitionMode" to "1")),
        )

        val rejected = runCatching {
            DingqiaoEngineConfig.validateRecognitionMode(
                StartParams("s1", AudioInfo(), mapOf("recognitionMode" to DingqiaoRecognitionMode.RECORD)),
            )
        }
        assertTrue(rejected.isFailure)
    }

    @Test
    fun voiceprintIds_fromStartParams() {
        val ids = DingqiaoEngineConfig.voiceprintIds(
            StartParams(
                sessionId = "s1",
                audioInfo = AudioInfo(),
                extraParams = mapOf(
                    "enableVoiceprintVerification" to true,
                    "voiceprintIds" to listOf("vp-1", "vp-2"),
                ),
            ),
        )
        assertEquals(listOf("vp-1", "vp-2"), ids)
        assertEquals(
            listOf("vp-3", "vp-4"),
            DingqiaoEngineConfig.voiceprintIds(
                StartParams("s2", AudioInfo(), mapOf("voiceprintIds" to "vp-3，vp-4")),
            ),
        )
    }
}

class PoliceEnhancementPolicyTest {

    @Test
    fun enabledFinalUsesEnhancerAndDisabledFinalReturnsRawText() {
        var calls = 0
        val enhance: (String) -> String = { raw ->
            calls += 1
            "增强:$raw"
        }

        assertEquals("增强:原文", PoliceEnhancementPolicy.finalText("原文", true, enhance))
        assertEquals("原文", PoliceEnhancementPolicy.finalText("原文", false, enhance))
        assertEquals(1, calls)
    }

    @Test
    fun consecutiveSessionsWithOppositeSettingsDoNotSharePolicyState() {
        val disabled = DingqiaoEngineConfig.enablePoliceEnhancement(
            StartParams("off", AudioInfo(), mapOf("enablePoliceEnhancement" to false)),
        )
        val enabled = DingqiaoEngineConfig.enablePoliceEnhancement(
            StartParams("on", AudioInfo(), emptyMap()),
        )

        assertEquals("第一句", PoliceEnhancementPolicy.finalText("第一句", disabled) { "错误增强" })
        assertEquals("第二句-增强", PoliceEnhancementPolicy.finalText("第二句", enabled) { "$it-增强" })
    }
}

class CallbackEpochTest {

    @Test
    fun replacementInvalidatesEveryQueuedCallbackFromTheOldSession() {
        val gate = CallbackEpoch()
        val old = gate.beginSession()
        assertTrue(gate.isCurrent(old))

        val replacement = gate.beginSession()

        assertFalse(gate.isCurrent(old))
        assertTrue(gate.isCurrent(replacement))
    }

    @Test
    fun shutdownInvalidatesQueuedEngineErrors() {
        val gate = CallbackEpoch()
        val queuedError = gate.current()

        gate.invalidate()

        assertFalse(gate.isCurrent(queuedError))
    }

    @Test
    fun staleTerminalClaimCannotBlockReplacementSession() {
        val gate = CallbackEpoch()
        val old = gate.beginSession()
        assertTrue(gate.claimTerminal(old))

        val replacement = gate.beginSession()

        assertFalse(gate.claimTerminal(old))
        assertTrue(gate.claimTerminal(replacement))
        assertFalse(gate.claimTerminal(replacement))
    }
}

class CallbackInvocationContextTest {
    @Test
    fun replacementCanBeAdoptedWithinResultButOldCompletionIsRestored() {
        val context = CallbackInvocationContext()

        context.withEpoch(7L) {
            context.adopt(8L)
            assertFalse(context.isStaleForActiveSession(activeEpoch = 8L, listening = true))
        }
        context.withEpoch(7L) {
            assertTrue(context.isStaleForActiveSession(activeEpoch = 8L, listening = true))
        }
    }

    @Test
    fun longLivedAudioThreadDoesNotInheritOneSessionsCallbackEpoch() {
        val context = CallbackInvocationContext()
        val stale = java.util.concurrent.atomic.AtomicBoolean(false)

        context.withEpoch(7L) {
            val worker = Thread {
                stale.set(context.isStaleForActiveSession(activeEpoch = 8L, listening = true))
            }
            worker.start()
            worker.join()
        }

        assertFalse(stale.get())
    }
}

class VoiceprintStoreTest {

    @Test
    fun saveLoadDelete_roundTrip() {
        val dir = File.createTempFile("dingqiao-vp", "").apply { delete(); mkdirs() }
        val store = VoiceprintStore(dir)
        val emb = floatArrayOf(0.6f, 0.8f)

        val result = store.saveVoiceprint(listOf("/tmp/sample1.pcm"), emb)
        val id = result.voiceprintId.keys.first()
        assertEquals(DingqiaoVoiceprintStatus.SUCCESS, result.status)
        assertEquals("sample1.pcm", result.voiceprintId[id])
        assertTrue(store.exists(id))

        val loaded = store.loadEmbedding(id)!!
        assertEquals(emb.size, loaded.size)
        assertEquals(emb[0], loaded[0], 1e-5f)
        assertEquals(emb[1], loaded[1], 1e-5f)

        assertTrue(store.deleteVoiceprint(id))
        assertTrue(!store.exists(id))
    }

    @Test
    fun loadMergedEmbedding_averagesMultiple() {
        val dir = File.createTempFile("dingqiao-vp-merge", "").apply { delete(); mkdirs() }
        val store = VoiceprintStore(dir)
        writeEmbeddingFile(dir, "vp-a", floatArrayOf(1f, 0f))
        writeEmbeddingFile(dir, "vp-b", floatArrayOf(0f, 1f))
        val merged = store.loadMergedEmbedding(listOf("vp-a", "vp-b"))!!
        assertEquals(2, merged.size)
        assertEquals(0.7071f, merged[0], 0.01f)
        assertEquals(0.7071f, merged[1], 0.01f)
    }

    private fun writeEmbeddingFile(workPath: File, id: String, emb: FloatArray) {
        val file = File(workPath, "voiceprints/$id/embedding.bin")
        file.parentFile?.mkdirs()
        val buf = ByteBuffer.allocate(4 + emb.size * 4).order(ByteOrder.LITTLE_ENDIAN)
        buf.putInt(emb.size)
        for (v in emb) buf.putFloat(v)
        file.writeBytes(buf.array())
    }
}

class PcmIoTest {

    @Test
    fun bytesToShortsLE_roundTrip() {
        val shorts = shortArrayOf(100, -200, 300)
        val bytes = ByteArray(6)
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).apply {
            for (s in shorts) putShort(s)
        }
        val out = PcmIo.bytesToShortsLE(bytes)
        assertEquals(shorts.size, out.size)
        for (i in shorts.indices) {
            assertEquals(shorts[i], out[i])
        }
    }
}
