import { SpeakerDiarizationTranscriptState, DiarizationTranscriptInput,
  SpeakerTimelineTurn } from './diarization/SpeakerDiarizationTranscriptState';

export interface ParallelTextDecision {
  rawText: string;
  text: string;
  changed: boolean;
  uncertain: boolean;
  rejected: boolean;
}

/** Reuses token-byte decoding, emission-time attribution and bounded UNKNOWN
 * rules. Only explicitly identified, non-overlapping non-target spans are cut. */
export function resolveParallelTargetText(input: DiarizationTranscriptInput,
  turns: SpeakerTimelineTurn[]): ParallelTextDecision {
  // A lexical ITN rewrite can remove character-level provenance. If every
  // original token is already directly owned by a non-target solo turn, its
  // rewritten text has the same source; no acoustic UNKNOWN is inferred away.
  if (input.rawText.length > 0 && input.text !== input.rawText) {
    const sourceOnly = resolveParallelTargetText({ ...input, text: input.rawText,
      textNormalization: undefined }, turns);
    if (sourceOnly.rejected) return { rawText: '', text: '', changed: true,
      uncertain: false, rejected: input.text.trim().length > 0 };
  }
  const state = new SpeakerDiarizationTranscriptState();
  state.applySpeakerTurns(turns);
  state.addUtterance(input);
  const units = state.sentenceUtterances(input.audioEndTime ?? input.endTime);
  let rawText = ''; let text = ''; let uncertain = false;
  for (const unit of units) {
    const spans = unit.speakerTextSpans ?? [];
    if (spans.length === 0) {
      const other = unit.speakerId === 'S2' && !unit.overlap &&
        unit.secondarySpeakerIds.length === 0 && !unit.speakerInferred;
      if (!other) {
        rawText += unit.rawText; text += unit.text;
        uncertain = uncertain || unit.speakerId !== 'S1' || unit.overlap ||
          unit.secondarySpeakerIds.length > 0 || unit.speakerInferred === true;
      }
      continue;
    }
    let sourcePosition = 0; let textPosition = 0;
    for (const span of spans) {
      // Unmapped provenance is retained as unknown, not silently deleted.
      if (span.sourceBegin > sourcePosition || span.textBegin > textPosition) {
        rawText += unit.rawText.slice(sourcePosition, span.sourceBegin);
        text += unit.text.slice(textPosition, span.textBegin); uncertain = true;
      }
      const other = span.speakerId === 'S2' && !span.overlap &&
        span.secondarySpeakerIds.length === 0 && !span.speakerInferred;
      if (!other) {
        rawText += unit.rawText.slice(span.sourceBegin, span.sourceEnd);
        text += unit.text.slice(span.textBegin, span.textEnd);
        uncertain = uncertain || span.speakerId !== 'S1' || span.overlap ||
          span.secondarySpeakerIds.length > 0 || span.speakerInferred;
      }
      sourcePosition = span.sourceEnd; textPosition = span.textEnd;
    }
    if (sourcePosition < unit.rawText.length || textPosition < unit.text.length) {
      rawText += unit.rawText.slice(sourcePosition); text += unit.text.slice(textPosition); uncertain = true;
    }
  }
  if (units.length === 0) return { rawText: input.rawText, text: input.text,
    changed: false, uncertain: input.text.length > 0, rejected: false };
  return { rawText, text, changed: rawText !== input.rawText || text !== input.text,
    uncertain, rejected: input.text.length > 0 && text.trim().length === 0 };
}
