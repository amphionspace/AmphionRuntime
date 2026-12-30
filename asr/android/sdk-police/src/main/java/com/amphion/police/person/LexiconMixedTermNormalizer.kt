package com.amphion.police.person

/**
 * Restores exact caller casing and compact formatting for mixed alphanumeric/English
 * hotwords configured via `sysGeneralLexicon` (e.g. `骁龙八GEN 二` / `骁龙8GEN 2` → `骁龙8Gen2`,
 * `六G 研发` / `6G 研发` → `6G研发`, `ANDROID AUTO` → `Android Auto`).
 *
 * Pure-Chinese entries are ignored here so everyday Chinese vocabulary is never rewritten.
 */
internal class LexiconMixedTermNormalizer(customHotwords: List<String>) {

    private data class Rule(
        val canonical: String,
        val regex: Regex,
        val requireLeftBoundary: Boolean,
        val requireRightBoundary: Boolean,
    )

    private val rules: List<Rule> = customHotwords
        .asSequence()
        .map { it.trim() }
        .filter { it.length >= 2 && it.any(::isAsciiAlnum) }
        .distinct()
        .sortedByDescending { it.length }
        .mapNotNull(::compileRule)
        .toList()

    fun normalize(text: String): String {
        if (text.isEmpty() || rules.isEmpty()) return text
        var current = text
        for (rule in rules) {
            val sb = StringBuilder(current.length)
            var cursor = 0
            for (match in rule.regex.findAll(current)) {
                val start = match.range.first
                val end = match.range.last + 1
                val leftOk = !rule.requireLeftBoundary || start == 0 || !isAsciiAlnum(current[start - 1])
                val rightOk = !rule.requireRightBoundary || end == current.length || !isAsciiAlnum(current[end])
                if (!leftOk || !rightOk) continue
                if (start < cursor) continue
                sb.append(current, cursor, start)
                sb.append(rule.canonical)
                cursor = end
            }
            if (cursor > 0) {
                sb.append(current, cursor, current.length)
                current = sb.toString()
            }
        }
        return current
    }

    private companion object {
        private val SPOKEN_DIGIT_OPTIONS = arrayOf(
            "(?:0|零)",
            "(?:1|一|幺)",
            "(?:2|二|两)",
            "(?:3|三)",
            "(?:4|四)",
            "(?:5|五)",
            "(?:6|六)",
            "(?:7|七)",
            "(?:8|八)",
            "(?:9|九)",
        )
        private val SPOKEN_DIGITS = charArrayOf('零', '一', '二', '三', '四', '五', '六', '七', '八', '九')

        private enum class TokenKind { ALPHA, DIGIT, SPACE, OTHER }
        private data class Token(val kind: TokenKind, val text: String)

        private fun isAsciiAlpha(c: Char): Boolean = c in 'A'..'Z' || c in 'a'..'z'
        private fun isAsciiDigit(c: Char): Boolean = c in '0'..'9'
        private fun isAsciiAlnum(c: Char): Boolean = isAsciiAlpha(c) || isAsciiDigit(c)

        private fun compileRule(canonical: String): Rule? {
            val tokens = tokenize(canonical)
            if (tokens.isEmpty()) return null
            val isMixedPhrase = tokens.any { it.kind == TokenKind.DIGIT || it.kind == TokenKind.OTHER }
            val pattern = StringBuilder()
            var prevKind: TokenKind? = null
            for (idx in tokens.indices) {
                val tok = tokens[idx]
                if (tok.kind == TokenKind.SPACE) {
                    val prev = tokens.getOrNull(idx - 1)?.kind
                    val next = tokens.getOrNull(idx + 1)?.kind
                    pattern.append(if (prev == TokenKind.ALPHA && next == TokenKind.ALPHA) """\s+""" else """\s*""")
                    prevKind = TokenKind.SPACE
                    continue
                }
                if (prevKind != null && prevKind != TokenKind.SPACE) {
                    pattern.append("""\s*""")
                }
                when (tok.kind) {
                    TokenKind.ALPHA -> {
                        val allowInnerSpace = isMixedPhrase && tok.text.length in 2..4
                        for ((k, c) in tok.text.withIndex()) {
                            if (allowInnerSpace && k > 0) pattern.append("""\s*""")
                            pattern.append('[').append(c.uppercaseChar()).append(c.lowercaseChar()).append(']')
                        }
                    }
                    TokenKind.DIGIT -> pattern.append(digitRegex(tok.text))
                    TokenKind.OTHER -> {
                        val isDecimalDot = tok.text == "." &&
                            tokens.getOrNull(idx - 1)?.kind == TokenKind.DIGIT &&
                            tokens.getOrNull(idx + 1)?.kind == TokenKind.DIGIT
                        pattern.append(if (isDecimalDot) "(?:\\.|点)" else Regex.escape(tok.text))
                    }
                    TokenKind.SPACE -> Unit
                }
                prevKind = tok.kind
            }
            return Rule(
                canonical = canonical,
                regex = Regex(pattern.toString()),
                requireLeftBoundary = isAsciiAlnum(canonical.first()),
                requireRightBoundary = isAsciiAlnum(canonical.last()),
            )
        }

        private fun tokenize(text: String): List<Token> {
            val out = ArrayList<Token>()
            var i = 0
            while (i < text.length) {
                val c = text[i]
                when {
                    c.isWhitespace() -> {
                        var j = i + 1
                        while (j < text.length && text[j].isWhitespace()) j++
                        if (out.isNotEmpty() && j < text.length) out += Token(TokenKind.SPACE, " ")
                        i = j
                    }
                    isAsciiAlpha(c) -> {
                        var j = i + 1
                        while (j < text.length && isAsciiAlpha(text[j])) j++
                        out += Token(TokenKind.ALPHA, text.substring(i, j))
                        i = j
                    }
                    isAsciiDigit(c) -> {
                        var j = i + 1
                        while (j < text.length && isAsciiDigit(text[j])) j++
                        out += Token(TokenKind.DIGIT, text.substring(i, j))
                        i = j
                    }
                    else -> {
                        val cp = text.codePointAt(i)
                        val len = Character.charCount(cp)
                        out += Token(TokenKind.OTHER, text.substring(i, i + len))
                        i += len
                    }
                }
            }
            return out
        }

        private fun digitRegex(digits: String): String {
            if (digits.length == 1) {
                return SPOKEN_DIGIT_OPTIONS[digits[0] - '0']
            }
            val perDigit = StringBuilder()
            for (c in digits) {
                if (perDigit.isNotEmpty()) perDigit.append("""\s*""")
                perDigit.append(SPOKEN_DIGIT_OPTIONS[c - '0'])
            }
            if (digits.length != 2) {
                return "(?:${Regex.escape(digits)}|$perDigit)"
            }
            val tens = digits[0] - '0'
            val ones = digits[1] - '0'
            val spokenValue = when {
                tens == 0 -> null
                tens == 1 && ones == 0 -> "十"
                tens == 1 -> "十${SPOKEN_DIGITS[ones]}"
                ones == 0 -> "${SPOKEN_DIGITS[tens]}十"
                else -> "${SPOKEN_DIGITS[tens]}十${SPOKEN_DIGITS[ones]}"
            }
            return if (spokenValue != null) {
                "(?:${Regex.escape(digits)}|$spokenValue|$perDigit)"
            } else {
                "(?:${Regex.escape(digits)}|$perDigit)"
            }
        }
    }
}
