"""Replay ordered score hops through production enqueue/evaluate methods."""
import subprocess
import tempfile
import unittest
from pathlib import Path

from asr.tools.tests.test_harmony_speaker_inference_threading import method_body

ROOT = Path(__file__).resolve().parents[3]
RUNTIME = ROOT / 'asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets'
SUPPORT = RUNTIME.with_name('RuntimeSupport.ets')
FINALIZER = RUNTIME.with_name('SpeakerTurnFinalizer.ts')
LANE = RUNTIME.with_name('SpeakerInferenceLane.ts')


class HarmonySpeakerVadSilenceTest(unittest.TestCase):
    def run_unconfirmed_hops(self, scenario):
        # Only native inference, VAD detection and the recognizer sink are fixtures. Exercise the
        # real deadline clock, PCM buffers, async feed, FIFO, finalizer and rejection/reset path.
        source = RUNTIME.read_text()
        request = 'class SpeakerVadInferenceRequest' + SUPPORT.read_text().split(
            'class SpeakerVadInferenceRequest', 1)[1].split('\nexport ', 1)[0]
        methods = [
            ('speakerVadSpeechWasActive()', 'speakerVadSpeechWasActive'),
            ('enqueueSpeakerVadInference(samplesInChunk)', 'enqueueSpeakerVadInference'),
            ('async evaluateSpeakerVadInferenceAsync(request, sv, scheduler, generation)',
             'evaluateSpeakerVadInferenceAsync'),
            ('syncSpeakerTurnState(finalizer)', 'syncSpeakerTurnState'),
            ('resetSpeakerVadState()', 'resetSpeakerVadState'),
            ('async drainSpeakerInferenceAsync()', 'drainSpeakerInferenceAsync'),
            ('async finalizeReadySpeakerEndpointAsync()', 'finalizeReadySpeakerEndpointAsync'),
            ('async triggerSpeakerVadEndpointAsync()', 'triggerSpeakerVadEndpointAsync'),
            ('restartRejectedSpeakerTurn(reason)', 'restartRejectedSpeakerTurn'),
            ('async feedChunkAndDecodeAsync(rawSamples, processedSamples, replay = false)',
             'feedChunkAndDecodeAsync'),
        ]
        runtime_methods = '\n'.join(sig + ' {' + method_body(source, name) + '}'
                                    for sig, name in methods)
        script = f"""
import assert from 'node:assert/strict';
import {{ SpeakerInferenceLane, shouldSettleSpeakerInferenceBeforeNextSlice }} from {LANE.as_uri()!r};
import {{ SpeakerPcmBuffers }} from {RUNTIME.with_name('SpeakerPcmBuffers.ts').as_uri()!r};
import {{ SpeakerVadScoreScheduler }} from {RUNTIME.with_name('SpeakerVadScoreScheduler.ts').as_uri()!r};
import {{ SpeakerTurnFinalizer }} from {FINALIZER.as_uri()!r};
const ASR_SAMPLE_RATE_HZ = 16000;
const Logger = {{ metric() {{}}, w(message) {{ throw new Error(message); }} }};
class AsrResult {{}}
{request}
class Session {{
  speakerVadEnabled = true; svAwaitingTargetAfterDeparture = false;
  speakerInferenceLane = new SpeakerInferenceLane();
  svScoreScheduler = new SpeakerVadScoreScheduler(24000, 8000);
  svTurnFinalizer = new SpeakerTurnFinalizer(16000, 24000, 8000, 2, 400000);
  speakerPcmBuffers = new SpeakerPcmBuffers(400000);
  effectiveSpeechBuffer = {{ observe() {{}}, reset() {{}}, hasVadSpeechEvidence: () => this.vadSpeechActive }};
  targetExtractor = {{}}; targetSpeaker = {{}}; stream = {{}};
  config = {{ threshold: 0.35, winSec: 1.5, hopSec: 0.5, consecutiveBelow: 2 }};
  callbackGate = {{ isClosed: () => false, invoke: f => {{ f(); return true; }} }};
  reentryQueue = {{ consumeStopAtEndpoint: () => false }};
  callback = {{ onFinalRejected: () => this.rejected.push(this.publicSamplesFed) }};
  detected = false; vad = {{ isDetected: () => this.detected }};
  recognizer = {{ getResult: () => ({{ text: '', tokens: [] }}) }};
  initialSilenceTracker = {{ isArmed: () => false, hasTimedOut: () => false, observeAcousticSamples() {{}} }};
  scored = []; rejected = []; decoded = 0;
  constructor(start, byEnd) {{ this.byEnd = byEnd; this.startAt(start); }}
  startAt(start) {{
    this.publicSamplesFed = start; this.decoded = 0; this.speakerPcmBuffers.clearAll();
    this.resetSpeakerVadState(); this.resetVadGateState();
  }}
  resetVadGateState() {{ this.vadSpeechActive = false; }}
  effectiveSpeakerVad() {{ return this.config; }}
  speakerVadScoreScheduler() {{ return this.svScoreScheduler; }}
  speakerTurnFinalizer() {{ return this.svTurnFinalizer; }}
  discardPreparedSpeakerTurnPrefix() {{}}
  emitSpeakerVadEndpoint() {{ return true; }}
  restartStreamAfterUtterance() {{ this.decoded = 0; }}
  async advanceVadGateAsync() {{ this.vadSpeechActive ||= this.detected; return {{ vadEndpoint: false }}; }}
  async feedRecognizerAsync(samples) {{ this.decoded += samples.length; }}
  async scoreSamplesAsync(samples) {{
    // Synthetic PCM encodes absolute sample indices, NOT speech or a score. Look up a score only
    // if the original window reached the extractor with exactly its recorded endpoints.
    const end = 1 + samples.at(-1) * 524288;
    assert.equal(samples.length, 24000);
    assert.equal(samples[0] * 524288, end - 24000);
    assert.ok(this.byEnd.has(end), `unexpected score window ending at ${{end}}`);
    this.scored.push(end);
    return this.byEnd.get(end);
  }}
  async feedUntil(end, detected, size = 320) {{
    this.detected = detected;
    while (this.publicSamplesFed < end) {{
      const start = this.publicSamplesFed;
      const n = Math.min(size, end - start, this.svScoreScheduler.samplesUntilNextScore());
      const pcm = Float32Array.from({{length: n}}, (_, i) => (start + i) / 524288);
      await this.feedChunkAndDecodeAsync(pcm, pcm);
    }}
    await this.speakerInferenceLane.drain();
  }}
  {runtime_methods}
}}
{scenario}
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'unconfirmed-hops.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', '--experimental-loader',
                            (ROOT / 'asr/tools/tests/ts_extension_loader.mjs').as_uri(), str(harness)],
                           check=True, cwd=ROOT)

    def test_af709_first_quiet_low_anchors_rejection_before_the_returning_owner(self):
        self.run_unconfirmed_hops("""
