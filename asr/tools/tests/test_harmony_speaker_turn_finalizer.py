import hashlib
import json
import subprocess
import textwrap
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
FINALIZER = (
    REPO_ROOT
    / "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerTurnFinalizer.ts"
)
RUNTIME = REPO_ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets"
TS_LOADER = REPO_ROOT / "asr/tools/tests/ts_extension_loader.mjs"
C1_DIARIZATION = (
    REPO_ROOT
    / "asr/tools/testdata/speaker_turn/c1_sequential_diarization.json"
)
SPEAKER_TURN_MODEL = (
    REPO_ROOT
    / "shared/models/asr/dingqiao/pyannote-segmentation-3.0.onnx"
)
SPEAKER_TURN_MODEL_METADATA = (
    REPO_ROOT
    / "delivery/harmony-dingqiao/delivery/pyannote_segmentation_3_0.json"
)
# shared/models/asr 2026-11-16 起外置（tools/assets/manifest.json 的 asr-shared-models-v1）；
# 干净检出里没有 .onnx 时用清单登记的逐文件 sha256 核对 pin。
ASSET_MANIFEST = REPO_ROOT / "tools/assets/manifest.json"
SPEAKER_TURN_NATIVE = (
    REPO_ROOT / "asr/harmony/sdk/src/main/cpp/speaker_turn_segmenter.cpp"
)
DEVICE_STRESS = (
    REPO_ROOT
    / "delivery/harmony-dingqiao/samples/dingqiao-demo/entry/src/main/ets/util/DeviceStressTest.ets"
)
SPEECH_RECOGNIZE_SDK = (
    REPO_ROOT
    / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/SpeechRecognizeSdk.ets"
)
ANDROID_DINGQIAO_ENGINE = (
    REPO_ROOT
    / "asr/android/sdk-dingqiao/src/main/java/com/amphion/dingqiao/DingqiaoRecognitionEngine.kt"
)
ANDROID_SESSION_IMPL = (
    REPO_ROOT / "asr/android/sdk/src/main/java/com/amphion/asr/internal/SessionImpl.kt"
)


