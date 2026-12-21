/**
 * 取最后 windowSamples 的“有效语音”而不是句子原始尾部（与安卓 speechAlignedTail 相同）。
 *
 * 句子收尾时尾部常带静音，原始尾窗可能整段是静音，声纹算不出 embedding，收尾离场检查就被静默跳过，
 * 旁人的话留在机主 final 里。这里从尾部往回找最后一个超过段内峰值一定比例的帧，窗口在那里结束。
 *
 * 段内没有活动帧、或不足一个窗口时返回 undefined，调用方保持“判不了就不判”。
 */
export function speechAlignedTail(samples: Float32Array, windowSamples: number,
  frameSamples: number, relativeFloor: number = DEFAULT_SPEECH_FLOOR_RATIO): Float32Array | undefined {
  if (windowSamples <= 0 || frameSamples <= 0 || samples.length < windowSamples) return undefined;
  const frameRms = (offset: number): number => {
    let sum = 0;
    for (let index = offset; index < offset + frameSamples; index++) sum += samples[index] * samples[index];
    return Math.sqrt(sum / frameSamples);
  };
  let peak = 0;
  for (let offset = 0; offset + frameSamples <= samples.length; offset += frameSamples) {
    peak = Math.max(peak, frameRms(offset));
  }
  if (peak <= 0) return undefined;
  const floor = peak * relativeFloor;
  let end = -1;
  for (let offset = samples.length - frameSamples; offset >= 0; offset -= frameSamples) {
    if (frameRms(offset) >= floor) {
      end = offset + frameSamples;
      break;
    }
  }
  if (end < windowSamples) return undefined;
  return samples.slice(end - windowSamples, end);
}

export const DEFAULT_SPEECH_FLOOR_RATIO = 0.1;