// AF-709 case 2: frozen real model scores for both forks of the same input. VAD is not
// simulated: select the next recorded natural endpoint by the actual first rejection sample.
const scores = new Map([[166720, 0.02613], [174720, 0.15064], [182720, 0.07536],
                        [240320, 0.33174], [248320, 0.36995],
                        [241600, 0.31920], [249600, 0.34457]]);
const vadEndAfterReject = new Map([[174720, 216320], [182720, 217600]]);
for (const size of [320, 3101, 32000]) {
  const s = new Session(142720, scores);
  await s.feedUntil(166720, false, size);
  assert.deepEqual(s.scored, [], 'quiet waiting must not run an embedding');
  await s.feedUntil(174720, true, size);
  if (!s.rejected.length) await s.feedUntil(182720, true, size);
  const ownerStart = vadEndAfterReject.get(s.rejected[0]);
  assert.notEqual(ownerStart, undefined, 'the preceding non-owner must be rejected');
  s.startAt(ownerStart);
  await s.feedUntil(ownerStart + 32000, true, size);
  assert.deepEqual({ scored: s.scored, rejected: s.rejected, ownerStart,
                     confirmed: s.svTargetConfirmed, ownerSamplesInAsr: s.decoded },
                   { scored: [166720, 174720, 240320, 248320], rejected: [174720],
                     ownerStart: 216320, confirmed: true, ownerSamplesInAsr: 32000 },
                   'do not discard the first two seconds of the returning owner');
}
""")

    def test_unconfirmed_quiet_and_non_owner_do_not_emit_target_audio(self):
        self.run_unconfirmed_hops("""
const silence = new Session(0, new Map());
await silence.feedUntil(96000, false);
assert.deepEqual(silence.scored, []);
assert.deepEqual(silence.rejected, []);
assert.equal(silence.svTargetConfirmed, false);
// Only the immediately preceding quiet hop can be needed (two-low configuration).
// A genuine owner on the first speech hop must win; silence alone cannot reject them.
silence.byEnd = new Map([[96000, 0.02613], [104000, 0.547]]);
await silence.feedUntil(104000, true);
assert.deepEqual(silence.scored, [96000, 104000]);
assert.deepEqual(silence.rejected, []);
assert.equal(silence.svTargetConfirmed, true);
const other = new Session(0, new Map([[24000, 0.15064], [32000, 0.07536]]));
await other.feedUntil(32000, true);
assert.deepEqual(other.scored, [24000, 32000]);
assert.deepEqual(other.rejected, [32000]);
assert.equal(other.svTargetConfirmed, false);
assert.equal(other.decoded, 0, 'no non-owner prefix survives the rejection');
""")

    def test_armed_vad_begin_keeps_speaker_windows_on_the_pcm_timeline(self):
        """客户 P6（12-16）：vadBegin 未解除的片推迟到解码后入队，但 Speaker VAD 时钟必须照走。

        时钟少走开口前的静音，之后每个窗的 endSample 都比真实位置早，离场时安全前缀被缩短。同一输入设不设
        vadBegin，打分窗口、拒绝位置与确认状态必须一致；等待期的静音跳仍不得跑 embedding。
        """
        self.run_unconfirmed_hops("""
