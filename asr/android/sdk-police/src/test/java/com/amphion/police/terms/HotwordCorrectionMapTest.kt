package com.amphion.police.terms

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class HotwordCorrectionMapTest {

    private fun map(pairs: List<String>, hotwords: List<String> = listOf("拘传", "情指中心")) =
        HotwordCorrectionMap.of(pairs, hotwords)

    @Test
    fun replacesWholeUtteranceAndKeepsPunctuation() {
        val m = map(listOf("渔船=>拘传"))
        assertEquals("拘传。", m.apply("渔船。"))
        assertEquals("拘传", m.apply("渔船"))
        assertEquals(" 拘传 ！", m.apply(" 渔船 ！"))
    }

    @Test
    fun leavesSentencesThatMerelyContainTheWrongForm() {
        val m = map(listOf("渔船=>拘传"))
        assertEquals("那条渔船停在码头。", m.apply("那条渔船停在码头。"))
        assertEquals("渔船出海了", m.apply("渔船出海了"))
    }

    @Test
    fun requiresTargetToBeAConfiguredHotword() {
        val m = HotwordCorrectionMap.of(listOf("渔船=>拘传"), listOf("缉枪"))
        assertTrue(m.isEmpty())
        assertEquals("渔船。", m.apply("渔船。"))
    }

    @Test
    fun acceptsAlternativeSeparatorsAndDropsBadEntries() {
        val m = map(listOf("云指中心->情指中心", "=>拘传", "拘传=>拘传", "", "一瞧=>缉枪"))
        assertEquals("情指中心。", m.apply("云指中心。"))
        assertEquals("一瞧。", m.apply("一瞧。"))
    }

    @Test
    fun firstPairWinsForTheSameWrongForm() {
        val m = map(listOf("云指中心=>情指中心", "云指中心=>拘传"))
        assertEquals("情指中心", m.apply("云指中心"))
    }

    @Test
    fun emptyConfigurationIsANoOp() {
        val m = map(emptyList())
        assertTrue(m.isEmpty())
        assertEquals("渔船。", m.apply("渔船。"))
    }
}
