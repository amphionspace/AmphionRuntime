package com.amphion.police.person

import org.junit.Assert.assertEquals
import org.junit.Test

class LexiconMixedTermNormalizerTest {

    @Test
    fun canonicalizesMixedAlphanumericHotwordsAndPreservesPureChinese() {
        val normalizer = LexiconMixedTermNormalizer(
            listOf("吴昶", "谢旻", "骁龙8Gen2", "6G研发", "Android Auto", "华为 mate", "USB3.0", "辽B88849"),
        )
        assertEquals("信息已发送到骁龙8Gen2。", normalizer.normalize("信息已发送到骁龙八GEN 二。"))
        assertEquals("信息已发送到骁龙8Gen2。", normalizer.normalize("信息已发送到骁龙八G E N 二。"))
        assertEquals("信息已发送到骁龙8Gen2。", normalizer.normalize("信息已发送到骁龙8GEN 2。"))
        assertEquals("系统显示6G研发。", normalizer.normalize("系统显示六G 研发。"))
        assertEquals("系统显示6G研发。", normalizer.normalize("系统显示6G 研发。"))
        assertEquals("请打开Android Auto。", normalizer.normalize("请打开ANDROID AUTO。"))
        assertEquals("我的华为 mate。", normalizer.normalize("我的华为MATE。"))
        assertEquals("使用USB3.0接口。", normalizer.normalize("使用USB 3 . 0接口。"))
        assertEquals("使用USB3.0接口。", normalizer.normalize("使用U S B三点零接口。"))
        assertEquals("查询辽B88849车辆。", normalizer.normalize("查询辽B 88849车辆。"))
        // 绝不误改常规中文近音词或其它英文词前缀
        assertEquals("系统显示六级研发。", normalizer.normalize("系统显示六级研发。"))
        assertEquals("刚联系了五场。", normalizer.normalize("刚联系了五场。"))
    }

    @Test
    fun respectsAsciiWordBoundaries() {
        val normalizer = LexiconMixedTermNormalizer(listOf("GEN"))
        assertEquals("GENERAL info GEN", normalizer.normalize("GENERAL info gen"))
    }
}