async function run(armed, size, scores, speechEnd) {
  const s = new Session(0, scores);
  const tracker = { armed, isArmed() { return this.armed; }, hasTimedOut: () => false,
                    observeAcousticSamples() {} };
  s.initialSilenceTracker = tracker;
  // VAD 确认开口即永久解除 vadBegin（InitialSilenceTracker.observeVad）。
  s.advanceVadGateAsync = async function () {
    this.vadSpeechActive ||= this.detected;
    if (this.detected) tracker.armed = false;
    return { vadEndpoint: false };
  };
  await s.feedUntil(19200, false, size);
  const quietScored = [...s.scored];
  await s.feedUntil(speechEnd, true, size);
  return { quietScored, scored: s.scored, rejected: s.rejected, confirmed: s.svTargetConfirmed,
           clock: s.svScoreScheduler.totalSamples(), fed: s.publicSamplesFed };
}
// 1.2 s 开口前静音之后是机主（确认）或旁人（两低拒绝）。分数按窗口真实终点登记，错位的窗会直接断言失败。
const owner = new Map([[24000, 0.02613], [32000, 0.547], [40000, 0.61]]);
const other = new Map([[24000, 0.15064], [32000, 0.07536]]);
for (const [scores, end, expected] of [[owner, 40000, [24000, 32000, 40000]], [other, 32000, [24000, 32000]]]) {
  for (const size of [320, 3101, 32000]) {
    const plain = await run(false, size, scores, end);
    assert.deepEqual(plain.scored, expected);
    const armed = await run(true, size, scores, end);
    assert.deepEqual(armed.quietScored, [], 'vadBegin 等待期的静音跳不得跑 embedding');
    // 旁人被拒后换句会重置时钟，只有未重置的机主句能直接核对时钟与已喂样本。
    if (scores === owner) assert.equal(armed.clock, armed.fed, 'Speaker VAD 时钟必须走过 vadBegin 等待期的每个样本');
    assert.deepEqual(armed, plain);
  }
}
""")

    def test_deferred_quiet_high_cannot_confirm_a_following_non_owner(self):
        self.run_unconfirmed_hops("""
// Counterfactual high score on the same kind of evidence-free window, not an AF-709 model score.
for (const quietScore of [0.35, 0.71]) {
  const s = new Session(0, new Map([[24000, quietScore], [32000, 0.15064], [40000, 0.07536]]));
  s.startSpeakerTurnPrefixPreparationAsync = () => {};
  await s.feedUntil(24000, false);
  await s.feedUntil(32000, true);
  assert.deepEqual({ confirmed: s.svTargetConfirmed, best: s.svBestTargetScore, below: s.svBelowCount,
                     rejected: s.rejected, last: s.lastSpeakerVadScore },
                   { confirmed: false, best: undefined, below: 1, rejected: [], last: 0.15064 },
                   'an evidence-free high score is neither a target confirmation nor a made-up low');
  await s.feedUntil(40000, true);
  assert.deepEqual(s.scored, [24000, 32000, 40000]);
  assert.deepEqual(s.rejected, [40000], 'two actual speech lows reject the non-owner');
  assert.equal(s.svTargetConfirmed, false);
  assert.equal(s.decoded, 0);
}
// A genuine first speech hop still confirms, including when ASR tokens alone establish speech.
for (const vad of [true, false]) {
  const s = new Session(0, new Map([[24000, 0.71], [32000, 0.36995]]));
  await s.feedUntil(24000, false);
  if (!vad) s.recognizer.getResult = () => ({text: '', tokens: [1]});
  await s.feedUntil(32000, vad);
  assert.deepEqual(s.scored, [24000, 32000]);
  assert.equal(s.svTargetConfirmed, true);
  assert.equal(s.svBestTargetScore, 0.36995, 'only the current, evidence-bearing high may confirm');
  assert.deepEqual(s.rejected, []);
}
""")

    def test_reset_drops_unscored_quiet_window_instead_of_scoring_old_pcm(self):
        self.run_unconfirmed_hops("""
const s = new Session(0, new Map([[56000, 0.15064]]));
await s.feedUntil(32000, false);
s.startAt(32000);
await s.feedUntil(56000, true);
assert.deepEqual(s.scored, [56000]);
assert.deepEqual(s.rejected, []);
assert.equal(s.svBelowCount, 1, 'a low hop from the previous generation cannot close this one');
""")

    def test_reset_during_quiet_backfill_discards_result_and_queued_speech(self):
        self.run_unconfirmed_hops("""
