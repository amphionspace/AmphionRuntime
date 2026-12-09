package com.amphion.police.person

import org.junit.Assert.assertEquals
import org.junit.Test

class PersonNameMatcherTest {
    @Test
    fun replacesSamePinyinWindowThatOverlapsPersonEntity() {
        val matcher = PersonNameMatcher(
            mapOf(
                "文" to "wen2", "赋" to "fu4", "富" to "fu4",
                "成" to "cheng2", "城" to "cheng2",
                "余" to "yu2", "祁" to "qi2", "其" to "qi2", "根" to "gen1",
            ),
            listOf("文赋成", "余祁根"),
        )
        assertEquals("往往给文赋成发一条信息", matcher.normalize("往往给文富城发一条信息", listOf(PersonSpan(3, 6))))
        assertEquals("给文赋成发短信。", matcher.normalize("给文富成发短信。", listOf(PersonSpan(1, 4))))
        assertEquals("该文赋成发短信。", matcher.normalize("该文富城发短信。", emptyList()))
        assertEquals("给余祁根发一条信息", matcher.normalize("给余其根发一条信息", listOf(PersonSpan(1, 2))))
    }

    @Test
    fun twoCharacterFallbackRequiresPersonAndAmbiguousSignatureIsIgnored() {
        val pinyin = mapOf(
            "文" to "wen2", "赋" to "fu4", "富" to "fu4",
            "成" to "cheng2", "城" to "cheng2",
        )
        assertEquals(
            "文富很好",
            PersonNameMatcher(pinyin, listOf("文赋")).normalize("文富很好", emptyList()),
        )
        assertEquals(
            "给文富城发信息",
            PersonNameMatcher(pinyin, listOf("文赋成", "文富城"))
                .normalize("给文富城发信息", listOf(PersonSpan(1, 4))),
        )
    }

    @Test
    fun ignoresNamesLongerThanThreeCharacters() {
        val matcher = PersonNameMatcher(
            mapOf(
                "三" to "san1", "科" to "ke1", "颗" to "ke1",
                "真" to "zhen1", "澄" to "cheng2", "诚" to "cheng2",
            ),
            listOf("三科真澄"),
        )
        assertEquals("请联系三颗真诚", matcher.normalize("请联系三颗真诚", listOf(PersonSpan(3, 7))))
    }

    @Test
    fun fuzzyChannelRewritesExactPersonSpanAndMatchesHarmony() {
        val pinyin = mapOf(
            "倪" to "ni2", "李" to "li3", "凯" to "kai3", "军" to "jun1",
            "在" to "zai4", "办" to "ban4", "公" to "gong1", "室" to "shi4",
        )
        val only = PersonNameMatcher(pinyin, listOf("倪凯"))
        assertEquals("倪凯", only.normalize("李凯", listOf(PersonSpan(0, 2))))
        assertEquals("倪凯在办公室", only.normalize("李凯在办公室", listOf(PersonSpan(0, 2))))
        assertEquals("李凯", only.normalize("李凯", emptyList()))
        assertEquals("倪凯", only.normalize("倪凯", listOf(PersonSpan(0, 2))))

        val both = PersonNameMatcher(pinyin, listOf("倪凯", "李凯"))
        assertEquals("李凯", both.normalize("李凯", listOf(PersonSpan(0, 2))))

        val three = PersonNameMatcher(pinyin, listOf("倪凯军"))
        assertEquals("李凯军", three.normalize("李凯军", emptyList()))
        assertEquals("倪凯军", three.normalize("李凯军", listOf(PersonSpan(0, 3))))
    }

    @Test
    fun fuzzyChannelDoesNotSliceAcrossPersonBoundaryOrConfiguredName() {
        val pinyin = mapOf(
            "再" to "zai4", "次" to "ci4", "别" to "bie2", "为" to "wei2",
            "难" to "nan2", "李" to "li3", "楠" to "nan2", "了" to "le5",
            "蓝" to "lan2", "妮" to "ni1", "明" to "ming2",
        )
        val matcher = PersonNameMatcher(pinyin, listOf("李楠", "蓝妮"))
        // 回归 #99：LAC 标出 [5, 7)「李楠」，滑窗 [4, 6)「难李」不得靠部分重叠切坏成「蓝妮楠」。
        assertEquals(
            "再次别为难李楠了",
            matcher.normalize("再次别为难李楠了", listOf(PersonSpan(5, 7))),
        )
        // 即使被部分重叠的 PER 区间本身不是配置人名，模糊通道也必须完整对齐区间才允许改写。
        assertEquals(
            "再次别为难李明了",
            matcher.normalize("再次别为难李明了", listOf(PersonSpan(5, 7))),
        )
    }
}
