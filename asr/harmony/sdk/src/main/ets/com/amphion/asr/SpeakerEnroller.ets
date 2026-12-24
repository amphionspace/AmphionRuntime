import { fileIo } from '@kit.CoreFileKit';
import {
  OnlineStream,
  readWaveFromBinary,
  Samples,
  SpeakerEmbeddingExtractor,
  SpeakerEmbeddingExtractorConfig
} from 'sherpa_onnx';

const SPEAKER_SAMPLE_RATE_HZ: number = 16000;

export class SpeakerEnroller {
  private modelPath: string;
  private extractor: SpeakerEmbeddingExtractor;
  private context?: Context;
  private ownsExtractor: boolean;
  private closed: boolean = false;

  constructor(modelPath: string, numThreads: number = 1, context?: Context, extractor?: SpeakerEmbeddingExtractor) {
    if (modelPath.trim().length === 0) throw new Error('SpeakerEnroller modelPath must not be blank');
    this.modelPath = modelPath;
    this.context = context;
    if (extractor !== undefined) {
      // Reuse a pooled extractor (shared with the recognition path) so the ~38 MB model loads once.
      this.extractor = extractor;
      this.ownsExtractor = false;
    } else {
      const config = new SpeakerEmbeddingExtractorConfig();
      config.model = modelPath;
      config.numThreads = numThreads;
      config.debug = false;
      // rawfile 加载器只能吃 rawfile 相对路径;把 resourceManager 传给一个绝对路径会让 native 端
      // 按 rawfile 找不到而 abort(与 Runtime.getOrCreateSpeakerExtractor 同一守卫,也与下方 readWaveSamples 一致)。
      const rm = modelPath.startsWith('/') ? undefined : context?.resourceManager;
      this.extractor = new SpeakerEmbeddingExtractor(config, rm);
      this.ownsExtractor = true;
    }
  }

  get embeddingDim(): number {
    return this.extractor.dim;
  }

  enroll(segments: Float32Array[], sampleRate: number = SPEAKER_SAMPLE_RATE_HZ): Float32Array {
    this.ensureOpen();
    if (segments.length === 0) throw new Error('enroll() needs at least 1 segment');
    if (sampleRate !== SPEAKER_SAMPLE_RATE_HZ) throw new Error('SpeakerEnroller only supports 16 kHz PCM');
    const embeddings: Float32Array[] = [];
    for (let i = 0; i < segments.length; i++) {
      if (segments[i].length === 0) continue;
      embeddings.push(this.computeEmbedding(segments[i], sampleRate));
    }
    if (embeddings.length === 0) throw new Error('all enrollment segments are empty');
    return meanNormalize(embeddings, this.extractor.dim);
  }

  /** 每份样本的独立归一化嵌入（缺陷 #97：多模板取最大，不合并质心）。 */
  enrollFileTemplates(audioPaths: string[]): Float32Array[] {
    this.ensureOpen();
    if (audioPaths.length === 0) throw new Error('enrollFileTemplates() needs at least 1 audio path');
    const out: Float32Array[] = [];
    for (let i = 0; i < audioPaths.length; i++) {
      const segment = this.readWaveSamples(audioPaths[i]);
      if (segment.length === 0) continue;
      out.push(this.computeEmbedding(segment, SPEAKER_SAMPLE_RATE_HZ));
    }
    if (out.length === 0) throw new Error('all enrollment segments are empty');
    return out;
  }

  mergeTemplates(templates: Float32Array[]): Float32Array {
    return meanNormalize(templates, this.extractor.dim);
  }

  async templatesAsync(paths: string[]): Promise<Float32Array[]> {
    this.ensureOpen();
    const templates: Float32Array[] = [];
    for (let i = 0; i < paths.length; i++) {
      const pcm = this.readWaveSamples(paths[i]);
      const count = Math.ceil(pcm.length / (8 * SPEAKER_SAMPLE_RATE_HZ));
      const parts: Float32Array[] = [];
      for (let j = 0; j < count; j++) {
        await new Promise<void>((resolve) => { setTimeout((): void => { resolve(); }, 16); });
        const part = pcm.slice(Math.floor(j * pcm.length / count), Math.floor((j+1) * pcm.length / count));
        parts.push(this.computeEmbedding(part, SPEAKER_SAMPLE_RATE_HZ));
      }
      templates.push(count === 1 ? parts[0] : this.mergeTemplates(parts));
    }
    return templates;
  }

  enrollFiles(audioPaths: string[]): Float32Array {
    this.ensureOpen();
    if (audioPaths.length === 0) throw new Error('enrollFiles() needs at least 1 audio path');
    const segments: Float32Array[] = [];
    for (let i = 0; i < audioPaths.length; i++) {
      segments.push(this.readWaveSamples(audioPaths[i]));
    }
    return this.enroll(segments, SPEAKER_SAMPLE_RATE_HZ);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    // A pooled extractor belongs to AmphionRuntime and is released by unloadModel()/unloadRuntime().
    if (this.ownsExtractor) this.extractor.close();
  }

  private ensureOpen(): void {
    if (this.closed) throw new Error('SpeakerEnroller is closed');
  }

  private computeEmbedding(samples: Float32Array, sampleRate: number): Float32Array {
    const stream: OnlineStream = this.extractor.createStream();
    try {
      const wave: Samples = { samples: samples, sampleRate: sampleRate } as Samples;
      stream.acceptWaveform(wave);
      return this.extractor.compute(stream);
    } finally {
      stream.close();
    }
  }

  private readWaveSamples(path: string): Float32Array {
    if (this.context !== undefined && !path.startsWith('/')) {
      const rawData: Uint8Array = this.context.resourceManager.getRawFileContentSync(path);
      const rawWave = readWaveFromBinary(rawData) as Samples;
      if (rawWave.sampleRate !== SPEAKER_SAMPLE_RATE_HZ) throw new Error(`voiceprint sample ${path} must be 16 kHz`);
      return rawWave.samples;
    }
    const fp = fileIo.openSync(path);
    try {
      const stat = fileIo.statSync(fp.fd);
      const buffer = new ArrayBuffer(stat.size);
      fileIo.readSync(fp.fd, buffer);
      const wave = readWaveFromBinary(new Uint8Array(buffer)) as Samples;
      if (wave.sampleRate !== SPEAKER_SAMPLE_RATE_HZ) throw new Error(`voiceprint sample ${path} must be 16 kHz`);
      return wave.samples;
    } finally {
      fileIo.closeSync(fp);
    }
  }
}

function meanNormalize(embeddings: Float32Array[], dim: number): Float32Array {
  const out = new Float32Array(dim);
  for (let i = 0; i < embeddings.length; i++) {
    const embedding = embeddings[i];
    for (let j = 0; j < Math.min(dim, embedding.length); j++) {
      out[j] += embedding[j];
    }
  }
  for (let j = 0; j < dim; j++) out[j] /= embeddings.length;
  let norm = 0;
  for (let j = 0; j < dim; j++) norm += out[j] * out[j];
  norm = Math.sqrt(norm);
  if (norm > 0) {
    for (let j = 0; j < dim; j++) out[j] /= norm;
  }
  return out;
}