const s = new Session(0, new Map([[24000, 0.02613], [56000, 0.547]]));
await s.feedUntil(24000, false);
const original = s.scoreSamplesAsync.bind(s);
let started, release;
const scoring = new Promise(r => { started = r; });
const blocked = new Promise(r => { release = r; });
s.scoreSamplesAsync = async pcm => { const score = await original(pcm); started(); await blocked; return score; };
const onset = s.feedUntil(32000, true, 8000);
await scoring;
s.resetSpeakerVadState();  // Live reconfiguration while the old native score is in flight.
release();
await onset;
assert.deepEqual(s.scored, [24000], 'do not even score the old queued speech after reset');
assert.equal(s.lastSpeakerVadScore, undefined);
assert.deepEqual(s.rejected, []);
s.scoreSamplesAsync = original;
await s.feedUntil(56000, true);
assert.deepEqual(s.scored, [24000, 56000]);
assert.equal(s.svTargetConfirmed, true);
""")

    def test_departure_evidence_requires_a_speech_bearing_low_hop(self):
        """离场证据必须有声学依据：至少一跳低分窗口带 VAD 语音。

        窗口是固定 winSec 的尾部音频，机主停口后被静音稀释，嵌入随之失真——同一段机主语音
        窗口满时 0.545、尾部 0.93 s 静音时 -0.072（手机 80 实测）。两跳低分都在静音里时据此
        切分，会把机主句尾切掉：缺陷 #98 实测「那我们按顺序逐项过一遍」只发布到「逐」，还
        拆开了「逐项」。只要有一跳低分带语音（真的有人接话），证据照旧保留到 vadEnd 后切分，
        #87 的非机主拦截不受影响。
        """
        source = RUNTIME.read_text()
        request = 'class SpeakerVadInferenceRequest' + SUPPORT.read_text().split(
            'class SpeakerVadInferenceRequest', 1)[1].split('\nexport ', 1)[0]
        enqueue = method_body(source, 'enqueueSpeakerVadInference')
        evaluate = method_body(source, 'evaluateSpeakerVadInferenceAsync')
        finalize = method_body(source, 'finalizeAnnouncedVadEndpointAsync')
        speech_active = method_body(source, 'speakerVadSpeechWasActive')
        script = f"""
