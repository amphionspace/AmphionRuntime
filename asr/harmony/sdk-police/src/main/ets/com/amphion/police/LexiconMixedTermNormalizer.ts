import { PoliceTextEdit, PoliceTextTrace } from './PoliceTextTrace';

const SPOKEN_DIGIT_OPTIONS: string[] = [
  '(?:0|零)',
  '(?:1|一|幺)',
  '(?:2|二|两)',
  '(?:3|三)',
  '(?:4|四)',
  '(?:5|五)',
  '(?:6|六)',
  '(?:7|七)',
  '(?:8|八)',
  '(?:9|九)',
];
const SPOKEN_DIGITS: string[] = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];

type TokenKind = 0 | 1 | 2 | 3;
const KIND_ALPHA: TokenKind = 0;
const KIND_DIGIT: TokenKind = 1;
const KIND_SPACE: TokenKind = 2;
const KIND_OTHER: TokenKind = 3;

interface Token {
  kind: TokenKind;
  text: string;
}

interface MixedTermRule {
  canonical: string;
  regex: RegExp;
  requireLeftBoundary: boolean;
  requireRightBoundary: boolean;
}

function isAsciiAlpha(code: number): boolean {
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function isAsciiDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

function isAsciiAlnumChar(ch: string): boolean {
  if (ch.length === 0) return false;
  const code = ch.charCodeAt(0);
  return isAsciiAlpha(code) || isAsciiDigit(code);
}

function containsAsciiAlnum(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (isAsciiAlpha(code) || isAsciiDigit(code)) return true;
  }
  return false;
}

function escapeRegexLiteral(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function digitRegex(digits: string): string {
  if (digits.length === 1) {
    return SPOKEN_DIGIT_OPTIONS[digits.charCodeAt(0) - 48];
  }
  let perDigit = '';
  for (let i = 0; i < digits.length; i++) {
    if (i > 0) perDigit += '\\s*';
    perDigit += SPOKEN_DIGIT_OPTIONS[digits.charCodeAt(i) - 48];
  }
  if (digits.length !== 2) {
    return `(?:${escapeRegexLiteral(digits)}|${perDigit})`;
  }
  const tens = digits.charCodeAt(0) - 48;
  const ones = digits.charCodeAt(1) - 48;
  let spokenValue: string | undefined = undefined;
  if (tens === 1 && ones === 0) {
    spokenValue = '十';
  } else if (tens === 1) {
    spokenValue = `十${SPOKEN_DIGITS[ones]}`;
  } else if (tens > 1 && ones === 0) {
    spokenValue = `${SPOKEN_DIGITS[tens]}十`;
  } else if (tens > 1) {
    spokenValue = `${SPOKEN_DIGITS[tens]}十${SPOKEN_DIGITS[ones]}`;
  }
  return spokenValue !== undefined
    ? `(?:${escapeRegexLiteral(digits)}|${spokenValue}|${perDigit})`
    : `(?:${escapeRegexLiteral(digits)}|${perDigit})`;
}

function tokenize(text: string): Token[] {
  const out: Token[] = [];
  let i = 0;
  const n = text.length;
  while (i < n) {
    const code = text.charCodeAt(i);
    if (code === 0x20 || code === 0x09 || code === 0x0A || code === 0x0D) {
      let j = i + 1;
      while (j < n) {
        const nc = text.charCodeAt(j);
        if (nc !== 0x20 && nc !== 0x09 && nc !== 0x0A && nc !== 0x0D) break;
        j++;
      }
      if (out.length > 0 && j < n) out.push({ kind: KIND_SPACE, text: ' ' });
      i = j;
    } else if (isAsciiAlpha(code)) {
      let j = i + 1;
      while (j < n && isAsciiAlpha(text.charCodeAt(j))) j++;
      out.push({ kind: KIND_ALPHA, text: text.substring(i, j) });
      i = j;
    } else if (isAsciiDigit(code)) {
      let j = i + 1;
      while (j < n && isAsciiDigit(text.charCodeAt(j))) j++;
      out.push({ kind: KIND_DIGIT, text: text.substring(i, j) });
      i = j;
    } else {
      const cp = text.codePointAt(i) ?? code;
      const charLen = cp > 0xFFFF ? 2 : 1;
      out.push({ kind: KIND_OTHER, text: text.substring(i, i + charLen) });
      i += charLen;
    }
  }
  return out;
}

function compileRule(canonical: string): MixedTermRule | undefined {
  const tokens = tokenize(canonical);
  if (tokens.length === 0) return undefined;
  let isMixedPhrase = false;
  for (let i = 0; i < tokens.length; i++) {
    if (tokens[i].kind === KIND_DIGIT || tokens[i].kind === KIND_OTHER) {
      isMixedPhrase = true;
      break;
    }
  }
  let pattern = '';
  let prevKind: TokenKind | undefined = undefined;
  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i];
    if (tok.kind === KIND_SPACE) {
      const prev = i > 0 ? tokens[i - 1].kind : undefined;
      const next = i + 1 < tokens.length ? tokens[i + 1].kind : undefined;
      pattern += (prev === KIND_ALPHA && next === KIND_ALPHA) ? '\\s+' : '\\s*';
      prevKind = KIND_SPACE;
      continue;
    }
    if (prevKind !== undefined && prevKind !== KIND_SPACE) {
      pattern += '\\s*';
    }
    if (tok.kind === KIND_ALPHA) {
      const allowInnerSpace = isMixedPhrase && tok.text.length >= 2 && tok.text.length <= 4;
      for (let k = 0; k < tok.text.length; k++) {
        if (allowInnerSpace && k > 0) pattern += '\\s*';
        const ch = tok.text[k];
        pattern += `[${ch.toUpperCase()}${ch.toLowerCase()}]`;
      }
    } else if (tok.kind === KIND_DIGIT) {
      pattern += digitRegex(tok.text);
    } else {
      const isDecimalDot = tok.text === '.' &&
        i > 0 && tokens[i - 1].kind === KIND_DIGIT &&
        i + 1 < tokens.length && tokens[i + 1].kind === KIND_DIGIT;
      pattern += isDecimalDot ? '(?:\\.|点)' : escapeRegexLiteral(tok.text);
    }
    prevKind = tok.kind;
  }
  return {
    canonical: canonical,
    regex: new RegExp(pattern, 'g'),
    requireLeftBoundary: isAsciiAlnumChar(canonical[0]),
    requireRightBoundary: isAsciiAlnumChar(canonical[canonical.length - 1]),
  };
}

