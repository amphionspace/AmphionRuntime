package com.amphion.asr.internal

import com.amphion.asr.AsrLanguage
import org.junit.Assert.assertEquals
import org.junit.Test

class HotwordEncoderNormalizerTest {

    @Test
    fun expandsMixedAlphanumericAndPreservesPerWordScore() {
        val normalized = HotwordEncoderNormalizer.normalize(
            entries = listOf(
                "骁龙8Gen2 :3.0",
                "6G研发 :3.0",
                "e警保",
                "辽B",
                "Android Auto :3.0",
                "华为 mate :3.0",
                "吴昶 :3.0",
                "__placeholder__",
            ),
            language = AsrLanguage.ZH_EN,
        )
        assertEquals(
            listOf(
                "骁龙 八 GEN 二 :3.0",
                "骁龙 八 G E N 二 :3.0",
                "六 G 研发 :3.0",
                "E 警保",
                "辽 B",
                "ANDROID AUTO :3.0",
                "华为 MATE :3.0",
                "华为 M A T E :3.0",
                "吴昶 :3.0",
                "__placeholder__",
            ),
            normalized,
        )
    }

    @Test
    fun expandsTwoDigitNumbersWithBoundedVariantsAndDeduplicates() {
        val normalized = HotwordEncoderNormalizer.normalize(
            entries = listOf("iPhone16 :3.0", "110", "USB3.0 :3.0", "辽B88849 :3.0", "6G研发 :3.0", "6G研发 :3.0"),
            language = AsrLanguage.ZH_EN,
        )
        assertEquals(
            listOf(
                "IPHONE 十六 :3.0",
                "IPHONE 一六 :3.0",
                "一 一 零",
                "USB 三 点 零 :3.0",
                "U S B 三 点 零 :3.0",
                "辽 B 八 八 八 四 九 :3.0",
                "六 G 研发 :3.0",
            ),
            normalized,
        )
    }

    @Test
    fun leavesYueEnUnchanged() {
        val normalized = HotwordEncoderNormalizer.normalize(
            entries = listOf("骁龙8Gen2 :3.0", "6G研发"),
            language = AsrLanguage.YUE_EN,
        )
        assertEquals(listOf("骁龙8Gen2 :3.0", "6G研发"), normalized)
    }
}
