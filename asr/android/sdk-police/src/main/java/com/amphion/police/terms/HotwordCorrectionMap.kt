package com.amphion.police.terms

/**
 * 集成方显式配置的纠错词对：把一个实测会被识错的写法整句替换成正确术语。
 *
 * 为什么需要它：热词偏置只在模型本来就接近正确时才有效。40 条真人 PTT 实测里，真正需要
 * 热词发挥作用的 15 个实例只救回 2 个；失败的多是声学相近但并不同音的混淆（拘传→渔船
 * ju1chuan2 对 yu2chuan2、缉枪→一瞧、情指中心→云指中心），既不能靠拼音同音层纠正，
 * 也不能靠放宽模糊匹配——那会把真说出原词的句子一起改坏。
 *
 * 因此这里只做一件最保守的事：**整句（去掉标点与空白后）正好等于被识错的写法时**才替换。
 * PTT 指令场景的 final 通常就是术语本身（「渔船。」），替换是安全的；而「那条渔船停在码头」
 * 这类句子不满足整句相等，不会被动到。
 *
 * 另一道闸门是正确写法必须同时出现在调用方的 `sysGeneralLexicon` 里：集成方要同时配热词
 * 和词对，才会生效，避免单边配置造成意外改写。
 */
internal class HotwordCorrectionMap private constructor(
    private val pairs: Map<String, String>,
) {

    fun isEmpty(): Boolean = pairs.isEmpty()

    /** 整句相等才替换；返回原文表示未命中。标点与空白原样保留。 */
    fun apply(text: String): String {
        if (pairs.isEmpty() || text.isEmpty()) return text
        val core = StringBuilder()
        var start = -1
        var end = -1
        text.forEachIndexed { index, ch ->
            if (isContentChar(ch)) {
                core.append(ch)
                if (start < 0) start = index
                end = index + 1
            }
        }
        if (start < 0) return text
        val replacement = pairs[core.toString()] ?: return text
        return text.substring(0, start) + replacement + text.substring(end)
    }

    private fun isContentChar(ch: Char): Boolean =
        ch.isLetterOrDigit() || ch.code in 0x4E00..0x9FFF

    companion object {
        /** 分隔符允许 `=>`、`->` 与全角箭头；两侧为空、自我映射或目标不在热词里的条目一律丢弃。 */
        fun of(rawPairs: List<String>, hotwords: Collection<String>): HotwordCorrectionMap {
            val allowed = hotwords.asSequence().map { it.trim() }.filter { it.isNotEmpty() }.toHashSet()
            val map = LinkedHashMap<String, String>()
            for (raw in rawPairs) {
                val line = raw.trim()
                if (line.isEmpty()) continue
                val separator = SEPARATORS.firstOrNull { line.contains(it) } ?: continue
                val index = line.indexOf(separator)
                val wrong = line.substring(0, index).trim()
                val right = line.substring(index + separator.length).trim()
                if (wrong.isEmpty() || right.isEmpty() || wrong == right) continue
                if (right !in allowed) continue
                map.putIfAbsent(wrong, right)
            }
            return HotwordCorrectionMap(map)
        }

        private val SEPARATORS = listOf("=>", "->", "＝＞", "→")
    }
}
