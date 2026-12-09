package com.amphion.police.person

internal data class PersonSpan(val start: Int, val end: Int)
private data class NameCandidate(val value: String, val signature: String)
private data class Replacement(val start: Int, val end: Int, val value: String)

/**
 * Replaces an ASR homophone when the candidate window overlaps a LAC PER span.
 * Three-character names also get an exact-pinyin fallback.
 *
 * When exact tone-aware pinyin does not match, a bounded fuzzy channel fires
 * (tone-stripped + n/l initial normalization) ONLY when the candidate window
 * exactly matches a LAC PER span and resolves to a unique configured name.
 */
internal class PersonNameMatcher(
    private val pinyin: Map<String, String>,
    names: List<String>,
) {
    private val candidates: List<NameCandidate>
    private val fuzzyCandidates: List<NameCandidate>
    private val configured: Set<String>

    init {
        val bySignature = linkedMapOf<String, MutableList<String>>()
        val byFuzzySignature = linkedMapOf<String, MutableList<String>>()
        val configuredSet = linkedSetOf<String>()
        names.map(String::trim).filter { it.length in 2..3 }.distinct().forEach { name ->
            val signature = signatureOf(name) ?: return@forEach
            configuredSet += name
            bySignature.getOrPut(signature) { mutableListOf() } += name
            fuzzySignatureOf(name)?.let { fuzzy ->
                byFuzzySignature.getOrPut(fuzzy) { mutableListOf() } += name
            }
        }
        configured = configuredSet
        candidates = bySignature.mapNotNull { (signature, values) ->
            values.singleOrNull()?.let { NameCandidate(it, signature) }
        }.sortedByDescending { it.value.length }
        fuzzyCandidates = byFuzzySignature.mapNotNull { (signature, values) ->
            values.singleOrNull()?.let { NameCandidate(it, signature) }
        }.sortedByDescending { it.value.length }
    }

    fun normalize(text: String, personSpans: List<PersonSpan>): String {
        if (text.isEmpty() || (candidates.isEmpty() && fuzzyCandidates.isEmpty())) return text
        val protectedSpans = personSpans.filter { span ->
            span.start >= 0 && span.end <= text.length && span.start < span.end &&
                text.substring(span.start, span.end) in configured
        }
        val replacements = mutableListOf<Replacement>()
        for (target in candidates) {
            val width = target.value.length
            if (width > text.length) continue
            for (start in 0..text.length - width) {
                val end = start + width
                val overlapsPerson = personSpans.any { start < it.end && end > it.start }
                if (!overlapsPerson && width < 3) continue
                val source = text.substring(start, end)
                if (source == target.value || signatureOf(source) != target.signature) continue
                if (protectedSpans.any { start < it.end && end > it.start }) continue
                if (replacements.any { start < it.end && end > it.start }) continue
                replacements += Replacement(start, end, target.value)
            }
        }
        // 精确通道未命中时，走与鸿蒙对齐的有界模糊通道：去声调 + 声母 n↔l 归一。
        // 必须完整对齐 LAC 人名区间，禁止靠部分重叠跨词切片，且不碰已正确识别的配置人名。
        for (target in fuzzyCandidates) {
            val width = target.value.length
            if (width > text.length) continue
            for (start in 0..text.length - width) {
                val end = start + width
                if (personSpans.none { it.start == start && it.end == end }) continue
                val source = text.substring(start, end)
                if (source == target.value || source in configured) continue
                if (protectedSpans.any { start < it.end && end > it.start }) continue
                if (fuzzySignatureOf(source) != target.signature) continue
                if (replacements.any { start < it.end && end > it.start }) continue
                replacements += Replacement(start, end, target.value)
            }
        }
        var output = text
        replacements.sortedByDescending { it.start }.forEach {
            output = output.substring(0, it.start) + it.value + output.substring(it.end)
        }
        return output
    }

    private fun signatureOf(text: String): String? {
        val syllables = text.map { character -> pinyin[character.toString()] ?: return null }
        return syllables.joinToString("|")
    }

    private fun fuzzySignatureOf(text: String): String? {
        val syllables = text.map { character ->
            val raw = pinyin[character.toString()] ?: return null
            if (raw.isEmpty()) return null
            fuzzySyllable(raw)
        }
        return syllables.joinToString("|")
    }

    private companion object {
        val INITIAL_CONFUSIONS: List<List<Char>> = listOf(listOf('n', 'l'))

        fun fuzzySyllable(value: String): String {
            var syllable = value
            if (syllable.isNotEmpty() && syllable.last() in '0'..'9') {
                syllable = syllable.substring(0, syllable.length - 1)
            }
            if (syllable.isEmpty()) return syllable
            val initial = syllable[0]
            for (group in INITIAL_CONFUSIONS) {
                if (initial in group) return group[0] + syllable.substring(1)
            }
            return syllable
        }
    }
}
