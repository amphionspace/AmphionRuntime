const TONE_MARKED_PINYIN_TAIL =
  /^([\u4e00-\u9fff]+)\s+([^\u4e00-\u9fff]*[āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜĀÁǍÀĒÉĚÈĪÍǏÌŌÓǑÒŪÚǓÙǕǗǙǛ][^\u4e00-\u9fff]*)$/;

/**
 * 清洗单条调用方热词（sysGeneralLexicon）：
 * 1. 剥离制表符（\t）及之后的附属列（如客户词表中的拼音列 `倪凯\tní kāi`）；
 * 2. 若纯中文词后以空格跟着带声调符号的拼音列（`倪凯 ní kāi`），保留首列中文词；
 * 3. 保留英文/中英混合热词中的空格（如 `Android Auto`、`警务 5G`）。
 */
export function sanitizeLexiconEntry(raw: string): string {
  const tabIndex = raw.indexOf('\t');
  const firstColumn = (tabIndex >= 0 ? raw.substring(0, tabIndex) : raw).trim();
  if (firstColumn.length === 0) return '';
  const match = TONE_MARKED_PINYIN_TAIL.exec(firstColumn);
  return match !== null ? match[1] : firstColumn;
}

export function parseLexiconValue(value: Object | undefined): string[] {
  if (value === undefined || value === null) return [];
  const out: string[] = [];
  if (Array.isArray(value)) {
    const items = value as Object[];
    for (let i = 0; i < items.length; i++) {
      if (items[i] === undefined || items[i] === null) continue;
      const cleaned = sanitizeLexiconEntry(`${items[i]}`);
      if (cleaned.length > 0) out.push(cleaned);
    }
    return out;
  }
  if (typeof value !== 'string' || value.length === 0) return [];
  const parts = value.split(/[\r\n,，]/);
  for (let i = 0; i < parts.length; i++) {
    const cleaned = sanitizeLexiconEntry(parts[i]);
    if (cleaned.length > 0) out.push(cleaned);
  }
  return out;
}
