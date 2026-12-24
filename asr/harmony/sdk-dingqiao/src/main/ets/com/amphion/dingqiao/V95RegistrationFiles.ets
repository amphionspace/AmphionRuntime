import { fileIo as fs } from '@kit.CoreFileKit';
import { registrationPcmFromWav, registrationPcmFromS16le, V95_MAX_REGISTRATION_SAMPLES } from './V95RegistrationPcm';

/** samplePaths 与 SpeakerEnroller 一致：有 context 的相对路径为 rawfile。不记录路径或音频。 */
export function readV95RegistrationPcm(samplePaths: string[], context?: Context): Float32Array {
  const out = new Float32Array(V95_MAX_REGISTRATION_SAMPLES);
  let used = 0;
  for (let i = 0; i < samplePaths.length && used < out.length; i++) {
    let raw: ArrayBuffer;
    const path = samplePaths[i];
    if (context !== undefined && !path.startsWith('/')) {
      const bytes = context.resourceManager.getRawFileContentSync(path);
      raw = new ArrayBuffer(bytes.byteLength);
      new Uint8Array(raw).set(bytes);
    } else {
      const fp = fs.openSync(path);
      try {
        const size = fs.statSync(fp.fd).size;
        // 注册文件读取上限，防止不可信 WAV 元数据导致无界分配。
        if (size > 64 * 1024 * 1024) throw new Error('V95_WAV_FILE_TOO_LARGE');
        raw = new ArrayBuffer(size);
        if (fs.readSync(fp.fd, raw) !== size) throw new Error('V95_WAV_SHORT_READ');
      } finally { fs.closeSync(fp.fd); }
    }
    // WAV 由 RIFF/WAVE magic 校验，不限制文件扩展名；仅 .pcm 显式使用无头 S16LE。
    const lower = path.toLowerCase();
    const pcm = lower.endsWith('.pcm') ? registrationPcmFromS16le(raw, out.length - used) :
      registrationPcmFromWav(raw, out.length - used);
    out.set(pcm, used);
    used += pcm.length;
  }
  if (used === 0) throw new Error('V95_REGISTRATION_PCM_EMPTY');
  return out.slice(0, used);
}
