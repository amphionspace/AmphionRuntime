package com.amphion.dingqiao.demo

import android.content.Context
import android.os.SystemClock
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.amphion.dingqiao.AudioInfo
import com.amphion.dingqiao.CreateEngineParams
import com.amphion.dingqiao.DingqiaoOnlineMode
import com.amphion.dingqiao.RecognitionListener
import com.amphion.dingqiao.SpeechRecognitionResult
import com.amphion.dingqiao.SpeechRecognizeSdk
import com.amphion.dingqiao.StartParams
import java.io.File
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 客户 6 条热词漏词样例的端到端 SpeechRecognizeSdk 验证（Opt-in，传 `-e custSdkEval true` 运行）。
 *
 * 默认从 app filesDir/cust_hw_6/wavs 读取 6 条 16kHz/16bit/mono WAV，使用客户参数：
 * offline + recognizerMode=short + vadEnd=1200 + maxAudioDuration=62000 + endpointMaxUtteranceMs=20000
 * 并通过 sysGeneralLexicon 下发 6 个热词（可通过 `-e custPadCount 294` 扩展至 300 词规模）。
 */
@RunWith(AndroidJUnit4::class)
class CustomerHotwordShortTermEvalInstrumentedTest {

    private val targetContext: Context
        get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test
    fun verifyCustomerHotwordSixCasesWithPublicSdk() {
        val args = InstrumentationRegistry.getArguments()
        val enabled = args.getString("custSdkEval")?.equals("true", ignoreCase = true) == true
        assumeTrue("Pass -e custSdkEval true to run customer hotword SDK eval", enabled)

        val runTag = args.getString("custRunTag")?.trim().orEmpty().ifEmpty { "shortterm" }
        val wavDir = File(
            args.getString("custWavDir")?.trim().orEmpty()
                .ifEmpty { File(targetContext.filesDir, "cust_hw_6/wavs").absolutePath },
        )
        val enablePolice = args.getString("custPolice")?.toBooleanStrictOrNull() ?: true
        val padCount = args.getString("custPadCount")?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val frameSleepMs = args.getString("custFrameSleepMs")?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
        val assertMixed = args.getString("custAssertMixed")?.toBooleanStrictOrNull() ?: enablePolice

        val baseLexicon = listOf(
            "吴昶",
            "谢旻",
            "黟县",
            "甪直",
            "骁龙8Gen2",
            "6G研发",
        )
        val lexicon = ArrayList<String>(baseLexicon.size + padCount)
        lexicon.addAll(baseLexicon)
        for (i in 1..padCount) {
            lexicon.add("测试热词$i")
        }

        val cases = listOf(
            "short-054_人名_吴昶.wav" to "吴昶",
            "short-060_人名_谢旻.wav" to "谢旻",
            "short-098_地名_黟县.wav" to "黟县",
            "short-102_地名_甪直.wav" to "甪直",
            "short-286_数字字母_骁龙8Gen2.wav" to "骁龙8Gen2",
            "short-288_数字字母_6G研发.wav" to "6G研发",
        )

        val workDir = File(targetContext.getExternalFilesDir(null), "cust_hw_sdk_work")
        prepareSdkRuntime(targetContext, workDir)

        val createExtra = mapOf<String, Any>(
            "sysGeneralLexicon" to lexicon,
            "disablePrepack" to true,
        )
        val engine = SpeechRecognizeSdk.createEngine(
            CreateEngineParams("zh-CN", DingqiaoOnlineMode.OFFLINE, createExtra),
        )
        val resultsArray = JSONArray()
        val finalByFile = LinkedHashMap<String, String>()
        try {
            for ((fileName, expectedHotword) in cases) {
                val wavFile = File(wavDir, fileName)
                assertTrue("Missing customer wav: ${wavFile.absolutePath}", wavFile.isFile)
                val raw = wavFile.readBytes()
                assertTrue("Invalid WAV header: ${wavFile.absolutePath}", raw.size > 44)
                val pcm = raw.copyOfRange(44, raw.size)

                val completeLatch = CountDownLatch(1)
                val startedLatch = CountDownLatch(1)
                val partials = Collections.synchronizedList(ArrayList<String>())
                val finals = Collections.synchronizedList(ArrayList<String>())
                val errors = Collections.synchronizedList(ArrayList<String>())
                val completeCount = AtomicInteger(0)

                engine.setListener(object : RecognitionListener {
                    override fun onStart(sessionId: String, eventMessage: String) {
                        startedLatch.countDown()
                    }

                    override fun onEvent(sessionId: String, eventCode: Int, eventMessage: String) = Unit

                    override fun onResult(sessionId: String, result: SpeechRecognitionResult) {
                        if (result.isFinal) {
                            finals.add(result.result)
                        } else {
                            partials.add(result.result)
                        }
                    }

                    override fun onComplete(sessionId: String, eventMessage: String) {
                        completeCount.incrementAndGet()
                        completeLatch.countDown()
                    }

                    override fun onError(sessionId: String, errorCode: Int, errorMessage: String) {
                        Log.e(TAG, "onError file=$fileName code=$errorCode msg=$errorMessage")
                        errors.add("$errorCode:$errorMessage")
                        startedLatch.countDown()
                        completeLatch.countDown()
                    }
                })

                val safeCaseId = fileName.substringBefore('.').replace(Regex("[^A-Za-z0-9_-]"), "_")
                val sessionId = "cust-$runTag-$safeCaseId-${System.nanoTime()}"
                val startExtra = mapOf<String, Any>(
                    "recognizerMode" to "short",
                    "enablePartialResult" to true,
                    "enablePoliceEnhancement" to enablePolice,
                    "vadEnd" to 1200,
                    "maxAudioDuration" to 62_000,
                    "endpointMaxUtteranceMs" to 20_000,
                )
                val t0 = SystemClock.elapsedRealtime()
                engine.startListening(StartParams(sessionId, AudioInfo(), startExtra))
                val startOk = startedLatch.await(30, TimeUnit.SECONDS)
                assertEquals("Unexpected SDK errors before start for $fileName: $errors", emptyList<String>(), errors.toList())
                assertTrue("onStart timed out for $fileName", startOk)

                var offset = 0
                val chunkBytes = 640
                while (offset < pcm.size) {
                    val len = minOf(chunkBytes, pcm.size - offset)
                    val chunk = ByteArray(chunkBytes)
                    System.arraycopy(pcm, offset, chunk, 0, len)
                    engine.writeAudio(sessionId, chunk)
                    offset += len
                    if (frameSleepMs > 0) Thread.sleep(frameSleepMs)
                }
                engine.finish(sessionId)
                assertTrue("onComplete timed out for $fileName", completeLatch.await(60, TimeUnit.SECONDS))
                val wallMs = SystemClock.elapsedRealtime() - t0

                assertEquals("Unexpected SDK errors for $fileName: $errors", emptyList<String>(), errors.toList())
                assertEquals("Expected single onComplete for $fileName", 1, completeCount.get())

                val finalText = finals.joinToString("")
                val lastPartial = partials.lastOrNull().orEmpty()
                finalByFile[fileName] = finalText
                Log.i(
                    TAG,
                    "case=$fileName expected=$expectedHotword lastPartial=$lastPartial final=$finalText finals=$finals wallMs=$wallMs",
                )
                resultsArray.put(
                    JSONObject()
                        .put("file", fileName)
                        .put("expectedHotword", expectedHotword)
                        .put("lastPartial", lastPartial)
                        .put("partialsCount", partials.size)
                        .put("partials", JSONArray(partials.toList()))
                        .put("finals", JSONArray(finals.toList()))
                        .put("finalText", finalText)
                        .put("wallMs", wallMs),
                )
            }
        } finally {
            engine.shutdown()
        }

        val outFile = File(targetContext.filesDir, "cust_hw_6/sdk_eval_$runTag.json")
        outFile.parentFile?.mkdirs()
        val root = JSONObject()
            .put("runTag", runTag)
            .put("lexiconSize", lexicon.size)
            .put("enablePoliceEnhancement", enablePolice)
            .put("results", resultsArray)
        outFile.writeText(root.toString(2), Charsets.UTF_8)
        Log.i(TAG, "wrote ${outFile.absolutePath}")

        if (assertMixed) {
            val f286 = finalByFile["short-286_数字字母_骁龙8Gen2.wav"].orEmpty()
            val f288 = finalByFile["short-288_数字字母_6G研发.wav"].orEmpty()
            assertTrue("Expected 骁龙8Gen2 in short-286 final, got: $f286", f286.contains("骁龙8Gen2"))
            assertTrue("Expected 6G研发 in short-288 final, got: $f288", f288.contains("6G研发"))
        }
    }