import assert from 'node:assert/strict';
import {{ SpeakerTurnFinalizer }} from {FINALIZER.as_uri()!r};
import {{ SpeakerInferenceLane }} from {LANE.as_uri()!r};
const ASR_SAMPLE_RATE_HZ = 16000;
const Logger = {{ metric() {{}}, w() {{}} }};
{request}
class Session {{
  speakerVadEnabled = true; svTurnFailOpen = false; svInferenceLoopActive = false;
  targetExtractor = {{}}; targetSpeaker = {{}}; vadSpeechActive = true;
  vadEndpointPending = false; svQueuedInferences = []; svContextWaitStartedSample = -1;
  svSilentDeparturePending = false; pendingVadStopAtEndpoint = true;
  svEndpointReady = false; svRejectCurrentUtterance = false;
  speakerInferenceLane = new SpeakerInferenceLane();
  finalizer = new SpeakerTurnFinalizer(16000, 24000, 8000, 2, 160000);
  callbackGate = {{ isClosed: () => false }};
  sample = 16000; score = 0.7; detected = true; resolverCalls = 0; delays = 0;
  published = []; vad = {{ isDetected: () => this.detected }};
  config = {{ threshold: 0.35, winSec: 1.5, hopSec: 0.5, consecutiveBelow: 2 }};
  scheduler = {{ observe: n => {{ this.sample += n; return true; }},
    totalSamples: () => this.sample, hopSamples: 8000 }};
  speakerPcmBuffers = {{ speakerVadTail: () => new Float32Array(24000) }};
  effectiveSpeakerVad() {{ return this.config; }}
  speakerVadScoreScheduler() {{ return this.scheduler; }}
  speakerTurnFinalizer() {{ return this.finalizer; }}
  async scoreSamplesAsync() {{ await new Promise(r => setTimeout(r, this.delays)); return this.score; }}
  syncSpeakerTurnState(f) {{ this.svTargetConfirmed = f.isTargetConfirmed(); }}
  discardPreparedSpeakerTurnPrefix() {{}}
  startSpeakerTurnPrefixPreparationAsync() {{}}
  async prepareVadEndpointSpeakerScoreAsync() {{ return true; }}
  dispatchFinal(endpointTriggered, decodeMs, isLast) {{
    this.published.push(`final:${{isLast ? 'last' : 'non-last'}}`);
  }}
  notifyStopped() {{ this.published.push('complete'); }}
  resetVadGateState() {{}}
  async commitCleanSpeakerTurnAsync() {{ this.published.push('clean-split'); return true; }}
  speakerVadSpeechWasActive() {{ {speech_active} }}
  async resolveSpeakerTurnSplitAsync(f) {{
    this.resolverCalls++;
    await new Promise(r => setTimeout(r, 10));
    f.deferResolution('insufficient-refine-context');
    return undefined;
  }}
  enqueueSpeakerVadInference(samplesInChunk) {{ {enqueue} }}
  async evaluateSpeakerVadInferenceAsync(request, sv, scheduler, generation) {{ {evaluate} }}
  async finalizeAnnouncedVadEndpointAsync(decodeDurationMs = 0) {{ {finalize} }}
}}
const scores = [0.656, 0.621, 0.520, 0.245, 0.021];
// speech[i] 是该跳窗口有没有 VAD 语音。两跳低分分别对应 0.245 / 0.021。
const cases = [
  {{ name: 'real-departure', speech: [true, true, true, true, true],
    resolverCalls: 1, contextWait: 56000, pendingDeparture: true,
    silentPending: false, published: null }},
  {{ name: 'mixed-first-low-has-speech', speech: [true, true, true, true, false],
    resolverCalls: 0, contextWait: -1, pendingDeparture: true,
    silentPending: true, published: ['clean-split'] }},
  {{ name: 'silence-only', speech: [true, true, true, false, false],
    resolverCalls: 0, contextWait: -1, pendingDeparture: false,
    silentPending: false, published: ['final:last', 'complete'] }},
];
for (const delay of [0, 5]) {{
  for (const scenario of cases) {{
    const s = new Session(); s.delays = delay;
    for (const [index, score] of scores.entries()) {{
      s.score = score;
      s.detected = scenario.speech[index];
      s.finalizer.accept(new Float32Array(8000));
      s.enqueueSpeakerVadInference(8000);
      // Mutating the live detector must not change the hop's immutable acoustic evidence.
      s.detected = !s.detected;
      await s.speakerInferenceLane.drain();
    }}
    const where = `${{scenario.name}} delay=${{delay}}`;
    assert.equal(s.resolverCalls, scenario.resolverCalls,
      `${{where}}: silence after a confirmed target must wait for acoustic vadEnd, not refinement`);
    assert.equal(s.svContextWaitStartedSample, scenario.contextWait, where);
    assert.equal(s.finalizer.hasPendingDeparture(), scenario.pendingDeparture,
      `${{where}}: a departure needs at least one low hop carrying VAD speech`);
    assert.equal(s.svSilentDeparturePending, scenario.silentPending, where);
    if (scenario.published !== null) {{
      await s.finalizeAnnouncedVadEndpointAsync();
      assert.deepEqual(s.published, scenario.published,
        `${{where}}: silence-only evidence must publish the owner's whole utterance, ` +
        `speech-bearing evidence must still cut the turn`);
    }}
  }}
}}
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'speaker-silence.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', '--experimental-loader',
                            (ROOT / 'asr/tools/tests/ts_extension_loader.mjs').as_uri(), str(harness)],
                           check=True, cwd=ROOT)

    def test_returning_speech_survives_clean_split_and_unresolved_fallback(self):
        body = method_body(RUNTIME.read_text(), 'feedChunkAndDecodeAsync')
        script = f"""
import assert from 'node:assert/strict';
const shouldSettleSpeakerInferenceBeforeNextSlice = () => false;
const pcm = Float32Array.from([0.2, -0.1, 0.3, -0.2]);
class Session {{
  svSilentDeparturePending = true; publicSamplesFed = 100;
  svQueuedInferences = [];
  speakerVadEnabled = true; svTargetConfirmed = true; svBelowCount = 2;
  callbackGate = {{ isClosed: () => false }};
  initialSilenceTracker = {{ hasTimedOut: () => false, isArmed: () => false,
    observeAcousticSamples() {{}} }};
  effectiveSpeechBuffer = {{ observe() {{}} }};
  speakerPcmBuffers = {{ observe() {{}} }};
  retained = []; decoded = []; timeline = []; cleanSplit = false;
  finalizer = {{ accept: raw => this.retained.push(...raw) }};
  effectiveSpeakerVad() {{ return {{ consecutiveBelow: 2 }}; }}
  speakerTurnFinalizer() {{ return this.finalizer; }}
  vad = {{ isDetected: () => true }};
  async advanceVadGateAsync() {{ return {{ vadEndpoint: false }}; }}
  async triggerSpeakerVadEndpointAsync() {{
    this.timeline.push('resolve-old-turn');
    // A clean split replays its retained suffix; an unresolved fallback resets the old turn.
    if (this.cleanSplit) this.decoded.push(...this.retained);
    this.retained = [];
    this.svSilentDeparturePending = false;
    this.svBelowCount = 0;
  }}
  enqueueSpeakerVadInference() {{
    assert.equal(this.svSilentDeparturePending, false, 'new score must not erase pending departure');
    this.timeline.push('new-score');
  }}
  async feedRecognizerAsync(raw) {{ this.decoded.push(...raw); }}
  async feedChunkAndDecodeAsync(rawSamples, processedSamples, replay = false) {{ {body} }}
}}
for (const cleanSplit of [true, false]) {{
  const s = new Session(); s.cleanSplit = cleanSplit;
  await s.feedChunkAndDecodeAsync(pcm, pcm);
  assert.equal(s.timeline[0], 'resolve-old-turn');
  assert.deepEqual(s.decoded, Array.from(pcm),
    `returning PCM must be decoded exactly once, cleanSplit=${{cleanSplit}}`);
  assert.equal(s.publicSamplesFed, 104, 'public PCM must only be counted once');
}}
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'returning-speaker.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', str(harness)],
                           check=True, cwd=ROOT)

    def test_pure_silence_skips_unconfirmed_speaker_vad_and_empty_endpoint_scoring(self):
        """客户 #98/#87：未确认机主且无 VAD/ASR 语音证据的纯静音期不得每 500 ms 跑 eres2net，
        非末条空端点也不得触发全缓冲声纹评分；一旦有 VAD 语音、ASR 证据或已确认机主，照常评分。"""
        source = RUNTIME.read_text()
        request = 'class SpeakerVadInferenceRequest' + SUPPORT.read_text().split(
            'class SpeakerVadInferenceRequest', 1)[1].split('\nexport ', 1)[0]
        enqueue = method_body(source, 'enqueueSpeakerVadInference')
        speech_active = method_body(source, 'speakerVadSpeechWasActive')
        has_evidence = method_body(source, 'hasCurrentStreamAsrEvidence')
        script = f"""
