import subprocess
import textwrap
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
BUFFER = REPO_ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/EffectiveSpeechBuffer.ts"
RUNTIME = REPO_ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets"


class HarmonyEffectiveSpeechBufferTest(unittest.TestCase):
    def run_buffer(self, body: str) -> None:
        script = textwrap.dedent(
            f"""
            import assert from 'node:assert/strict';
            import {{ EffectiveSpeechBuffer }} from {BUFFER.as_uri()!r};

            const sampleRate = 16000;
            const frameSamples = sampleRate / 50;
            const speech = (durationSamples, scale = 1) => {{
              const output = new Float32Array(durationSamples);
              const levels = [0.012 * scale, 0.040 * scale, 0.020 * scale, 0.055 * scale];
              for (let offset = 0; offset < durationSamples; offset += frameSamples) {{
                const level = levels[Math.floor(offset / frameSamples) % levels.length];
                for (let i = offset; i < Math.min(durationSamples, offset + frameSamples); i++) {{
                  output[i] = (i - offset) % 16 < 8 ? level : -level;
                }}
              }}
              return output;
            }};
            {body}
            """
        )
        subprocess.run(
            ["node", "--experimental-strip-types", "--input-type=module", "-e", script],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_filler_without_vad_evidence_is_suppressed_even_with_acoustic_support(self) -> None:
        # 客户 #92：真人声之后的普通底噪能过 −74 dBFS 声学门禁，识别器却吐出"嗯"；VAD 全程无语音。
        self.run_buffer(
            f"""
            import {{ SUPPRESS_REASON_FILLER_WITHOUT_VAD }} from {BUFFER.as_uri()!r};
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(2 * sampleRate));
            assert.equal(buffer.hasIndependentSpeechEvidence(), true);
            const decision = buffer.resolveFinal('嗯', true, false);
            assert.equal(decision.publish, false);
            assert.equal(decision.reason, SUPPRESS_REASON_FILLER_WITHOUT_VAD);
            assert.equal(decision.samples.length, 0);
            """
        )

    def test_suppressed_filler_clears_the_utterance(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(sampleRate));
            buffer.confirmSpeech();
            assert.equal(buffer.hasVadSpeechEvidence(), true);
            assert.equal(buffer.resolveFinal('嗯', true, false).publish, true);
            buffer.observe(speech(2 * sampleRate));
            assert.equal(buffer.resolveFinal('嗯', true, false).publish, false);
            assert.equal(buffer.take().length, 0);
            assert.equal(buffer.hasIndependentSpeechEvidence(), false);
            """
        )

    def test_runtime_feeds_the_publish_gate_regardless_of_voiceprint(self) -> None:
        runtime = RUNTIME.read_text(encoding="utf-8")
        self.assertNotIn(
            "if (this.targetSpeakerEnabled || this.speakerVadEnabled) {\n      this.effectiveSpeechBuffer.observe(rawSamples);",
            runtime,
        )
        self.assertEqual(runtime.count("this.effectiveSpeechBuffer.observe(rawSamples);"), 2)

    def test_filler_with_vad_evidence_publishes(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(sampleRate));
            buffer.confirmSpeech();
            const decision = buffer.resolveFinal('嗯。', true, false);
            assert.equal(decision.publish, true);
            assert.equal(decision.reason, '');
            """
        )

    def test_short_real_word_without_vad_evidence_still_publishes(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(sampleRate));
            assert.equal(buffer.resolveFinal('好', true, false).publish, true);
            assert.equal(buffer.resolveFinal('嗯好的', true, false).publish, true);
            """
        )

    def test_filler_only_text_definition(self) -> None:
        self.run_buffer(
            f"""
            import {{ isFillerOnlyText }} from {BUFFER.as_uri()!r};
            for (const text of ['嗯', '嗯。', '嗯嗯', '呃，啊', 'Um.', 'hmm']) {{
              assert.equal(isFillerOnlyText(text), true, text);
            }}
            for (const text of ['', '。', '喂', '嗯好', '嗯嗯嗯嗯嗯', 'ok']) {{
              assert.equal(isFillerOnlyText(text), false, text);
            }}
            """
        )

    def test_leading_silence_does_not_satisfy_minimum_speech_duration(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(new Float32Array(sampleRate));
            buffer.observe(speech(sampleRate / 2));
            const effective = buffer.take();
            assert.equal(effective.length, sampleRate / 2);
            assert.equal(effective.length >= 1.5 * sampleRate, false);
            """
        )

    def test_exactly_minimum_effective_speech_is_retained(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(1.5 * sampleRate));
            assert.equal(buffer.take().length, 1.5 * sampleRate);
            """
        )

    def test_trailing_silence_does_not_satisfy_minimum_speech_duration(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(0.75 * sampleRate));
            buffer.observe(new Float32Array(sampleRate));
            const effective = buffer.take();
            assert.equal(effective.length, 0.75 * sampleRate);
            assert.equal(effective.length >= 1.5 * sampleRate, false);

            const nearBoundary = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            nearBoundary.observe(speech(1.49 * sampleRate));
            nearBoundary.observe(new Float32Array(sampleRate));
            assert.equal(nearBoundary.take().length >= 1.5 * sampleRate, false);
            """
        )

    def test_effective_speech_selection_is_caller_chunk_invariant(self) -> None:
        self.run_buffer(
            """
            const input = new Float32Array(2.5 * sampleRate);
            input.set(speech(1.5 * sampleRate), sampleRate / 2);

            const merged = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            const framed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            merged.observe(input);
            for (let offset = 0; offset < input.length;) {
              const size = Math.min(input.length - offset, (offset % 997) + 1);
              framed.observe(input.slice(offset, offset + size));
              offset += size;
            }
            assert.deepEqual(framed.take(), merged.take());
            """
        )

    def test_low_level_boundary_is_deterministic(self) -> None:
        self.run_buffer(
            """
            const below = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            const usable = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            below.observe(speech(1.5 * sampleRate, 0.20));
            usable.observe(speech(1.5 * sampleRate, 1.00));
            assert.equal(below.take().length, 0);
            assert.equal(usable.take().length, 1.5 * sampleRate);
            """
        )

    def test_vad_or_asr_evidence_retains_scaled_low_volume_speech(self) -> None:
        self.run_buffer(
            """
            const noEvidence = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            noEvidence.observe(speech(1.5 * sampleRate, 0.05));
            assert.equal(noEvidence.take().length, 0);

            const vadConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            vadConfirmed.observe(speech(1.5 * sampleRate, 0.05));
            vadConfirmed.confirmSpeech();
            assert.equal(vadConfirmed.take().length, 1.5 * sampleRate);

            const asrConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            asrConfirmed.observe(speech(1.5 * sampleRate, 0.05));
            assert.equal(asrConfirmed.take(true).length, 1.5 * sampleRate);

            const belowMinimum = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            belowMinimum.observe(speech(1.49 * sampleRate, 0.05));
            belowMinimum.observe(new Float32Array(sampleRate));
            belowMinimum.confirmSpeech();
            assert.equal(belowMinimum.take().length >= 1.5 * sampleRate, false);
            """
        )

    def test_isolated_candidates_are_not_promoted_by_later_vad_evidence(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(speech(2 * frameSamples, 0.05));
            buffer.observe(new Float32Array(sampleRate / 2));
            buffer.confirmSpeech();
            assert.equal(buffer.take().length, 0);
            """
        )

    def test_vad_or_asr_evidence_retains_constant_envelope_candidates(self) -> None:
        self.run_buffer(
            """
            const constantEnvelope = (durationSamples, level) => {
              const output = new Float32Array(durationSamples);
              for (let i = 0; i < durationSamples; i++) {
                output[i] = i % 16 < 8 ? level : -level;
              }
              return output;
            };

            const noEvidence = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            noEvidence.observe(constantEnvelope(2 * sampleRate, 0.04));
            assert.equal(noEvidence.take().length, 0);

            const vadConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            vadConfirmed.observe(constantEnvelope(1.5 * sampleRate, 0.002));
            vadConfirmed.confirmSpeech();
            assert.equal(vadConfirmed.take().length, 1.5 * sampleRate);

            const asrConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            asrConfirmed.observe(constantEnvelope(1.5 * sampleRate, 0.002));
            assert.equal(asrConfirmed.take(true).length, 1.5 * sampleRate);

            const belowMinimum = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            belowMinimum.observe(constantEnvelope(1.49 * sampleRate, 0.002));
            belowMinimum.confirmSpeech();
            assert.equal(belowMinimum.take().length >= 1.5 * sampleRate, false);
            """
        )

    def test_external_evidence_does_not_authorize_a_disjoint_steady_tone(self) -> None:
        self.run_buffer(
            """
            const steadyTone = new Float32Array(sampleRate);
            for (let i = 0; i < steadyTone.length; i++) {
              steadyTone[i] = Math.sin(2 * Math.PI * 100 * i / sampleRate) * 0.04;
            }
            const separator = new Float32Array(sampleRate / 5);
            const shortSpeech = speech(sampleRate / 2);

            const vadConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            vadConfirmed.observe(steadyTone);
            vadConfirmed.observe(separator);
            vadConfirmed.observe(shortSpeech);
            vadConfirmed.confirmSpeech();
            assert.equal(vadConfirmed.take().length < 1.5 * sampleRate, true);

            const asrConfirmed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            asrConfirmed.observe(steadyTone);
            asrConfirmed.observe(separator);
            asrConfirmed.observe(shortSpeech);
            assert.equal(asrConfirmed.take(true).length < 1.5 * sampleRate, true);
            """
        )

    def test_external_evidence_does_not_collect_a_disjoint_mildly_varying_tone(self) -> None:
        self.run_buffer(
            """
            const varyingTone = new Float32Array(sampleRate);
            for (let i = 0; i < varyingTone.length; i++) {
              const window = Math.floor(i / frameSamples);
              const level = window % 2 === 0 ? 0.040 : 0.045;
              varyingTone[i] = Math.sin(2 * Math.PI * 100 * i / sampleRate) * level;
            }
            const shortSpeech = speech(sampleRate / 2);
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(varyingTone);
            buffer.observe(new Float32Array(sampleRate / 5));
            buffer.observe(shortSpeech);
            buffer.confirmSpeech();
            assert.equal(buffer.take().length, shortSpeech.length);
            """
        )

    def test_vad_evidence_for_a_future_run_expires_after_bounded_lag(self) -> None:
        self.run_buffer(
            """
            const constantEnvelope = new Float32Array(1.5 * sampleRate);
            for (let i = 0; i < constantEnvelope.length; i++) {
              constantEnvelope[i] = i % 16 < 8 ? 0.002 : -0.002;
            }

            const recent = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            recent.confirmSpeech();
            recent.observe(new Float32Array(frameSamples));
            recent.observe(constantEnvelope);
            assert.equal(recent.take().length, constantEnvelope.length);

            const expired = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            expired.confirmSpeech();
            expired.observe(new Float32Array(sampleRate));
            expired.observe(constantEnvelope);
            assert.equal(expired.take().length, 0);
            """
        )

    def test_external_evidence_selection_is_caller_chunk_invariant(self) -> None:
        self.run_buffer(
            """
            const input = new Float32Array(2 * sampleRate);
            for (let i = sampleRate / 4; i < 1.75 * sampleRate; i++) {
              input[i] = i % 16 < 8 ? 0.002 : -0.002;
            }

            const merged = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            merged.observe(input);
            merged.confirmSpeech();

            const framed = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            for (let offset = 0; offset < input.length;) {
              const size = Math.min(input.length - offset, (offset % 997) + 1);
              framed.observe(input.slice(offset, offset + size));
              offset += size;
            }
            framed.confirmSpeech();
            assert.deepEqual(framed.take(), merged.take());
            """
        )

    def test_empty_non_last_final_preserves_audio_for_the_next_public_result(self) -> None:
        self.run_buffer(
            """
            const constantEnvelope = (durationSamples) => {
              const output = new Float32Array(durationSamples);
              for (let i = 0; i < durationSamples; i++) {
                output[i] = i % 16 < 8 ? 0.002 : -0.002;
              }
              return output;
            };
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(constantEnvelope(1.5 * sampleRate));
            // 这里要的是独立于识别器的证据。原先只传 asrSpeechConfirmed=true，而那来自识别器
            // 自己，现在不再能让文本发布。生产里 VAD 检出语音时就会调它。
            buffer.confirmSpeech();

            const tokenOnly = buffer.resolveFinal('', true, false);
            assert.equal(tokenOnly.publish, false);
            assert.equal(tokenOnly.samples.length, 0);

            buffer.observe(new Float32Array(frameSamples));
            buffer.observe(constantEnvelope(0.5 * sampleRate));
            const publicResult = buffer.resolveFinal('recognized', true, false);
            assert.equal(publicResult.publish, true);
            assert.equal(publicResult.samples.length, 2 * sampleRate);
            """
        )

    def test_empty_last_final_publishes_retained_speech_and_clears_audio(self) -> None:
        self.run_buffer(
            """
            const constantEnvelope = new Float32Array(2 * sampleRate);
            for (let i = 0; i < constantEnvelope.length; i++) {
              constantEnvelope[i] = i % 16 < 8 ? 0.002 : -0.002;
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(constantEnvelope);

            const terminal = buffer.resolveFinal('', true, true);
            assert.equal(terminal.publish, true);
            assert.equal(terminal.samples.length, 2 * sampleRate);

            const afterTerminal = buffer.resolveFinal('late', true, false);
            assert.equal(afterTerminal.publish, true);
            assert.equal(afterTerminal.samples.length, 0);
            """
        )

    def test_asr_evidence_alone_does_not_publish_without_independent_support(self) -> None:
        """客户复现音频那一类输入：量化抖动级别，识别器却吐出了"嗯"。"""
        self.run_buffer(
            """
            const nearSilence = new Float32Array(2 * sampleRate);
            for (let i = 0; i < nearSilence.length; i++) {
              nearSilence[i] = i % 16 < 8 ? 0.0001 : -0.0001;
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(nearSilence);

            const decision = buffer.resolveFinal('嗯', true, false);
            assert.equal(decision.publish, false);
            assert.equal(decision.samples.length, 0);
            """
        )

    def test_asr_evidence_alone_does_not_publish_on_the_final_flush_either(self) -> None:
        """会话收尾那次 flush 同样会暴露投机 token，不能因为 isLast 就放行。"""
        self.run_buffer(
            """
            const nearSilence = new Float32Array(2 * sampleRate);
            for (let i = 0; i < nearSilence.length; i++) {
              nearSilence[i] = i % 16 < 8 ? 0.0001 : -0.0001;
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(nearSilence);

            assert.equal(buffer.resolveFinal('嗯', true, true).publish, false);
            """
        )

    def test_quiet_far_field_speech_publishes_without_vad_evidence(self) -> None:
        """真实远场语音落在 0.01 之下、0.0002 之上；用 0.01 当发布门禁会丢 13.3%。"""
        self.run_buffer(
            """
            const levels = [0.001, 0.006, 0.0015, 0.008];
            const quiet = new Float32Array(sampleRate);
            for (let offset = 0; offset < quiet.length; offset += frameSamples) {
              const level = levels[Math.floor(offset / frameSamples) % levels.length];
              for (let i = offset; i < Math.min(quiet.length, offset + frameSamples); i++) {
                quiet[i] = (i - offset) % 16 < 8 ? level : -level;
              }
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(quiet);

            assert.equal(buffer.resolveFinal('远场也要发', true, false).publish, true);
            """
        )

    def test_vad_evidence_below_the_quantization_floor_is_not_evidence(self) -> None:
        """客户 #92 第三轮：关麦后宿主仍喂音频，对端通道全是稀疏 ±1 LSB（−116.5 dBFS）。

        主机用同一套 silero 配置复跑这段，994/1056 个窗被判成语音，于是"无 VAD 语音"与
        "无独立证据"两个前提都不成立，静音里的「嗯。」照常上屏。整个 run 都在量化噪声底
        以下时不认 VAD 证据。
        """
        self.run_buffer(
            """
            const dither = new Float32Array(3 * sampleRate);
            const step = Math.round(1 / 0.0024);
            let sign = 1;
            for (let i = 0; i < dither.length; i += step) {
              dither[i] = sign / 32768; sign = -sign;
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(dither);
            buffer.confirmSpeech();

            const filler = buffer.resolveFinal('嗯。', true, false);
            assert.equal(filler.publish, false);
            assert.equal(filler.reason, 'effective-speech-boundary');

            const buffer2 = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer2.observe(dither);
            buffer2.confirmSpeech();
            // 同一条输入上的实词也要拦下。
            assert.equal(buffer2.resolveFinal('帮我记录一下。', true, false).publish, false);
            """
        )

    def test_vad_evidence_just_above_the_quantization_floor_still_counts(self) -> None:
        """门只拦量化噪声底以下的输入：1e-5 之上的低音量真实语音照常算 VAD 证据。"""
        self.run_buffer(
            """
            const constant = new Float32Array(Math.round(1.5 * sampleRate));
            for (let i = 0; i < constant.length; i++) constant[i] = i % 16 < 8 ? 0.0002 : -0.0002;
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(constant);
            buffer.confirmSpeech();

            const decision = buffer.resolveFinal('嗯。', true, false);
            assert.equal(decision.publish, true);
            assert.equal(decision.reason, '');
            """
        )

    def test_vad_floor_constant_matches_android(self) -> None:
        android = (REPO_ROOT /
                   "asr/android/sdk/src/main/java/com/amphion/asr/internal/EffectiveSpeechBuffer.kt"
                   ).read_text(encoding="utf-8")
        harmony = BUFFER.read_text(encoding="utf-8")
        self.assertIn("const val VAD_EVIDENCE_RMS_FLOOR = 1e-5", android)
        self.assertIn("VAD_EVIDENCE_RMS_FLOOR: number = 1e-5", harmony)

    def test_vad_confirmed_constant_envelope_speech_still_publishes(self) -> None:
        """低音量恒定包络过不了包络起伏那关，靠原生 VAD 这条独立信号救回。"""
        self.run_buffer(
            """
            const constant = new Float32Array(sampleRate);
            for (let i = 0; i < constant.length; i++) {
              constant[i] = i % 16 < 8 ? 0.002 : -0.002;
            }
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(constant);
            buffer.confirmSpeech();

            assert.equal(buffer.resolveFinal('低音量恒定包络', true, false).publish, true);
            """
        )

    def test_empty_last_final_with_only_silence_has_no_scoring_samples(self) -> None:
        self.run_buffer(
            """
            const buffer = new EffectiveSpeechBuffer(sampleRate, 25 * sampleRate);
            buffer.observe(new Float32Array(2 * sampleRate));

            const terminal = buffer.resolveFinal('', false, true);
            assert.equal(terminal.publish, true);
            assert.equal(terminal.samples.length, 0);
            """
        )

    def test_runtime_falls_back_to_confirmed_utterance_pcm_for_scoring(self) -> None:
        runtime = RUNTIME.read_text(encoding="utf-8")
        # Voiceprint fallback must observe the original signal, not the AGC-normalized ASR domain.
        self.assertIn("this.effectiveSpeechBuffer.observe(rawSamples)", runtime)
        self.assertIn("this.effectiveSpeechBuffer.confirmSpeech()", runtime)
        self.assertIn("this.effectiveSpeechBuffer.resolveFinal(result.text, hasEvidence, isLast)", runtime)
        suppressed_start = runtime.index("if (!boundary.publish) {")
        suppressed_reason = runtime.index(
            "reason=${boundary.reason.length > 0 ? boundary.reason : 'effective-speech-boundary'}",
            suppressed_start,
        )
        clear_segment = runtime.index(
            "if (this.speakerVadEnabled) this.speakerPcmBuffers.clearNativeSegment()",
            suppressed_reason,
        )
        suppressed_return = runtime.index("if (!isLast) return hasEvidence;", clear_segment)
        self.assertLess(suppressed_start, suppressed_reason)
        self.assertLess(suppressed_reason, clear_segment)
        self.assertLess(clear_segment, suppressed_return)
        # A suppressed terminal still closes the session with one empty isLast, without a score.
        blank_terminal = runtime.index("result.text = '';", suppressed_return)
        score_evidence = runtime.index("const scoreEvidence = boundary.publish && hasEvidence;", blank_terminal)
        self.assertLess(suppressed_return, blank_terminal)
        self.assertLess(blank_terminal, score_evidence)
        self.assertIn(
            "selectSpeakerScoreSamples(boundary.samples, utteranceSamples, minSpeakerSamples, scoreEvidence)",
            runtime,
        )
        self.assertIn("scoreSelection.samples,", runtime)
        self.assertIn(
            "(scoreSelection.samples.length > 0 || this.pendingSpeakerFinals.length > 0)",
            runtime,
        )
        self.assertIn(
            "rawSamples, this.speakerVadEnabled, "
            "this.targetSpeakerEnabled || this.speakerVadEnabled)",
            runtime,
        )
        self.assertIn(
            "this.speakerPcmBuffers.fallbackSamples()",
            runtime,
        )
        self.assertIn("this.speakerPcmBuffers.clearAll();", runtime)
        self.assertNotIn("this.effectiveSpeechBuffer.take(hasEvidence)", runtime)
        self.assertNotIn("suppressEmpty", runtime)

        boundary = runtime.index(
            "const boundary = this.effectiveSpeechBuffer.resolveFinal(result.text, hasEvidence, isLast);"
        )
        publish_guard = runtime.index("if (!boundary.publish) {", boundary)
        external_count = runtime.index("this.utteranceIndex += 1;", publish_guard)
        external_reset = runtime.index("this.pcmBytesAccepted = 0;", external_count)
        self.assertLess(boundary, publish_guard)
        self.assertLess(publish_guard, external_count)
        self.assertLess(external_count, external_reset)

        self.assertIn("private recognizerResetGeneration: number = 0;", runtime)
        self.assertIn("const resetGenerationBefore = this.recognizerResetGeneration;", runtime)
        self.assertIn(
            "if (this.recognizerResetGeneration !== resetGenerationBefore)", runtime
        )
        self.assertNotIn("const utteranceBefore = this.utteranceIndex;", runtime)

    def test_buffer_caps_audio_and_run_metadata_at_the_same_limit(self) -> None:
        self.run_buffer(
            """
            const limit = 5 * frameSamples;
            const buffer = new EffectiveSpeechBuffer(sampleRate, limit);
            buffer.observe(speech(10 * frameSamples));
            buffer.confirmSpeech();
            for (let i = 0; i < 100; i++) {
              buffer.observe(new Float32Array(frameSamples));
              buffer.observe(speech(3 * frameSamples));
            }
            assert.equal(buffer.take().length, limit);
            """
        )
        source = BUFFER.read_text(encoding="utf-8")
        self.assertIn("if (this.retainedSamples >= this.maxSamples) return;", source)


if __name__ == "__main__":
    unittest.main()
