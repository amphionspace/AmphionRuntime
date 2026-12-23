const PLACEHOLDER: string = '__placeholder__';
const MAX_VARIANTS_PER_ENTRY: number = 4;
const SCORE_SUFFIX_REGEX: RegExp = /^(.*?)\s+(:[-+]?\d+(?:\.\d+)?)\s*$/;
const SPOKEN_DIGITS: string[] = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];

function expandDigits(digits: string): string[] {
  let literal = '';
  for (let i = 0; i < digits.length; i++) {
    if (digits.length >= 3 && i > 0) literal += ' ';
    literal += SPOKEN_DIGITS[digits.charCodeAt(i) - 48];
  }
  if (digits.length !== 2) {
    return [literal];
  }
  const tens = digits.charCodeAt(0) - 48;
  const ones = digits.charCodeAt(1) - 48;
  let valueReading = literal;
  if (tens === 1 && ones === 0) {
    valueReading = '十';
  } else if (tens === 1) {
    valueReading = `十${SPOKEN_DIGITS[ones]}`;
  } else if (tens > 1 && ones === 0) {
    valueReading = `${SPOKEN_DIGITS[tens]}十`;
  } else if (tens > 1) {
    valueReading = `${SPOKEN_DIGITS[tens]}十${SPOKEN_DIGITS[ones]}`;
  }
  return valueReading === literal ? [literal] : [valueReading, literal];
}

function splitTypedChunks(phrase: string): string[][] {
  let hasDigitOrNonAscii = false;
  for (let idx = 0; idx < phrase.length; idx++) {
    const code = phrase.charCodeAt(idx);
    if ((code >= 48 && code <= 57) || code >= 0x80) {
      hasDigitOrNonAscii = true;
      break;
    }
  }
  const chunks: string[][] = [];
  let i = 0;
  const n = phrase.length;
  while (i < n) {
    const cp = phrase.codePointAt(i) ?? phrase.charCodeAt(i);
    const charLen = cp > 0xFFFF ? 2 : 1;
    if (cp === 0x20 || cp === 0x09 || cp === 0x0A || cp === 0x0D) {
      i += charLen;
    } else if (cp >= 48 && cp <= 57) {
      let j = i + charLen;
      while (j < n) {
        const nextCode = phrase.charCodeAt(j);
        if (nextCode < 48 || nextCode > 57) break;
        j++;
      }
      chunks.push(expandDigits(phrase.substring(i, j)));
      i = j;
    } else if ((cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122)) {
      let j = i + charLen;
      while (j < n) {
        const nextCode = phrase.charCodeAt(j);
        if (!((nextCode >= 65 && nextCode <= 90) || (nextCode >= 97 && nextCode <= 122))) break;
        j++;
      }
      const upper = phrase.substring(i, j).toUpperCase();
      if (hasDigitOrNonAscii && upper.length >= 2 && upper.length <= 4) {
        chunks.push([upper, upper.split('').join(' ')]);
      } else {
        chunks.push([upper]);
      }
      i = j;
    } else if (cp === 39 || cp === 40 || cp === 41) {
      chunks.push([phrase.substring(i, i + charLen)]);
      i += charLen;
    } else if (cp === 46 && i > 0 && i + 1 < n &&
        phrase.charCodeAt(i - 1) >= 48 && phrase.charCodeAt(i - 1) <= 57 &&
        phrase.charCodeAt(i + 1) >= 48 && phrase.charCodeAt(i + 1) <= 57) {
      chunks.push(['点']);
      i += charLen;
    } else if (cp < 0x80) {
      // Unsupported ASCII punctuation acts as separator instead of emitting OOV token.
      i += charLen;
    } else {
      // Keep contiguous 3-byte BMP CJK characters together; isolate 2-byte / 4-byte codepoints.
      let seg = '';
      let j = i;
      while (j < n) {
        const nextCp = phrase.codePointAt(j) ?? phrase.charCodeAt(j);
        const nextLen = nextCp > 0xFFFF ? 2 : 1;
        if (nextCp < 0x80 || nextCp === 0x20 || nextCp === 0x09 || nextCp === 0x0A || nextCp === 0x0D) break;
        if (nextCp > 0xFFFF || nextCp < 0x0800) {
          if (seg.length > 0) break;
          seg += phrase.substring(j, j + nextLen);
          j += nextLen;
          break;
        }
        seg += phrase.substring(j, j + nextLen);
        j += nextLen;
      }
      if (seg.length > 0) chunks.push([seg]);
      i = j;
    }
  }
  return chunks;
}

function expandPhrase(phrase: string): string[] {
  const chunkOptions = splitTypedChunks(phrase);
  if (chunkOptions.length === 0) return [];
  let acc: string[] = [''];
  for (let i = 0; i < chunkOptions.length; i++) {
    const options = chunkOptions[i];
    const next: string[] = [];
    for (let a = 0; a < acc.length; a++) {
      for (let o = 0; o < options.length; o++) {
        if (next.length >= MAX_VARIANTS_PER_ENTRY) break;
        const prefix = acc[a];
        next.push(prefix.length === 0 ? options[o] : `${prefix} ${options[o]}`);
      }
      if (next.length >= MAX_VARIANTS_PER_ENTRY) break;
    }
    acc = next;
  }
  const unique: string[] = [];
  const seen = new Set<string>();
  for (let i = 0; i < acc.length; i++) {
    if (!seen.has(acc[i])) {
      seen.add(acc[i]);
      unique.push(acc[i]);
    }
  }
  return unique;
}

/**
 * Normalizes and expands ASR hotwords right before feeding sherpa-onnx `OnlineRecognizer`
 * so ZH-EN BBPE models (`tokens.txt` contains uppercase `A-Z` and CJK, no `0-9` or `a-z`)
 * handle mixed-case ASCII and alphanumeric terms without corrupting UTF-8 CJK boundaries.
 */
export function normalizeHotwordsForRecognizer(entries: string[], zhEnMode: boolean = true): string[] {
  if (!zhEnMode) {
    const plain: string[] = [];
    for (let i = 0; i < entries.length; i++) {
      const trimmed = entries[i].trim();
      if (trimmed.length > 0) plain.push(trimmed);
    }
    return plain;
  }
  const out: string[] = [];
  const seen = new Set<string>();
  for (let i = 0; i < entries.length; i++) {
    const trimmed = entries[i].trim();
    if (trimmed.length === 0) continue;
    const scoreMatch = SCORE_SUFFIX_REGEX.exec(trimmed);
    const phrase = (scoreMatch !== null ? scoreMatch[1] : trimmed).trim();
    const scoreSuffix = scoreMatch !== null ? ` ${scoreMatch[2]}` : '';
    if (phrase.length === 0) continue;
    if (phrase === PLACEHOLDER) {
      const entry = `${phrase}${scoreSuffix}`;
      if (!seen.has(entry)) {
        seen.add(entry);
        out.push(entry);
      }
      continue;
    }
    const expanded = expandPhrase(phrase);
    for (let j = 0; j < expanded.length; j++) {
      const entry = `${expanded[j]}${scoreSuffix}`;
      if (!seen.has(entry)) {
        seen.add(entry);
        out.push(entry);
      }
    }
  }
  return out;
}