import assert from 'node:assert/strict';
import {{ SpeakerInferenceLane }} from {LANE.as_uri()!r};
const ASR_SAMPLE_RATE_HZ = 16000;
const Logger = {{ metric() {{}}, w() {{}} }};
{request}
class Session {{
  speakerVadEnabled = true; svTurnFailOpen = false; svInferenceLoopActive = false;
  svTargetConfirmed = false; svAwaitingTargetAfterDeparture = false;
  targetExtractor = {{}}; targetSpeaker = {{}}; vadSpeechActive = false;
  vadEndpointPending = false; svQueuedInferences = [];
  speakerInferenceLane = new SpeakerInferenceLane();
  callbackGate = {{ isClosed: () => false }};
  detected = false; hasVadRun = false; text = ''; tokens = [];
  scoredEnds = [];
  vad = {{ isDetected: () => this.detected }};
  effectiveSpeechBuffer = {{ hasVadSpeechEvidence: () => this.hasVadRun }};
  recognizer = {{ getResult: () => ({{ text: this.text, tokens: this.tokens }}) }};
  stream = {{}};
  config = {{ threshold: 0.35, winSec: 1.5, hopSec: 0.5, consecutiveBelow: 2 }};
  sample = 16000;
  scheduler = {{ observe: n => {{ this.sample += n; return true; }},
    totalSamples: () => this.sample, hopSamples: 8000 }};
  speakerPcmBuffers = {{ speakerVadTail: n => new Float32Array(n), speakerVadLength: () => this.sample }};
  effectiveSpeakerVad() {{ return this.config; }}
  speakerVadScoreScheduler() {{ return this.scheduler; }}
  speakerVadSpeechWasActive() {{ {speech_active} }}
  hasCurrentStreamAsrEvidence() {{ {has_evidence} }}
  async evaluateSpeakerVadInferenceAsync(request) {{ this.scoredEnds.push(request.endSample); return false; }}
  enqueueSpeakerVadInference(samplesInChunk) {{ {enqueue} }}
}}
const s = new Session();
// 纯静音：无 VAD、无 ASR 文本/token、未确认机主 -> 跳过滑窗评分
s.enqueueSpeakerVadInference(8000);
await s.speakerInferenceLane.drain();
assert.deepEqual(s.scoredEnds, [], 'pure silence before speech must not run Speaker VAD ONNX');
assert.equal(s.hasCurrentStreamAsrEvidence(), false);

// 仅有 ASR 文本（例如远场低音量未触发 VAD）-> 必须照常评分
s.text = '喂';
assert.equal(s.hasCurrentStreamAsrEvidence(), true);
s.enqueueSpeakerVadInference(8000);
await s.speakerInferenceLane.drain();
assert.deepEqual(s.scoredEnds, [24000, 32000], 'first ASR evidence must also settle the preceding quiet hop');

