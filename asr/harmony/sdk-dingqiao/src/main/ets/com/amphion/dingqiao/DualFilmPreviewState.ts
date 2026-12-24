import { provisionalTranscriptAfter } from './diarization/SpeakerDiarizationTranscriptState';

export interface DualPreviewPiece {
  rawText: string;
  tokens: string[];
  timesMs: number[];
  endSample?: number;
}

/** Fast-recognizer hypotheses remain revisable until the target branch commits. */
export class DualFilmPreviewState {
  private pieces: DualPreviewPiece[] = [];
  private current?: DualPreviewPiece;
  private committed: number = 0;

  update(piece: DualPreviewPiece, final: boolean): void {
    const frozen: DualPreviewPiece = { rawText: piece.rawText,
      tokens: piece.tokens.slice(), timesMs: piece.timesMs.slice(), endSample: piece.endSample };
    if (final) {
      if (frozen.rawText.length > 0) this.pieces.push(frozen);
      this.current = undefined;
    } else this.current = frozen;
    this.trim();
  }

  commit(endSample: number): void {
    if (endSample < this.committed) throw new Error('Target commit clock moved backwards');
    this.committed = endSample;
    this.trim();
  }

  private trim(): void {
    this.pieces = this.pieces.filter((piece: DualPreviewPiece): boolean =>
      piece.endSample === undefined || piece.endSample > this.committed);
    if (this.current?.endSample !== undefined && this.current.endSample <= this.committed) this.current = undefined;
  }

  text(): string {
    let text = '';
    for (const piece of this.pieces) text += provisionalTranscriptAfter(
      piece.rawText, piece.tokens, piece.timesMs, this.committed / 16) ?? '';
    const current = this.current;
    if (current !== undefined) text += provisionalTranscriptAfter(
      current.rawText, current.tokens, current.timesMs, this.committed / 16) ?? '';
    return text.trim();
  }

  clear(): void { this.pieces = []; this.current = undefined; }
}
