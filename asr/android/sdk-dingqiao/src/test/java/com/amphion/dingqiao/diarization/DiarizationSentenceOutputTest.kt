package com.amphion.dingqiao.diarization

import com.amphion.asr.AsrTextNormalization
import com.amphion.asr.AsrTextNormalizationSpan
import org.junit.Assert.*
import org.junit.Test

class DiarizationSentenceOutputTest {
    @Test fun ctSpacingChangesPreserveSpeakerOwnershipWithoutGuessingEnglishWords() {
        for ((raw, text, speaker) in listOf(
            Triple("你好 世界", "你好世界。", "S1"),
            Triple("hello 世界", "hello世界。", "S1"),
            Triple("你好 world", "你好world。", "S1"),
            Triple("hello world", "hello，world。", "S1"),
            Triple(" hello", "hello。", "S1"),
            // 对不回 token 的改写：整句区间只有 S1 一个已知角色，归属仍是 S1（客户 #29）。
            Triple("hello world", "helloworld。", "S1"),
            Triple("你好 世界", "你好地球。", "S1"),
        )) {
            val state = DiarizationTranscriptState()
            state.addUtterance(raw, text, raw.map { it.toString() },
                raw.indices.map { it * 100 }, 0, 2000)
            state.applySpeakerTurns(listOf(turn(0, 2000, "S1")))
            val before = state.allTurns()
            val result = state.sentenceUtterances().single()
            assertEquals(raw, speaker, result.speakerId)
            assertEquals(text, result.text)
            assertEquals(raw, result.rawText)
            assertFalse(result.speakerInferred)
            assertEquals(before, state.allTurns())
        }
    }