// 有 VAD 语音活动 -> 必须照常评分
s.text = '';
s.detected = true;
s.enqueueSpeakerVadInference(8000);
await s.speakerInferenceLane.drain();
assert.deepEqual(s.scoredEnds, [24000, 32000, 40000], 'VAD speech must still trigger exactly its own hop');
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'pure-silence-skip.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', '--experimental-loader',
                            (ROOT / 'asr/tools/tests/ts_extension_loader.mjs').as_uri(), str(harness)],
                           check=True, cwd=ROOT)

    def test_silent_below_does_not_start_prefix_preparation(self):
        """机主说完进入 vadEnd 静音后的 below 窗口不得启动整句前缀重解码（#98 / live-streams-2）。"""
        source = RUNTIME.read_text()
        request = 'class SpeakerVadInferenceRequest' + SUPPORT.read_text().split(
            'class SpeakerVadInferenceRequest', 1)[1].split('\nexport ', 1)[0]
        evaluate = method_body(source, 'evaluateSpeakerVadInferenceAsync')
        script = f"""
import assert from 'node:assert/strict';
import {{ SpeakerTurnFinalizer }} from {FINALIZER.as_uri()!r};
import {{ SpeakerInferenceLane }} from {LANE.as_uri()!r};
const ASR_SAMPLE_RATE_HZ = 16000;
const Logger = {{ metric() {{}}, w() {{}} }};
{request}
class Session {{
  svTurnFailOpen = false; svSilentDeparturePending = false;
  svEndpointReady = false; svRejectCurrentUtterance = false;
  svTargetConfirmed = false; svBelowCount = 0; svContextWaitStartedSample = -1;
  speakerInferenceLane = new SpeakerInferenceLane();
  finalizer = new SpeakerTurnFinalizer(16000, 24000, 8000, 2, 160000);
  score = 0.7; prepareCalls = 0;
  sv = {{ threshold: 0.35, winSec: 1.5, hopSec: 0.5, consecutiveBelow: 2 }};
  scheduler = {{ hopSamples: 8000 }};
  speakerTurnFinalizer() {{ return this.finalizer; }}
  async scoreSamplesAsync() {{ return this.score; }}
  syncSpeakerTurnState(f) {{ this.svTargetConfirmed = f.isTargetConfirmed(); this.svBelowCount = f.consecutiveLowScores(); }}
  discardPreparedSpeakerTurnPrefix() {{}}
  startSpeakerTurnPrefixPreparationAsync() {{ this.prepareCalls += 1; }}
  async evaluateSpeakerVadInferenceAsync(request, sv, scheduler, generation) {{ {evaluate} }}
}}
const s = new Session();
const gen = s.speakerInferenceLane.generation();
s.finalizer.accept(new Float32Array(32000));
s.score = 0.75;
await s.evaluateSpeakerVadInferenceAsync(new SpeakerVadInferenceRequest(new Float32Array(24000), 24000, true), s.sv, s.scheduler, gen);
assert.equal(s.prepareCalls, 0);

// 静音 below：不得启动前缀预解码
s.score = 0.02;
await s.evaluateSpeakerVadInferenceAsync(new SpeakerVadInferenceRequest(new Float32Array(24000), 32000, false), s.sv, s.scheduler, gen);
assert.equal(s.prepareCalls, 0, 'silent below window must not start prefix preparation');

// 回到目标再遇到带语音的 below：必须正常启动前缀预解码
s.score = 0.72;
await s.evaluateSpeakerVadInferenceAsync(new SpeakerVadInferenceRequest(new Float32Array(24000), 40000, true), s.sv, s.scheduler, gen);
s.score = 0.18;
await s.evaluateSpeakerVadInferenceAsync(new SpeakerVadInferenceRequest(new Float32Array(24000), 48000, true), s.sv, s.scheduler, gen);
assert.equal(s.prepareCalls, 1, 'speech-bearing below window must start prefix preparation');
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'silent-below-skip.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', '--experimental-loader',
                            (ROOT / 'asr/tools/tests/ts_extension_loader.mjs').as_uri(), str(harness)],
                           check=True, cwd=ROOT)

    def test_unaligned_clean_split_retry_reslices_to_next_speaker_vad_deadline(self):
        source = RUNTIME.read_text()
        feed = method_body(source, 'feedChunkAndDecodeAsync')
        trigger = method_body(source, 'triggerSpeakerVadEndpointAsync')
        enqueue = method_body(source, 'enqueueSpeakerVadInference')
        request = 'class SpeakerVadInferenceRequest' + SUPPORT.read_text().split(
            'class SpeakerVadInferenceRequest', 1)[1].split('\nexport ', 1)[0]
        script = f"""
