import { AmphionRuntime } from 'amphion_asr';
import { Samples, SpeakerEmbeddingExtractor } from 'sherpa_onnx';
import { DingqiaoSpeakerModelAssets } from './DingqiaoSpeakerModelAssets';

/** Public similarity remains the registered ERes2Net cosine, independent of FiLM activity cues. */
export class V95SpeakerVerifier {
  private extractor?: SpeakerEmbeddingExtractor;
  private context: Context;
  private templates: Float32Array[];

  constructor(context: Context, templates: Float32Array[]) {
    if (templates.length === 0) throw new Error('voiceprint templates are required');
    this.context = context;
    this.templates = templates.map((template: Float32Array): Float32Array => template.slice());
  }

  async score(samples: Float32Array): Promise<number | undefined> {
    if (samples.length === 0) return undefined;
    if (this.extractor === undefined) {
      this.extractor = AmphionRuntime.getOrCreateSpeakerExtractor(
        this.context, DingqiaoSpeakerModelAssets.bundledPath(), 1);
    }
    const extractor = this.extractor;
    const stream = extractor.createStream();
    try {
      stream.acceptWaveform({ samples: samples, sampleRate: 16000 } as Samples);
      if (!extractor.isReady(stream)) return undefined;
      const embedding = await extractor.computeAsync(stream);
      let best: number | undefined = undefined;
      for (const template of this.templates) {
        if (template.length !== embedding.length) throw new Error('voiceprint dimension mismatch');
        let dot = 0;
        let left = 0;
        let right = 0;
        for (let i = 0; i < embedding.length; i++) {
          dot += embedding[i] * template[i];
          left += embedding[i] * embedding[i];
          right += template[i] * template[i];
        }
        if (left === 0 || right === 0) continue;
        const similarity = dot / Math.sqrt(left * right);
        if (Number.isFinite(similarity) && (best === undefined || similarity > best)) best = similarity;
      }
      return best;
    } finally {
      stream.close();
    }
  }
}
