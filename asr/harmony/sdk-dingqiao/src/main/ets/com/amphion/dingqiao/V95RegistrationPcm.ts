/** 独立 PCM 格式；绝不接受 embedding.bin。所有样本为真实 16 kHz 单声道归一化 PCM。 */
export const V95_MAX_REGISTRATION_SAMPLES: number = 960000;
export function boundRegistrationPcm(pcm: Float32Array): Float32Array {
  if (pcm.length === 0) throw new Error('V95_REGISTRATION_PCM_EMPTY');
  const out = pcm.slice(0, V95_MAX_REGISTRATION_SAMPLES);
  for (let i = 0; i < out.length; i++) {
    if (!Number.isFinite(out[i]) || Math.abs(out[i]) > 1) throw new Error('V95_REGISTRATION_PCM_INVALID');
  }
  return out;
}
export function encodeRegistrationPcm(pcm: Float32Array): ArrayBuffer {
  const samples = boundRegistrationPcm(pcm);
  const raw = new ArrayBuffer(16 + samples.length * 4);
  const v = new DataView(raw);
  v.setUint32(0, 0x50353956, true); // V95P
  v.setUint32(4, 1, true);
  v.setUint32(8, 16000, true);
  v.setUint32(12, samples.length, true);
  for (let i = 0; i < samples.length; i++) v.setFloat32(16 + i * 4, samples[i], true);
  return raw;
}
export function decodeRegistrationPcm(raw: ArrayBuffer): Float32Array {
  if (raw.byteLength < 20 || raw.byteLength > 16 + V95_MAX_REGISTRATION_SAMPLES * 4) throw new Error('V95_REGISTRATION_PCM_CORRUPT');
  const v = new DataView(raw);
  const n = v.getUint32(12, true);
  if (v.getUint32(0, true) !== 0x50353956 || v.getUint32(4, true) !== 1 ||
    v.getUint32(8, true) !== 16000 || n === 0 || n > V95_MAX_REGISTRATION_SAMPLES ||
    raw.byteLength !== 16 + n * 4) throw new Error('V95_REGISTRATION_PCM_CORRUPT');
  const out = new Float32Array(n);
  for (let i = 0; i < n; i++) out[i] = v.getFloat32(16 + i * 4, true);
  return boundRegistrationPcm(out);
}

/** RIFF/WAVE PCM16 或 IEEE float32；拒绝隐式重采样/混音，支持附加块和奇数字节填充。 */
export function registrationPcmFromWav(raw: ArrayBuffer, limit: number = V95_MAX_REGISTRATION_SAMPLES): Float32Array {
  const v = new DataView(raw);
  if (!Number.isInteger(limit) || limit < 1 || limit > V95_MAX_REGISTRATION_SAMPLES) throw new Error('V95_PCM_LIMIT_INVALID');
  if (raw.byteLength < 12 || v.getUint32(0, false) !== 0x52494646 ||
    v.getUint32(8, false) !== 0x57415645) throw new Error('V95_WAV_INVALID');
  const end = v.getUint32(4, true) + 8;
  if (end > raw.byteLength || end < 12) throw new Error('V95_WAV_TRUNCATED');
  let format = 0;
  let bits = 0;
  let start = -1;
  let size = 0;
  for (let pos = 12; pos < end;) {
    if (pos + 8 > end) throw new Error('V95_WAV_TRUNCATED');
    const tag = v.getUint32(pos, false);
    const len = v.getUint32(pos + 4, true);
    const next = pos + 8 + len;
    if (next + len % 2 > end) throw new Error('V95_WAV_TRUNCATED');
    if (tag === 0x666d7420) {
      if (len < 16 || format !== 0) throw new Error('V95_WAV_FORMAT_INVALID');
      format = v.getUint16(pos + 8, true);
      bits = v.getUint16(pos + 22, true);
      const align = bits / 8;
      if (v.getUint16(pos + 10, true) !== 1 || v.getUint32(pos + 12, true) !== 16000 ||
        !((format === 1 && bits === 16) || (format === 3 && bits === 32)) ||
        v.getUint16(pos + 20, true) !== align || v.getUint32(pos + 16, true) !== 16000 * align) {
        throw new Error('V95_WAV_REQUIRES_MONO_16KHZ_PCM16_OR_FLOAT32');
      }
    } else if (tag === 0x64617461) {
      if (start !== -1) throw new Error('V95_WAV_MULTIPLE_DATA');
      start = pos + 8;
      size = len;
    }
    pos = next + len % 2;
  }
  if (format === 0 || start < 0 || size === 0 || size % (bits / 8) !== 0) throw new Error('V95_WAV_DATA_INVALID');
  const count = Math.min(size / (bits / 8), limit);
  const out = new Float32Array(count);
  for (let i = 0; i < count; i++) out[i] = format === 1 ? v.getInt16(start + i * 2, true) / 32768 : v.getFloat32(start + i * 4, true);
  return boundRegistrationPcm(out);
}

/** 无头 .pcm 的明确契约：16 kHz mono S16LE。 */
export function registrationPcmFromS16le(raw: ArrayBuffer, limit: number = V95_MAX_REGISTRATION_SAMPLES): Float32Array {
  if (!Number.isInteger(limit) || limit < 1 || limit > V95_MAX_REGISTRATION_SAMPLES) throw new Error('V95_PCM_LIMIT_INVALID');
  if (raw.byteLength === 0 || raw.byteLength % 2 !== 0) throw new Error('V95_PCM_S16LE_INVALID');
  const view = new DataView(raw);
  const out = new Float32Array(Math.min(raw.byteLength / 2, limit));
  for (let i = 0; i < out.length; i++) out[i] = view.getInt16(i * 2, true) / 32768;
  return out;
}