import assert from 'node:assert/strict';
import {{ SpeakerInferenceLane, shouldSettleSpeakerInferenceBeforeNextSlice }} from {LANE.as_uri()!r};
import {{ SpeakerPcmBuffers }} from {RUNTIME.with_name('SpeakerPcmBuffers.ts').as_uri()!r};
import {{ SpeakerVadScoreScheduler }} from {RUNTIME.with_name('SpeakerVadScoreScheduler.ts').as_uri()!r};
import {{ SpeakerTurnFinalizer, SpeakerTurnSplit }} from {FINALIZER.as_uri()!r};
const ASR_SAMPLE_RATE_HZ = 16000;
const Logger = {{ metric() {{}}, w(message) {{ throw new Error(message); }} }};
class AsrResult {{}}
{request}
class Session {{
  speakerVadEnabled = true; svTurnFailOpen = false; svTargetConfirmed = false;
  svBelowCount = 0; svRejectCurrentUtterance = true; svAwaitingTargetAfterDeparture = false;
  svPrecededByRejectedUtterance = false; svEndpointReady = true; svSilentDeparturePending = false;
  svInferenceLoopActive = false; svQueuedInferences = []; vadEndpointPending = false;
  recognizerResetGeneration = 1; publicSamplesFed = 0;
  speakerInferenceLane = new SpeakerInferenceLane();
  svScoreScheduler = new SpeakerVadScoreScheduler(24000, 8000);
  svTurnFinalizer = new SpeakerTurnFinalizer(16000, 24000, 8000, 2, 400000);
  speakerPcmBuffers = new SpeakerPcmBuffers(400000);
  effectiveSpeechBuffer = {{ observe() {{}}, confirmSpeech() {{}}, reset() {{}}, hasVadSpeechEvidence: () => false }};
  targetExtractor = undefined; targetSpeaker = undefined;
  config = {{ threshold: 0.35, winSec: 1.5, hopSec: 0.5, consecutiveBelow: 2 }};
  callbackGate = {{ isClosed: () => false, invoke: f => {{ f(); return true; }} }};
  reentryQueue = {{ consumeStopAtEndpoint: () => false }};
  callback = {{}};
  vad = undefined; recognizer = undefined;
  initialSilenceTracker = {{ isArmed: () => false, hasTimedOut: () => false, observeAcousticSamples() {{}} }};
  observed = []; committed = 0;
  effectiveSpeakerVad() {{ return this.config; }}
  speakerVadScoreScheduler() {{ return this.svScoreScheduler; }}
  speakerTurnFinalizer() {{ return this.svTurnFinalizer; }}
  speakerVadSpeechWasActive() {{ return true; }}
  async drainSpeakerInferenceAsync() {{ return true; }}
  async advanceVadGateAsync() {{ return {{ vadEndpoint: false }}; }}
  async feedRecognizerAsync() {{}}
  emitSpeakerVadEndpoint() {{ return true; }}
  restartRejectedSpeakerTurn() {{}}
  restartStreamAfterUtterance() {{}}
  notifyStopped() {{}}
  async prepareVadEndpointSpeakerScoreAsync() {{ return true; }}
  dispatchFinal() {{ return true; }}
  resetVadGateState() {{ this.svScoreScheduler.reset(); this.svEndpointReady = false; }}
  async commitCleanSpeakerTurnAsync() {{
    this.committed += 1;
    // 模拟非 320 对齐切点后的重放：还差 295 样本到达下一个 32000 截止点，小于传入的 320。
    this.svPendingSplit = undefined;
    this.resetVadGateState();
    this.svScoreScheduler.observe(24000);
    this.svScoreScheduler.observe(7705);
    assert.equal(this.svScoreScheduler.samplesUntilNextScore(), 295);
    return true;
  }}
  async finalizeReadySpeakerEndpointAsync() {{ await this.triggerSpeakerVadEndpointAsync(); }}
  enqueueSpeakerVadInference(samplesInChunk) {{
    this.observed.push(samplesInChunk);
    {enqueue}
  }}
  async triggerSpeakerVadEndpointAsync() {{ {trigger} }}
  async feedChunkAndDecodeAsync(rawSamples, processedSamples, replay = false) {{ {feed} }}
}}
const s = new Session();
s.svPendingSplit = new SpeakerTurnSplit(87975, new Float32Array(1), new Float32Array(1), new Float32Array(1), new Float32Array(1), true);
const pcm = new Float32Array(320);
await s.feedChunkAndDecodeAsync(pcm, pcm, false);
assert.equal(s.committed, 1, 'pending split must commit even when svRejectCurrentUtterance is true');
assert.deepEqual(s.observed, [295, 25], 'retry after clean split must reslice to 295 + 25 instead of throwing');
"""
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'reslice-after-split.mts'
            harness.write_text(script)
            subprocess.run(['node', '--experimental-strip-types', '--experimental-loader',
                            (ROOT / 'asr/tools/tests/ts_extension_loader.mjs').as_uri(), str(harness)],
                           check=True, cwd=ROOT)


if __name__ == '__main__':
    unittest.main()