class HarmonySpeakerTurnFinalizerTest(unittest.TestCase):
    def run_finalizer(self, body: str) -> None:
        script = textwrap.dedent(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerTurnFinalizer, SpeakerTurnSegment, shouldRejectSpeakerVadFinal,
              speakerFinalGateScore, speakerFinishSliceGateScore,
              speakerStreamingConfirmCounts }} from {FINALIZER.as_uri()!r};
            {body}
            """
        )
        subprocess.run(
            [
                "node",
                "--experimental-strip-types",
                "--experimental-loader",
                TS_LOADER.as_uri(),
                "--input-type=module",
                "-e",
                script,
            ],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_sequential_turn_uses_quiet_valley_and_replays_suffix(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(3_600);
            for (let i = 0; i < 2_000; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;
            for (let i = 2_200; i < samples.length; i++) samples[i] = i % 2 === 0 ? 0.15 : -0.15;

            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(samples);
            assert.equal(finalizer.observeScore(2_000, 0.65, 0.35), 'target-confirmed');
            assert.equal(finalizer.observeScore(3_000, 0.20, 0.35), 'below');
            assert.equal(finalizer.observeScore(3_200, 0.10, 0.35), 'departure');

            const split = finalizer.resolve([0.3, 1.0, 2.2], 0.35,
              (_samples, start, end) => end <= 2_200 ? 0.60 : start >= 2_200 ? 0.10 : undefined);
            assert.ok(split);
            assert.equal(split.cutSample, 2_200);
            assert.equal(split.prefix.length, 2_200);
            assert.equal(split.suffix.length, 1_400);
            assert.equal(split.suffix[0], samples[2_200]);
            """
        )

    def test_silence_only_low_hops_are_not_departure_evidence(self) -> None:
        """机主停口后窗口被静音稀释，低分不是离场证据（缺陷 #98 的截断根因）。

        客户录音实测分数序列：0.545 / 0.545 → 0.327 → -0.072，后两跳窗口都落在本句语音
        结束之后。照旧计入离场会在机主自己的句子里切一刀，「那我们按顺序逐项过一遍」只
        发布到「逐」。分数照常记录（lastScore 不变），只有离场结论要求声学依据。
        """
        self.run_finalizer(
            """
            const hop = new Float32Array(500);
            for (let i = 0; i < hop.length; i++) hop[i] = i % 2 === 0 ? 0.2 : -0.2;
            const feed = (finalizer, count) => {
              for (let i = 0; i < count; i++) finalizer.accept(hop);
            };

            // 两跳低分都在静音里：不构成离场，整句仍归机主。
            const silent = new SpeakerTurnFinalizer(1_000, 1_000, 500, 2, 10_000);
            feed(silent, 8);
            assert.equal(silent.observeScore(1_000, 0.545, 0.35, true), 'target-confirmed');
            assert.equal(silent.observeScore(1_500, 0.545, 0.35, true), 'target-active');
            assert.equal(silent.observeScore(2_000, 0.327, 0.35, false), 'below');
            assert.equal(silent.observeScore(2_500, -0.072, 0.35, false), 'departure');
            assert.equal(silent.hasSpeechBearingLowScore(), false);
            assert.equal(silent.hasPendingDeparture(), false,
              'silence-diluted windows must not cut the confirmed target own sentence');
            assert.equal(silent.hasPendingFinishDeparture(), false);
            assert.equal(silent.lastScore(), -0.072, 'the score itself is still recorded');
            assert.equal(silent.consecutiveLowScores(), 2, 'the ledger is unchanged');

            // 有一跳低分带语音：真的有人接话，离场证据照旧成立。
            const spoken = new SpeakerTurnFinalizer(1_000, 1_000, 500, 2, 10_000);
            feed(spoken, 8);
            assert.equal(spoken.observeScore(1_000, 0.545, 0.35, true), 'target-confirmed');
            assert.equal(spoken.observeScore(2_000, 0.327, 0.35, true), 'below');
            assert.equal(spoken.hasPendingFinishDeparture(), true,
              'a speech-bearing low hop is finish-time departure evidence');
            assert.equal(spoken.observeScore(2_500, -0.072, 0.35, false), 'departure');
            assert.equal(spoken.hasSpeechBearingLowScore(), true);
            assert.equal(spoken.hasPendingDeparture(), true,
              'one low hop with real speech still proves the owner left');

            // 机主再被确认后，证据清零，不跨 turn 残留。
            const returning = new SpeakerTurnFinalizer(1_000, 1_000, 500, 2, 10_000);
            feed(returning, 8);
            returning.observeScore(1_000, 0.545, 0.35, true);
            returning.observeScore(2_000, 0.327, 0.35, true);
            assert.equal(returning.hasSpeechBearingLowScore(), true);
            assert.equal(returning.observeScore(2_500, 0.61, 0.35, true), 'target-active');
            assert.equal(returning.hasSpeechBearingLowScore(), false);
            assert.equal(returning.hasPendingFinishDeparture(), false);

            // 默认入参保持旧行为：未显式传语音证据的调用方不受影响。
            const legacy = new SpeakerTurnFinalizer(1_000, 1_000, 500, 2, 10_000);
            feed(legacy, 8);
            legacy.observeScore(1_000, 0.545, 0.35);
            legacy.observeScore(2_000, 0.327, 0.35);
            assert.equal(legacy.observeScore(2_500, -0.072, 0.35), 'departure');
            assert.equal(legacy.hasPendingDeparture(), true);
            """
        )

    def test_split_preserves_aligned_raw_and_agc_domains(self) -> None:
        self.run_finalizer(
            """
            const raw = new Float32Array(3_600);
            for (let i = 0; i < 2_000; i++) raw[i] = i % 2 === 0 ? 0.2 : -0.2;
            for (let i = 2_200; i < raw.length; i++) raw[i] = i % 2 === 0 ? 0.15 : -0.15;
            const processed = Float32Array.from(raw, value => value * 2);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(raw, processed);
            finalizer.observeScore(2_000, 0.65, 0.35);
            finalizer.observeScore(3_000, 0.20, 0.35);
            finalizer.observeScore(3_200, 0.10, 0.35);
            const split = finalizer.resolve([0.3, 1.0, 2.2], 0.35,
              (_samples, start, end) => end <= 2_200 ? 0.60 : start >= 2_200 ? 0.10 : undefined);
            assert.ok(split);
            assert.equal(split.processedPrefix.length, split.prefix.length);
            assert.equal(split.processedSuffix.length, split.suffix.length);
            assert.equal(split.processedPrefix[100], split.prefix[100] * 2);
            assert.equal(split.processedSuffix[100], split.suffix[100] * 2);
            """
        )

    def test_finish_rejects_replayed_suffix_without_a_confirmed_target(self) -> None:
        self.run_finalizer(
            """
            assert.equal(shouldRejectSpeakerVadFinal(true, true, false), true);
            assert.equal(shouldRejectSpeakerVadFinal(true, false, false), true);
            assert.equal(shouldRejectSpeakerVadFinal(true, false, true), false);
            assert.equal(shouldRejectSpeakerVadFinal(false, true, false), false);
            """
        )

    def test_clean_split_keeps_a_replayed_non_target_tail_rejected(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        commit = source.split("private commitCleanSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        reset = source.split("private resetSpeakerVadState", 1)[1].split(
            "private speakerTurnFinalizer", 1
        )[0]
        sync = source.split("private syncSpeakerTurnState", 1)[1].split(
            "private restartRejectedSpeakerTurn", 1
        )[0]
        replay_index = commit.index("this.replaySpeakerSuffixForFinish(split)")
        departure_index = commit.index("this.svAwaitingTargetAfterDeparture = true")
        self.assertLess(departure_index, replay_index)
        self.assertIn(
            "this.svRejectCurrentUtterance = this.svAwaitingTargetAfterDeparture",
            reset,
        )
        # 待确认标记不能由流式状态在 sync 中清除（finalizer 的 targetSeen 是粘性的，
        # 切分后第一窗含机主尾音就会立刻"重新确认"），只在拒绝重启时复位（缺陷 #98）。
        self.assertNotIn("this.svAwaitingTargetAfterDeparture = false", sync)
        restart = source.split("private restartRejectedSpeakerTurn", 1)[1].split(
            "speakerPcmBuffers.clearAll()", 1
        )[0]
        self.assertIn("this.svAwaitingTargetAfterDeparture = false", restart)

    def test_known_non_target_tail_still_attempts_a_real_final_score(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        scoring_gate = delivery.split("this.applyTargetSpeaker", 1)[0]
        self.assertNotIn("!pending.speakerVadRejectCurrent", scoring_gate)

    def test_finish_time_split_publishes_prefix_before_unique_last_tail(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        commit = source.split("private commitCleanSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        endpoint = commit.index("this.callback.onEndpoint?.()")
        prefix_dispatch = commit.index(
            "this.dispatchFinal(endpointTriggered || finishTriggered"
        )
        replay = commit.index("this.replaySpeakerSuffixForFinish(split)")
        tail_flush = commit.index("'speaker-suffix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS")
        input_finished = commit.index("this.stream.inputFinished()", tail_flush)
        tail_last = commit.index("this.drain(true, false, true, suffixTailDecodeMs)")
        self.assertIn("const prefixIsLast = isLast && !finishTriggered", commit)
        self.assertLess(endpoint, prefix_dispatch)
        self.assertLess(prefix_dispatch, replay)
        self.assertLess(replay, tail_flush)
        self.assertLess(tail_flush, input_finished)
        self.assertLess(input_finished, tail_last)
        self.assertIn("if (finishTriggered && !this.callbackGate.isClosed())", commit)
        self.assertIn("this.reentryQueue.consumeStopAtEndpoint()", commit)

    def test_finish_uses_final_score_for_short_target_without_stream_confirmation(self) -> None:
        self.run_finalizer(
            """
            // A short utterance can finish before the first streaming Speaker VAD window. Once
            // ASR has speech evidence, the final score must decide the gate instead of the missing
            // streaming confirmation by itself.
            assert.equal(shouldRejectSpeakerVadFinal(true, false, false, true), false);
            assert.equal(shouldRejectSpeakerVadFinal(true, false, false, false), true);
            assert.equal(shouldRejectSpeakerVadFinal(true, true, false, true), true);
            """
        )

    def test_unconfirmed_utterance_clears_the_measured_floor(self) -> None:
        """短于一个窗+步长的句子只有句级分可依，必须过实测空带下沿 0.45。

        设备实测：非机主独立成句的 1.6 s 打分 0.362，刚过默认阈值 0.35 就被当作机主发布。
        aishell3 三段注册实测，1.0~2.0 s 段上非机主最高 0.432、机主自己最低 0.52。
        """
        self.run_finalizer(
            """
            // 未确认：阈值抬到实测空带下沿，设备上泄露的 0.362 被拒。
            assert.equal(speakerFinalGateScore(0.35, false), 0.45);
            // 已确认：保持调用方阈值，流式证据已经存在。
            assert.equal(speakerFinalGateScore(0.35, true), 0.35);
            // 调用方设得更严时以调用方为准。
            assert.equal(speakerFinalGateScore(0.60, false), 0.60);
            assert.equal(speakerFinalGateScore(0.60, true), 0.60);
            """
        )
        source = RUNTIME.read_text(encoding="utf-8")
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertIn(
            "speakerFinalGateScore(pending.speakerVadThreshold,",
            delivery,
        )
        self.assertIn("this.speakerVadGateConfirmed(pending)", delivery)
        gate = source.split("private speakerVadGateConfirmed", 1)[1].split("\n  }", 1)[0]
        self.assertIn("this.svAwaitingTargetAfterDeparture", gate)
        self.assertIn("speakerStreamingConfirmCounts", gate)
        self.assertIn("this.svTargetPublishedInSession", gate)

    def test_streaming_confirm_needs_the_floor_once_the_target_was_published(self) -> None:
        """旁人接话时一个擦线窗就把 final 门限拉回 0.35（缺陷 #87）。

        自造难样本真机实测：非机主窗 max 0.41~0.44、整句 0.366~0.408 被当机主发布；
        机主自己各句窗 max 0.71~0.78。所以本会话已发布过机主 final 之后，流式确认必须有窗
        达到 0.45 才算数。会话开头不收紧，保住约 1 秒的机主短指令（缺陷 #97）。
        """
        self.run_finalizer(
            """
            // 从未确认：与原来一样，走未确认门限。
            assert.equal(speakerStreamingConfirmCounts(false, true, 0.9), false);
            // 会话还没发布过机主 final：保持 0.35 这条路（缺陷 #97 的短指令）。
            assert.equal(speakerStreamingConfirmCounts(true, false, 0.38), true);
            assert.equal(speakerStreamingConfirmCounts(true, false, undefined), true);
            // 已发布过机主 final：擦线窗不算确认，真机泄漏的 0.43 / 0.41 / 0.44 都在这一档。
            assert.equal(speakerStreamingConfirmCounts(true, true, 0.43), false);
            assert.equal(speakerStreamingConfirmCounts(true, true, 0.41), false);
            assert.equal(speakerStreamingConfirmCounts(true, true, 0.44), false);
            // 机主自己的句子窗 max 0.71~0.78，照常算确认。
            assert.equal(speakerStreamingConfirmCounts(true, true, 0.45), true);
            assert.equal(speakerStreamingConfirmCounts(true, true, 0.71), true);
            """
        )

    def test_finalizer_reports_the_best_confirming_window(self) -> None:
        self.run_finalizer(
            """
            const f = new SpeakerTurnFinalizer(24000, 8000, 3200, 2, 480000);
            assert.equal(f.bestTargetScore(), undefined);
            f.observeScore(8000, 0.36, 0.35, true);
            assert.ok(Math.abs(f.bestTargetScore() - 0.36) < 1e-6);
            f.observeScore(16000, 0.44, 0.35, true);
            assert.ok(Math.abs(f.bestTargetScore() - 0.44) < 1e-6);
            f.observeScore(24000, 0.31, 0.35, true);   // 低分窗不降低最高分
            assert.ok(Math.abs(f.bestTargetScore() - 0.44) < 1e-6);
            f.reset();
            assert.equal(f.bestTargetScore(), undefined);
            """
        )

    def test_runtime_scores_short_speech_before_the_speaker_vad_final_gate(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertLess(
            delivery.index("this.applyTargetSpeaker"),
            delivery.index("shouldRejectSpeakerVadFinal"),
        )
        self.assertIn("pending.result.isTargetSpeaker", delivery)
        self.assertNotIn("lastSpeakerVadScore: number = -1", source)

    def test_cold_speaker_vad_final_waits_for_the_deferred_extractor(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        dispatch = source.split("private dispatchFinal", 1)[1].split(
            "private deliverSpeakerFinal", 1
        )[0]
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]

        # Speaker VAD-only callers need the same readiness barrier as score-only verification.
        # The final gate must run after the deferred extractor has supplied the final score, using
        # the state captured at the native final boundary rather than mutable next-utterance state.
        self.assertIn("(this.targetSpeakerEnabled || this.speakerVadEnabled)", dispatch)
        self.assertNotIn("shouldRejectSpeakerVadFinal", dispatch)
        self.assertIn("pending.speakerVadEnabled", delivery)
        self.assertIn("pending.speakerVadThreshold", delivery)
        self.assertIn("pending.speakerVadRejectCurrent", delivery)
        self.assertIn("pending.speakerVadTargetConfirmed", delivery)
        self.assertIn("pending.result.speakerScore >=", delivery)
        self.assertIn(
            "speakerFinalGateScore(pending.speakerVadThreshold,",
            delivery,
        )
        self.assertIn("this.speakerVadGateConfirmed(pending)", delivery)
        gate = source.split("private speakerVadGateConfirmed", 1)[1].split("\n  }", 1)[0]
        self.assertIn("this.svAwaitingTargetAfterDeparture", gate)
        self.assertIn("speakerStreamingConfirmCounts", gate)
        self.assertIn("this.svTargetPublishedInSession", gate)
        self.assertLess(
            delivery.index("this.applyTargetSpeaker"),
            delivery.index("shouldRejectSpeakerVadFinal"),
        )
        self.assertLess(
            delivery.index("shouldRejectSpeakerVadFinal"),
            delivery.index("if (pending.result.isTargetSpeaker === false)"),
        )

    def test_rejected_final_routing_does_not_require_voiceprint_verification(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertIn("if (pending.result.isTargetSpeaker === false)", delivery)
        self.assertNotIn(
            "this.targetSpeakerEnabled && pending.result.isTargetSpeaker === false",
            delivery,
        )

    def test_packaged_boundary_model_matches_pinned_upstream_artifact(self) -> None:
        metadata = json.loads(SPEAKER_TURN_MODEL_METADATA.read_text(encoding="utf-8"))
        manifest = json.loads(ASSET_MANIFEST.read_text(encoding="utf-8"))
        registered = {
            item["path"]: item["sha256"]
            for item in manifest["bundles"]["asr-shared-models-v1"]["files"]
        }
        self.assertEqual(metadata["sha256"], registered["dingqiao/pyannote-segmentation-3.0.onnx"])
        if SPEAKER_TURN_MODEL.is_file():
            digest = hashlib.sha256(SPEAKER_TURN_MODEL.read_bytes()).hexdigest()
            self.assertEqual(metadata["sha256"], digest)
        self.assertEqual(
            "733a93b6473d019a773298e08cefa686894b1854",
            metadata["source_revision"],
        )

    def test_boundary_model_loader_supports_rawfile_and_absolute_speaker_paths(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        loader = source.split("static getOrCreateSpeakerTurnSegmenterAsync", 1)[1].split(
            "static async getOrCreateSpeakerExtractorAsync", 1
        )[0]
        self.assertIn("await fileIo.open(segmentationModelPath)", loader)
        self.assertIn("await fileIo.stat(fp.fd)", loader)
        self.assertIn("await fileIo.read(fp.fd, buffer)", loader)
        self.assertIn("await context.resourceManager.getRawFileContent", loader)
        self.assertNotIn("getRawFileContentSync", loader)
        self.assertNotIn("fileIo.openSync", loader)
        self.assertNotIn("fileIo.readSync", loader)
        self.assertNotIn("absolute speaker model has no bundled segmentation peer", loader)

    def test_stale_boundary_model_read_cannot_submit_after_runtime_unload(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        loader = source.split("static getOrCreateSpeakerTurnSegmenterAsync", 1)[1].split(
            "static async getOrCreateSpeakerExtractorAsync", 1
        )[0]
        generation = loader.index("const generation = AmphionRuntime.loadGeneration;")
        absolute_read = loader.index("await fileIo.read(fp.fd, buffer)")
        rawfile_read = loader.index("await context.resourceManager.getRawFileContent")
        stale_guard = loader.index(
            "generation !== AmphionRuntime.loadGeneration || !AmphionRuntime.initialized"
        )
        native_submit = loader.index("await loadSpeakerTurnSegmentationModelAsync(model)")
        self.assertLess(generation, absolute_read)
        self.assertLess(generation, rawfile_read)
        self.assertLess(absolute_read, stale_guard)
        self.assertLess(rawfile_read, stale_guard)
        self.assertLess(stale_guard, native_submit)
        self.assertIn("runtime released during speaker boundary load", loader)

    def test_boundary_model_is_optional_for_existing_speaker_vad_layouts(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        loader = source.split("private ensureSpeakerTurnSegmenterLoad", 1)[1].split(
            "isClosed(): boolean", 1
        )[0]
        resolver = source.split("private resolveSpeakerTurnSplit", 1)[1].split(
            "private replaySpeakerSuffix", 1
        )[0]
        self.assertIn("speakerTurnSegmenterUnavailable = true", loader)
        self.assertIn("using acoustic resolver", loader)
        self.assertNotIn("this.close()", loader)
        self.assertIn("resolveSpeakerTurnAcoustic(finalizer, config, [], 'unavailable', atFinish)", resolver)

    def test_native_segmenter_uses_model_declared_io_names(self) -> None:
        source = SPEAKER_TURN_NATIVE.read_text(encoding="utf-8")
        self.assertIn("GetInputNameAllocated(0, allocator)", source)
        self.assertIn("GetOutputNameAllocated(0, allocator)", source)
        self.assertNotIn('const char* input_names[] = {"x"}', source)

    def test_harmony_falls_back_to_bounded_acoustic_resolver_on_diarization_conflict(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        resolver = source.split("private resolveSpeakerTurnSplit", 1)[1].split(
            "private replaySpeakerSuffix", 1
        )[0]
        self.assertIn("if (diarizedSplit !== undefined) return diarizedSplit", resolver)
        self.assertIn("finalizer.resolve(speculative.timestamps", resolver)
        self.assertIn("boundaryHints", resolver)
        self.assertIn("resolver=acoustic-fallback", resolver)

    def test_async_lane_advances_vad_and_queues_speaker_work_before_decode(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        async_lane = source.split("private async feedChunkAndDecodeAsync", 1)[1].split(
            "// Acoustic activity only grants", 1
        )[0]
        accept_index = async_lane.index(
            "this.speakerTurnFinalizer(speakerVad).accept(rawSamples, processedSamples)"
        )
        # Normal input is retained before VAD/scoring. Deferred departures first probe VAD to
        # settle the old boundary before assigning returning PCM (covered by the behavioral test).
        deferred_vad_index = async_lane.index("await this.advanceVadGateAsync(rawSamples, replay)")
        vad_index = async_lane.index("await this.advanceVadGateAsync(rawSamples, replay)", accept_index)
        speaker_index = async_lane.index("this.enqueueSpeakerVadInference(rawSamples.length)")
        decode_index = async_lane.index("await this.feedRecognizerAsync(processedSamples, false)")
        self.assertLess(accept_index, vad_index)
        self.assertLess(deferred_vad_index, accept_index)
        self.assertLess(vad_index, speaker_index)
        self.assertLess(speaker_index, decode_index)
        self.assertNotIn("await this.enqueueSpeakerVadInference", async_lane)

    def test_async_finish_commits_a_pending_clean_speaker_turn(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        async_stop = source.split("private async stopNowAsync", 1)[1].split(
            "updateHotwords", 1
        )[0]
        self.assertIn("if (await this.commitSpeakerTurnAtFinishAsync()) return", async_stop)
        commit = source.split("private commitSpeakerTurnAtFinish", 1)[1].split(
            "setTargetSpeaker", 1
        )[0]
        self.assertIn(
            "const finishRecovery = finalizer.hasPendingFinishDeparture()",
            commit,
        )
        self.assertIn(
            "const finishDiarization = finalizer.hasFinishDiarizationCandidate()",
            commit,
        )
        self.assertIn(
            "!finalizer.hasPendingDeparture() && !finishRecovery && !finishDiarization",
            commit,
        )
        commit_index = async_stop.index("this.commitSpeakerTurnAtFinishAsync()")
        speculative_flush_index = async_stop.index("this.flushAdaptiveFinalTailAsync()")
        self.assertLess(commit_index, speculative_flush_index)

    def test_sync_finish_uses_the_same_short_departure_recovery(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        sync_stop = source.split("private stopNow(): void", 1)[1].split(
            "private async stopNowAsync", 1
        )[0]
        self.assertIn("if (this.commitSpeakerTurnAtFinish()) return", sync_stop)
        commit_index = sync_stop.index("this.commitSpeakerTurnAtFinish()")
        speculative_flush_index = sync_stop.index("this.flushAdaptiveFinalTail()")
        self.assertLess(commit_index, speculative_flush_index)

    def test_enabled_by_default_starts_boundary_model_loading(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        constructor = source.split("constructor(sessionId:", 1)[1].split(
            "acceptPcm16", 1
        )[0]
        self.assertIn(
            "if (this.speakerVadEnabled) this.ensureSpeakerTurnSegmenterLoad()",
            constructor,
        )

    def test_missing_target_config_disables_default_speaker_vad_without_throwing(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        loader = source.split("private ensureSpeakerTurnSegmenterLoad", 1)[1].split(
            "ensureSpeakerTurnSegmenterReady", 1
        )[0]
        missing_target = loader.split("if (target === undefined)", 1)[1].split(
            "if (isSpeakerTurnSegmentationModelLoaded()", 1
        )[0]
        self.assertIn("this.speakerVadEnabled = false", missing_target)
        self.assertIn("Logger.w", missing_target)
        self.assertNotIn("throw new Error", missing_target)

    def test_clean_redecode_failure_is_reported_as_decode_failure(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        commit = source.split("private commitCleanSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        self.assertIn("AsrErrorCode.DECODE_FAILED", commit)
        self.assertNotIn("AsrErrorCode.NATIVE_CRASH", commit)

    def test_endpoint_latency_starts_before_clean_prefix_redecode(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        endpoint = source.split("private triggerSpeakerVadEndpoint", 1)[1].split(
            "private resetSpeakerVadState", 1
        )[0]
        timestamp_index = endpoint.index("this.endpointAtMs = Date.now()")
        commit_index = endpoint.index("this.commitCleanSpeakerTurn(stopAtEndpoint, true)")
        self.assertLess(timestamp_index, commit_index)
        self.assertIn(
            "endpointTriggered ? this.endpointAtMs : -1",
            source,
        )

    def test_clean_prefix_similarity_is_computed_before_the_endpoint_once(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        departure = source.split("if (state === 'departure'", 1)[1].split(
            "private speakerVadScoreScheduler", 1
        )[0]
        clean_split = departure.split("this.svPendingSplit = split", 1)[1]
        self.assertLess(
            clean_split.index("this.prepareCleanPrefixSpeakerScore(split)"),
            clean_split.index("this.triggerSpeakerVadEndpoint()"),
        )
        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertIn(
            "pending.result.speakerScore === undefined", delivery
        )
        precompute = source.split("private prepareCleanPrefixSpeakerScore", 1)[1].split(
            "private syncSpeakerTurnState", 1
        )[0]
        self.assertNotIn("targetSpeakerEnabled", precompute)

    def test_low_score_predecodes_only_the_immutable_prefix_before_endpoint(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        commit = source.split("private commitCleanSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        speaker_gate = source.split("private maybeTriggerSpeakerVadEndpoint", 1)[1].split(
            "private speakerVadScoreScheduler", 1
        )[0]
        prepare_index = speaker_gate.index("this.prepareSpeakerTurnPrefix(finalizer)")
        departure_index = speaker_gate.index("if (state === 'departure'")
        endpoint_index = speaker_gate.index("this.triggerSpeakerVadEndpoint()", departure_index)
        self.assertLess(prepare_index, endpoint_index)
        self.assertIn("preparedSamples < split.prefix.length", commit)
        self.assertIn("'speaker-prefix', SPEAKER_FINAL_TAIL_MIN_PADDING_MS", commit)
        self.assertNotIn("this.appendFinalTailSilence()", commit)
        self.assertNotIn("CLEAN_PREFIX_FINAL_TAIL_SILENCE_MS", source)

    def test_safe_predecode_watermark_is_before_the_score_transition_band(self) -> None:
        self.run_finalizer(
            """
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(new Float32Array(3_000));
            finalizer.observeScore(2_000, 0.65, 0.35);
            assert.equal(finalizer.safePrefixEndSample(), 1_000);
            finalizer.observeScore(2_400, 0.20, 0.35);
            assert.equal(finalizer.safePrefixEndSample(), 1_000);
            """
        )

    def test_speaker_turn_accuracy_accepts_short_finish_recovery_without_partial(self) -> None:
        carrier = DEVICE_STRESS.read_text(encoding="utf-8")
        cycle = carrier.split("async function runSpeakerVadTurnCycle", 1)[1].split(
            "function enableTargetSpeakerEnhancement", 1
        )[0]
        self.assertIn("const speechEndsBeforeFinish = events.speechEnds", cycle)
        self.assertIn("options.speakerVadFinishRecoveryEntryIds", cycle)
        self.assertIn("speechEndsBeforeFinish > 0 || finishRecovery", cycle)
        self.assertIn("finishToFirstNonEmptyResultMs <= 1200", cycle)
        self.assertIn("finishRecovery || events.partials > 0", cycle)
        self.assertIn("businessTextPassed && partialSignalPassed", cycle)
        self.assertIn("speaker-vad-turn-missing-endpoint", cycle)

    def test_diarization_rejects_more_than_one_target_to_other_turn(self) -> None:
        self.run_finalizer(
            f"""
            const fixture = JSON.parse(await import('node:fs/promises').then(fs =>
              fs.readFile({str(C1_DIARIZATION)!r}, 'utf8')));
            const samples = new Float32Array(fixture.total_samples);
            samples.fill(0.1);
            const finalizer = new SpeakerTurnFinalizer(
              fixture.sample_rate, 24_000, 8_000, 2, fixture.total_samples);
            finalizer.accept(samples);
            finalizer.observeScore(96_000, 0.459, 0.35);
            finalizer.observeScore(104_000, 0.072, 0.35);
            finalizer.observeScore(112_000, -0.036, 0.35);

            const split = finalizer.resolveDiarized(
              fixture.segments.map(segment => new SpeakerTurnSegment(
                segment.start_sample, segment.end_sample, segment.speaker)),
              0.35,
              (_samples, speaker) => fixture.cluster_scores[String(speaker)]);

            assert.equal(split, undefined);
            assert.equal(finalizer.lastResolutionReason(),
              'diarization-turn-order:0-1-0-1');
            """
        )

    def test_finish_resolves_a_short_sequential_suffix_before_confirmed_departure(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(70_400);
            samples.fill(0.2, 0, 48_000);
            samples.fill(0.1, 48_000);
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 70_400);
            finalizer.accept(samples);
            assert.equal(finalizer.observeScore(48_000, 0.62, 0.35), 'target-confirmed');
            assert.equal(finalizer.observeScore(64_000, 0.08, 0.35), 'below');
            assert.equal(finalizer.hasPendingDeparture(), false);
            assert.equal(finalizer.hasPendingFinishDeparture(), true);

            const segments = [
              new SpeakerTurnSegment(0, 48_000, 0),
              new SpeakerTurnSegment(48_000, 70_400, 1),
            ];
            const ordinary = finalizer.resolveDiarized(
              segments, 0.35, (_samples, speaker) => speaker === 0 ? 0.62 : 0.08);
            assert.equal(ordinary, undefined);

            let finishScoreCalls = 0;
            const atFinish = finalizer.resolveDiarizedAtFinish(
              segments, 0.35, (_samples, speaker) => {
                finishScoreCalls += 1;
                return speaker === 0 ? 0.62 : 0.08;
              });
            assert.ok(atFinish);
            assert.equal(finishScoreCalls, 1);
            assert.equal(atFinish.cutSample, 48_000);
            assert.equal(atFinish.prefix.length, 48_000);
            assert.equal(atFinish.suffix.length, 22_400);
            """
        )

    def test_finish_uses_diarization_when_short_suffix_misses_streaming_low_window(self) -> None:
        self.run_finalizer(
            """
            // Preserve target-only and overlap fail-open behavior; only a simple non-overlapping
            // target -> other diarization with a strong score margin may recover this short tail.
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 67_200);
            finalizer.accept(new Float32Array(67_200));
            assert.equal(finalizer.observeScore(56_000, 0.42, 0.35), 'target-confirmed');
            assert.equal(finalizer.hasPendingFinishDeparture(), false);

            const split = finalizer.resolveDiarizedAtFinish([
              new SpeakerTurnSegment(0, 48_000, 0),
              new SpeakerTurnSegment(48_000, 67_200, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.42 : 0.08);

            assert.ok(split);
            assert.equal(split.cutSample, 48_000);
            assert.equal(split.prefix.length, 48_000);
            assert.equal(split.suffix.length, 19_200);
            """
        )
        source = RUNTIME.read_text(encoding="utf-8")
        resolver = source.split("private resolveSpeakerTurnSplit", 1)[1].split(
            "private resolveSpeakerTurnAcoustic", 1
        )[0]
        self.assertIn(
            "resolveDiarizedAtFinish(resolvedSegments, config.threshold, scoreCluster, false)",
            resolver,
        )

    def test_finish_keeps_ambiguous_short_suffix_fail_open(self) -> None:
        self.run_finalizer(
            """
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 70_400);
            finalizer.accept(new Float32Array(70_400));
            finalizer.observeScore(48_000, 0.40, 0.35);
            finalizer.observeScore(64_000, 0.30, 0.35);

            const split = finalizer.resolveDiarizedAtFinish([
              new SpeakerTurnSegment(0, 48_000, 0),
              new SpeakerTurnSegment(48_000, 70_400, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.40 : 0.30);

            assert.equal(split, undefined);
            assert.match(finalizer.lastResolutionReason(), /diarization-finish-score-margin/);
            """
        )

    def test_finish_keeps_a_contiguous_diarized_boundary_fail_open(self) -> None:
        self.run_finalizer(
            """
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 70_400);
            finalizer.accept(new Float32Array(70_400));
            finalizer.observeScore(48_000, 0.62, 0.35);
            finalizer.observeScore(64_000, 0.08, 0.35);

            const split = finalizer.resolveDiarizedAtFinish([
              new SpeakerTurnSegment(0, 48_000, 0),
              new SpeakerTurnSegment(48_000, 70_400, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.62 : 0.08, true);

            assert.equal(split, undefined);
            assert.equal(finalizer.lastResolutionReason(),
              'diarization-contiguous-boundary:48000');
            """
        )

    def test_diarized_boundary_must_agree_with_speaker_score_transition(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(64_000);
            samples.fill(0.1);
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 64_000);
            finalizer.accept(samples);
            finalizer.observeScore(48_000, 0.363, 0.35);
            finalizer.observeScore(56_000, -0.038, 0.35);
            finalizer.observeScore(64_000, 0.031, 0.35);

            const split = finalizer.resolveDiarized([
              new SpeakerTurnSegment(6_000, 20_000, 0),
              new SpeakerTurnSegment(20_000, 52_000, 1),
              new SpeakerTurnSegment(52_000, 64_000, 0),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.526 : 0.088);

            assert.equal(split, undefined);
            assert.equal(finalizer.lastResolutionReason(),
              'diarization-turn-order:0-1-0');
            """
        )

    def test_contiguous_diarized_boundary_requires_independent_refinement(self) -> None:
        self.run_finalizer(
            """
            const resolve = (rightStart) => {
              const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 4_000);
              finalizer.accept(new Float32Array(4_000));
              finalizer.observeScore(2_500, 0.62, 0.35);
              finalizer.observeScore(3_000, 0.12, 0.35);
              finalizer.observeScore(3_200, 0.08, 0.35);
              return finalizer.resolveDiarized([
                new SpeakerTurnSegment(0, 2_000, 0),
                new SpeakerTurnSegment(rightStart, 4_000, 1),
              ], 0.35, (_samples, speaker) => speaker === 0 ? 0.62 : 0.08, true);
            };

            const contiguous = resolve(2_000);
            assert.equal(contiguous, undefined);

            const quietGap = resolve(2_100);
            assert.ok(quietGap);
            assert.equal(quietGap.cutSample, 2_100);

            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 4_000);
            finalizer.accept(new Float32Array(4_000));
            finalizer.observeScore(2_500, 0.62, 0.35);
            finalizer.observeScore(3_000, 0.12, 0.35);
            finalizer.observeScore(3_200, 0.08, 0.35);
            const refined = finalizer.resolve([2.4], 0.35,
              (_samples, start, end) => {
                if (start === 1_000 && end === 2_000) return 0.62;
                if (start === 2_000 && end === 3_000) return 0.30;
                if (start === 1_400 && end === 2_400) return 0.62;
                if (start === 2_400 && end === 3_400) return 0.08;
                return undefined;
              }, [2_000]);
            assert.ok(refined);
            assert.equal(refined.cutSample, 2_400);
            """
        )

    def test_diarized_boundary_rejects_an_ambiguous_score_margin(self) -> None:
        self.run_finalizer(
            """
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 4_000);
            finalizer.accept(new Float32Array(4_000));
            finalizer.observeScore(2_500, 0.40, 0.35);
            finalizer.observeScore(3_000, 0.30, 0.35);
            finalizer.observeScore(3_200, 0.29, 0.35);

            const split = finalizer.resolveDiarized([
              new SpeakerTurnSegment(0, 2_000, 0),
              new SpeakerTurnSegment(2_100, 4_000, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.40 : 0.30, true);

            assert.equal(split, undefined);
            assert.match(finalizer.lastResolutionReason(), /diarization-score-margin/);
            """
        )

    def test_late_sequential_boundary_allows_a_conservative_prefix(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(72_000);
            samples.fill(0.1);
            const finalizer = new SpeakerTurnFinalizer(16_000, 24_000, 8_000, 2, 72_000);
            finalizer.accept(samples);
            finalizer.observeScore(48_000, 0.60, 0.35);
            finalizer.observeScore(56_000, 0.20, 0.35);
            finalizer.observeScore(64_000, 0.10, 0.35);

            const precise = finalizer.resolveDiarized([
              new SpeakerTurnSegment(0, 52_000, 0),
              new SpeakerTurnSegment(52_000, 72_000, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.60 : 0.10);

            assert.equal(precise, undefined);
            assert.equal(finalizer.lastResolutionReason(),
              'diarization-boundary-after-score-transition:52000:not-in:24000-48000');
            const containment = finalizer.resolveContainment();
            assert.ok(containment);
            assert.equal(containment.cutSample, 24_000);
            """
        )

    def test_boundary_is_independent_of_public_pcm_partitioning(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(3_600);
            for (let i = 0; i < 2_000; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;
            for (let i = 2_200; i < samples.length; i++) samples[i] = i % 2 === 0 ? 0.15 : -0.15;

            function cut(partitions) {
              const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
              let offset = 0;
              for (const size of partitions) {
                finalizer.accept(samples.slice(offset, offset + size));
                offset += size;
              }
              finalizer.observeScore(2_000, 0.65, 0.35);
              finalizer.observeScore(3_000, 0.20, 0.35);
              finalizer.observeScore(3_200, 0.10, 0.35);
              return finalizer.resolve([0.3, 1.0, 2.2], 0.35,
                (_samples, start, end) => end <= 2_200 ? 0.60 : start >= 2_200 ? 0.10 : undefined)?.cutSample;
            }

            assert.equal(cut([3_600]), 2_200);
            assert.equal(cut([137, 863, 41, 1_559, 1_000]), 2_200);
            """
        )

    def test_short_target_and_boundary_after_last_positive_window_are_resolved(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(5_000);
            samples.fill(0.2, 0, 2_000);
            samples.fill(0, 2_000, 2_100);
            samples.fill(0.12, 2_100);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 5_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_000, 0.62, 0.35);
            finalizer.observeScore(3_000, 0.18, 0.35);
            finalizer.observeScore(3_500, 0.10, 0.35);

            const split = finalizer.resolve([2.1], 0.35,
              (_samples, start, end) => end <= 2_100 ? 0.61 : start >= 2_100 ? 0.09 : undefined);
            assert.ok(split);
            assert.equal(split.cutSample, 2_100);
            """
        )

    def test_strong_hint_waits_for_its_right_context_instead_of_truncating(self) -> None:
        self.run_finalizer(
            """
            const initial = new Float32Array(3_500);
            initial.fill(0.1);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            finalizer.accept(initial);
            finalizer.observeScore(2_100, 0.60, 0.35);
            finalizer.observeScore(3_000, 0.20, 0.35);
            finalizer.observeScore(3_500, 0.10, 0.35);

            const scorer = (_samples, start, end) =>
              end <= 2_100 ? 0.60 : start >= 2_100 ? 0.10 : undefined;
            const early = finalizer.resolve([2.1], 0.35, scorer);
            assert.equal(early, undefined);
            assert.equal(finalizer.lastResolutionReason(), 'insufficient-refine-context');

            finalizer.accept(new Float32Array(100));
            const resolved = finalizer.resolve([2.1], 0.35, scorer);
            assert.ok(resolved);
            assert.equal(resolved.cutSample, 2_100);
            """
        )

    SQUARE_WAVE = """
            function squareWave(total, firstEnd, secondStart) {
              const samples = new Float32Array(total);
              for (let i = 0; i < firstEnd; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;
              for (let i = secondStart; i < total; i++) samples[i] = i % 2 === 0 ? 0.15 : -0.15;
              return samples;
            }
    """

    def test_finish_slice_declares_a_departure_the_streaming_rule_missed(self) -> None:
        # 与安卓 finishSliceDeclaresADepartureTheStreamingRuleMissed 相同。
        self.run_finalizer(self.SQUARE_WAVE + """
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(squareWave(3_600, 2_000, 2_200));
            finalizer.observeScore(2_000, 0.65, 0.35);
            // 机主尾音稀释的尾窗凑不出第二跳低分。
            assert.equal(finalizer.observeScore(3_000, 0.30, 0.35), 'below');
            assert.equal(finalizer.hasPendingDeparture(), false);
            assert.equal(finalizer.resolveContainment(), undefined);

            assert.equal(finalizer.observeFinishSlice(0.10, 0.35), true);
            assert.equal(finalizer.hasPendingDeparture(), true);
            const split = finalizer.resolveContainment();
            assert.ok(split);
            assert.equal(split.cutSample, 1_000);
            assert.equal(finalizer.lastScore(), 0.10);
        """)

    def test_finish_slice_leaves_target_departed_and_unconfirmed_turns_alone(self) -> None:
        self.run_finalizer(self.SQUARE_WAVE + """
            const target = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            target.accept(squareWave(3_600, 2_000, 2_200));
            target.observeScore(2_000, 0.65, 0.35);
            assert.equal(target.observeFinishSlice(0.60, 0.35), false);
            assert.equal(target.hasPendingDeparture(), false);
            assert.equal(target.resolveContainment(), undefined);

            const departed = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            departed.accept(squareWave(3_600, 2_000, 2_200));
            departed.observeScore(2_000, 0.65, 0.35);
            departed.observeScore(3_000, 0.20, 0.35);
            departed.observeScore(3_200, 0.10, 0.35);
            assert.equal(departed.observeFinishSlice(0.10, 0.35), false);

            const unconfirmed = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            unconfirmed.accept(squareWave(3_600, 2_000, 2_200));
            assert.equal(unconfirmed.observeFinishSlice(0.10, 0.35), false);
        """)

    def test_finish_slice_gate_follows_owner_lowest_window_and_keeps_floor(self) -> None:
        # 与安卓 speakerFinishSliceGateScore 两组用例相同（2026-12-04 客户 VR 语料与标定场景）。
        self.run_finalizer("""
            const near = (actual, expected) => assert.ok(Math.abs(actual - expected) < 1e-9, `${actual} != ${expected}`);
            near(speakerFinishSliceGateScore(0.35, 0.412), 0.362);
            near(speakerFinishSliceGateScore(0.35, 0.418), 0.368);
            near(speakerFinishSliceGateScore(0.35, 0.408), 0.358);
            assert.equal(speakerFinishSliceGateScore(0.35, 0.525), 0.45);
            assert.equal(speakerFinishSliceGateScore(0.35, 0.45), 0.45);
            assert.equal(speakerFinishSliceGateScore(0.35, undefined), 0.45);
            assert.equal(speakerFinishSliceGateScore(0.40, 0.41), 0.40);
            assert.equal(speakerFinishSliceGateScore(0.60, 0.41), 0.60);
        """)

    def test_finalizer_tracks_the_lowest_confirmed_target_window(self) -> None:
        self.run_finalizer(self.SQUARE_WAVE + """
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(squareWave(3_600, 2_000, 2_200));
            assert.equal(finalizer.lowestTargetScore(), undefined);
            finalizer.observeScore(1_000, 0.412, 0.35);
            finalizer.observeScore(1_500, 0.563, 0.35);
            finalizer.observeScore(2_000, 0.30, 0.35);
            assert.equal(finalizer.lowestTargetScore(), 0.412);
            assert.equal(finalizer.bestTargetScore(), 0.563);
            // 客户 0011：切片 0.450 对门 0.362，不是离场。
            const gate = speakerFinishSliceGateScore(0.35, finalizer.lowestTargetScore());
            assert.equal(finalizer.observeFinishSlice(0.450, gate), false);
            finalizer.reset();
            assert.equal(finalizer.lowestTargetScore(), undefined);
        """)

    def test_finish_slice_departure_gets_a_precise_cut_at_finish(self) -> None:
        # 鸿蒙收尾：切片判离场后按收尾语义定位，切在真实换人处而不是保守前缀（1_000）。
        self.run_finalizer("""
            const samples = new Float32Array(3_700);
            samples.fill(0.1, 0, 2_100);
            samples.fill(0.3, 2_100);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_100, 0.60, 0.35);
            assert.equal(finalizer.observeFinishSlice(0.20, speakerFinishSliceGateScore(0.35)), true);
            const scorer = (_samples, start, end) =>
              end <= 2_100 ? 0.60 : start >= 2_100 ? 0.10 : undefined;
            const split = finalizer.resolve([2.1], 0.35, scorer, [], true);
            assert.ok(split);
            assert.equal(split.cutSample, 2_100);
        """)

    def test_finish_commits_score_the_finish_slice_before_resolving(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        self.assertIn("const FINISH_DEPARTURE_SLICE_MS: number = 1200;", source)
        tail = source.split("private finishSliceTail(", 1)[1].split("private observeFinishSliceScore", 1)[0]
        self.assertIn("!finalizer.isTargetConfirmed() || finalizer.hasPendingDeparture()", tail)
        self.assertIn("speechAlignedTail(", tail)
        observe = source.split("private observeFinishSliceScore(", 1)[1].split("/**", 1)[0]
        self.assertIn("speakerFinishSliceGateScore(config.threshold, finalizer.lowestTargetScore())", observe)
        self.assertIn("finalizer.observeFinishSlice(score, gate)", observe)
        for name in ("private commitSpeakerTurnAtFinish(): boolean", "private async commitSpeakerTurnAtFinishAsync()"):
            body = source.split(name, 1)[1].split("return committed;", 1)[0]
            self.assertLess(body.index("this.finishSliceTail(finalizer)"),
                            body.index("const finishRecovery = finalizer.hasPendingFinishDeparture()"))
            self.assertIn("this.observeFinishSliceScore(finalizer, config, score, startedMs)", body)

    def test_finish_does_not_wait_for_a_late_hint_right_context(self) -> None:
        # 客户场景（12-16）：机主说完旁人只接了 1~2 s 就结束，晚到的强提示没有右侧上下文。
        # 流式时等它的证据；收尾不会再有音频，必须用已有候选定位，而不是退回保守前缀截掉机主句尾。
        self.run_finalizer(
            """
            const samples = new Float32Array(3_700);
            samples.fill(0.1, 0, 2_100);
            samples.fill(0.3, 2_100);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_100, 0.60, 0.35);
            finalizer.observeScore(3_000, 0.20, 0.35);
            finalizer.observeScore(3_500, 0.10, 0.35);
            const scorer = (_samples, start, end) =>
              end <= 2_100 ? 0.60 : start >= 2_100 ? 0.10 : undefined;

            assert.equal(finalizer.resolve([2.1, 3.0], 0.35, scorer), undefined);
            assert.equal(finalizer.lastResolutionReason(), 'insufficient-refine-context');
            const atFinish = finalizer.resolve([2.1, 3.0], 0.35, scorer, [], true);
            assert.ok(atFinish);
            assert.equal(atFinish.cutSample, 2_100);
            """
        )

    def test_finish_commits_resolve_with_finish_semantics(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        commit = source.split("private commitSpeakerTurnAtFinish", 1)[1].split(
            "setTargetSpeaker", 1
        )[0]
        self.assertIn(
            "this.commitCleanSpeakerTurn(true, false, finishRecovery || finishDiarization, true)",
            commit,
        )
        self.assertIn(
            "this.commitCleanSpeakerTurnAsync(\n      true, false, finishRecovery || finishDiarization, true)",
            commit,
        )
        for name in ("private resolveSpeakerTurnAcoustic(", "private async resolveSpeakerTurnAcousticAsync("):
            body = source.split(name, 1)[1].split("Logger.metric", 1)[0]
            self.assertIn("boundaryHints, atFinish)", body)

    def test_departure_uses_candidate_context_not_entire_search_band_context(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(4_200);
            for (let i = 0; i < 2_000; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;
            for (let i = 2_200; i < samples.length; i++) samples[i] = i % 2 === 0 ? 0.15 : -0.15;

            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            for (let i = 2_000; i < 2_500; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;
            samples.fill(0, 2_500, 2_600);
            finalizer.accept(samples.slice(0, 3_700));
            finalizer.observeScore(2_500, 0.65, 0.35);
            finalizer.observeScore(3_500, 0.20, 0.35);
            finalizer.observeScore(3_700, 0.10, 0.35);

            const split = finalizer.resolve([0.3, 1.0, 2.5], 0.35,
              (_samples, start, end) => end <= 2_500 ? 0.60 : start >= 2_500 ? 0.10 : undefined);
            assert.equal(finalizer.needsMoreContext(), false);
            assert.equal(split?.cutSample, 2_500);
            """
        )

    def test_acoustic_resolver_scans_transition_instead_of_trusting_one_late_valley(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(5_000);
            samples.fill(0.2, 0, 2_000);
            samples.fill(0.12, 2_000);
            // A later quiet patch is not the speaker boundary. The previous implementation picked
            // it once, obtained a contaminated left score, then failed open.
            samples.fill(0, 2_750, 2_900);

            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 250, 2, 10_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_500, 0.60, 0.35);
            finalizer.observeScore(3_000, 0.20, 0.35);
            finalizer.observeScore(3_250, 0.10, 0.35);

            let scoreCalls = 0;
            const split = finalizer.resolve([], 0.35, (_samples, start, end) => {
              scoreCalls += 1;
              if (end <= 2_000) return 0.62;
              if (start >= 2_000) return 0.08;
              return 0.20;
            });
            assert.ok(split);
            assert.equal(split.cutSample, 2_000);
            assert.ok(scoreCalls <= 8, `speaker scorer calls must be bounded, got ${scoreCalls}`);
            assert.match(finalizer.lastResolutionReason(), /candidate=2000/);
            """
        )

    def test_acoustic_candidates_publish_a_safe_predecode_bound(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(4_000);
            samples.fill(0.1);
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_500, 0.62, 0.35);
            finalizer.observeScore(3_000, 0.12, 0.35);
            finalizer.observeScore(3_200, 0.08, 0.35);

            const pending = finalizer.resolve([2.4], 0.35,
              () => undefined, [2_200]);
            assert.equal(pending, undefined);
            assert.equal(finalizer.candidatePrefixEndSample(), 1_500);
            assert.ok(finalizer.candidatePrefixEndSample() >= finalizer.safePrefixEndSample());

            // 多个强候选填满前 4 槽时，预解码共享上限留在候选区左沿（高于保守前缀）。
            const tightPending = finalizer.resolve([2.4, 2.6], 0.35,
              () => undefined, [2_200]);
            assert.equal(tightPending, undefined);
            assert.equal(finalizer.candidatePrefixEndSample(), 2_200);

            const split = finalizer.resolve([2.4], 0.35,
              (_samples, start, end) => end <= 2_200 ? 0.62 : start >= 2_200 ? 0.08 : 0.20,
              [2_200]);
            assert.ok(split);
            assert.ok(finalizer.candidatePrefixEndSample() <= split.cutSample);
            finalizer.reset();
            assert.equal(finalizer.candidatePrefixEndSample(), -1);
            """
        )

    def test_ambiguous_boundaries_do_not_claim_a_precise_split(self) -> None:
        self.run_finalizer(
            """
            const continuous = new Float32Array(3_600);
            for (let i = 0; i < continuous.length; i++) continuous[i] = i % 2 === 0 ? 0.2 : -0.2;

            const oneDip = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            oneDip.accept(continuous);
            oneDip.observeScore(2_000, 0.65, 0.35);
            assert.equal(oneDip.observeScore(2_400, 0.20, 0.35), 'below');
            assert.equal(oneDip.resolve([0.3, 1.0, 2.2], 0.35, () => 0.1), undefined);

            const noValley = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            noValley.accept(continuous);
            noValley.observeScore(2_000, 0.65, 0.35);
            noValley.observeScore(3_000, 0.20, 0.35);
            noValley.observeScore(3_200, 0.10, 0.35);
            assert.equal(noValley.resolve([0.3, 1.0, 2.2], 0.35, () => 0.1), undefined);

            const contradictory = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            const withValley = continuous.slice();
            withValley.fill(0, 2_000, 2_200);
            contradictory.accept(withValley);
            contradictory.observeScore(2_000, 0.65, 0.35);
            contradictory.observeScore(3_000, 0.20, 0.35);
            contradictory.observeScore(3_200, 0.10, 0.35);
            assert.equal(contradictory.resolve([0.3, 1.0, 2.2], 0.35, () => 0.60), undefined);
            """
        )

    def test_ambiguous_sequential_departure_uses_safe_containment_prefix(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(3_600);
            for (let i = 0; i < samples.length; i++) samples[i] = i % 2 === 0 ? 0.2 : -0.2;

            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.accept(samples);
            finalizer.observeScore(2_000, 0.65, 0.35);
            finalizer.observeScore(3_000, 0.20, 0.35);
            finalizer.observeScore(3_200, 0.10, 0.35);
            assert.equal(finalizer.resolve([0.3, 1.0, 2.2], 0.35, () => 0.1), undefined);

            const containment = finalizer.resolveContainment();
            assert.ok(containment);
            assert.equal(containment.cutSample, 1_000);
            assert.equal(containment.prefix.length, 1_000);
            assert.equal(containment.suffix.length, 2_600);
            assert.equal(finalizer.lastResolutionReason(), 'containment-safe-prefix:1000');
            """
        )

    def test_containment_requires_a_confirmed_uncapped_departure(self) -> None:
        self.run_finalizer(
            """
            const beforeDeparture = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            beforeDeparture.accept(new Float32Array(2_000));
            beforeDeparture.observeScore(2_000, 0.65, 0.35);
            assert.equal(beforeDeparture.resolveContainment(), undefined);
            assert.equal(beforeDeparture.lastResolutionReason(), 'containment-not-ready');

            const capped = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 2_500);
            capped.accept(new Float32Array(3_000));
            capped.observeScore(2_000, 0.65, 0.35);
            capped.observeScore(2_200, 0.20, 0.35);
            capped.observeScore(2_400, 0.10, 0.35);
            assert.equal(capped.resolveContainment(), undefined);
            assert.equal(capped.lastResolutionReason(), 'containment-buffer-capped');
            """
        )

    def test_containment_cut_is_independent_of_caller_pcm_partitioning(self) -> None:
        self.run_finalizer(
            """
            const samples = new Float32Array(3_600);
            samples.fill(0.2);
            const resolveWithChunks = (chunks) => {
              const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
              let offset = 0;
              for (const size of chunks) {
                finalizer.accept(samples.slice(offset, offset + size));
                offset += size;
              }
              finalizer.observeScore(2_000, 0.65, 0.35);
              finalizer.observeScore(3_000, 0.20, 0.35);
              finalizer.observeScore(3_200, 0.10, 0.35);
              return finalizer.resolveContainment();
            };
            const whole = resolveWithChunks([3_600]);
            const framed = resolveWithChunks([320, 160, 640, 80, 1_000, 1_400]);
            assert.ok(whole);
            assert.ok(framed);
            assert.equal(whole.cutSample, framed.cutSample);
            assert.deepEqual(Array.from(whole.prefix), Array.from(framed.prefix));
            assert.deepEqual(Array.from(whole.suffix), Array.from(framed.suffix));
            """
        )

    def test_sequential_classification_remains_pending_while_refine_context_arrives(self) -> None:
        self.run_finalizer(
            """
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 10_000);
            finalizer.deferResolution(
              'sequential-boundary-ambiguous:diarization-boundary-after-score-transition:3200:not-in:1000-3000:insufficient-refine-context');
            assert.equal(finalizer.needsMoreContext(), true);
            """
        )

    def test_finish_departure_reaches_the_acoustic_resolver(self) -> None:
        """设备实测：pyannote 聚类把两个人并成一个标签时，finish 不能直接 fail-open。

        会话 5 的诊断链是 score 0.70 -> 0.17 判定离场、
        `reason=diarization-speaker-count:1`、`decision=fail-open`，非机主首句随机主 final
        发了出去。声学解析器自带左右目标分验证，不依赖 diarization 的聚类，finish 时必须也走到。
        """
        source = RUNTIME.read_text(encoding="utf-8")
        for resolver_name in ("private resolveSpeakerTurnSplit", "private async resolveSpeakerTurnSplitAsync"):
            resolver = source.split(resolver_name, 1)[1].split("private resolveSpeakerTurnAcoustic", 1)[0]
            self.assertNotIn("if (finishTriggered) return undefined", resolver)
            self.assertNotIn("|| finishTriggered ||", resolver)

    def test_confirmed_departure_contains_instead_of_publishing_a_mixture(self) -> None:
        """两次低分已独立证明机主离场时，任一解析器定不出边界都应退到保守前缀，而不是 fail-open。"""
        source = RUNTIME.read_text(encoding="utf-8")
        containment = source.split("private canContainSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        self.assertIn("this.svTurnFinalizer?.hasPendingDeparture()", containment)
        self.assertIn("SPEAKER_TURN_CONTAINABLE_REASONS.some", containment)
        # 重叠与缓冲越界不可包含：同时说话没有单一切点。
        self.assertIn("if (unresolvedReason === 'unsupported-overlap') return false", containment)
        reasons = source.split("const SPEAKER_TURN_CONTAINABLE_REASONS", 1)[1].split(
            "= [", 1)[1].split("];", 1)[0]
        self.assertIn("'diarization-speaker-count:'", reasons)
        self.assertIn("'no-verified-boundary:'", reasons)
        self.assertNotIn("buffer-capped", reasons)
        self.assertNotIn("unsupported-overlap", reasons)

    def test_runtime_contains_sequential_ambiguity_but_preserves_overlap_scope(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        containment = source.split("private canContainSpeakerTurn", 1)[1].split(
            "private resolveSpeakerTurnSplit", 1
        )[0]
        self.assertIn("unresolvedReason.startsWith('sequential-boundary-ambiguous:')", containment)
        self.assertIn("isSpeakerTurnSegmentationModelLoaded()", containment)
        resolver = source.split("private resolveSpeakerTurnContainment", 1)[1].split(
            "private canContainSpeakerTurn", 1
        )[0]
        self.assertIn("if (!this.canContainSpeakerTurn(unresolvedReason)) return undefined", resolver)
        self.assertIn("finalizer.resolveContainment()", resolver)
        precise_resolver = source.split("private resolveSpeakerTurnSplit", 1)[1].split(
            "private replaySpeakerSuffix", 1
        )[0]
        self.assertIn(
            "diarizationReason.startsWith('diarization-boundary-after-score-transition:')",
            precise_resolver,
        )
        self.assertNotIn(
            "acousticSplit !== undefined || finalizer.needsMoreContext()",
            precise_resolver,
        )
        self.assertIn(
            "`sequential-boundary-ambiguous:${diarizationReason}:${acousticReason}`",
            precise_resolver,
        )

        finalizer_source = FINALIZER.read_text(encoding="utf-8")
        context_gate = finalizer_source.split("needsMoreContext(): boolean", 1)[1].split(
            "hasPendingDeparture", 1
        )[0]
        self.assertIn("this.resolutionReason.endsWith(':insufficient-refine-context')", context_gate)

        departure = source.split("if (state === 'departure'", 1)[1].split(
            "private speakerVadScoreScheduler", 1
        )[0]
        reject_index = departure.index("this.svRejectCurrentUtterance = true")
        endpoint_index = departure.index("this.triggerSpeakerVadEndpoint()", reject_index)
        self.assertLess(reject_index, endpoint_index)

        rejected_final = source.split("if (speakerVadReject)", 1)[1].split(
            "const targetConfig", 1
        )[0]
        self.assertIn("result.text = '';", rejected_final)
        self.assertIn("result.tokens = [];", rejected_final)
        self.assertIn("result.timestamps = [];", rejected_final)
        self.assertIn("result.tokenConfidences = [];", rejected_final)

    def test_speaker_vad_preserves_requested_partials_while_final_stays_gated(self) -> None:
        source = SPEECH_RECOGNIZE_SDK.read_text(encoding="utf-8")
        start = source.split("const verify = strictBooleanParam", 1)[1].split(
            "this.policeFinalSession =", 1
        )[0]
        self.assertIn(
            "this.partialRequested = params.extraParams['enablePartialResult'] !== false;",
            start,
        )
        self.assertIn("this.partialEnabled = this.partialRequested;", start)
        runtime_toggle = source.split("setSpeakerVadEnabled(enabled: boolean)", 1)[1].split(
            "finish(sessionId: string)", 1
        )[0]
        self.assertNotIn("if (enabled) this.partialEnabled = false;", runtime_toggle)
        self.assertNotIn("this.partialRequested && !enabled", runtime_toggle)

        android = ANDROID_DINGQIAO_ENGINE.read_text(encoding="utf-8")
        self.assertIn("partialRequested = DingqiaoEngineConfig.enablePartialResult(params)", android)
        self.assertIn("enablePartial = partialRequested", android)
        self.assertNotIn("if (enabled) enablePartial = false", android)
        self.assertNotIn("partialRequested && !enabled", android)
        self.assertIn("val speakerVadBeforeToggle = speakerVadEnabled", android)
        self.assertIn(
            "speakerVadEnabled = if (disabled) false else speakerVadBeforeToggle",
            android,
        )
        self.assertIn("enablePartial = partialRequested", android)
        dispatch = android.split("private fun dispatchResult(", 1)[1].split(
            "private fun resultPayload(", 1
        )[0]
        self.assertIn("if (!isFinal && !enablePartial) return@execute", dispatch)

        harmony_decode = RUNTIME.read_text(encoding="utf-8").split(
            "private processDecodedResult(", 1
        )[1].split("private dispatchFinal(", 1)[0]
        self.assertNotIn("this.speakerVadEnabled && !this.svTargetConfirmed", harmony_decode)

        android_core = ANDROID_SESSION_IMPL.read_text(encoding="utf-8")
        post_partial = android_core.split("private fun postPartial(", 1)[1].split(
            "private fun postFinalToProcessor(", 1
        )[0]
        self.assertNotIn("speakerVadEnabled && !svTargetConfirmed", post_partial)

    def test_quiet_margin_departure_split_preserves_trailing_syllables_before_pause(self) -> None:
        self.run_finalizer(
            """
            const wave = new Float32Array(5_000);
            for (let i = 0; i < wave.length; i++) {
              if (i < 2_360) wave[i] = i % 2 === 0 ? 0.25 : -0.25;
              else if (i >= 3_000) wave[i] = i % 2 === 0 ? 0.18 : -0.18;
            }
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            finalizer.accept(wave);
            assert.equal(finalizer.observeScore(2_600, 0.62, 0.35, true), 'target-confirmed');
            assert.equal(finalizer.observeScore(3_400, 0.18, 0.35, true), 'below');
            assert.equal(finalizer.observeScore(3_900, 0.12, 0.35, true), 'departure');
            const split = finalizer.resolve([2.15], 0.45, (_samples, start, end) => {
              const mid = (start + end) / 2;
              if (end === 3_000) return 0.40;
              if (mid <= 2_560) return 0.65;
              if (start >= 2_500) return 0.15;
              return 0.22;
            });
            assert.ok(split);
            assert.equal(split.cutSample, 2_560);
            """
        )

    def test_finish_departure_relaxes_right_context_to_half_second(self) -> None:
        self.run_finalizer(
            """
            const wave = new Float32Array(3_000);
            for (let i = 0; i < wave.length; i++) {
              if (i < 2_200) wave[i] = i % 2 === 0 ? 0.25 : -0.25;
              else if (i >= 2_500) wave[i] = i % 2 === 0 ? 0.18 : -0.18;
            }
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            finalizer.accept(wave);
            assert.equal(finalizer.observeScore(2_200, 0.60, 0.35, true), 'target-confirmed');
            assert.equal(finalizer.observeScore(2_700, 0.18, 0.35, true), 'below');
            assert.equal(finalizer.observeScore(3_000, 0.12, 0.35, true), 'departure');
            const scorer = (_samples, start, end) => {
              if (end <= 2_500) return 0.64;
              if (start >= 2_300) return 0.14;
              return 0.25;
            };
            assert.equal(finalizer.resolve([], 0.45, scorer, [], false), undefined);
            assert.equal(finalizer.lastResolutionReason(), 'insufficient-refine-context');
            const finishSplit = finalizer.resolve([], 0.45, scorer, [], true);
            assert.ok(finishSplit);
            assert.ok(finishSplit.cutSample >= 2_320 && finishSplit.cutSample <= 2_500);
            """
        )

    def test_arrival_handles_zero_window_start_and_zero_hop_carryover_safely(self) -> None:
        self.run_finalizer(
            """
            const arrivalWave = new Float32Array(3_500);
            for (let i = 0; i < arrivalWave.length; i++) {
              if (i < 1_200) arrivalWave[i] = i % 2 === 0 ? 0.15 : -0.15;
              else if (i >= 1_500) arrivalWave[i] = i % 2 === 0 ? 0.22 : -0.22;
            }
            const immediate = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            immediate.accept(arrivalWave);
            assert.equal(immediate.observeScore(1_000, 0.20, 0.35, true), 'waiting-target');
            assert.equal(immediate.observeScore(1_500, 0.55, 0.35, true), 'target-confirmed');
            const split0 = immediate.resolveArrival(300, 1_000);
            assert.ok(split0);
            assert.equal(split0.cutSample, 1_420);
            assert.equal(split0.prefixIsTarget, false);

            const carryoverWave = new Float32Array(3_000);
            for (let i = 0; i < carryoverWave.length; i++) {
              if (i < 400) carryoverWave[i] = i % 2 === 0 ? 0.16 : -0.16;
              else if (i >= 700) carryoverWave[i] = i % 2 === 0 ? 0.22 : -0.22;
            }
            const carryover = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            carryover.accept(carryoverWave);
            assert.equal(carryover.observeScore(1_500, 0.55, 0.35, true), 'target-confirmed');
            assert.equal(carryover.resolveArrival(300, 1_000, false), undefined);
            const carrySplit = carryover.resolveArrival(300, 1_000, true);
            assert.ok(carrySplit);
            assert.equal(carrySplit.cutSample, 620);
            assert.equal(carrySplit.prefixIsTarget, false);

            const silentHead = new Float32Array(3_000);
            for (let i = 0; i < silentHead.length; i++) {
              if ((i >= 400 && i < 700) || i >= 1_000) silentHead[i] = i % 2 === 0 ? 0.22 : -0.22;
            }
            const silentCarry = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            silentCarry.accept(silentHead);
            silentCarry.observeScore(1_500, 0.55, 0.35, true);
            assert.equal(silentCarry.resolveArrival(300, 1_000, true), undefined);
            assert.equal(silentCarry.lastResolutionReason(), 'arrival-zero-hop-silent-head');

            const latePauseWave = new Float32Array(3_000);
            for (let i = 0; i < latePauseWave.length; i++) {
              if (i < 900) latePauseWave[i] = i % 2 === 0 ? 0.15 : -0.15;
              else if (i >= 1_200 && i < 1_700) latePauseWave[i] = i % 2 === 0 ? 0.22 : -0.22;
              else if (i >= 2_000) latePauseWave[i] = i % 2 === 0 ? 0.22 : -0.22;
            }
            const latePause = new SpeakerTurnFinalizer(1_000, 1_500, 500, 2, 10_000);
            latePause.accept(latePauseWave);
            assert.equal(latePause.observeScore(1_000, 0.22, 0.35, true), 'waiting-target');
            assert.equal(latePause.observeScore(2_150, 0.46, 0.35, true), 'target-confirmed');
            const lateSplit = latePause.resolveArrival(300, 1_000);
            assert.ok(lateSplit);
            assert.equal(lateSplit.cutSample, 1_120);
            """
        )

    def test_diarized_boundary_snaps_to_nearby_quiet_valley(self) -> None:
        self.run_finalizer(
            """
            const wave = new Float32Array(4_000);
            for (let i = 0; i < wave.length; i++) {
              if (i < 2_260) wave[i] = i % 2 === 0 ? 0.25 : -0.25;
              else if (i >= 2_460) wave[i] = i % 2 === 0 ? 0.18 : -0.18;
            }
            const finalizer = new SpeakerTurnFinalizer(1_000, 1_000, 200, 2, 4_000);
            finalizer.accept(wave);
            finalizer.observeScore(2_500, 0.62, 0.35, true);
            finalizer.observeScore(3_000, 0.12, 0.35, true);
            finalizer.observeScore(3_200, 0.08, 0.35, true);
            const split = finalizer.resolveDiarized([
              new SpeakerTurnSegment(0, 2_000, 0),
              new SpeakerTurnSegment(2_120, 4_000, 1),
            ], 0.35, (_samples, speaker) => speaker === 0 ? 0.62 : 0.08, true);
            assert.ok(split);
            assert.equal(split.cutSample, 2_360);
            """
        )

    def test_speaker_window_memo_caches_by_checksum_and_evicts_lru(self) -> None:
        memo_path = (
            REPO_ROOT
            / "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerWindowMemo.ts"
        )
        script = (
            f"import {{ SpeakerWindowMemo }} from '{memo_path.as_posix()}';\n"
            """
            import assert from 'node:assert/strict';
            const memo = new SpeakerWindowMemo(2);
            const a = new Float32Array([0.1, -0.2, 0.3, -0.4]);
            const b = new Float32Array([0.2, -0.1, 0.4, -0.3]);
            const c = new Float32Array([0.5, -0.5, 0.5, -0.5]);
            const embA = new Float32Array([1, 0]);
            const embB = new Float32Array([0, 1]);
            const embC = new Float32Array([1, 1]);
            memo.put(a, embA);
            memo.put(b, embB);
            assert.equal(memo.lookup(a), embA);
            memo.put(c, embC);
            assert.equal(memo.lookup(b), undefined);
            assert.equal(memo.lookup(a), embA);
            assert.equal(memo.lookup(c), embC);
            const padded = new Float32Array([9, 0.1, -0.2, 0.3, -0.4, 9]);
            assert.equal(memo.lookup(padded, 1, 4), embA);
            """
        )
        subprocess.run(
            ["node", "--experimental-strip-types", "--input-type=module", "-e", script],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_harmony_runtime_wires_arrival_split_and_zero_hop_carryover(self) -> None:
        source = RUNTIME.read_text(encoding="utf-8")
        sync_eval = source.split("private maybeTriggerSpeakerVadEndpoint", 1)[1].split(
            "private speakerVadSpeechWasActive", 1
        )[0]
        async_eval = source.split("private async evaluateSpeakerVadInferenceAsync", 1)[1].split(
            "private speakerVadScoreScheduler", 1
        )[0]
        for body in (sync_eval, async_eval):
            self.assertIn("state === 'target-confirmed' && this.svTargetPublishedInSession", body)
            self.assertIn("finalizer.resolveArrival(", body)
            self.assertIn("this.svPrecededByRejectedUtterance", body)
            self.assertIn("decision=contain-on-arrival", body)

        delivery = source.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertIn("this.svPrecededByRejectedUtterance = true;", delivery)
        self.assertIn("this.svPrecededByRejectedUtterance = false;", delivery)

        commit = source.split("private commitCleanSpeakerTurn", 1)[1].split(
            "private fallBackFromEmptyCleanPrefix", 1
        )[0]
        self.assertIn("!split.prefixIsTarget", commit)
        self.assertIn("!split.prefixIsTarget)", commit)
        self.assertIn("this.commitEmptyArrivalSuffix(", commit)
        self.assertIn("this.commitEmptyArrivalSuffixAsync(", commit)

    def test_sliding_window_starts_includes_trailing_uncovered_window(self) -> None:
        script = (
            f"import {{ speakerSlidingWindowStarts }} from '{FINALIZER.as_posix()}';\n"
            """
            import assert from 'node:assert/strict';
            assert.deepEqual(speakerSlidingWindowStarts(20000, 24000, 8000), []);
            assert.deepEqual(speakerSlidingWindowStarts(24000, 24000, 8000), [0]);
            assert.deepEqual(speakerSlidingWindowStarts(27200, 24000, 8000), [0, 3200]);
            assert.deepEqual(speakerSlidingWindowStarts(32000, 24000, 8000), [0, 8000]);
            assert.deepEqual(speakerSlidingWindowStarts(36000, 24000, 8000), [0, 8000, 12000]);
            """
        )
        subprocess.run(
            ["node", "--experimental-strip-types", "--input-type=module", "-e", script],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_arrival_prefix_gate_and_batch_scoring_on_harmony_and_android(self) -> None:
        runtime_src = RUNTIME.read_text(encoding="utf-8")
        delivery = runtime_src.split("private deliverSpeakerFinal", 1)[1].split(
            "private flushPendingSpeakerFinals", 1
        )[0]
        self.assertIn("const arrivalFloor = speakerFinalGateScore(pending.speakerVadThreshold, false);", delivery)
        self.assertIn("pending.forceRejectArrivalPrefix", delivery)
        self.assertIn("pending.result.speakerScore < arrivalFloor", delivery)

        score_async = runtime_src.split("private async scoreSamplesAsync(", 1)[1].split(
            "private async scoreSamplesBatchAsync(", 1
        )[0]
        self.assertIn("speakerSlidingWindowStarts(samples.length, winSamples, hopSamples)", score_async)
        self.assertIn("await extractor.computeBatchAsync(missStreams)", score_async)

        android_src = ANDROID_SESSION_IMPL.read_text(encoding="utf-8")
        self.assertIn("val arrivalFloor = speakerFinalGateScore(", android_src)
        self.assertIn("prefixScore < arrivalFloor", android_src)


if __name__ == "__main__":
    unittest.main()
