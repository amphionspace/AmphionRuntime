export interface DiarizationTranscriptInput {
  rawText: string;
  text: string;
  tokens: string[];
  tokenTimesMs: number[];
  beginTime: number;
  endTime: number;
  audioEndTime?: number;
  textNormalization?: TranscriptTextNormalization;
  presentation?: TranscriptTextPresentation;
}

export interface TranscriptNormalizationSpan {
  sourceBegin: number;
  sourceEnd: number;
  textBegin: number;
  textEnd: number;
}

export interface TranscriptTextNormalization {
  text: string;
  spans: TranscriptNormalizationSpan[];
}

// Records from a later postprocessor that rewrites the final text without an
// internal offset map: spans map clauses of sourceText (its input) to `text`.
export interface TranscriptTextPresentation {
  sourceText: string;
  spans: TranscriptNormalizationSpan[];
}

export interface SpeakerTimelineTurn {
  beginTime: number;
  endTime: number;
  speakerId: string;
  /** 只按 Sortformer 槽位得到的主身份；开启声纹身份后 speakerId 被覆盖，这里保留模型判断。 */
  modelSpeakerId?: string;
  secondarySpeakerIds: string[];
  confidence?: number;
  overlap?: boolean;
  evidenceKey?: string;
  secondaryEvidenceKeys?: string[];
  // One ID per acoustic channel, even when display IDs currently collapse.
  secondaryEvidenceSpeakerIds?: string[];
}

export interface DiarizationTranscriptUpdate extends SpeakerTimelineTurn {
  utteranceId: string;
  revision: number;
  confidence: number;
}

export interface DiarizedTranscriptUtterance extends SpeakerTimelineTurn {
  sourceUtteranceId: string;
  // Every original ASR final this item was aggregated from, in time order.
  // Absent on sentence units; aggregatedUtterances() always fills it.
  sourceUtteranceIds?: string[];
  utteranceId: string;
  rawText: string;
  text: string;
  overlap: boolean;
  speakerInferred?: boolean;
  speakerTextSpans?: DiarizedTranscriptTextSpan[];
}

// UTF-16 offsets into the containing item's rawText and text. These describe
// text ownership, not replacement acoustic intervals or paragraph boundaries.
export interface DiarizedTranscriptTextSpan {
  sourceBegin: number;
  sourceEnd: number;
  textBegin: number;
  textEnd: number;
  speakerId: string;
  secondarySpeakerIds: string[];
  confidence: number;
  overlap: boolean;
  speakerInferred: boolean;
}

interface StoredUtterance extends DiarizationTranscriptInput {
  utteranceId: string;
  revision: number;
  speakerId: string;
  secondarySpeakerIds: string[];
}

