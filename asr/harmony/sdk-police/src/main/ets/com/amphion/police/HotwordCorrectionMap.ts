/**
 * 集成方显式配置的纠错词对：把一个实测会被识错的写法整句替换成正确术语。
 * 与安卓 `HotwordCorrectionMap.kt` 同一契约与同一判定。
 *
 * 热词偏置只在模型本来就接近正确时才有效：40 条真人 PTT 实测里，真正需要热词发挥作用的
 * 15 个实例只救回 2 个，失败的多是声学相近但并不同音的混淆（拘传 ju1chuan2 被识成渔船
 * yu2chuan2），既过不了拼音同音层，也不能靠放宽模糊匹配——那会把真说出原词的句子改坏。
 *
 * 所以这里只做最保守的一件事：**整句（去掉标点与空白）正好等于被识错的写法时**才替换。
 * PTT 指令场景的 final 通常就是术语本身（「渔船。」），替换安全；「那条渔船停在码头」
 * 不满足整句相等，不会被动到。另一道闸门是正确写法必须同时在 `sysGeneralLexicon` 里。
 */
const SEPARATORS: string[] = ['=>', '->', '＝＞', '→'];

function isContentChar(ch: string): boolean {
  const code = ch.charCodeAt(0);
  if (code >= 0x30 && code <= 0x39) return true;              // 0-9
  if (code >= 0x41 && code <= 0x5a) return true;              // A-Z
  if (code >= 0x61 && code <= 0x7a) return true;              // a-z
  return code >= 0x4e00 && code <= 0x9fff;                    // CJK
}

export class HotwordCorrectionMap {
  private pairs: Map<string, string>;

  private constructor(pairs: Map<string, string>) {
    this.pairs = pairs;
  }

  static of(rawPairs: string[], hotwords: string[]): HotwordCorrectionMap {
    const allowed = new Set<string>();
    for (const word of hotwords) {
      const trimmed = word.trim();
      if (trimmed.length > 0) allowed.add(trimmed);
    }
    const pairs = new Map<string, string>();
    for (const raw of rawPairs) {
      const line = raw.trim();
      if (line.length === 0) continue;
      let separator = '';
      for (const candidate of SEPARATORS) {
        if (line.includes(candidate)) { separator = candidate; break; }
      }
      if (separator.length === 0) continue;
      const index = line.indexOf(separator);
      const wrong = line.substring(0, index).trim();
      const right = line.substring(index + separator.length).trim();
      if (wrong.length === 0 || right.length === 0 || wrong === right) continue;
      if (!allowed.has(right)) continue;
      if (!pairs.has(wrong)) pairs.set(wrong, right);
    }
    return new HotwordCorrectionMap(pairs);
  }

  isEmpty(): boolean {
    return this.pairs.size === 0;
  }

  /** 整句相等才替换；返回原文表示未命中。标点与空白原样保留。 */
  apply(text: string): string {
    if (this.pairs.size === 0 || text.length === 0) return text;
    let core = '';
    let start = -1;
    let end = -1;
    for (let i = 0; i < text.length; i++) {
      const ch = text.charAt(i);
      if (isContentChar(ch)) {
        core += ch;
        if (start < 0) start = i;
        end = i + 1;
      }
    }
    if (start < 0) return text;
    const replacement = this.pairs.get(core);
    if (replacement === undefined) return text;
    return text.substring(0, start) + replacement + text.substring(end);
  }
}