    /** Opt-in generic JSONL manifest batch runner (`-e custManifest /path/to/manifest.jsonl`). */
    @Test
    fun runManifestBatchEval() {
        val args = InstrumentationRegistry.getArguments()
        val manifestPath = args.getString("custManifest")?.trim().orEmpty()
        assumeTrue("Pass -e custManifest <path> to run batch manifest eval", manifestPath.isNotEmpty())
        val outPath = args.getString("custOutPath")?.trim().orEmpty()
            .ifEmpty { File(targetContext.filesDir, "mixed_plate_eval/android_eval_out.jsonl").absolutePath }
        val enablePolice = args.getString("custPolice")?.toBooleanStrictOrNull() ?: true
        val overrideEmptyLexicon = args.getString("custEmptyLexicon")?.toBooleanStrictOrNull() ?: false

        val lines = File(manifestPath).readLines(Charsets.UTF_8).map { it.trim() }.filter { it.isNotEmpty() }
        assertTrue("Manifest is empty: $manifestPath", lines.isNotEmpty())

        val workDir = File(targetContext.getExternalFilesDir(null), "cust_hw_sdk_work")
        prepareSdkRuntime(targetContext, workDir)

        val outFile = File(outPath).apply {
            parentFile?.mkdirs()
            writeText("", Charsets.UTF_8)
        }
        val firstObj = JSONObject(lines.first())
        val lexiconArr = firstObj.optJSONArray("hotwords")
        val lexicon = ArrayList<String>()
        if (!overrideEmptyLexicon && lexiconArr != null) {
            for (i in 0 until lexiconArr.length()) {
                val w = lexiconArr.optString(i).trim()
                if (w.isNotEmpty()) lexicon.add(w)
            }
        }
        val createExtra = mutableMapOf<String, Any>("disablePrepack" to true)
        if (lexicon.isNotEmpty()) createExtra["sysGeneralLexicon"] = lexicon

        val engine = SpeechRecognizeSdk.createEngine(
            CreateEngineParams("zh-CN", DingqiaoOnlineMode.OFFLINE, createExtra),
        )
        try {
            for (rawLine in lines) {
                val item = JSONObject(rawLine)
                val caseId = item.getString("id")
                val expected = item.optString("expected", "")
                val wavFile = File(item.getString("path"))
                assertTrue("Missing wav: ${wavFile.absolutePath}", wavFile.isFile)
                val raw = wavFile.readBytes()
                val pcm = raw.copyOfRange(44, raw.size)

                val startedLatch = CountDownLatch(1)
                val completeLatch = CountDownLatch(1)
                val partials = Collections.synchronizedList(ArrayList<String>())
                val finals = Collections.synchronizedList(ArrayList<String>())
                val errors = Collections.synchronizedList(ArrayList<String>())
                val completeCount = AtomicInteger(0)

                engine.setListener(object : RecognitionListener {
                    override fun onStart(sessionId: String, eventMessage: String) { startedLatch.countDown() }
                    override fun onEvent(sessionId: String, eventCode: Int, eventMessage: String) = Unit
                    override fun onResult(sessionId: String, result: SpeechRecognitionResult) {
                        if (result.isFinal) finals.add(result.result) else partials.add(result.result)
                    }
                    override fun onComplete(sessionId: String, eventMessage: String) {
                        completeCount.incrementAndGet()
                        completeLatch.countDown()
                    }
                    override fun onError(sessionId: String, errorCode: Int, errorMessage: String) {
                        errors.add("$errorCode:$errorMessage")
                        startedLatch.countDown()
                        completeLatch.countDown()
                    }
                })

                val safeId = caseId.replace(Regex("[^A-Za-z0-9_-]"), "_")
                val sessionId = "mp-$safeId-${System.nanoTime()}"
                val startExtra = mapOf<String, Any>(
                    "recognizerMode" to "short",
                    "enablePartialResult" to true,
                    "enablePoliceEnhancement" to enablePolice,
                    "vadEnd" to 1200,
                    "maxAudioDuration" to 62_000,
                    "endpointMaxUtteranceMs" to 20_000,
                )
                val t0 = SystemClock.elapsedRealtime()
                engine.startListening(StartParams(sessionId, AudioInfo(), startExtra))
                assertTrue("onStart timed out for $caseId: $errors", startedLatch.await(30, TimeUnit.SECONDS))
                var offset = 0
                val chunkBytes = 640
                while (offset < pcm.size) {
                    val len = minOf(chunkBytes, pcm.size - offset)
                    val chunk = ByteArray(chunkBytes)
                    System.arraycopy(pcm, offset, chunk, 0, len)
                    engine.writeAudio(sessionId, chunk)
                    offset += len
                }
                engine.finish(sessionId)
                assertTrue("onComplete timed out for $caseId", completeLatch.await(60, TimeUnit.SECONDS))
                val wallMs = SystemClock.elapsedRealtime() - t0
                assertEquals("SDK error on $caseId", emptyList<String>(), errors.toList())
                assertEquals("Expected 1 onComplete on $caseId", 1, completeCount.get())
                val finalText = finals.joinToString("")
                val row = JSONObject()
                    .put("id", caseId)
                    .put("expected", expected)
                    .put("finalText", finalText)
                    .put("lastPartial", partials.lastOrNull().orEmpty())
                    .put("wallMs", wallMs)
                outFile.appendText(row.toString() + "\n", Charsets.UTF_8)
            }
        } finally {
            engine.shutdown()
        }
    }

    private companion object {
        const val TAG = "CustHotwordEval"
    }
}
