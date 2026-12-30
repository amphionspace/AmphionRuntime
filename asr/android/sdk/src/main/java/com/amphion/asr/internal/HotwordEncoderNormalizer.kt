package com.amphion.asr.internal

import com.amphion.asr.AsrLanguage

/**
 * Normalizes and expands ASR hotwords right before feeding sherpa-onnx `OnlineRecognizer`
 * so ZH-EN BBPE models (`tokens.txt` contains uppercase `A-Z` and CJK, no `0-9` or `a-z`)
 * handle mixed-case ASCII and alphanumeric terms without corrupting UTF-8 CJK boundaries.
 */
internal object HotwordEncoderNormalizer {

    private const val PLACEHOLDER = "__placeholder__"
    private const val MAX_VARIANTS_PER_ENTRY = 4

    private val SCORE_SUFFIX_REGEX = Regex("""^(.*?)\s+(:[-+]?\d+(?:\.\d+)?)\s*$""")
    private val SPOKEN_DIGITS = charArrayOf('零', '一', '二', '三', '四', '五', '六', '七', '八', '九')

    fun normalizeJoined(entries: List<String>, language: AsrLanguage): String =
        normalize(entries, language).joinToString("\n")

    fun normalize(entries: List<String>, language: AsrLanguage): List<String> {
        if (language != AsrLanguage.ZH_EN) {
            return entries.map { it.trim() }.filter { it.isNotEmpty() }
        }
        val out = ArrayList<String>(entries.size)
        val seen = LinkedHashSet<String>()
        for (raw in entries) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) continue
            val scoreMatch = SCORE_SUFFIX_REGEX.matchEntire(trimmed)
            val phrase = (scoreMatch?.groupValues?.get(1) ?: trimmed).trim()
            val scoreSuffix = scoreMatch?.groupValues?.get(2)?.let { " $it" } ?: ""
            if (phrase.isEmpty()) continue
            if (phrase == PLACEHOLDER) {
                val entry = "$phrase$scoreSuffix"
                if (seen.add(entry)) out += entry
                continue
            }
            for (expanded in expandPhrase(phrase)) {
                val entry = "$expanded$scoreSuffix"
                if (seen.add(entry)) out += entry
            }
        }
        return out
    }

    private fun expandPhrase(phrase: String): List<String> {
        val chunkOptions = splitTypedChunks(phrase)
        if (chunkOptions.isEmpty()) return emptyList()
        var acc = listOf(StringBuilder())
        for (options in chunkOptions) {
            val next = ArrayList<StringBuilder>(acc.size * options.size)
            for (prefix in acc) {
                for (opt in options) {
                    if (next.size >= MAX_VARIANTS_PER_ENTRY) break
                    val sb = StringBuilder(prefix)
                    if (sb.isNotEmpty()) sb.append(' ')
                    sb.append(opt)
                    next += sb
                }
                if (next.size >= MAX_VARIANTS_PER_ENTRY) break
            }
            acc = next
        }
        return acc.map { it.toString() }.distinct()
    }

    private fun splitTypedChunks(phrase: String): List<List<String>> {
        val hasDigitOrNonAscii = phrase.any { it in '0'..'9' || it.code >= 0x80 }
        val chunks = ArrayList<List<String>>()
        var i = 0
        val n = phrase.length
        while (i < n) {
            val cp = phrase.codePointAt(i)
            val charLen = Character.charCount(cp)
            when {
                Character.isWhitespace(cp) -> {
                    i += charLen
                }
                cp in '0'.code..'9'.code -> {
                    var j = i + charLen
                    while (j < n && phrase[j] in '0'..'9') j++
                    chunks += expandDigits(phrase.substring(i, j))
                    i = j
                }
                cp in 'A'.code..'Z'.code || cp in 'a'.code..'z'.code -> {
                    val sb = StringBuilder()
                    var j = i
                    while (j < n) {
                        val c = phrase[j]
                        if (c in 'A'..'Z' || c in 'a'..'z') {
                            sb.append(c.uppercaseChar())
                            j++
                        } else {
                            break
                        }
                    }
                    val upper = sb.toString()
                    chunks += if (hasDigitOrNonAscii && upper.length in 2..4) {
                        listOf(upper, upper.toCharArray().joinToString(" "))
                    } else {
                        listOf(upper)
                    }
                    i = j
                }
                cp == '\''.code || cp == '('.code || cp == ')'.code -> {
                    chunks += listOf(phrase.substring(i, i + charLen))
                    i += charLen
                }
                cp == '.'.code && i > 0 && i + 1 < n && phrase[i - 1] in '0'..'9' && phrase[i + 1] in '0'..'9' -> {
                    chunks += listOf("点")
                    i += charLen
                }
                cp < 0x80 -> {
                    // Unsupported ASCII punctuation (e.g. '-', '_', '/', '.') acts as separator.
                    i += charLen
                }
                else -> {
                    // Keep contiguous 3-byte BMP CJK characters together; isolate 4-byte codepoints
                    // so sherpa-onnx's byte-length % 3 BBPE splitter never splits a UTF-8 glyph.
                    val sb = StringBuilder()
                    var j = i
                    while (j < n) {
                        val nextCp = phrase.codePointAt(j)
                        val nextLen = Character.charCount(nextCp)
                        if (nextCp < 0x80 || Character.isWhitespace(nextCp)) break
                        if (nextCp > 0xFFFF) {
                            if (sb.isNotEmpty()) break
                            sb.appendCodePoint(nextCp)
                            j += nextLen
                            break
                        }
                        if (nextCp < 0x0800) {
                            // 2-byte UTF-8 character: isolate safely as its own chunk.
                            if (sb.isNotEmpty()) break
                            sb.appendCodePoint(nextCp)
                            j += nextLen
                            break
                        }
                        sb.appendCodePoint(nextCp)
                        j += nextLen
                    }
                    if (sb.isNotEmpty()) chunks += listOf(sb.toString())
                    i = j
                }
            }
        }
        return chunks
    }

    private fun expandDigits(digits: String): List<String> {
        val digitByDigit = StringBuilder(digits.length * 2)
        for ((idx, c) in digits.withIndex()) {
            if (digits.length >= 3 && idx > 0) digitByDigit.append(' ')
            digitByDigit.append(SPOKEN_DIGITS[c - '0'])
        }
        val literal = digitByDigit.toString()
        if (digits.length != 2) {
            return listOf(literal)
        }
        val tens = digits[0] - '0'
        val ones = digits[1] - '0'
        val valueReading = when {
            tens == 0 -> literal
            tens == 1 && ones == 0 -> "十"
            tens == 1 -> "十${SPOKEN_DIGITS[ones]}"
            ones == 0 -> "${SPOKEN_DIGITS[tens]}十"
            else -> "${SPOKEN_DIGITS[tens]}十${SPOKEN_DIGITS[ones]}"
        }
        return if (valueReading == literal) listOf(literal) else listOf(valueReading, literal)
    }
}