    @Test fun ctSpacingChangesKeepTokenOwnersAcrossRealSpeakerChanges() {
        // CT drops the separators before "report" and "result" and replaces the
        // others with sentence punctuation; each sits on a real speaker change.
        val raw = "先讨论 report 张三说明 result 嗯"
        val text = "先讨论report。张三说明result。嗯。"
        val state = DiarizationTranscriptState()
        state.addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, 2400)
        state.applySpeakerTurns(listOf(turn(0, 1050, "S1"), turn(1050, 2250, "S2"), turn(2250, 2400, "S1")))
        val before = state.allTurns()
        val result = state.finalUtterances()
        assertEquals(listOf("先讨论report。" to "S1", "张三说明result。" to "S2", "嗯。" to "S1"),
            result.map { it.text to it.speakerId })
        assertEquals(raw, result.joinToString("") { it.rawText })
        assertEquals(text, result.joinToString("") { it.text })
        assertTrue(result.none { it.speakerInferred })
        assertEquals(before, state.allTurns())
    }

    @Test fun punctuationCannotChangeEmissionLaggedTailOwner() {
        val raw = "可以听见我说话吗你好"
        for (text in listOf("可以听见我说话吗？你好。", "可以听见我说话吗你好。")) {
            val state = DiarizationTranscriptState()
            state.addUtterance(raw, text, raw.map { it.toString() },
                listOf(19700, 19740, 19820, 19900, 20020, 20140, 20300, 20460, 20660, 20860), 19700, 20860)
            state.applySpeakerTurns(listOf(turn(19600, 20652, "S1")))
            val before = state.allTurns()
            val result = state.sentenceUtterances().single()
            assertEquals("S1", result.speakerId)
            // Tail tokens 8 and 208 ms after the turn are emission lag, not missing coverage.
            assertFalse(result.speakerInferred)
            assertEquals(.8f, result.confidence)
            assertEquals(text, result.text)
            assertEquals(before, state.allTurns())
        }
    }

    @Test fun lexicalRewriteWithoutProvenanceKeepsTheOnlyAcousticOwner() {
        // 客户 #29：填单里的数字/电话经 ITN 改写、没有来源记录。整句区间内只有一个已知角色时，
        // 归属由声学决定，不需要逐字对齐；两个角色同句时仍不猜。
        for ((raw, text) in listOf("一百元" to "100元。", "百分之三" to "3%。", "三" to "THREE。")) {
            val state = DiarizationTranscriptState()
            state.addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, 1000)
            state.applySpeakerTurns(listOf(turn(0, 1000, "S1")))
            val result = state.sentenceUtterances().single()
            assertEquals(raw, result.rawText)
            assertEquals(text, result.text)
            assertEquals("S1", result.speakerId)
            assertFalse(result.speakerInferred)
        }
        val mixed = DiarizationTranscriptState()
        mixed.addUtterance("一百元", "100元。", listOf("一", "百", "元"), listOf(0, 100, 200), 0, 1000)
        mixed.applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(500, 1000, "S2")))
        val result = mixed.sentenceUtterances().single()
        assertEquals("UNKNOWN", result.speakerId)
        assertEquals(listOf("S1", "S2"), result.secondarySpeakerIds)
        assertEquals(0f, result.confidence)
    }

    @Test fun tokenEvidenceCoversEmissionLagAndUntimedFinals() {
        val state = DiarizationTranscriptState()
        state.addUtterance("你好", "你好。", listOf("你", "好"), listOf(3300, 3900), 3100, 3900)
        assertFalse("a track that ended before the first token has no evidence", state.hasTokenEvidence(0, 1330))
        assertTrue("emission lag: a token 300 ms after the track still counts", state.hasTokenEvidence(2400, 3000))
        assertFalse("beyond the 600 ms emission lag it does not", state.hasTokenEvidence(2400, 2600))
        assertTrue(state.hasTokenEvidence(3500, 8000))
        state.addUtterance("嗯", "嗯。", emptyList(), emptyList(), 9000, 9500)
        assertTrue("an untimed final counts by interval overlap", state.hasTokenEvidence(9200, 12000))
        assertFalse(state.hasTokenEvidence(9600, 12000))
    }

    @Test fun emissionLaggedTailOfACleanSentenceIsDirectAttribution() {
        // Mate80 capture of the 19.58 s four-speaker clip: the final token is stamped
        // 268 ms after the speech turn, the first one 295 ms after its onset.
        val state = DiarizationTranscriptState()
        state.addUtterance("呃我是角色一", "呃，我是角色一。",
            listOf("▁ƌ", "Ĵ", "Ĥ", "▁ƍĩĴ", "▁ƍĻŕ", "▁Əōĵ", "▁ƏĪŘ", "▁ƋŞġ"),
            listOf(1440, 1480, 1520, 1680, 1920, 2080, 2240, 2560), 1440, 2560)
        state.applySpeakerTurns(listOf(turn(1145, 2292, "S1")))
        val before = state.allTurns()
        val result = state.sentenceUtterances().single()
        assertEquals("呃，我是角色一。", result.text)
        assertEquals("S1", result.speakerId)
        assertFalse("a clean single-speaker sentence must not be reported as inference", result.speakerInferred)
        assertEquals(.8f, result.confidence)
        assertEquals(before, state.allTurns())
    }

    @Test fun emissionLagAttributionIsCausalBoundedAndUnambiguous() {
        fun owners(times: List<Int>, turns: List<SpeakerTimelineTurn>) = DiarizationTranscriptState().run {
            addUtterance("甲乙", "甲乙。", listOf("甲", "乙"), times, times[0], times[1] + 100)
            applySpeakerTurns(turns)
            finalUtterances().map { it.speakerId to it.speakerInferred }
        }
        // Exactly at the measured 600 ms emission lag the tail is still this turn's speech.
        assertEquals(listOf("S1" to false), owners(listOf(100, 1100), listOf(turn(0, 500, "S1"))))
        // One millisecond beyond it, only the existing bounded backfill may infer the owner.
        assertEquals(listOf("S1" to true), owners(listOf(100, 1101), listOf(turn(0, 500, "S1"))))
        // UNKNOWN speech and ambiguous simultaneous ends never become direct owners.
        assertEquals(listOf("UNKNOWN"), owners(listOf(100, 600), listOf(turn(0, 500, "UNKNOWN"))).map { it.first })
        val ambiguous = DiarizationTranscriptState().apply {
            addUtterance("乙", "乙。", listOf("乙"), listOf(600), 600, 700)
            applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(200, 500, "S2")))
        }
        assertEquals(listOf("UNKNOWN"), ambiguous.finalUtterances().map { it.speakerId })
        // Overlapped speech ends several voices at once: a known secondary blocks any owner,
        // and an unknown secondary leaves only the marked bounded backfill.
        assertEquals(listOf("S1" to false, "UNKNOWN" to false),
            owners(listOf(100, 600), listOf(turn(0, 500, "S1", listOf("S2")))))
        assertEquals(listOf("S1" to true),
            owners(listOf(100, 600), listOf(turn(0, 500, "S1", listOf("UNKNOWN_SECONDARY")))))
        // Emission is causal: a token before any speech is not given the following speaker directly.
        val leading = DiarizationTranscriptState().apply {
            addUtterance("甲", "甲。", listOf("甲"), listOf(100), 100, 150)
            applySpeakerTurns(listOf(turn(300, 800, "S1")))
        }
        assertTrue(leading.finalUtterances().all { it.speakerId != "S1" || it.speakerInferred })
    }

    // ---- 以下为鸿蒙 punctuationUnits / aggregatedUtterances 的移植契约（asr/tools/tests/test_harmony_diarization_sentence_output.py）----

    @Test fun punctuatedEndpointKeepsSupportedSentenceOwners() {
        val text = "先讨论方案。张三说明结论。嗯。"
        val raw = "先讨论方案张三说明结论嗯"
        fun sample(turns: List<SpeakerTimelineTurn>) = DiarizationTranscriptState().apply {
            addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, 1200)
            applySpeakerTurns(turns)
        }
        val state = sample(listOf(turn(0, 500, "S1"), turn(500, 1100, "S2"), turn(1100, 1200, "S1")))
        val before = state.allTurns()
        val result = state.sentenceUtterances()
        assertEquals(listOf("先讨论方案。" to "S1", "张三说明结论。" to "S2", "嗯。" to "S1"), result.map { it.text to it.speakerId })
        assertEquals(raw, result.joinToString("") { it.rawText })
        assertEquals(text, result.joinToString("") { it.text })
        assertTrue(result.all { it.sourceUtteranceId == "u1" && !it.speakerInferred })
        assertEquals(3, result.map { it.utteranceId }.toSet().size)
        assertEquals(before, state.allTurns())
        assertEquals(1, sample(listOf(turn(0, 1200, "S1"))).sentenceUtterances().size)
        val mixed = sample(listOf(turn(0, 600, "S1"), turn(600, 1100, "S2"), turn(1100, 1200, "S1")))
        assertTrue(mixed.sentenceUtterances().any { it.text == "张三说明结论。" && it.speakerId == "UNKNOWN" })
        val frozen = state.commitThrough(1200)
        state.applySpeakerRemap(mapOf("S1" to "S3"))
        assertEquals(result, frozen)
        assertTrue(state.sentenceUtterances().isEmpty())
    }

    @Test fun customerMeetingQuestionAndAnswerInOneFinalSplitIntoTwoSpeakers() {
        // 客户 12-02 会议室双人：主持人问 + 受访者答没有 ≥vadEnd 的停顿，落在同一条 final 里。
        val raw = "好先简单介绍一下你的岗位吧我是城东派出所的民警"
        val text = "好，先简单介绍一下你的岗位吧。我是城东派出所的民警。"
        val state = DiarizationTranscriptState()
        // 问句 13 个字落在 3350～5150 ms（S1 轨道），答句 10 个字从 6000 ms 起（S2 轨道）。按两端共同契约，
        // 问句单元的区间延伸到答句首 token 6000 ms，所以换人点必须不晚于 6000 ms 才能分开（实测 Sortformer
        // 换人 5890 ms 落在 token 间隔里时两端都给 UNKNOWN，这是契约层的已知边界，不在本端单独放宽）。
        val times = raw.indices.map { if (it < 13) 3350 + it * 150 else 6000 + (it - 13) * 150 }
        state.addUtterance(raw, text, raw.map { it.toString() }, times, 3350, 8200)
        state.applySpeakerTurns(listOf(turn(1570, 6000, "S1"), turn(6000, 14990, "S2")))
        val result = state.sentenceUtterances()
        assertEquals(listOf("好，先简单介绍一下你的岗位吧。" to "S1", "我是城东派出所的民警。" to "S2"), result.map { it.text to it.speakerId })
        // 单元编号按标点切点给出（"好，"是 u1，合回 u1 后答句仍是 u1.3），与鸿蒙相同，不重新编号。
        assertEquals(listOf("u1", "u1.3"), result.map { it.utteranceId })
        assertTrue(result.all { it.sourceUtteranceId == "u1" })
        // 整句归属（临时 final 的 speakerIndex）仍按契约是 UNKNOWN：两人同句。
        assertEquals("UNKNOWN", state.currentAssignment("u1")!!.speakerId)
    }

    @Test fun punctuationCannotShortenUnknownOrPropagateInference() {
        val state = DiarizationTranscriptState()
        state.addUtterance("甲乙丙丁戊己庚", "甲乙，丙丁，戊己，庚。", "甲乙丙丁戊己庚".map { it.toString() },
            listOf(0, 500, 2000, 3000, 4000, 6000, 6500), 0, 7000)
        state.applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(500, 6000, "UNKNOWN"), turn(6000, 7000, "S1")))
        val result = state.sentenceUtterances()
        assertTrue("punctuation must not turn a 5500 ms UNKNOWN into separate eligible gaps",
            result.filter { it.beginTime < 6000 }.all { it.speakerId == "UNKNOWN" })
        val known = result.single { it.text == "庚。" }
        assertEquals("S1", known.speakerId)
        assertFalse(known.speakerInferred)
        val separate = DiarizationTranscriptState()
        separate.addUtterance("甲乙", "甲。乙。", listOf("甲", "乙"), listOf(0, 500), 0, 1000)
        separate.applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(500, 1000, "UNKNOWN")))
        assertEquals(listOf("S1"), separate.sentenceUtterances().map { it.speakerId })
        assertTrue("presentation punctuation is not a native utterance boundary", separate.sentenceUtterances()[0].speakerInferred)
    }

    @Test fun lexicalRewriteWithoutProvenanceCannotGuessClauseOwners() {
        val raw = "先讨论方案这这个我理解然后继续嗯"
        val text = "先讨论方案。这J个我理解。然后继续。嗯。"
        val state = DiarizationTranscriptState()
        state.addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, raw.length * 100)
        state.applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(500, 1100, "S2"), turn(1100, 1500, "S1"), turn(1500, 1600, "S2")))
        val before = state.allTurns()
        val result = state.sentenceUtterances()
        assertEquals(listOf(text to "UNKNOWN"), result.map { it.text to it.speakerId })
        assertEquals(raw, result.joinToString("") { it.rawText })
        assertEquals(before, state.allTurns())
        assertTrue(result.all { it.sourceUtteranceId == "u1" })
    }

    @Test fun adjacentSameSpeakerFinalsJoinIntoOnePublicItem() {
        val state = DiarizationTranscriptState()
        fun add(raw: String, begin: Int, end: Int) =
            state.addUtterance(raw, "$raw。", raw.map { it.toString() }, raw.indices.map { begin + it * 100 }, begin, end)
        add("你好", 0, 1000); add("大家", 1000, 2000); add("再见", 2000, 3000)
        state.applySpeakerTurns(listOf(turn(0, 2000, "S1"), turn(2000, 3000, "S2")))
        val units = state.sentenceUtterances()
        assertEquals("sentence units stay per final", 3, units.size)
        assertTrue(units.all { it.sourceUtteranceIds == listOf(it.sourceUtteranceId) })
        val out = state.aggregatedUtterances()
        assertEquals(
            listOf(
                listOf("u1", "u1", listOf("u1", "u2"), "你好大家", "你好。大家。", 0, 2000, "S1"),
                listOf("u3", "u3", listOf("u3"), "再见", "再见。", 2000, 3000, "S2"),
            ),
            out.map { listOf(it.utteranceId, it.sourceUtteranceId, it.sourceUtteranceIds, it.rawText, it.text, it.beginTime, it.endTime, it.speakerId) },
        )
        assertEquals(minOf(units[0].confidence, units[1].confidence), out[0].confidence)
        assertEquals("aggregation does not mutate sentence units", listOf("你好。", "大家。", "再见。"), units.map { it.text })
        assertEquals(3, state.commitThrough(3000).size)
        assertTrue(state.aggregatedUtterances().isEmpty())
    }

    @Test fun otherVoiceOrUnknownSummaryBlocksJoining() {
        fun sample(turns: List<SpeakerTimelineTurn>) = DiarizationTranscriptState().apply {
            for ((raw, b, e) in listOf(Triple("你好", 0, 1000), Triple("大家", 1500, 2500))) {
                addUtterance(raw, "$raw。", raw.map { it.toString() }, listOf(b, b + 100), b, e)
            }
            applySpeakerTurns(turns)
        }
        // A confirmed second voice in the silent gap ends the paragraph.
        assertEquals(listOf(listOf("u1"), listOf("u2")),
            sample(listOf(turn(0, 1000, "S1"), turn(1000, 1500, "S2"), turn(1500, 2500, "S1"))).aggregatedUtterances().map { it.sourceUtteranceIds })
        // A known secondary voice in the gap also ends it.
        assertEquals(listOf(listOf("u1"), listOf("u2")),
            sample(listOf(turn(0, 1000, "S1"), turn(1000, 1500, "S1", listOf("S2")), turn(1500, 2500, "S1"))).aggregatedUtterances().map { it.sourceUtteranceIds })
        // Unattributed speech in the gap does not.
        assertEquals(listOf(listOf("u1", "u2")),
            sample(listOf(turn(0, 1000, "S1"), turn(1000, 1500, "UNKNOWN"), turn(1500, 2500, "S1"))).aggregatedUtterances().map { it.sourceUtteranceIds })
        // Silence in the gap does not.
        assertEquals(listOf(listOf("u1", "u2")),
            sample(listOf(turn(0, 1000, "S1"), turn(1500, 2500, "S1"))).aggregatedUtterances().map { it.sourceUtteranceIds })
        // Two UNKNOWN sentences never join, even back to back. Each sentence's own tokens
        // name both voices (a voice only after the last token is a handoff and keeps the owner).
        val unknown = sample(listOf(turn(0, 50, "S1"), turn(50, 1000, "S2"), turn(1500, 1550, "S1"), turn(1550, 2500, "S2"))).aggregatedUtterances()
        assertEquals(listOf("UNKNOWN" to listOf("u1"), "UNKNOWN" to listOf("u2")), unknown.map { it.speakerId to it.sourceUtteranceIds })
        // A different speaker never joins.
        assertEquals(listOf("S1", "S2"), sample(listOf(turn(0, 1000, "S1"), turn(1500, 2500, "S2"))).aggregatedUtterances().map { it.speakerId })
    }

    @Test fun splitMixedFinalTailJoinsTheNextFinalOfItsSpeaker() {
        val state = DiarizationTranscriptState()
        val raw = "先说这件事我来回答"
        state.addUtterance(raw, "先说这件事。我来回答。", raw.map { it.toString() },
            listOf(100, 220, 300, 500, 700, 1500, 1600, 1700, 1800), 100, 1900)
        state.addUtterance("好的", "好的。", listOf("好", "的"), listOf(1900, 2000), 1900, 2100)
        state.applySpeakerTurns(listOf(turn(0, 1500, "S1"), turn(1500, 2100, "S2")))
        val units = state.sentenceUtterances()
        assertEquals(listOf(Triple("u1", "u1", "S1"), Triple("u1.2", "u1", "S2"), Triple("u2", "u2", "S2")),
            units.map { Triple(it.utteranceId, it.sourceUtteranceId, it.speakerId) })
        val out = state.aggregatedUtterances()
        assertEquals(
            listOf(
                listOf("u1", "u1", listOf("u1"), "先说这件事。", "S1", 100, 1500),
                listOf("u1.2", "u1", listOf("u1", "u2"), "我来回答。好的。", "S2", 1500, 2100),
            ),
            out.map { listOf(it.utteranceId, it.sourceUtteranceId, it.sourceUtteranceIds, it.text, it.speakerId, it.beginTime, it.endTime) },
        )
    }

    @Test fun secondaryIndexesPreserveOneUnassignedMarkerLikeHarmony() {
        assertEquals(listOf(0, 1), speakerIndexesFromInternalIds(listOf("S1", "S2", "S1"), 2, true))
        assertEquals(listOf(0, -1), speakerIndexesFromInternalIds(listOf("S1", "UNKNOWN", "S3"), 2, true))
        assertEquals(listOf(0), speakerIndexesFromInternalIds(listOf("S1", "UNKNOWN", "S3"), 2, false))
        assertEquals(listOf(-1), speakerIndexesFromInternalIds(listOf("UNKNOWN_SECONDARY"), 4, true))
    }

    private fun turn(begin: Int, end: Int, id: String, secondary: List<String> = emptyList(), slot: String? = null) =
        SpeakerTimelineTurn(begin, end, id, secondary, .8f, overlap = secondary.isNotEmpty(), modelSpeakerId = slot)

    private fun sample(turns: List<SpeakerTimelineTurn>, end: Int = 1000, times: List<Int> = listOf(100, 700)) =
        DiarizationTranscriptState().apply {
            addUtterance("张三", "张三。", listOf("张", "三"), times, 0, end)
            applySpeakerTurns(turns)
        }

    @Test fun mixedAndOverlappingSentenceHasNoSingleOwner() {
        for (turns in listOf(
            listOf(turn(0, 600, "S1"), turn(600, 1000, "S2")),
            listOf(turn(0, 250, "S1"), turn(250, 270, "S2"), turn(270, 1000, "S1")),
            listOf(turn(0, 1000, "S1", listOf("S2"))),
            listOf(turn(0, 1000, "UNKNOWN")),
        )) {
            val state = sample(turns)
            val before = state.allTurns()
            val result = state.sentenceUtterances().single()
            assertEquals("张三。", result.text)
            assertEquals("张三", result.rawText)
            assertEquals("UNKNOWN", result.speakerId)
            assertEquals(0f, result.confidence)
            assertFalse(result.speakerInferred)
            assertEquals("UNKNOWN", state.currentAssignment("u1")!!.speakerId)
            assertEquals(before, state.allTurns())
            assertEquals(listOf(result), state.commitThrough(1000))
            assertTrue(state.sentenceUtterances().isEmpty())
        }
    }

    // An unidentified secondary voice does not establish a different primary, so the
    // unanimous known primary keeps the sentence and the overlap marker is still
    // published. See ASR_CONTRACTS.md and UNKNOWN_SPEAKER_BACKFILL.md.
    @Test fun unidentifiedSecondaryKeepsTheUnanimousPrimary() {
        val state = sample(listOf(turn(0, 1000, "S1", listOf("UNKNOWN"))))
        val before = state.allTurns()
        val result = state.sentenceUtterances().single()
        assertEquals("张三。", result.text)
        assertEquals("S1", result.speakerId)
        assertTrue(result.overlap)
        assertEquals(listOf("UNKNOWN"), result.secondarySpeakerIds)
        assertFalse(result.speakerInferred)
        assertEquals("UNKNOWN", state.currentAssignment("u1")!!.speakerId)
        assertEquals(before, state.allTurns())
    }

    @Test fun boundedBackfillCannotChainUnknownCellsOrPropagateAcrossSentences() {
        val state = sample(listOf(turn(0, 500, "S1"), turn(500, 1000, "UNKNOWN")))
        val first = state.sentenceUtterances().single()
        assertEquals("S1", first.speakerId)
        assertTrue(first.speakerInferred)
        assertEquals(0f, first.confidence)
        state.addUtterance("嗯", "嗯。", listOf("嗯"), listOf(1100), 1000, 1300)
        state.applySpeakerTurns(listOf(turn(1000, 1300, "UNKNOWN")))
        assertEquals("UNKNOWN", state.sentenceUtterances().last().speakerId)
        val long = sample(listOf(turn(0, 200, "S1"), turn(200, 1700, "UNKNOWN"),
            turn(1700, 3200, "UNKNOWN"), turn(3200, 4000, "S1")), 4000, listOf(100, 3500))
        assertEquals("UNKNOWN", long.sentenceUtterances().single().speakerId)
    }

    private fun normalization(text: String, vararg spans: IntArray) =
        AsrTextNormalization(text, spans.map { AsrTextNormalizationSpan(it[0], it[1], it[2], it[3]) })

    @Test fun itnSourceRecordsLetAMixedFinalSplitAtPunctuation() {
        // 自录"两个人户外/室内"：含号码的 final 跨两人，ITN 改写后 token 对不回定稿文本，原来整句只能给 -1。
        val raw = "电话一三八好的"
        val text = "电话138。好的。"
        val itn = normalization("电话138好的", intArrayOf(0, 1, 0, 1), intArrayOf(1, 2, 1, 2),
            intArrayOf(2, 5, 2, 5), intArrayOf(5, 6, 5, 6), intArrayOf(6, 7, 6, 7))
        fun sample(normalization: AsrTextNormalization?) = DiarizationTranscriptState().apply {
            addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, 700,
                textNormalization = normalization)
            applySpeakerTurns(listOf(turn(0, 500, "S1"), turn(500, 800, "S2")))
        }
        assertEquals(listOf("电话138。" to "S1", "好的。" to "S2"),
            sample(itn).sentenceUtterances().map { it.text to it.speakerId })
        assertEquals(listOf(text to "UNKNOWN"), sample(null).sentenceUtterances().map { it.text to it.speakerId })
    }

    @Test fun itnSourceRecordsPreserveOriginalOwnerAndInference() {
        // 与鸿蒙 test_itn_source_records_preserve_original_owner_and_inference 同一用例。
        val raw = "到了一百二十秒再说你好"
        val text = "到了120s，再说你好。"
        val itn = normalization("到了120s再说你好", intArrayOf(0, 1, 0, 1), intArrayOf(1, 2, 1, 2),
            intArrayOf(2, 7, 2, 6), intArrayOf(7, 8, 6, 7), intArrayOf(8, 9, 7, 8),
            intArrayOf(9, 10, 8, 9), intArrayOf(10, 11, 9, 10))
        val state = DiarizationTranscriptState()
        state.addUtterance(raw, text, raw.map { it.toString() }, raw.indices.map { it * 100 }, 0, 1100,
            textNormalization = itn)
        state.applySpeakerTurns(listOf(turn(0, 300, "S1")))
        val before = state.allTurns()
        val out = state.sentenceUtterances()
        assertEquals(text, out.joinToString("") { it.text })
        assertEquals(raw, out.joinToString("") { it.rawText })
        assertTrue(out.all { it.speakerId == "S1" })
        assertTrue(out.any { it.speakerInferred })
        assertTrue(out.filter { it.speakerInferred }.all { it.confidence == 0f })
        assertEquals(before, state.allTurns())
    }

    @Test fun itnRecordStaysIndivisibleAndMalformedRecordsFallBack() {
        // 与鸿蒙 test_itn_record_cannot_hide_a_short_speaker_change_overlap_or_unknown 同口径。
        fun sample(turns: List<SpeakerTimelineTurn>, normalization: AsrTextNormalization?) = DiarizationTranscriptState().apply {
            addUtterance("百分之三", "3%。", "百分之三".map { it.toString() }, listOf(0, 100, 200, 300), 0, 400,
                textNormalization = normalization)
            applySpeakerTurns(turns)
        }
        val whole = normalization("3%", intArrayOf(0, 4, 0, 2))
        val out = sample(listOf(turn(0, 200, "S1"), turn(200, 400, "S2")), whole).sentenceUtterances()
        assertEquals(listOf("3%。" to "UNKNOWN"), out.map { it.text to it.speakerId })
        for (malformed in listOf(normalization("3%"), normalization("3%", intArrayOf(0, 3, 0, 2)),
            normalization("3%", intArrayOf(0, 4, 1, 2)))) {
            assertEquals("S1", sample(listOf(turn(0, 400, "S1")), malformed).sentenceUtterances().single().speakerId)
        }
        val unicode = DiarizationTranscriptState()
        unicode.addUtterance("\uD842\uDFB7三", "\uD842\uDFB73。", listOf("\uD842\uDFB7", "三"), listOf(0, 100), 0, 200,
            textNormalization = normalization("\uD842\uDFB73", intArrayOf(0, 2, 0, 2), intArrayOf(2, 3, 2, 3)))
        unicode.applySpeakerTurns(listOf(turn(0, 200, "S1")))
        assertEquals("S1", unicode.sentenceUtterances().single().speakerId)
    }

    @Test fun handoffOverlapAfterTheLastTokenKeepsTheSpeakersSentence() {
        // 自录两人对话："耽误您10min。"整句在 S1 轨道里，单元区间按契约延伸到下一单元首 token，
        // 只在末尾碰到换人交接的短暂双槽段与 S2 的开头；归 S1，重叠与次说话人照常发布。
        val state = sample(listOf(turn(0, 750, "S1"), turn(750, 900, "S1", listOf("S2")), turn(900, 1200, "S2")))
        val result = state.sentenceUtterances().single()
        assertEquals("S1", result.speakerId)
        assertTrue(result.overlap)
        assertEquals(listOf("S2"), result.secondarySpeakerIds)
        // 整句的临时归属（更新通道）不放宽，仍按契约给 UNKNOWN。
        assertEquals("UNKNOWN", state.currentAssignment("u1")!!.speakerId)
    }

    @Test fun inSentenceSpeakerChangeIsCutOnlyOnARealSlotChange() {
        // 与鸿蒙 test_in_sentence_speaker_change_is_cut_only_on_a_real_slot_change 相同。自录两人对话
        // "家里现在常住几个人三个"：问答之间没有标点，换人处是 Sortformer 的双槽交接段，前后是不同槽位。
        fun state(turns: List<SpeakerTimelineTurn>, times: List<Int> = listOf(100, 400, 1100, 1400), text: String = "甲乙丙丁。") =
            DiarizationTranscriptState().apply {
                addUtterance("甲乙丙丁", text, listOf("甲", "乙", "丙", "丁"), times, 0, 2000)
                applySpeakerTurns(turns)
            }
        val handoff = listOf(turn(0, 800, "S1", slot = "m0"), turn(800, 1000, "S1", listOf("S2"), "m0"), turn(1000, 2000, "S2", slot = "m1"))
        val out = state(handoff).commitThrough(2000)
        assertEquals(listOf("甲乙" to "S1", "丙丁。" to "S2"), out.map { it.text to it.speakerId })
        assertEquals(listOf("u1", "u1.2"), out.map { it.utteranceId })
        assertTrue(out.all { it.sourceUtteranceId == "u1" })
        assertEquals(listOf(0 to 1100, 1100 to 2000), out.map { it.beginTime to it.endTime })
        // 前段碰到交接段：重叠标记与次说话人照常发布。
        assertTrue(out[0].overlap)
        assertEquals(listOf("S2"), out[0].secondarySpeakerIds)
        assertEquals(false, out[1].overlap)
        // 整句临时归属（更新通道）不变，仍是 UNKNOWN。
        assertEquals("UNKNOWN", state(handoff).currentAssignment("u1")!!.speakerId)
        for ((why, turns, times) in listOf(
            // 同一槽位只换了身份编号（三人声纹模式窗口边界重映射）：同一个人，不切。
            Triple("same slot", listOf(turn(0, 1000, "S1", slot = "m0"), turn(1000, 2000, "S2", slot = "m0")), listOf(100, 400, 1100, 1400)),
            // 没有槽位信息，不据此切分。
            Triple("no slot", listOf(turn(0, 800, "S1"), turn(800, 1000, "S1", listOf("S2")), turn(1000, 2000, "S2")), listOf(100, 400, 1100, 1400)),
            // 前一方的字只落在重叠段里（两人同时说"好的"）：没有本人单独说话的证据，不切。
            Triple("overlap only", listOf(turn(0, 300, "S1", slot = "m0"), turn(300, 800, "S1", listOf("S2"), "m0"), turn(800, 2000, "S2", slot = "m1")), listOf(400, 500, 1100, 1400)),
            // 单元里 P → Q → P：短插话，不是一处换人。
            Triple("interjection", listOf(turn(0, 300, "S1", slot = "m0"), turn(300, 600, "S2", slot = "m1"), turn(600, 2000, "S1", slot = "m0")), listOf(100, 400, 1100, 1400)),
            // 首字留在上一个人的轨道里，不切也不归属。
            Triple("one-token head", handoff, listOf(100, 1100, 1300, 1500)),
        )) {
            assertEquals(why, listOf("甲乙丙丁。" to "UNKNOWN"), state(turns, times).sentenceUtterances().map { it.text to it.speakerId })
        }
        // 句末单字因发射延迟落进下一个人的交接轨道：不切，整句归属主说话人并保留次说话人。
        val laggedTail = state(handoff, listOf(100, 400, 700, 1100)).sentenceUtterances()
        assertEquals(listOf("甲乙丙丁。" to "S1"), laggedTail.map { it.text to it.speakerId })
        assertTrue(laggedTail.single().overlap)
        assertEquals(listOf("S2"), laggedTail.single().secondarySpeakerIds)
        // 同槽位 <= 500 ms 的短 UNKNOWN 碎片不阻断同槽位主说话人归属。
        val shortUnknownTurns = listOf(turn(200, 250, "UNKNOWN", slot = "m0"), turn(260, 1200, "S1", slot = "m0"))
        val shortUnknownOut = state(shortUnknownTurns, listOf(150, 400, 700, 900)).sentenceUtterances()
        assertEquals(listOf("甲乙丙丁。" to "S1"), shortUnknownOut.map { it.text to it.speakerId })
        assertTrue(shortUnknownOut.single().speakerInferred)
        // 改写过、对不回 token 的句子没有安全切点，整句不切。
        assertEquals(listOf("23。" to "UNKNOWN"), state(handoff, text = "23。").sentenceUtterances().map { it.text to it.speakerId })
    }

    @Test fun handoffRuleCannotHideAnInterjectionAMixedTokenOrALongOverlap() {
        for (turns in listOf(
            // 别人的短插话落在首末 token 之间。
            listOf(turn(0, 300, "S1"), turn(300, 400, "S2"), turn(400, 850, "S1"), turn(850, 900, "S1", listOf("S2"))),
            // 末 token 落在别人的轨道里：一个单元里真的换了人。
            listOf(turn(0, 500, "S1"), turn(500, 600, "S1", listOf("S2")), turn(600, 1000, "S2")),
            // 一开口就在重叠段里。
            listOf(turn(0, 150, "S1", listOf("S2")), turn(150, 800, "S1"), turn(800, 1000, "S2")),
        )) {
            assertEquals("UNKNOWN", sample(turns).sentenceUtterances().single().speakerId)
        }
    }

    @Test fun shortSentenceAtAHandoffKeepsItsSpeaker() {
        // 2026-12-18 用户决定：1~2 s 的短句碰上一整段换人交接（自录"车牌是多少？"交接段 0.9 s），
        // 重叠不超过 HANDOFF_MAX_OVERLAP_MS 时归主说话人；别人紧接着开口、没有交接段时同理
        // （"是被人偷了。"）。与鸿蒙 test_short_sentence_at_a_handoff_keeps_its_speaker 相同。
        // 首末 token 之间重叠 400 ms，占 67%，不超过 1 s：归 S1，重叠与次说话人照常发布。
        val share = sample(listOf(turn(0, 300, "S1"), turn(300, 750, "S1", listOf("S2")), turn(750, 1000, "S2")))
        val kept = share.sentenceUtterances().single()
        assertEquals("S1", kept.speakerId)
        assertTrue(kept.overlap)
        assertEquals(listOf("S2"), kept.secondarySpeakerIds)
        assertEquals("UNKNOWN", share.currentAssignment("u1")!!.speakerId)
        // 没有交接段，别人在末 token 之后开口。
        val plain = sample(listOf(turn(0, 800, "S1"), turn(800, 1000, "S2"))).sentenceUtterances().single()
        assertEquals("S1" to false, plain.speakerId to plain.overlap)
        // 重叠超过 1 s（也超过 30%）：真实重叠，仍不给单一归属。
        assertEquals("UNKNOWN", sample(listOf(turn(0, 300, "S1"), turn(300, 1600, "S1", listOf("S2")), turn(1600, 2000, "S2")),
            end = 2000, times = listOf(100, 1700)).sentenceUtterances().single().speakerId)
        // 别人在末 token 之前已开口（末 token 落在别人轨道里）、开口前就有别人：仍不给。
        for (turns in listOf(
            listOf(turn(0, 600, "S1"), turn(600, 1000, "S2")),
            listOf(turn(0, 50, "S2"), turn(50, 800, "S1"), turn(800, 1000, "S2")),
        )) {
            assertEquals("UNKNOWN", sample(turns).sentenceUtterances().single().speakerId)
        }
    }

    @Test fun handoffTailFlickerKeepsOwnerWhileMidSentenceInterruptionStaysUnknown() {
        // 客户报告 12-23 安卓复现：9.8 s 单人句末尾出现 20 ms 重叠抖动 + 110 ms 本人单独回弹，
        // 应保留主说话人且照常发布 overlap=true 与次说话人。
        val flicker = sample(
            listOf(turn(0, 800, "S1"), turn(800, 820, "S1", listOf("S2")), turn(820, 930, "S1"), turn(930, 1000, "S2")),
            end = 1000, times = listOf(100, 700),
        ).sentenceUtterances().single()
        assertEquals("S1", flicker.speakerId)
        assertTrue(flicker.overlap)
        assertEquals(listOf("S2"), flicker.secondarySpeakerIds)
        // 重叠后本人继续单独说话 > 200 ms（真实中途插话）：仍给 UNKNOWN。
        val realInterruption = sample(
            listOf(turn(0, 300, "S1"), turn(300, 450, "S1", listOf("S2")), turn(450, 1000, "S1")),
            end = 1000, times = listOf(100, 700),
        ).sentenceUtterances().single()
        assertEquals("UNKNOWN", realInterruption.speakerId)
    }
}