/**
 * Restores exact caller casing and compact formatting for mixed alphanumeric/English
 * hotwords configured via `sysGeneralLexicon` (e.g. `骁龙八GEN 二` / `骁龙8GEN 2` -> `骁龙8Gen2`,
 * `六G 研发` / `6G 研发` -> `6G研发`, `ANDROID AUTO` -> `Android Auto`).
 */
export class LexiconMixedTermNormalizer {
  private rules: MixedTermRule[] = [];

  constructor(customHotwords: string[]) {
    const seen = new Set<string>();
    const filtered: string[] = [];
    for (let i = 0; i < customHotwords.length; i++) {
      const item = customHotwords[i].trim();
      if (item.length < 2 || !containsAsciiAlnum(item) || seen.has(item)) continue;
      seen.add(item);
      filtered.push(item);
    }
    filtered.sort((a: string, b: string): number => b.length - a.length);
    for (let i = 0; i < filtered.length; i++) {
      const rule = compileRule(filtered[i]);
      if (rule !== undefined) this.rules.push(rule);
    }
  }

  normalize(text: string, trace?: PoliceTextTrace): string {
    if (text.length === 0 || this.rules.length === 0) return text;
    let current = text;
    for (let r = 0; r < this.rules.length; r++) {
      const rule = this.rules[r];
      rule.regex.lastIndex = 0;
      const edits: PoliceTextEdit[] = [];
      let rebuilt = '';
      let cursor = 0;
      let match = rule.regex.exec(current);
      while (match !== null) {
        const matched = match[0];
        const start = match.index;
        const end = start + matched.length;
        if (matched.length === 0) {
          rule.regex.lastIndex = start + 1;
          match = rule.regex.exec(current);
          continue;
        }
        const leftOk = !rule.requireLeftBoundary || start === 0 || !isAsciiAlnumChar(current[start - 1]);
        const rightOk = !rule.requireRightBoundary || end === current.length || !isAsciiAlnumChar(current[end]);
        if (leftOk && rightOk && start >= cursor) {
          rebuilt += current.substring(cursor, start) + rule.canonical;
          if (matched !== rule.canonical) {
            edits.push(new PoliceTextEdit(start, end, rule.canonical));
          }
          cursor = end;
        }
        match = rule.regex.exec(current);
      }
      if (cursor > 0) {
        const updated = rebuilt + current.substring(cursor);
        if (trace !== undefined && updated !== current) {
          trace.step(current, updated, edits);
        }
        current = updated;
      }
    }
    return current;
  }
}