const UNKNOWN_SPEAKER = 'UNKNOWN';
// Fixed authorized inference bound (not the model hop). See delivery/harmony-dingqiao/docs/UNKNOWN_SPEAKER_BACKFILL.md for the
// measured bounded/unbounded comparison; this is not an identity threshold.
const MAX_UNKNOWN_BACKFILL_MS = 2_500;
// 句内换人切点两侧各自至少要有的 token 数。单字一侧多是边界抖动而不是换人：字时间戳滞后，P 的句末字落进
// Q 的轨道（"全勤保住|了""登记过|啊"）；Sortformer 起点滞后，Q 的首字留在 P 的轨道（"那|你在外面稍等"）。
// 与安卓 MIN_SPEAKER_CHANGE_SIDE_TOKENS 相同。
const MIN_SPEAKER_CHANGE_SIDE_TOKENS = 2;
const SHORT_SAME_SLOT_UNKNOWN_MS = 500;
const TRAILING_PUNCT_REGEX = /[\s，。？！、,.?!；;：:“”"'（）()]/g;
// Measured streaming ASR token emission lag; not an identity threshold. See the same document.
const MAX_TOKEN_EMISSION_LAG_MS = 600;
// 换人交接段（Sortformer 在换人处给出的短暂双槽激活）在单元首末 token 之间的最大占比；
// 超过即视为真实重叠，不按主说话人归属。与安卓 HANDOFF_MAX_OVERLAP_SHARE 相同。
const HANDOFF_MAX_OVERLAP_SHARE = 0.3;
// 交接段的绝对容许时长：自录三段对话里 Sortformer 的换人交接段 0.4~0.9 s，1~2 s 的短句碰上一整段
// 交接，占比必然超过 HANDOFF_MAX_OVERLAP_SHARE；不超过这个时长时仍按交接归属（2026-12-18 用户决定，
// 代价是真实短插话更可能归给主说话人，重叠标记与次说话人照常发布）。与安卓 HANDOFF_MAX_OVERLAP_MS 相同。
const HANDOFF_MAX_OVERLAP_MS = 1_000;

// 换人交接尾部的帧级抖动容限：Sortformer 在换人处可能出现 10~190 ms 的"重叠 → 本人单独 → 重叠/别人"
// 颤振；仅当重叠之后本人继续单独说话超过该时长才视为别人中途插话的真实重叠。与安卓 HANDOFF_TAIL_SOLO_FLICKER_MS 相同。
const HANDOFF_TAIL_SOLO_FLICKER_MS = 200;

function overlapMs(beginA: number, endA: number, beginB: number, endB: number): number {
  return Math.max(0, Math.min(endA, endB) - Math.max(beginA, beginB));
}

function sameStrings(left: string[], right: string[]): boolean {
  if (left.length !== right.length) return false;
  for (let i = 0; i < left.length; i++) {
    if (left[i] !== right[i]) return false;
  }
  return true;
}

function visibleSecondaryIds(ids: string[], primary: string): string[] {
  return ids.filter((id: string, index: number, all: string[]): boolean =>
    id !== primary && all.indexOf(id) === index);
}

function isAsciiAt(text: string, index: number): boolean {
  return index >= 0 && index < text.length && text.charCodeAt(index) < 0x80;
}

// Exact alignment handles inserted punctuation/spacing. Lexical rewrites
// require provenance from the postprocessor; edit distance is not provenance.
function tokenTextBoundaries(tokens: string[], text: string): number[] | undefined {
  const inserted = ' ,.!?，。！？、;；:：\t\r\n';
  const boundaries: number[] = [0];
  let cursor = 0;
  for (let index = 0; index < tokens.length; index++) {
    const token = tokens[index];
    if (token.length === 0) return undefined;
    for (let character = 0; character < token.length; character++) {
      const beforeInserted = cursor;
      while (cursor < text.length && text[cursor] !== token[character] &&
        inserted.indexOf(text[cursor]) >= 0) cursor++;
      const matches = cursor < text.length && text[cursor] === token[character];
      // Punctuation can replace a word separator. Keep its timestamp boundary
      // without treating the following lexical character as that separator.
      // A sliced clause can also start with the replaced separator. sherpa's
      // CT punctuation rejoins words with a space only between two ASCII
      // characters, so it drops every other separator; joined ASCII words stay unaligned.
      const replacedSpace = !matches && ' \t\r\n'.indexOf(token[character]) >= 0 &&
        (cursor === 0 || /[,.!?，。！？、;；:：]/.test(text.slice(beforeInserted, cursor)) ||
          !(isAsciiAt(text, cursor - 1) && isAsciiAt(text, cursor)));
      if (!matches && !replacedSpace) return undefined;
      // Keep inserted sentence punctuation with the preceding token.
      if (index > 0 && character === 0) boundaries.push(cursor);
      if (matches) cursor++;
    }
  }
  while (cursor < text.length && inserted.indexOf(text[cursor]) >= 0) cursor++;
  if (cursor !== text.length) return undefined;
  boundaries.push(cursor);
  return boundaries;
}

interface TranscriptCut {
  tokenIndex: number;
  textOffset: number;
}

interface TranscriptPresentationAlignment {
  sourceOffsets: number[];
  textOffsets: number[];
}

// Maps an alignment against a postprocessor's input onto its published text.
// An unchanged record maps character for character; a rewritten record has no
// internal offsets, so boundaries inside it are dropped and it stays indivisible.
// Text inserted at a boundary stays with the preceding unit, like inserted
// punctuation; a boundary that would leave an empty unit is dropped.
function presentedAlignment(alignment: TranscriptPresentationAlignment,
  presentation: TranscriptTextPresentation, text: string): TranscriptPresentationAlignment | undefined {
  const spans = presentation.spans;
  let sourceEnd = 0;
  let textEnd = 0;
  for (const span of spans) {
    if (![span.sourceBegin, span.sourceEnd, span.textBegin, span.textEnd].every(value => Number.isInteger(value)) ||
      span.sourceBegin !== sourceEnd || span.textBegin !== textEnd ||
      span.sourceEnd < span.sourceBegin || span.textEnd < span.textBegin) return undefined;
    sourceEnd = span.sourceEnd;
    textEnd = span.textEnd;
  }
  if (spans.length === 0 || sourceEnd !== presentation.sourceText.length || textEnd !== text.length) return undefined;
  const sourceOffsets = [0];
  const textOffsets = [0];
  let record = 0;
  const last = alignment.textOffsets.length - 1;
  for (let index = 1; index < last; index++) {
    const offset = alignment.textOffsets[index];
    while (spans[record].sourceEnd < offset) record++;
    let mapped = -1;
    if (spans[record].sourceEnd === offset) {
      let end = record;
      while (end + 1 < spans.length && spans[end + 1].sourceBegin === offset &&
        spans[end + 1].sourceEnd === offset) end++;
      mapped = spans[end].textEnd;
    } else if (presentation.sourceText.slice(spans[record].sourceBegin, spans[record].sourceEnd) ===
      text.slice(spans[record].textBegin, spans[record].textEnd)) {
      mapped = spans[record].textBegin + offset - spans[record].sourceBegin;
    }
    if (mapped <= textOffsets[textOffsets.length - 1] || mapped >= text.length) continue;
    sourceOffsets.push(alignment.sourceOffsets[index]);
    textOffsets.push(mapped);
  }
  sourceOffsets.push(alignment.sourceOffsets[last]);
  textOffsets.push(text.length);
  return { sourceOffsets, textOffsets };
}

interface TimedTranscriptTokens {
  tokens: string[];
  times: number[];
}

// Byte alphabet and separator semantics match sherpa-onnx/csrc/{bbpe,symbol-table}.cc.
// A UTF-8 character may span tokens; its first byte owns its timestamp.
function decodedTranscriptTokens(rawText: string, tokens: string[],
  times: number[]): TimedTranscriptTokens | undefined {
  if (tokens.length !== times.length || tokens.join('') === rawText) return undefined;
  const alphabet = "ĀāĂăĄąĆćĈĉĊċČčĎďĐđĒēĔĕĖėĘęĚěĜĝĞğ !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~ĠġĢģĤĥĦħĨĩĪīĬĭĮįİıĴĵĶķĸĹĺĻļĽľŁłŃńŅņŇňŊŋŌōŎŏŐőŒœŔŕŖŗŘřŚśŜŝŞşŠšŢţŤťŦŧŨũŪūŬŭŮůŰűŲųŴŵŶŷŸŹźŻżŽžƀƁƂƃƄƅƆƇƈƉƊƋƌƍƎƏƐƑƒƓƔƕƖƗƘƙƚƛƜƝƞƟƠơƢƣƤƥƦ";
  const bytes: number[] = [];
  const owners: number[] = [];
  for (let index = 0; index < tokens.length; index++) {
    for (let offset = 0; offset < tokens[index].length; offset++) {
      const character = tokens[index][offset];
      if (character === '▁') {
        const last = bytes.length > 0 ? bytes[bytes.length - 1] : -1;
        if (last > 32 && last <= 126) {
          bytes.push(32);
          owners.push(times[index]);
        }
        continue;
      }
      const value = character === '⁇' ? 32 : alphabet.indexOf(character);
      if (value < 0) return undefined;
      bytes.push(value);
      owners.push(times[index]);
    }
  }
  const decoded: string[] = [];
  const decodedTimes: number[] = [];
  let byteOffset = 0;
  for (let index = 0; index < rawText.length;) {
    const point = rawText.codePointAt(index) ?? 0;
    if (point >= 0xD800 && point <= 0xDFFF) return undefined;
    const width = point > 0xFFFF ? 2 : 1;
    const encoded: number[] = point < 0x80 ? [point] : point < 0x800 ?
      [0xC0 | (point >> 6), 0x80 | (point & 63)] : point < 0x10000 ?
      [0xE0 | (point >> 12), 0x80 | ((point >> 6) & 63), 0x80 | (point & 63)] :
      [0xF0 | (point >> 18), 0x80 | ((point >> 12) & 63),
        0x80 | ((point >> 6) & 63), 0x80 | (point & 63)];
    for (let part = 0; part < encoded.length; part++) {
      if (bytes[byteOffset + part] !== encoded[part]) return undefined;
    }
    decoded.push(rawText.slice(index, index + width));
    decodedTimes.push(owners[byteOffset]);
    byteOffset += encoded.length;
    index += width;
  }
  return byteOffset === bytes.length ? { tokens: decoded, times: decodedTimes } : undefined;
}

export class SpeakerDiarizationTranscriptState {
  private readonly utterances: StoredUtterance[] = [];
  private nextUtteranceId: number = 1;
  private readonly turns: SpeakerTimelineTurn[] = [];
  // Audio after this point was never inferred (finish-timeout salvage). Its lack of
  // turns is not evidence of silence, so UNKNOWN text there is not backfilled.
  private evidenceEndTime: number = Number.POSITIVE_INFINITY;

  addUtterance(input: DiarizationTranscriptInput): string {
    const decoded = decodedTranscriptTokens(input.rawText, input.tokens, input.tokenTimesMs);
    const utteranceId = `u${this.nextUtteranceId++}`;
    const assignment = this.assignmentFor(input.beginTime, input.endTime);
    this.utterances.push({
      utteranceId,
      rawText: input.rawText,
      text: input.text,
      tokens: decoded?.tokens ?? input.tokens.slice(),
      tokenTimesMs: decoded?.times ?? input.tokenTimesMs.slice(),
      beginTime: input.beginTime,
      endTime: input.endTime,
      audioEndTime: input.audioEndTime,
      textNormalization: input.textNormalization === undefined ? undefined : {
        text: input.textNormalization.text,
        spans: input.textNormalization.spans.map(span => ({ ...span })),
      },
      presentation: input.presentation === undefined ? undefined : {
        sourceText: input.presentation.sourceText,
        spans: input.presentation.spans.map(span => ({ ...span })),
      },
      revision: 0,
      speakerId: assignment.speakerId,
      secondarySpeakerIds: assignment.secondarySpeakerIds,
    });
    return utteranceId;
  }

  /** 返回当前已到达 ASR 句子的起止及句内标点边界时间戳（ms），用于引导长声纹轨道在真实停顿处切分。 */
  sentenceBoundaryTimesMs(): number[] {
    if (this.utterances.length === 0) return [];
    const times = new Set<number>();
    for (const utterance of this.utterances) {
      times.add(utterance.beginTime);
      times.add(utterance.endTime);
      for (const unit of this.punctuationUnits(utterance)) {
        times.add(unit.beginTime);
        times.add(unit.endTime);
      }
    }
    return Array.from(times).sort((a, b) => a - b);
  }

  /**
   * [beginMs, endMs] 内有没有 ASR 语音证据：任一 token 的发射时间落在区间内（允许
   * MAX_TOKEN_EMISSION_LAG_MS 的发射滞后）；没有 token 时间的 final 按整句区间相交算。
   * 供声纹身份分配把关：没有证据的分割轨道不开新身份（客户 #29）。
   */
  hasTokenEvidence(beginMs: number, endMs: number): boolean {
    for (const utterance of this.utterances) {
      if (utterance.tokenTimesMs.length > 0) {
        for (const time of utterance.tokenTimesMs) {
          if (time >= beginMs && time <= endMs + MAX_TOKEN_EMISSION_LAG_MS) return true;
        }
      } else if (overlapMs(beginMs, endMs, utterance.beginTime, utterance.endTime) > 0) {
        return true;
      }
    }
    return false;
  }

  currentAssignment(utteranceId: string): DiarizationTranscriptUpdate | undefined {
    const utterance = this.utterances.find(
      (candidate: StoredUtterance): boolean => candidate.utteranceId === utteranceId);
    if (utterance === undefined) return undefined;
    return {
      utteranceId: utterance.utteranceId,
      revision: utterance.revision,
      speakerId: utterance.speakerId,
      secondarySpeakerIds: utterance.secondarySpeakerIds.slice(),
      beginTime: utterance.beginTime,
      endTime: utterance.endTime,
      confidence: this.assignmentFor(utterance.beginTime, utterance.endTime).confidence,
    };
  }

  limitEvidence(endTime: number): void { this.evidenceEndTime = Math.min(this.evidenceEndTime, endTime); }

  applySpeakerTurns(newTurns: SpeakerTimelineTurn[], replace: boolean = false): DiarizationTranscriptUpdate[] {
    // Community previews are complete snapshots of the uncommitted range.
    // A correction to silence/UNKNOWN must also remove earlier provisional turns.
    if (replace) this.turns.splice(0, this.turns.length);
    if (newTurns.length === 0 && !replace) return [];
    for (let i = 0; i < newTurns.length; i++) {
      const evidenceIds = newTurns[i].secondaryEvidenceSpeakerIds ?? newTurns[i].secondarySpeakerIds;
      this.turns.push({
        beginTime: newTurns[i].beginTime,
        endTime: newTurns[i].endTime,
        speakerId: newTurns[i].speakerId,
        modelSpeakerId: newTurns[i].modelSpeakerId,
        secondarySpeakerIds: visibleSecondaryIds(evidenceIds, newTurns[i].speakerId),
        confidence: newTurns[i].confidence,
        overlap: newTurns[i].overlap,
        evidenceKey: newTurns[i].evidenceKey,
        secondaryEvidenceKeys: newTurns[i].secondaryEvidenceKeys?.slice(),
        secondaryEvidenceSpeakerIds: evidenceIds.slice(),
      });
    }

    const updates: DiarizationTranscriptUpdate[] = [];
    for (let i = 0; i < this.utterances.length; i++) {
      const utterance = this.utterances[i];
      if (!replace && !this.intersectsAny(utterance, newTurns)) continue;
      const assignment = this.assignmentFor(utterance.beginTime, utterance.endTime);
      if (assignment.speakerId === utterance.speakerId &&
        sameStrings(assignment.secondarySpeakerIds, utterance.secondarySpeakerIds)) continue;
      utterance.speakerId = assignment.speakerId;
      utterance.secondarySpeakerIds = assignment.secondarySpeakerIds;
      utterance.revision += 1;
      updates.push({
        utteranceId: utterance.utteranceId,
        revision: utterance.revision,
        speakerId: utterance.speakerId,
        secondarySpeakerIds: utterance.secondarySpeakerIds.slice(),
        beginTime: utterance.beginTime,
        endTime: utterance.endTime,
        confidence: assignment.confidence,
      });
    }
    return updates;
  }

  // Internal alignment evidence for the existing bounded UNKNOWN backfill.
  // Public output uses sentenceUtterances; these pieces are never published.
  finalUtterances(throughTime: number = Number.POSITIVE_INFINITY): DiarizedTranscriptUtterance[] {
    const result: DiarizedTranscriptUtterance[] = [];
    for (let i = 0; i < this.utterances.length; i++) {
      const utterance = this.utterances[i];
      if ((utterance.audioEndTime ?? utterance.endTime) > throughTime) continue;
      const boundaries = utterance.tokens.length > 0 &&
        utterance.tokens.length === utterance.tokenTimesMs.length ?
        tokenTextBoundaries(utterance.tokens, utterance.text) : undefined;
      if (boundaries === undefined) {
        result.push(this.unsplitUtterance(utterance));
        continue;
      }
      const split = this.splitByTokenSpeaker(utterance, boundaries);
      if (split.map((item: DiarizedTranscriptUtterance): string => item.text).join('') !==
        utterance.text) {
        result.push(this.unsplitUtterance(utterance));
      } else {
        result.push(...split);
      }
    }
    return result;
  }

  private sourceAssignments(utterance: StoredUtterance): DiarizedTranscriptUtterance[] {
    const source: StoredUtterance = { ...utterance, text: utterance.rawText };
    const boundaries = source.tokens.length > 0 && source.tokens.length === source.tokenTimesMs.length &&
      source.tokens.join('') === source.rawText ? tokenTextBoundaries(source.tokens, source.rawText) : undefined;
    return boundaries === undefined ? [this.unsplitUtterance(source)] :
      this.splitByTokenSpeaker(source, boundaries, false);
  }

  private punctuationUnits(utterance: StoredUtterance,
    parts: DiarizedTranscriptUtterance[] = []): StoredUtterance[] {
    if (utterance.tokens.length === 0 || utterance.tokens.length !== utterance.tokenTimesMs.length ||
      utterance.tokens.join('') !== utterance.rawText) return [utterance];
    const alignment = this.presentationAlignment(utterance);
    let cuts: TranscriptCut[];
    if (alignment === undefined) {
      return [utterance];
    } else {
      const tokenOffsets = [0];
      for (const token of utterance.tokens) tokenOffsets.push(tokenOffsets[tokenOffsets.length - 1] + token.length);
      cuts = [{ tokenIndex: 0, textOffset: 0 }];
      for (let index = 1; index < alignment.sourceOffsets.length - 1; index++) {
        const tokenIndex = tokenOffsets.indexOf(alignment.sourceOffsets[index]);
        if (tokenIndex <= 0) continue;
        if (/[，。！？；]\s*$/.test(utterance.text.slice(alignment.textOffsets[index - 1], alignment.textOffsets[index]))) {
          if (alignment.textOffsets[index] < utterance.text.length) {
            cuts.push({ tokenIndex, textOffset: alignment.textOffsets[index] });
          }
        }
      }
      cuts.push({ tokenIndex: utterance.tokens.length, textOffset: utterance.text.length });
      cuts = this.withSpeakerChangeCuts(utterance, parts, alignment, tokenOffsets, cuts);
    }
    if (cuts.length === 2) return [utterance];
    return cuts.slice(0, -1).map((cut, index) => {
      const start = cut.tokenIndex;
      const end = cuts[index + 1].tokenIndex;
      return { ...utterance, utteranceId: index === 0 ? utterance.utteranceId : `${utterance.utteranceId}.${index + 1}`,
        text: utterance.text.slice(cut.textOffset, cuts[index + 1].textOffset),
        rawText: utterance.tokens.slice(start, end).join(''), tokens: utterance.tokens.slice(start, end),
        tokenTimesMs: utterance.tokenTimesMs.slice(start, end),
        beginTime: start === 0 ? utterance.beginTime : utterance.tokenTimesMs[start],
        endTime: end === utterance.tokens.length ? utterance.endTime : utterance.tokenTimesMs[end] };
    });
  }

  // 句内换人：问答之间没有标点时（"家里现在常住几个人三个"），一个标点单元里的 token 归属从 P 换到 Q，
  // 整单元按契约只能给 UNKNOWN。声学上确有换人时在 Q 的首 token 处再切一刀，两段各走下面的单元归属：
  // 单元内恰好两段已知归属 P → Q（无 UNKNOWN、无推断），两侧各有不少于 MIN_SPEAKER_CHANGE_SIDE_TOKENS 个
  // token 且有 token 落在本人单独说话的轨道里，离换人点最近的这两条轨道是不同的 Sortformer 槽位（modelSpeakerId）。同一槽位只是身份编号变了
  // （声纹身份在窗口边界重映射，三人声纹模式常见，切点常落在词中间）不是换人，不切；没有槽位信息、
  // 一方只在重叠段里出现（两人同时说"好的"、接话者在重叠里开口）或切点不是文本对齐边界时也不切。
  private withSpeakerChangeCuts(utterance: StoredUtterance, parts: DiarizedTranscriptUtterance[],
    alignment: TranscriptPresentationAlignment, tokenOffsets: number[], cuts: TranscriptCut[]): TranscriptCut[] {
    const runs: { speakerId: string; begin: number; end: number; inferred: boolean }[] = [];
    let offset = 0;
    for (const part of parts) {
      const begin = tokenOffsets.indexOf(offset);
      offset += part.rawText.length;
      const end = tokenOffsets.indexOf(offset);
      if (begin < 0 || end <= begin) return cuts;
      runs.push({ speakerId: part.speakerId, begin, end, inferred: part.speakerInferred ?? false });
    }
    if (runs.length < 2 || offset !== utterance.rawText.length) return cuts;
    const known = (id: string): boolean => id !== UNKNOWN_SPEAKER && id !== 'UNKNOWN_SECONDARY';
    const result: TranscriptCut[] = [cuts[0]];
    for (let index = 1; index < cuts.length; index++) {
      const start = cuts[index - 1].tokenIndex;
      const end = cuts[index].tokenIndex;
      const inside = runs.filter(run => run.begin < end && run.end > start);
      if (inside.length === 2 && inside.every(run => known(run.speakerId) && !run.inferred) &&
        inside[0].speakerId !== inside[1].speakerId) {
        const left = inside[0];
        const right = inside[1];
        const sideTokens = Math.min(right.begin - Math.max(left.begin, start), Math.min(right.end, end) - right.begin);
        const boundary = alignment.sourceOffsets.indexOf(tokenOffsets[right.begin]);
        const textOffset = boundary > 0 ? alignment.textOffsets[boundary] : -1;
        const leftSlot = this.soloSlotNearChange(utterance, left.speakerId, Math.max(left.begin, start), right.begin, true);
        const rightSlot = this.soloSlotNearChange(utterance, right.speakerId, right.begin, Math.min(right.end, end), false);
        if (sideTokens >= MIN_SPEAKER_CHANGE_SIDE_TOKENS &&
          textOffset > cuts[index - 1].textOffset && textOffset < cuts[index].textOffset && leftSlot !== undefined && rightSlot !== undefined && leftSlot !== rightSlot) {
          result.push({ tokenIndex: right.begin, textOffset });
        }
      }
      result.push(cuts[index]);
    }
    return result;
  }

  // [from, to) 内离换人点最近、落在 speakerId 单独说话轨道里的 token 所在轨道的 Sortformer 槽位。
  // 与 turnAt 相同取最后加入的那条覆盖轨道；没有槽位信息时返回 undefined，不据此切分。
  private soloSlotNearChange(utterance: StoredUtterance, speakerId: string, from: number, to: number,
    fromEnd: boolean): string | undefined {
    for (let step = 0; step < to - from; step++) {
      const time = utterance.tokenTimesMs[fromEnd ? to - 1 - step : from + step];
      let turn: SpeakerTimelineTurn | undefined;
      for (let i = this.turns.length - 1; i >= 0 && turn === undefined; i--) {
        if (time >= this.turns[i].beginTime && time < this.turns[i].endTime) turn = this.turns[i];
      }
      if (turn !== undefined && turn.speakerId === speakerId && !(turn.overlap ?? false) &&
        turn.secondarySpeakerIds.every(id => id === speakerId)) return turn.modelSpeakerId;
    }
    return undefined;
  }

  // 换人交接的句尾重叠：本单元每个 token 都归同一个已知说话人 P，首 token 落在 P 单独说话的轨道里，
  // 首末 token 之间只有 P 自己的轨道或主说话人是 P 的重叠段，且重叠不超过 HANDOFF_MAX_OVERLAP_SHARE 与
  // HANDOFF_MAX_OVERLAP_MS 中较大者，别人只出现在末 token 之后——那是下一单元的开头（单元区间按契约
  // 延伸到下一单元首 token；没有交接段、别人紧接着开口时同理）。此时本单元归 P，重叠标记与次说话人照常
  // 发布。一开口就在重叠里、超过上限的重叠、重叠之后 P 又单独说话（别人中途插入）、别人的轨道落在首末
  // token 之间（短插话）或单元里有 UNKNOWN 轨道时，仍按原规则不给单一归属。
  private isSameSlotShortUnknown(
    turn: SpeakerTimelineTurn,
    owner: string,
    covered: SpeakerTimelineTurn[],
  ): boolean {
    if (turn.speakerId !== UNKNOWN_SPEAKER || (turn.overlap ?? false) || turn.secondarySpeakerIds.length > 0) {
      return false;
    }
    if (turn.endTime - turn.beginTime > SHORT_SAME_SLOT_UNKNOWN_MS) return false;
    const slot = turn.modelSpeakerId;
    if (slot === undefined) return false;
    return covered.some(it =>
      it.speakerId === owner && !(it.overlap ?? false) &&
      it.secondarySpeakerIds.every(s => s === owner) && it.modelSpeakerId === slot);
  }

  private handoffTailOwner(unit: StoredUtterance, parts: DiarizedTranscriptUtterance[],
    turns: SpeakerTimelineTurn[], overlap: boolean, bounded: boolean): string | undefined {
    if (!bounded || parts.length === 0 || unit.tokenTimesMs.length === 0) return undefined;
    const owner = parts[0].speakerId;
    if (owner === UNKNOWN_SPEAKER || owner === 'UNKNOWN_SECONDARY') return undefined;
    const allSameOwner = parts.every(part => part.speakerId === owner);
    const lastPart = parts[parts.length - 1];
    const trailingSingleTokenLag = !allSameOwner && parts.length >= 2 &&
      unit.tokenTimesMs.length >= MIN_SPEAKER_CHANGE_SIDE_TOKENS + 1 &&
      parts.slice(0, -1).every(part => part.speakerId === owner) &&
      lastPart.speakerId !== UNKNOWN_SPEAKER && lastPart.speakerId !== 'UNKNOWN_SECONDARY' &&
      lastPart.rawText.replace(TRAILING_PUNCT_REGEX, '').length <= 1;
    if (!allSameOwner && !trailingSingleTokenLag) return undefined;
    const firstToken = unit.tokenTimesMs[0];
    const lastToken = unit.tokenTimesMs[unit.tokenTimesMs.length - 1];
    const handoffBoundaryToken = trailingSingleTokenLag ? unit.tokenTimesMs[unit.tokenTimesMs.length - 2] : lastToken;
    if (trailingSingleTokenLag) {
      const ownerEnds = turns.filter(turn => turn.speakerId === owner).map(turn => turn.endTime);
      if (ownerEnds.length === 0) return undefined;
      const ownerEnd = Math.max(...ownerEnds);
      if (lastToken - ownerEnd > MAX_TOKEN_EMISSION_LAG_MS) return undefined;
    }
    const alone = (turn: SpeakerTimelineTurn): boolean =>
      !(turn.overlap ?? false) && turn.secondarySpeakerIds.every(id => id === owner);
    if (!turns.some(turn => turn.speakerId === owner && alone(turn) &&
      firstToken >= turn.beginTime && firstToken < turn.endTime)) return undefined;
    const overlapInSpeech = turns.filter(turn => turn.overlap ?? false)
      .reduce((sum, turn) => sum + overlapMs(firstToken, handoffBoundaryToken, turn.beginTime, turn.endTime), 0);
    if (overlapInSpeech > Math.max((handoffBoundaryToken - firstToken) * HANDOFF_MAX_OVERLAP_SHARE, HANDOFF_MAX_OVERLAP_MS)) {
      return undefined;
    }
    // 交接只能是"P 单独 → P 与别人重叠 → 别人"：重叠之后 P 又单独说话超过帧级抖动容限，
    // 或后面没有紧接其他说话人的交接轨道时，视为别人中途插进来的真实重叠；
    // ≤ HANDOFF_TAIL_SOLO_FLICKER_MS 的短回弹且紧接换人轨道才视作换人边界抖动。
    const overlapBegins = turns.filter(turn => turn.overlap ?? false).map(turn => turn.beginTime);
    if (overlapBegins.length > 0) {
      const firstOverlap = Math.min(...overlapBegins);
      const soloAfterOverlapMs = turns
        .filter(turn => turn.speakerId === owner && alone(turn) && turn.beginTime >= firstOverlap)
        .reduce((sum, turn) => sum + overlapMs(unit.beginTime, unit.endTime, turn.beginTime, turn.endTime), 0);
      const hasFollowingOther = soloAfterOverlapMs > 0 && this.turns.some(turn =>
        turn.beginTime >= firstOverlap && turn.beginTime <= unit.endTime + MAX_TOKEN_EMISSION_LAG_MS &&
        turn.speakerId !== owner && turn.speakerId !== UNKNOWN_SPEAKER && turn.speakerId !== 'UNKNOWN_SECONDARY');
      if (soloAfterOverlapMs > HANDOFF_TAIL_SOLO_FLICKER_MS || (soloAfterOverlapMs > 0 && !hasFollowingOther)) {
        return undefined;
      }
    }
    const clean = turns.every(turn => {
      if (turn.speakerId === UNKNOWN_SPEAKER) return this.isSameSlotShortUnknown(turn, owner, turns);
      if (turn.speakerId === owner) return (turn.overlap ?? false) || alone(turn);
      return turn.beginTime >= handoffBoundaryToken;
    });
    return clean ? owner : undefined;
  }

  private presentationAlignment(utterance: StoredUtterance): TranscriptPresentationAlignment | undefined {
    const direct = this.alignmentTo(utterance, utterance.text);
    if (direct !== undefined || utterance.presentation === undefined) return direct;
    const source = this.alignmentTo(utterance, utterance.presentation.sourceText);
    return source === undefined ? undefined : presentedAlignment(source, utterance.presentation, utterance.text);
  }

  private alignmentTo(utterance: StoredUtterance, text: string): TranscriptPresentationAlignment | undefined {
    if (utterance.tokens.length === 0 || utterance.tokens.length !== utterance.tokenTimesMs.length ||
      utterance.tokens.join('') !== utterance.rawText) return undefined;
    const exact = tokenTextBoundaries(utterance.tokens, text);
    if (exact !== undefined) {
      const sourceOffsets = [0];
      for (const token of utterance.tokens) sourceOffsets.push(sourceOffsets[sourceOffsets.length - 1] + token.length);
      return { sourceOffsets, textOffsets: exact };
    }
    const normalization = utterance.textNormalization;
    if (normalization === undefined || normalization.spans.length === 0) return undefined;
    const sourceOffsets = [0];
    const pieces: string[] = [];
    let textEnd = 0;
    for (const span of normalization.spans) {
      if (![span.sourceBegin, span.sourceEnd, span.textBegin, span.textEnd].every(value => Number.isInteger(value)) ||
        span.sourceBegin !== sourceOffsets[sourceOffsets.length - 1] || span.textBegin !== textEnd ||
        span.sourceEnd <= span.sourceBegin || span.sourceEnd > utterance.rawText.length ||
        span.textEnd <= span.textBegin || span.textEnd > normalization.text.length) return undefined;
      // Offsets must be complete Unicode boundaries, not the middle of a pair.
      if ([utterance.rawText.charCodeAt(span.sourceEnd), normalization.text.charCodeAt(span.textEnd)]
        .some(value => value >= 0xDC00 && value <= 0xDFFF)) return undefined;
      sourceOffsets.push(span.sourceEnd);
      pieces.push(normalization.text.slice(span.textBegin, span.textEnd));
      textEnd = span.textEnd;
    }
    if (sourceOffsets[sourceOffsets.length - 1] !== utterance.rawText.length ||
      textEnd !== normalization.text.length) return undefined;
    const textOffsets = tokenTextBoundaries(pieces, text);
    return textOffsets === undefined ? undefined : { sourceOffsets, textOffsets };
  }

  sentenceUtterances(throughTime: number = Number.POSITIVE_INFINITY): DiarizedTranscriptUtterance[] {
    const result: DiarizedTranscriptUtterance[] = [];
    for (const original of this.utterances.filter(utterance => (utterance.audioEndTime ?? utterance.endTime) <= throughTime)) {
      // Associate and infer once within the native utterance. Presentation cuts
      // may select existing assignments, but must never rerun neighbour inference.
      const alignment = this.presentationAlignment(original);
      const source = this.sourceAssignments(original);
      const aligned = alignment === undefined ? [this.unsplitUtterance(original)] : source;
      const textSpans = alignment === undefined ? [] : this.alignedTextSpans(original, source, alignment);
      let sourceOffset = 0;
      let textOffset = 0;
      const units = this.punctuationUnits(original, alignment === undefined ? [] : source).map(utterance => {
        const sourceBegin = sourceOffset;
        const textBegin = textOffset;
        sourceOffset += utterance.rawText.length;
        textOffset += utterance.text.length;
        const speakerTextSpans = textSpans.filter(span =>
          span.sourceBegin >= sourceBegin && span.sourceEnd <= sourceOffset).map(span => ({
            ...span, sourceBegin: span.sourceBegin - sourceBegin, sourceEnd: span.sourceEnd - sourceBegin,
            textBegin: span.textBegin - textBegin, textEnd: span.textEnd - textBegin,
            secondarySpeakerIds: span.secondarySpeakerIds.slice(),
          }));
        let partOffset = 0;
        const parts = aligned.filter(part => {
          const partBegin = partOffset;
          partOffset += part.rawText.length;
          return partBegin < sourceOffset && partOffset > sourceBegin;
        });
        const turns = this.turns.filter(turn =>
          overlapMs(utterance.beginTime, utterance.endTime, turn.beginTime, turn.endTime) > 0);
        const participants = new Set<string>();
        // Secondary voices only, kept apart from primaries: a retained primary
        // still has to publish the other voice this sentence observed.
        const observedSecondaries = new Set<string>();
        for (const turn of turns) {
          participants.add(turn.speakerId);
          for (const id of turn.secondarySpeakerIds) {
            participants.add(id);
            observedSecondaries.add(id);
          }
        }
        // An inferred tail may have no acoustic turn inside this display unit.
        // Its owner comes from the original utterance's bounded inference above.
        for (const part of parts) {
          if (part.speakerId !== UNKNOWN_SPEAKER && part.speakerId !== 'UNKNOWN_SECONDARY') {
            participants.add(part.speakerId);
          }
        }
        const known = Array.from(participants).filter(id => id !== UNKNOWN_SPEAKER && id !== 'UNKNOWN_SECONDARY');
        const overlap = turns.some(turn => turn.overlap || turn.secondarySpeakerIds.length > 0);
        // Check actual acoustic UNKNOWN spans too: token timestamps may skip one.
        const unknown = this.turns.filter(turn =>
          overlapMs(original.beginTime, original.endTime, turn.beginTime, turn.endTime) > 0).filter(turn => turn.speakerId === UNKNOWN_SPEAKER)
          .sort((a, b) => a.beginTime - b.beginTime);
        let unknownBegin = -1;
        let unknownEnd = -1;
        let bounded = true;
        for (const turn of unknown) {
          const begin = Math.max(original.beginTime, turn.beginTime);
          const end = Math.min(original.endTime, turn.endTime);
          if (begin > unknownEnd) unknownBegin = begin;
          unknownEnd = Math.max(unknownEnd, end);
          if (unknownEnd - unknownBegin > MAX_UNKNOWN_BACKFILL_MS &&
            overlapMs(utterance.beginTime, utterance.endTime, unknownBegin, unknownEnd) > 0) bounded = false;
        }
        // An unidentified secondary voice does not establish a different primary, so
        // it must not strip a display sentence whose own acoustic turns and tokens
        // already name one speaker. A known secondary or an overlap with no named
        // source still blocks, and the marker itself stays in `overlap`.
        // 同一个人被 Sortformer 同时放进两个槽位时，次说话人会标成与主说话人同一个身份；
        // 那不是"这句还有别人"，不能因此阻断整句归属。整场只解析出一个已知身份时，
        // 任何重叠都只能是同一人占两个槽位，同样不阻断（缺陷 #77：单人落到"其他角色"）。
        const singleSpeakerSession = this.knownSpeakerIds().length <= 1;
        const blocked = !singleSpeakerSession && turns.some(turn => {
          const others = turn.secondarySpeakerIds.filter(id => id !== turn.speakerId);
          const sameSpeakerOverlap = turn.secondarySpeakerIds.length > 0 && others.length === 0;
          return this.blocksBackfillWith(others, (turn.overlap ?? false) && !sameSpeakerOverlap);
        });
        const singleKnown = known.length === 1 ? known[0] : undefined;
        const unitUnknownTurns = turns.filter(turn => turn.speakerId === UNKNOWN_SPEAKER);
        const allUnknownAreSameSlotShort = singleKnown !== undefined && unitUnknownTurns.length > 0 &&
          unitUnknownTurns.every(turn => this.isSameSlotShortUnknown(turn, singleKnown, turns));
        const unanimous = singleKnown !== undefined && !blocked && bounded && parts.length > 0 &&
          (parts.every(part => part.speakerId === singleKnown) ||
            (allUnknownAreSameSlotShort && parts.some(part => part.speakerId === singleKnown) &&
              parts.every(part => part.speakerId === singleKnown || part.speakerId === UNKNOWN_SPEAKER)));
        const owner = unanimous ? singleKnown : this.handoffTailOwner(utterance, parts, turns, overlap, bounded);
        const single = owner !== undefined;
        const inferred = parts.some(part => part.speakerInferred) ||
          (single && turns.some(turn => turn.speakerId === UNKNOWN_SPEAKER));
        return {
          utteranceId: utterance.utteranceId,
          sourceUtteranceId: original.utteranceId,
          rawText: utterance.rawText,
          text: utterance.text,
          beginTime: utterance.beginTime,
          endTime: utterance.endTime,
          speakerId: owner ?? UNKNOWN_SPEAKER,
          // Keep the unidentified secondary even when the primary is kept: the
          // sentence observed another voice, and that must not be swallowed.
          secondarySpeakerIds: owner !== undefined ? visibleSecondaryIds(Array.from(observedSecondaries).sort(), owner) :
            Array.from(participants).sort(),
          confidence: single && !inferred ? Math.min(...parts.map(part => part.confidence ?? 0)) : 0,
          overlap,
          speakerInferred: inferred,
          speakerTextSpans,
        };
      });
      for (const part of units) {
        const previous = result[result.length - 1];
        if (previous !== undefined && previous.sourceUtteranceId === part.sourceUtteranceId &&
          previous.endTime === part.beginTime && previous.speakerId === part.speakerId &&
          previous.overlap === part.overlap && sameStrings(previous.secondarySpeakerIds, part.secondarySpeakerIds)) {
          const sourceBegin = previous.rawText.length, textBegin = previous.text.length;
          previous.speakerTextSpans?.push(...(part.speakerTextSpans ?? []).map(span => ({
            ...span, sourceBegin: span.sourceBegin + sourceBegin, sourceEnd: span.sourceEnd + sourceBegin,
            textBegin: span.textBegin + textBegin, textEnd: span.textEnd + textBegin,
            secondarySpeakerIds: span.secondarySpeakerIds.slice(),
          })));
          previous.text += part.text;
          previous.rawText += part.rawText;
          previous.endTime = part.endTime;
          previous.confidence = Math.min(previous.confidence ?? 0, part.confidence ?? 0);
          previous.speakerInferred = previous.speakerInferred || part.speakerInferred;
        } else {
          result.push(part);
        }
      }
    }
    for (const utterance of result) {
      const merged: DiarizedTranscriptTextSpan[] = [];
      for (const span of utterance.speakerTextSpans ?? []) {
        const previous = merged[merged.length - 1];
        if (previous !== undefined && previous.sourceEnd === span.sourceBegin &&
          previous.textEnd === span.textBegin && previous.speakerId === span.speakerId &&
          previous.speakerInferred === span.speakerInferred && previous.overlap === span.overlap &&
          previous.confidence === span.confidence && sameStrings(previous.secondarySpeakerIds, span.secondarySpeakerIds)) {
          previous.sourceEnd = span.sourceEnd;
          previous.textEnd = span.textEnd;
        } else merged.push(span);
      }
      utterance.speakerTextSpans = merged;
    }
    return result;
  }

  /**
   * Public window items: sentence units joined across adjacent ASR finals while
   * the same confirmed speaker continues and no other confirmed voice spoke in
   * between. UNKNOWN units never join. `sourceUtteranceIds` lists every source
   * final so callers can replace their provisional sentences.
   */
  aggregatedUtterances(throughTime: number = Number.POSITIVE_INFINITY): DiarizedTranscriptUtterance[] {
    const result: DiarizedTranscriptUtterance[] = [];
    for (const unit of this.sentenceUtterances(throughTime)) {
      const part: DiarizedTranscriptUtterance = { ...unit,
        secondarySpeakerIds: unit.secondarySpeakerIds.slice(),
        speakerTextSpans: (unit.speakerTextSpans ?? []).map(span =>
          ({ ...span, secondarySpeakerIds: span.secondarySpeakerIds.slice() })),
        sourceUtteranceIds: [unit.sourceUtteranceId] };
      const previous = result[result.length - 1];
      if (previous === undefined || !this.continuesSpeaker(previous, part)) {
        result.push(part);
        continue;
      }
      const sourceBegin = previous.rawText.length, textBegin = previous.text.length;
      const previousSpans = previous.speakerTextSpans ?? [], partSpans = part.speakerTextSpans ?? [];
      // Partial provenance would misstate ownership; keep spans only when both sides have them.
      previous.speakerTextSpans = previousSpans.length > 0 && partSpans.length > 0 ?
        previousSpans.concat(partSpans.map(span => ({ ...span,
          sourceBegin: span.sourceBegin + sourceBegin, sourceEnd: span.sourceEnd + sourceBegin,
          textBegin: span.textBegin + textBegin, textEnd: span.textEnd + textBegin }))) : [];
      previous.rawText += part.rawText;
      previous.text += part.text;
      previous.endTime = part.endTime;
      previous.confidence = Math.min(previous.confidence ?? 0, part.confidence ?? 0);
      previous.overlap = (previous.overlap ?? false) || (part.overlap ?? false);
      previous.speakerInferred = (previous.speakerInferred ?? false) || (part.speakerInferred ?? false);
      previous.secondarySpeakerIds = Array.from(new Set([...previous.secondarySpeakerIds,
        ...part.secondarySpeakerIds])).sort();
      const sources = previous.sourceUtteranceIds ?? [previous.sourceUtteranceId];
      if (!sources.includes(part.sourceUtteranceId)) sources.push(part.sourceUtteranceId);
      previous.sourceUtteranceIds = sources;
    }
    return result;
  }

  private continuesSpeaker(previous: DiarizedTranscriptUtterance, part: DiarizedTranscriptUtterance): boolean {
    if (previous.speakerId === UNKNOWN_SPEAKER || part.speakerId !== previous.speakerId) return false;
    if (part.beginTime < previous.endTime) return false;
    // Another confirmed voice between the two sentences ends the paragraph even
    // when it produced no recognised text of its own. UNKNOWN does not.
    return !this.turns.some(turn =>
      overlapMs(previous.endTime, part.beginTime, turn.beginTime, turn.endTime) > 0 &&
      ((turn.speakerId !== previous.speakerId && turn.speakerId !== UNKNOWN_SPEAKER) ||
        turn.secondarySpeakerIds.some(id =>
          id !== previous.speakerId && id !== UNKNOWN_SPEAKER && id !== 'UNKNOWN_SECONDARY')));
  }

  private alignedTextSpans(original: StoredUtterance, parts: DiarizedTranscriptUtterance[],
    alignment: TranscriptPresentationAlignment): DiarizedTranscriptTextSpan[] {
    const result: DiarizedTranscriptTextSpan[] = [];
    const tokenOffsets = [0];
    for (const token of original.tokens) tokenOffsets.push(tokenOffsets[tokenOffsets.length - 1] + token.length);
    for (let index = 1; index < alignment.sourceOffsets.length; index++) {
      const sourceBegin = alignment.sourceOffsets[index - 1], sourceEnd = alignment.sourceOffsets[index];
      let offset = 0;
      const owners = parts.filter(part => {
        const begin = offset;
        offset += part.rawText.length;
        return begin < sourceEnd && offset > sourceBegin;
      });
      let single = owners.length > 0 && owners.every(part => part.speakerId === owners[0].speakerId);
      // A rewritten grammar record is indivisible. Retain contrary acoustic
      // evidence even when no token start landed inside that short turn.
      const rewritten = tokenTextBoundaries([original.rawText.slice(sourceBegin, sourceEnd)],
        original.text.slice(alignment.textOffsets[index - 1], alignment.textOffsets[index])) === undefined;
      const acoustic: SpeakerTimelineTurn[] = [];
      if (rewritten) {
        const first = tokenOffsets.findIndex((offset, token) => token < original.tokens.length &&
          tokenOffsets[token + 1] > sourceBegin);
        const after = tokenOffsets.findIndex(offset => offset >= sourceEnd);
        const begin = original.tokenTimesMs[first];
        const end = original.tokenTimesMs[after] ?? original.endTime;
        acoustic.push(...this.turns.filter(turn => overlapMs(begin, end, turn.beginTime, turn.endTime) > 0));
        if (acoustic.some(turn => turn.speakerId !== UNKNOWN_SPEAKER &&
          turn.speakerId !== owners[0]?.speakerId)) single = false;
      }
      const speakerId = single ? owners[0].speakerId : UNKNOWN_SPEAKER;
      const secondary = new Set<string>();
      for (const part of owners) {
        if (part.speakerId !== speakerId) secondary.add(part.speakerId);
        for (const id of part.secondarySpeakerIds) if (id !== speakerId) secondary.add(id);
      }
      for (const turn of acoustic) {
        if (turn.speakerId !== speakerId) secondary.add(turn.speakerId);
        for (const id of turn.secondarySpeakerIds) if (id !== speakerId) secondary.add(id);
      }
      const inferred = owners.some(part => part.speakerInferred);
      result.push({ sourceBegin, sourceEnd,
        textBegin: alignment.textOffsets[index - 1], textEnd: alignment.textOffsets[index],
        speakerId, secondarySpeakerIds: Array.from(secondary).sort(),
        confidence: single && speakerId !== UNKNOWN_SPEAKER && !inferred ?
          Math.min(...owners.map(part => part.confidence ?? 0)) : 0,
        overlap: owners.some(part => part.overlap) || acoustic.some(turn => turn.overlap), speakerInferred: inferred });
    }
    return result;
  }

  commitThrough(endTime: number): DiarizedTranscriptUtterance[] {
    const result = this.sentenceUtterances(endTime);
    for (let i = this.utterances.length - 1; i >= 0; i--) {
      if ((this.utterances[i].audioEndTime ?? this.utterances[i].endTime) <= endTime) {
        this.utterances.splice(i, 1);
      }
    }
    // Keep a crossing utterance's timeline until the original ASR final is complete.
    let retainFrom = endTime;
    for (const utterance of this.utterances) retainFrom = Math.min(retainFrom, utterance.beginTime);
    for (let i = this.turns.length - 1; i >= 0; i--) {
      if (this.turns[i].endTime <= retainFrom) this.turns.splice(i, 1);
      else this.turns[i].beginTime = Math.max(this.turns[i].beginTime, retainFrom);
    }
    return result;
  }

  allTurns(): SpeakerTimelineTurn[] {
    return this.turns.map((turn) => ({
      beginTime: turn.beginTime,
      endTime: turn.endTime,
      speakerId: turn.speakerId,
      modelSpeakerId: turn.modelSpeakerId,
      secondarySpeakerIds: turn.secondarySpeakerIds.slice(),
      confidence: turn.confidence,
      overlap: turn.overlap,
      evidenceKey: turn.evidenceKey,
      secondaryEvidenceKeys: turn.secondaryEvidenceKeys?.slice(),
      secondaryEvidenceSpeakerIds: turn.secondaryEvidenceSpeakerIds?.slice(),
    }));
  }

  applySpeakerRemap(remap: Record<string, string>, fromTime: number = 0): DiarizationTranscriptUpdate[] {
    for (let i = 0; i < this.turns.length; i++) {
      if (this.turns[i].endTime < fromTime) continue;
      const turn = this.turns[i];
      turn.speakerId = remap[turn.speakerId] ?? turn.speakerId;
      turn.secondaryEvidenceSpeakerIds = (turn.secondaryEvidenceSpeakerIds ?? turn.secondarySpeakerIds)
        .map((speakerId: string): string => remap[speakerId] ?? speakerId);
      turn.secondarySpeakerIds = visibleSecondaryIds(turn.secondaryEvidenceSpeakerIds, turn.speakerId);
    }
    const updates: DiarizationTranscriptUpdate[] = [];
    for (let i = 0; i < this.utterances.length; i++) {
      const utterance = this.utterances[i];
      if (utterance.endTime < fromTime) continue;
      const assignment = this.assignmentFor(utterance.beginTime, utterance.endTime);
      if (assignment.speakerId === utterance.speakerId &&
        sameStrings(assignment.secondarySpeakerIds, utterance.secondarySpeakerIds)) continue;
      utterance.speakerId = assignment.speakerId;
      utterance.secondarySpeakerIds = assignment.secondarySpeakerIds;
      utterance.revision += 1;
      updates.push({
        utteranceId: utterance.utteranceId,
        revision: utterance.revision,
        speakerId: utterance.speakerId,
        secondarySpeakerIds: utterance.secondarySpeakerIds.slice(),
        beginTime: utterance.beginTime,
        endTime: utterance.endTime,
        confidence: assignment.confidence,
      });
    }
    return updates;
  }

  resolveUnknownSpan(evidenceKey: string, beginTime: number, endTime: number, speakerId: string,
    confidence: number, remap: Record<string, string>): void {
    if (endTime <= beginTime) return;
    const revised: SpeakerTimelineTurn[] = [];
    for (const turn of this.turns) {
      if (turn.evidenceKey !== evidenceKey || (remap[evidenceKey] ?? turn.speakerId) !== UNKNOWN_SPEAKER ||
        turn.overlap || (turn.secondaryEvidenceSpeakerIds ?? turn.secondarySpeakerIds).length > 0 ||
        overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) <= 0) {
        revised.push(turn);
        continue;
      }
      const start = Math.max(beginTime, turn.beginTime);
      const end = Math.min(endTime, turn.endTime);
      if (turn.beginTime < start) revised.push({ ...turn, endTime: start });
      revised.push({ ...turn, beginTime: start, endTime: end, speakerId, confidence, evidenceKey: undefined });
      if (end < turn.endTime) revised.push({ ...turn, beginTime: end });
    }
    this.turns.splice(0, this.turns.length, ...revised);
  }

  // Used only at commit, after identity resolution and before the final remap.
  // A new native boundary may split a mistaken single identity; it must not erase
  // UNKNOWN, overlap, or even a brief already-distinct known speaker.
  refineSingleSpeakerSpan(beginTime: number, cutTime: number, endTime: number,
    leftId: string, rightId: string, leftConfidence: number, rightConfidence: number,
    remap: Record<string, string>): void {
    if (cutTime <= beginTime || cutTime >= endTime || leftId === rightId) return;
    const covered = this.turns.filter(turn => overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) > 0);
    const ids = new Set(covered.map(turn => remap[turn.evidenceKey ?? ''] ?? turn.speakerId));
    if (ids.size !== 1 || (!ids.has(leftId) && !ids.has(rightId)) || ids.has(UNKNOWN_SPEAKER) ||
      covered.some(turn => turn.overlap || (turn.secondaryEvidenceSpeakerIds ?? turn.secondarySpeakerIds).length > 0)) return;
    const revised: SpeakerTimelineTurn[] = [];
    for (const turn of this.turns) {
      const cuts = [turn.beginTime, ...[beginTime, cutTime, endTime].filter(time =>
        time > turn.beginTime && time < turn.endTime), turn.endTime].sort((a, b) => a - b);
      for (let index = 1; index < cuts.length; index++) {
        const start = cuts[index - 1];
        const end = cuts[index];
        const part: SpeakerTimelineTurn = { ...turn, beginTime: start, endTime: end };
        if (start >= beginTime && end <= endTime) {
          part.speakerId = start < cutTime ? leftId : rightId;
          part.confidence = start < cutTime ? leftConfidence : rightConfidence;
          // This committed child is supported by its own PCM, not the old parent.
          part.evidenceKey = undefined;
        }
        revised.push(part);
      }
    }
    this.turns.splice(0, this.turns.length, ...revised);
  }

  applyEvidenceRemap(remap: Record<string, string>, fromTime: number = 0,
    confidences: Record<string, number> = {}): DiarizationTranscriptUpdate[] {
    for (let index = 0; index < this.turns.length; index++) {
      const turn = this.turns[index];
      if (turn.endTime < fromTime) continue;
      if (turn.evidenceKey !== undefined) {
        turn.speakerId = remap[turn.evidenceKey] ?? turn.speakerId;
        turn.confidence = confidences[turn.evidenceKey] ?? turn.confidence;
      }
      const evidenceKeys = turn.secondaryEvidenceKeys ?? [];
      turn.secondaryEvidenceSpeakerIds = (turn.secondaryEvidenceSpeakerIds ?? turn.secondarySpeakerIds)
        .map((speakerId: string, secondaryIndex: number): string =>
          remap[evidenceKeys[secondaryIndex]] ?? speakerId);
      turn.secondarySpeakerIds = visibleSecondaryIds(turn.secondaryEvidenceSpeakerIds, turn.speakerId);
    }
    const updates: DiarizationTranscriptUpdate[] = [];
    for (let index = 0; index < this.utterances.length; index++) {
      const utterance = this.utterances[index];
      if (utterance.endTime < fromTime) continue;
      const assignment = this.assignmentFor(utterance.beginTime, utterance.endTime);
      if (assignment.speakerId === utterance.speakerId &&
        sameStrings(assignment.secondarySpeakerIds, utterance.secondarySpeakerIds)) continue;
      utterance.speakerId = assignment.speakerId;
      utterance.secondarySpeakerIds = assignment.secondarySpeakerIds;
      utterance.revision += 1;
      updates.push({
        utteranceId: utterance.utteranceId,
        revision: utterance.revision,
        speakerId: utterance.speakerId,
        secondarySpeakerIds: utterance.secondarySpeakerIds.slice(),
        beginTime: utterance.beginTime,
        endTime: utterance.endTime,
        confidence: assignment.confidence,
      });
    }
    return updates;
  }

  private intersectsAny(utterance: StoredUtterance, turns: SpeakerTimelineTurn[]): boolean {
    for (let i = 0; i < turns.length; i++) {
      if (overlapMs(utterance.beginTime, utterance.endTime,
        turns[i].beginTime, turns[i].endTime) > 0) return true;
    }
    return false;
  }

  private assignmentFor(beginTime: number, endTime: number): {
    speakerId: string;
    secondarySpeakerIds: string[];
    confidence: number;
  } {
    const participants = new Set<string>();
    let overlap = false;
    let unidentified = false;
    let confidence = 1;
    for (let i = 0; i < this.turns.length; i++) {
      const turn = this.turns[i];
      const duration = overlapMs(beginTime, endTime, turn.beginTime, turn.endTime);
      if (duration <= 0) continue;
      participants.add(turn.speakerId);
      confidence = Math.min(confidence, turn.confidence ?? 0);
      // 更新通道比"句子显示"更保守：只要还看到未定的次说话人就不给确定身份。
      // 只放开两条：#77 需要的"同人次说话人不算冲突"与"单人会话的重叠是误报"。
      const others = turn.secondarySpeakerIds.filter(id => id !== turn.speakerId);
      if (others.some(id => id === UNKNOWN_SPEAKER || id === 'UNKNOWN_SECONDARY')) unidentified = true;
      const sameSpeakerOverlap = turn.secondarySpeakerIds.length > 0 && others.length === 0;
      overlap = overlap || (!!turn.overlap && !sameSpeakerOverlap) || others.length > 0;
      for (let j = 0; j < turn.secondarySpeakerIds.length; j++) {
        participants.add(turn.secondarySpeakerIds[j]);
      }
    }
    const effectiveOverlap = overlap && this.knownSpeakerIds().length > 1;
    const single = participants.size === 1 && !participants.has(UNKNOWN_SPEAKER) &&
      !participants.has('UNKNOWN_SECONDARY') && !effectiveOverlap && !unidentified;
    const speakerId = single ? Array.from(participants)[0] : UNKNOWN_SPEAKER;
    return {
      speakerId,
      secondarySpeakerIds: single ? [] : Array.from(participants).sort(),
      confidence: single ? confidence : 0,
    };
  }

  // Streaming ASR stamps a token when it is emitted, after its audio. A token in a
  // non-speech gap therefore belongs to the known speech that ended just before it,
  // within the measured emission lag. Ambiguous or UNKNOWN speech stays unowned, and
  // so does overlapped speech: several voices end together, so the bounded backfill decides.
  private turnAt(timeMs: number): SpeakerTimelineTurn | undefined {
    for (let i = this.turns.length - 1; i >= 0; i--) {
      if (timeMs >= this.turns[i].beginTime && timeMs < this.turns[i].endTime) {
        return this.turns[i];
      }
    }
    // A turn cut at the inferred-evidence end did not necessarily end there.
    if (timeMs > this.evidenceEndTime) return undefined;
    let previousEnd = -Infinity;
    for (const turn of this.turns) {
      if (turn.endTime <= timeMs) previousEnd = Math.max(previousEnd, turn.endTime);
    }
    if (timeMs - previousEnd > MAX_TOKEN_EMISSION_LAG_MS) return undefined;
    const ending = this.turns.filter(turn => turn.endTime === previousEnd);
    if (ending.some(turn => (turn.overlap ?? false) || turn.secondarySpeakerIds.length > 0)) return undefined;
    if (new Set(ending.map(turn => turn.speakerId)).size !== 1) return undefined;
    const speakerId = ending[0].speakerId;
    return speakerId === UNKNOWN_SPEAKER || speakerId === 'UNKNOWN_SECONDARY' ? undefined : ending[0];
  }

  private splitByTokenSpeaker(utterance: StoredUtterance,
    textBoundaries: number[], merge: boolean = true): DiarizedTranscriptUtterance[] {
    const result: DiarizedTranscriptUtterance[] = [];
    let groupStart = 0;
    let active = this.turnAt(utterance.tokenTimesMs[0]);
    for (let index = 1; index <= utterance.tokens.length; index++) {
      const next = index < utterance.tokens.length ?
        this.turnAt(utterance.tokenTimesMs[index]) : undefined;
      const same = index < utterance.tokens.length &&
        (next?.speakerId ?? UNKNOWN_SPEAKER) === (active?.speakerId ?? UNKNOWN_SPEAKER);
      if (same) continue;
      const beginTime = groupStart === 0 ? utterance.beginTime : utterance.tokenTimesMs[groupStart];
      const endTime = index < utterance.tokens.length ?
        utterance.tokenTimesMs[index] : utterance.endTime;
      // Secondary/overlap changes annotate speech; they are not primary speaker
      // boundaries. Keep the exact intervals in allTurns() and summarize every
      // overlapping interval here, including those between token timestamps.
      const secondarySpeakerIds = new Set<string>(active?.secondarySpeakerIds ?? []);
      let overlap = active?.overlap ?? secondarySpeakerIds.size > 0;
      for (const turn of this.turns) {
        if (overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) <= 0) continue;
        for (const id of turn.secondarySpeakerIds) {
          if (id !== (active?.speakerId ?? UNKNOWN_SPEAKER) ||
            (active?.speakerId ?? UNKNOWN_SPEAKER) === UNKNOWN_SPEAKER) secondarySpeakerIds.add(id);
        }
        overlap = overlap || (turn.overlap ?? turn.secondarySpeakerIds.length > 0);
      }
      result.push({
        utteranceId: result.length === 0 ? utterance.utteranceId :
          `${utterance.utteranceId}.${result.length + 1}`,
        sourceUtteranceId: utterance.utteranceId,
        rawText: utterance.tokens.slice(groupStart, index).join(''),
        text: utterance.text.slice(textBoundaries[groupStart], textBoundaries[index]),
        beginTime,
        endTime,
        speakerId: active?.speakerId ?? UNKNOWN_SPEAKER,
        secondarySpeakerIds: Array.from(secondarySpeakerIds),
        confidence: active?.confidence ?? 0,
        overlap,
      });
      groupStart = index;
      active = next;
    }
    return this.backfillUnknown(result, merge);
  }

  private backfillUnknown(parts: DiarizedTranscriptUtterance[], merge: boolean = true): DiarizedTranscriptUtterance[] {
    const resolved = parts.map((part, index): DiarizedTranscriptUtterance => {
      const duration = part.endTime - part.beginTime;
      if (part.speakerId !== UNKNOWN_SPEAKER || duration < 0 || duration > MAX_UNKNOWN_BACKFILL_MS ||
        part.endTime > this.evidenceEndTime || this.blocksBackfill(part)) return part;
      const previous = index > 0 ? parts[index - 1] : undefined;
      const next = index + 1 < parts.length ? parts[index + 1] : undefined;
      if (previous !== undefined && next !== undefined && previous.speakerId !== next.speakerId) return part;
      if ([previous, next].some(neighbour => neighbour !== undefined &&
        this.blocksBackfill(neighbour))) return part;
      const speakerId = previous?.speakerId ?? next?.speakerId;
      if (speakerId === undefined || speakerId === UNKNOWN_SPEAKER) return part;
      let evidenceBegin = part.beginTime;
      if (duration === 0) {
        // The last token's start can equal the public end timestamp. It has no
        // interval of its own; require recent acoustic support, not just an old
        // paragraph label, before keeping this terminal text with its neighbour.
        if (next !== undefined || previous === undefined || previous.endTime !== part.beginTime) return part;
        evidenceBegin = Math.max(previous.beginTime, part.beginTime - MAX_UNKNOWN_BACKFILL_MS);
        if (!this.turns.some(turn => turn.speakerId === speakerId &&
          overlapMs(evidenceBegin, part.endTime, turn.beginTime, turn.endTime) > 0)) return part;
      }
      // Preserve real short turns even when no token timestamp landed in them.
      if (this.turns.some(turn => overlapMs(evidenceBegin, part.endTime, turn.beginTime, turn.endTime) > 0 &&
        ((turn.speakerId !== UNKNOWN_SPEAKER && turn.speakerId !== speakerId) ||
          this.blocksBackfill(turn)))) return part;
      return { ...part, speakerId, confidence: 0, speakerInferred: true };
    });
    if (!merge) return resolved;
    const merged: DiarizedTranscriptUtterance[] = [];
    for (const part of resolved) {
      const previous = merged[merged.length - 1];
      if (previous !== undefined && previous.speakerId === part.speakerId) {
        previous.rawText += part.rawText;
        previous.text += part.text;
        previous.endTime = part.endTime;
        previous.confidence = Math.min(previous.confidence ?? 0, part.confidence ?? 0);
        previous.speakerInferred = previous.speakerInferred || part.speakerInferred;
        previous.overlap = previous.overlap || part.overlap;
        previous.secondarySpeakerIds = Array.from(new Set([...previous.secondarySpeakerIds,
          ...part.secondarySpeakerIds]));
      } else {
        merged.push({ ...part, secondarySpeakerIds: part.secondarySpeakerIds.slice(),
          utteranceId: merged.length === 0 ? part.sourceUtteranceId :
            `${part.sourceUtteranceId}.${merged.length + 1}` });
      }
    }
    return merged;
  }

  /** 本次会话到目前为止解析出的已知身份；单人会话判定用它。 */
  private knownSpeakerIds(): string[] {
    const ids = new Set<string>();
    for (const turn of this.turns) {
      if (turn.speakerId !== UNKNOWN_SPEAKER && turn.speakerId !== 'UNKNOWN_SECONDARY') ids.add(turn.speakerId);
    }
    return Array.from(ids);
  }

  private blocksBackfillWith(secondary: string[], overlap: boolean): boolean {
    return secondary.some(id => id !== 'UNKNOWN' && id !== 'UNKNOWN_SECONDARY') ||
      (overlap && secondary.length === 0);
  }

  private blocksBackfill(part: SpeakerTimelineTurn): boolean {
    // An unidentified secondary voice does not establish a different primary
    // identity. Preserve that uncertainty in the merged text and raw timeline.
    return part.secondarySpeakerIds.some(id => id !== 'UNKNOWN' && id !== 'UNKNOWN_SECONDARY') ||
      ((part.overlap ?? false) && part.secondarySpeakerIds.length === 0);
  }

  private unsplitUtterance(utterance: StoredUtterance): DiarizedTranscriptUtterance {
    const assignment = this.assignmentFor(utterance.beginTime, utterance.endTime);
    // 文本对不回 token（ITN / 词法改写没有来源记录）时，整句的归属只看声学：这句区间内
    // 只有一个已知角色、无重叠无未知，归属就是它，不需要逐字对齐——对齐只在要**切分**
    // 文字时才有意义。此前这里一律给 UNKNOWN，让填单场景里凡带数字、电话、证件号（必经
    // ITN 改写）的句子全部落成「其他角色」（客户 #29：机主第一句"我是角色112345678910"
    // 真机 -1、次说话人 [S2]）。多人同句、重叠或未知仍按 assignmentFor 给 UNKNOWN。
    const owned = assignment.speakerId !== UNKNOWN_SPEAKER;
    return {
      utteranceId: utterance.utteranceId,
      sourceUtteranceId: utterance.utteranceId,
      rawText: utterance.rawText,
      text: utterance.text,
      beginTime: utterance.beginTime,
      endTime: utterance.endTime,
      speakerId: owned ? assignment.speakerId : UNKNOWN_SPEAKER,
      secondarySpeakerIds: assignment.secondarySpeakerIds.slice(),
      confidence: owned ? assignment.confidence : 0,
      overlap: this.hasOverlap(utterance.beginTime, utterance.endTime),
    };
  }

  private hasOverlap(beginTime: number, endTime: number): boolean {
    for (let index = 0; index < this.turns.length; index++) {
      const turn = this.turns[index];
      if ((turn.overlap ?? turn.secondarySpeakerIds.length > 0) &&
        overlapMs(beginTime, endTime, turn.beginTime, turn.endTime) > 0) return true;
    }
    return false;
  }
}
