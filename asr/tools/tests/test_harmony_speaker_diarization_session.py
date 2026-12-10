import re
import subprocess
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
DIARIZATION = ROOT / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/diarization"
MODELS = ROOT / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/DingqiaoModels.ets"
REGISTRY = DIARIZATION / "OnlineSpeakerRegistry.ts"
BARRIER = DIARIZATION / "SpeakerDiarizationFinishBarrier.ts"
TIMELINE = DIARIZATION / "SpeakerDiarizationTranscriptState.ts"
CLUSTERER = DIARIZATION / "SpeakerDiarizationGlobalClusterer.ts"
RUNTIME_LEASE = DIARIZATION / "SpeakerDiarizationRuntimeLease.ts"
TURN_NATIVE = ROOT / "asr/harmony/sdk/src/main/cpp/speaker_turn_segmenter.cpp"
TURN_TYPES = ROOT / "asr/harmony/sdk/src/main/cpp/types/libamphion_asr/index.d.ts"
RUNTIME = ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets"
CORE_TYPES = ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/Types.ets"
CORE_DIARIZATION = ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerDiarizationInference.ets"
PUBLIC_MODELS = ROOT / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/DingqiaoModels.ets"
CONFIG_POLICY = DIARIZATION / "SpeakerDiarizationConfigPolicy.ts"
SPEAKER_INDEX_POLICY = DIARIZATION / "SpeakerDiarizationSpeakerIndex.ts"
LOCAL_CLIENT = DIARIZATION / "SortformerLocalClient.ets"
SESSION = DIARIZATION / "SpeakerDiarizationSession.ets"
ADAPTER = ROOT / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/SpeechRecognizeSdk.ets"
DEVICE_STRESS = ROOT / (
    "delivery/harmony-dingqiao/samples/dingqiao-demo/entry/src/main/ets/util/DeviceStressTest.ets"
)
ENTRY_ABILITY = ROOT / (
    "delivery/harmony-dingqiao/samples/dingqiao-demo/entry/src/main/ets/entryability/EntryAbility.ets"
)
DEMO_MANIFEST = ROOT / "delivery/harmony-dingqiao/samples/dingqiao-demo/entry/src/main/module.json5"
PUBLIC_DOC = ROOT / "delivery/harmony-dingqiao/docs/语音识别SDK接口.md"
TS_LOADER = ROOT / "asr/tools/tests/ts_extension_loader.mjs"


def run_node(script: str) -> None:
    subprocess.run(
        [
            "node",
            "--experimental-strip-types",
            "--experimental-loader",
            TS_LOADER.as_uri(),
            "--input-type=module",
            "-e",
            textwrap.dedent(script),
        ],
        check=True,
        cwd=ROOT,
    )


class HarmonySpeakerDiarizationSessionTest(unittest.TestCase):
    def test_meeting_stress_exports_the_final_diarization_timeline(self) -> None:
        carrier = DEVICE_STRESS.read_text(encoding="utf-8")
        self.assertIn("SpeakerDiarizationResult", carrier)
        self.assertIn("onSpeakerDiarizationUpdate(", carrier)
        self.assertIn("onSpeakerDiarizationResult(", carrier)
        self.assertIn("speakerDiarizationResults", carrier)
        self.assertIn("speakerTurnsHex", carrier)
        meeting_cycle = carrier.split("async function runCustomerScenarioCycle", 1)[1].split(
            "async function run", 1
        )[0]
        self.assertIn("events.speakerDiarizationTerminalResults === 1", meeting_cycle)
        self.assertIn("events.speakerDiarizationViolations === 0", meeting_cycle)
        self.assertIn("events.speakerDiarizationDegraded === 0", meeting_cycle)
        self.assertIn("events.speakerDiarizationSpeakerCount > 0", meeting_cycle)
        self.assertIn("events.speakerTurnsJson !== '[]'", meeting_cycle)
        self.assertIn("speakerDiarizationTerminalOrderOk", meeting_cycle)

    def test_public_diarization_api_is_generic_optional_and_does_not_reuse_asr_last_fields(self) -> None:
        models = PUBLIC_MODELS.read_text(encoding="utf-8")
        for field in ("utteranceId?", "speakerIndex: number = -1",
                      "secondarySpeakerIndexes: number[] = []",
                      "speakerConfidence: number = 0"):
            self.assertIn(field, models)
        self.assertIn("speakerDiarization?: SpeakerDiarizationConfig", models)
        self.assertIn("export class SpeakerDiarizationConfig", models)
        self.assertIn("maxSpeakers: number = 4", models)
        self.assertNotIn("serviceUrl", models)
        self.assertNotIn("serviceHeaders", models)
        self.assertIn("onSpeakerDiarizationUpdate?", models)
        self.assertIn("onSpeakerDiarizationResult?", models)
        self.assertIn("export class SpeakerDiarizationUpdate", models)
        self.assertIn("export class SpeakerDiarizationResult", models)
        self.assertIn("export enum SpeakerDiarizationDegradedReason", models)
        diarization_result = models.split(
            "export class SpeakerDiarizationResult", 1
        )[1].split("}", 1)[0]
        self.assertNotIn("isLast", diarization_result)
        self.assertNotIn("isFinal", diarization_result)

        adapter = ADAPTER.read_text(encoding="utf-8")
        for removed_name in (
            "enableSpeakerDiarization",
            "maxSpeakerCount",
            "expectedActiveSpeakerCount",
            "speakerCountHint",
            "speakerDiarizationProcessEntry",
            "onSpeakerUpdate",
            "SpeakerUpdate",
        ):
            self.assertNotIn(removed_name, models + adapter)
        self.assertIn("params.speakerDiarization", adapter)
        self.assertNotIn("resolveSpeakerDiarizationProcessEntry", adapter)
        for meeting_scoped_name in (
            "enableMeetingSpeakerSeparation",
            "maxMeetingSpeakers",
            "meetingSpeakerProcessEntry",
            "onMeetingResult",
            "MeetingResult",
        ):
            self.assertNotIn(meeting_scoped_name, models + adapter)

    def test_public_speaker_indexes_have_stable_defaults_and_config_is_validated(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ validateSpeakerDiarizationConfig }} from {CONFIG_POLICY.as_uri()!r};

            assert.equal(validateSpeakerDiarizationConfig({{ maxSpeakers: 4 }}), 4);
            assert.equal(validateSpeakerDiarizationConfig({{ maxSpeakers: 2 }}), 2);
            for (const maxSpeakers of [0, 5, 1.5, Number.NaN, Number.POSITIVE_INFINITY]) {{
              assert.throws(() => validateSpeakerDiarizationConfig({{ maxSpeakers }}));
            }}
            """
        )

    def test_speaker_identity_mode_defaults_to_model_and_rejects_typos(self) -> None:
        """拼错的 mode 必须抛错而不是静默回落到 'model'。

        静默回落会让调用方以为打开了声纹身份、而实际跑的还是模型槽位，现场排查极难发现。
        """
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ validateSpeakerDiarizationConfig, validateSpeakerIdentityMode,
                      SPEAKER_IDENTITY_MODES }} from {CONFIG_POLICY.as_uri()!r};

            // 未设置时等同 0.3.26 行为
            assert.equal(validateSpeakerIdentityMode(undefined), 'voiceprint');  // 0.3.27 起默认声纹
            assert.equal(validateSpeakerIdentityMode('model'), 'model');
            assert.equal(validateSpeakerIdentityMode('voiceprint'), 'voiceprint');
            assert.deepEqual(SPEAKER_IDENTITY_MODES, ['model', 'voiceprint']);

            for (const bad of ['Voiceprint', 'VOICEPRINT', 'embedding', 'on', '', 'campplus']) {{
              assert.throws(() => validateSpeakerIdentityMode(bad), `应拒绝 ${{bad}}`);
            }}
            // 走完整配置校验这条路也要拒
            assert.throws(() => validateSpeakerDiarizationConfig(
              {{ maxSpeakers: 4, speakerIdentityMode: 'embedding' }}));
            assert.equal(validateSpeakerDiarizationConfig(
              {{ maxSpeakers: 4, speakerIdentityMode: 'voiceprint' }}), 4);
            """
        )

    def test_model_speaker_index_is_exposed_on_speaker_turns_only(self) -> None:
        """打开声纹身份后 speakerIndex 被覆盖，原始模型槽位必须仍可读，否则现场无法对比回退。

        只在 `SpeakerTurn`（声学真值）上提供。句级 `DiarizedUtterance` 刻意不带它：
        那要穿过整条文本聚合链路，而留一个永远是 -1 的字段比没有更误导。
        """
        models = MODELS.read_text(encoding="utf-8")
        turn_start = models.index("export class SpeakerTurn")
        turn_end = models.index("}", models.index("{", turn_start))
        self.assertIn("modelSpeakerIndex", models[turn_start:turn_end])

        utterance_start = models.index("export class DiarizedUtterance")
        utterance_end = models.index("}", models.index("{", utterance_start))
        self.assertNotIn(
            "modelSpeakerIndex", models[utterance_start:utterance_end],
            "句级暂不提供该字段；若要加，必须真的填上而不是恒为 -1",
        )

        # 时间线必须并行算出模型槽位身份，否则上面那个字段填不出来
        timeline = (DIARIZATION / "SpeakerTimeline.ts").read_text(encoding="utf-8")
        self.assertIn("modelSpeakerId", timeline)
        session = SESSION.read_text(encoding="utf-8")
        self.assertIn("turn.modelSpeakerIndex", session)

    def test_model_speaker_id_survives_the_transcript_state(self) -> None:
        """modelSpeakerId 必须穿过文本状态活下来。

        实测踩过：`allTurns()` 是逐字段重建对象的，漏了这个字段，而发布处用
        `modelSpeakerId ?? speakerId` 静默回落，于是真机上两者在**所有** turn 上都相同，
        字段看起来有值却毫无信息。这条用例直接盯住"进去的能出来"。
        """
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};

            const state = new SpeakerDiarizationTranscriptState();
            state.applySpeakerTurns([
              {{beginTime:0,endTime:1000,speakerId:'S1',modelSpeakerId:'S1',secondarySpeakerIds:[]}},
              // 声纹把这段判成 S2，而模型槽位仍是 S1 —— 正是要能分辨的情况
              {{beginTime:1000,endTime:2000,speakerId:'S2',modelSpeakerId:'S1',secondarySpeakerIds:[]}},
            ]);
            const turns = state.allTurns();
            assert.equal(turns.length, 2);
            assert.equal(turns[0].modelSpeakerId, 'S1');
            assert.equal(turns[1].speakerId, 'S2');
            assert.equal(turns[1].modelSpeakerId, 'S1',
              'allTurns() 丢了 modelSpeakerId；发布处的 ?? 回落会把这个 bug 掩盖成"两者总是相同"');
            """
        )

    def test_model_speaker_index_does_not_silently_fall_back(self) -> None:
        """拿不到 modelSpeakerId 时必须报 -1，不能回落到 speakerId。"""
        session = SESSION.read_text(encoding="utf-8")
        self.assertNotIn("modelSpeakerId ?? turns[i].speakerId", session)
        self.assertIn("modelId === undefined ? -1", session)

    def test_local_executor_is_sdk_owned_and_has_no_network_or_host_adapter(self) -> None:
        adapter = ADAPTER.read_text(encoding="utf-8")
        self.assertNotIn("childProcessManager", adapter)
        self.assertNotIn("resolveSpeakerDiarizationProcessEntry", adapter)
        self.assertIn("validateSpeakerDiarizationConfig", adapter)

        entry_ability = ENTRY_ABILITY.read_text(encoding="utf-8")
        self.assertNotIn("SpeakerDiarizationChild", entry_ability)

        client = LOCAL_CLIENT.read_text(encoding="utf-8")
        self.assertIn("SortformerDiarizationInference", client)
        self.assertIn("this.inference.load(context)", client)
        inference = (CORE_DIARIZATION.parent / "SortformerDiarizationInference.ets").read_text()
        self.assertIn("context.resourceManager", inference)
        self.assertIn("loadSortformerDiarizationResources(context.resourceManager", inference)
        self.assertNotIn("NetworkKit", client)
        self.assertNotIn("http.createHttp", client)
        self.assertNotIn("startArkChildProcess", client)

        manifest = DEMO_MANIFEST.read_text(encoding="utf-8")
        self.assertNotIn("ohos.permission.INTERNET", manifest)
        self.assertFalse((DIARIZATION / "SpeakerDiarizationRemoteClient.ets").exists())
        self.assertFalse((ROOT / "delivery/harmony-dingqiao/delivery/run_speaker_diarization_service.py").exists())
    def test_engine_scheduling_qos_reaches_the_role_executor(self) -> None:
        adapter = ADAPTER.read_text(encoding="utf-8")
        construction = adapter[adapter.index("new SpeakerDiarizationSession("):]
        construction = construction[:construction.index("} catch")]
        self.assertIn("recognizerQos: this.params.scheduling?.qos", adapter)
        # 断言 diarizationOptions 确实传进去了，但不钉它是最后一个参数：
        # 构造函数后面还有 commitPeriodMs 与 speakerEmbed。
        self.assertIn("diarizationOptions,", construction)
        self.assertIn("speakerEmbed);", construction)

    def test_local_model_load_and_inference_are_quiescent_before_runtime_release(self) -> None:
        client = LOCAL_CLIENT.read_text(encoding="utf-8")
        inference = CORE_DIARIZATION.read_text(encoding="utf-8")
        self.assertIn("private loadSettled: boolean = false", client)
        self.assertIn("!this.loadSettled", client)
        self.assertIn("await this.settle(call)", client)
        self.assertIn("AmphionRuntime.getOrCreateSpeakerTurnSegmenterAsync", inference)
        self.assertNotIn("unloadSpeakerTurnSegmentationModel", inference)
    def test_internal_speaker_ids_map_to_absolute_zero_based_public_indexes(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{
              UNASSIGNED_SPEAKER_INDEX,
              speakerIndexFromInternalId,
              speakerIndexesFromInternalIds
            }} from {SPEAKER_INDEX_POLICY.as_uri()!r};

            assert.equal(UNASSIGNED_SPEAKER_INDEX, -1);
            assert.equal(speakerIndexFromInternalId('UNKNOWN'), -1);
            assert.equal(speakerIndexFromInternalId('S1'), 0);
            assert.equal(speakerIndexFromInternalId('S2'), 1);
            assert.equal(speakerIndexFromInternalId('S4'), 3);
            assert.equal(speakerIndexFromInternalId('S5'), -1);
            assert.equal(speakerIndexFromInternalId('S3', 2), -1);
            assert.equal(speakerIndexFromInternalId('S0'), -1);
            assert.equal(speakerIndexFromInternalId('speaker-1'), -1);
            assert.deepEqual(
              speakerIndexesFromInternalIds(['S2', 'UNKNOWN', 'S1', 'S2']),
              [1, 0]
            );
            assert.deepEqual(
              speakerIndexesFromInternalIds(['S2', 'UNKNOWN_SECONDARY'], 4, true),
              [1, -1]
            );
            """
        )

    def test_runtime_converts_native_token_times_to_session_global_clock(self) -> None:
        runtime = RUNTIME.read_text(encoding="utf-8")
        core_types = CORE_TYPES.read_text(encoding="utf-8")
        self.assertIn("streamStartSample", runtime)
        self.assertIn("toSessionGlobalTimestamps", runtime)
        self.assertIn("result.rawText =", runtime)
        self.assertIn("rawText: string", core_types)
        self.assertIn("private publicSamplesFed: number = 0", runtime)
        self.assertGreaterEqual(
            runtime.count("this.streamStartSample = this.publicSamplesFed"), 3
        )
        self.assertNotIn(
            "this.streamStartSample = Math.floor(this.totalPcmBytes / 2)", runtime
        )
        self.assertIn("if (!replay) this.publicSamplesFed += rawSamples.length", runtime)

    def test_native_segmentation_preserves_overlap_speaker_mask(self) -> None:
        native = TURN_NATIVE.read_text(encoding="utf-8")
        types = TURN_TYPES.read_text(encoding="utf-8")
        self.assertIn("speaker_mask", native)
        self.assertIn("ClassToSpeakerMask", native)
        self.assertIn('"speakerMask"', native)
        self.assertIn("speakerMask: number", types)

        session = SESSION.read_text(encoding="utf-8")
        self.assertIn("timelineTurns(tracks, this.identities.mapping()", session)
        self.assertIn("assignment.secondarySpeakerIds, this.maxSpeakers, true", session)

    def test_rejected_speaker_vad_final_redacts_raw_and_processed_text(self) -> None:
        runtime = RUNTIME.read_text(encoding="utf-8")
        rejection = runtime.split("if (speakerVadReject) {", 1)[1].split(
            "if (this.targetSpeakerEnabled)", 1
        )[0]
        self.assertIn("result.rawText = '';", rejection)
        self.assertIn("result.text = '';", rejection)

    def test_all_asr_last_paths_join_the_diarization_finish_barrier(self) -> None:
        adapter = ADAPTER.read_text(encoding="utf-8")
        rejected = adapter.split("handleFinalRejected", 1)[1].split(
            "handleAsrError", 1
        )[0]
        fallback = adapter.split("handleSessionStopped", 1)[1].split(
            "private ensureAlive", 1
        )[0]
        self.assertIn(
            "diarization.observeAsrFinal(payload, result)", rejected
        )
        self.assertGreater(rejected.index("diarization.asrFinalDelivered(result)"),
                           rejected.index("this.listener?.onResult?.(sessionId, payload)"))
        self.assertIn(
            "speakerDiarizationFinishBarrier?.resolveAsr(payload)", rejected
        )
        self.assertIn(
            "speakerDiarizationSession.observeAsrFinal(result, asrTail)", fallback
        )
        self.assertIn(
            "speakerDiarizationFinishBarrier?.resolveAsr(result)", fallback
        )

    def test_diarization_initialization_failure_degrades_without_failing_asr_start(self) -> None:
        adapter = ADAPTER.read_text(encoding="utf-8")
        diarization_start = adapter.split(
            "params.speakerDiarization", 1
        )[1].split("publishSession", 1)[0]
        self.assertIn("try {", diarization_start)
        self.assertIn("new DegradedSpeakerDiarizationSession", diarization_start)
        self.assertIn("SpeakerDiarizationDegradedReason.STORAGE_UNAVAILABLE", diarization_start)

        process_client = LOCAL_CLIENT.read_text(encoding="utf-8")
        self.assertIn(
            "onDegraded(reason: SpeakerDiarizationDegradedReason, message: string)",
            process_client,
        )
        self.assertIn("SpeakerDiarizationDegradedReason.INFERENCE_UNAVAILABLE", process_client)
        self.assertIn("SpeakerDiarizationDegradedReason.INFERENCE_TIMEOUT", process_client)
        self.assertIn("SpeakerDiarizationDegradedReason.MODEL_UNAVAILABLE", process_client)
        session = SESSION.read_text(encoding="utf-8")
        self.assertNotIn("function degradedReasonOf", session)
        self.assertIn("speaker diarization initialization failed", diarization_start)
    def test_local_executor_scales_pcm_without_a_file_window(self) -> None:
        client = LOCAL_CLIENT.read_text(encoding="utf-8")
        # Int16 frames become [-1, 1) floats straight from memory; an odd trailing
        # byte is dropped rather than read as half a sample.
        self.assertIn("samples[offset + index] = part[index] / 32768.0", client)
        self.assertIn("audio.byteLength - audio.byteLength % 2", client)
        self.assertNotIn("WINDOW_SAMPLES", client, "the engine cuts its own chunks; no padded window exists here")
    def test_local_executor_writes_no_files_and_names_no_session(self) -> None:
        client = LOCAL_CLIENT.read_text(encoding="utf-8")
        self.assertNotIn("speaker-diarization-jobs", client)
        self.assertNotIn("fileIo", client)
        self.assertNotIn("sessionId", client)
    def test_local_executor_feeds_in_order_with_one_call_in_flight(self) -> None:
        client = LOCAL_CLIENT.read_text(encoding='utf-8')
        self.assertIn('this.activeJobId.length > 0) return;', client)
        self.assertIn('MAX_PENDING_SAMPLES', client)
        self.assertIn('FEED_MIN_SAMPLES', client)
        self.assertIn('flushQueued', client)
        self.assertIn('INFERENCE_TIMEOUT_MS', client)
        session = SESSION.read_text(encoding='utf-8')
        self.assertIn('clientOptions?: SortformerLocalClientOptions', session)
        self.assertIn('diagnostic, clientOptions)', session)
    def test_registry_keeps_ids_stable_and_never_forces_a_fifth_speaker(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ OnlineSpeakerRegistry }} from {REGISTRY.as_uri()!r};

            const registry = new OnlineSpeakerRegistry(4, 0.72, 0.05);
            const s1 = registry.assign(new Float32Array([1, 0, 0, 0]), 2_000, 2_000);
            const s2 = registry.assign(new Float32Array([0, 1, 0, 0]), 2_000, 4_000);
            assert.equal(s1.speakerId, 'S1');
            assert.equal(s2.speakerId, 'S2');
            assert.equal(registry.assign(new Float32Array([0.99, 0.05, 0, 0]), 1_500, 6_000).speakerId, 'S1');
            assert.equal(registry.assign(new Float32Array([0.03, 0.99, 0, 0]), 1_500, 8_000).speakerId, 'S2');
            assert.equal(registry.assign(new Float32Array([0, 0, 1, 0]), 2_000, 10_000).speakerId, 'S3');
            assert.equal(registry.assign(new Float32Array([0, 0, 0, 1]), 2_000, 12_000).speakerId, 'S4');
            const fifth = registry.assign(new Float32Array([-1, 0, 0, 0]), 2_000, 14_000);
            assert.equal(fifth.speakerId, 'UNKNOWN');
            assert.equal(registry.assign(undefined, 400, 14_400).speakerId, 'UNKNOWN');
            assert.deepEqual(registry.speakerIds(), ['S1', 'S2', 'S3', 'S4']);

            const mutual = new OnlineSpeakerRegistry(3, 0.72, 0.01);
            assert.equal(mutual.assign(new Float32Array([1, 0]), 2_000, 1_000).speakerId, 'S1');
            const batch = mutual.assignBatch([
              new Float32Array([1, 0]), new Float32Array([0.98, 0.2])
            ], [2_000, 2_000], 3_000);
            assert.equal(batch[0].speakerId, 'S1');
            assert.equal(batch[1].speakerId, 'S2');
            """
        )

    def test_global_clusterer_uses_weak_prior_and_maps_back_to_display_ids(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationGlobalClusterer }} from {CLUSTERER.as_uri()!r};

            const clusterer = new SpeakerDiarizationGlobalClusterer(4, 2);
            const result = clusterer.cluster([
              {{ embedding: [1, 0], durationMs: 3000, onlineSpeakerId: 'S1' }},
              {{ embedding: [0.98, 0.1], durationMs: 2000, onlineSpeakerId: 'S1' }},
              {{ embedding: [0, 1], durationMs: 2500, onlineSpeakerId: 'S2' }},
              {{ embedding: [0.1, 0.98], durationMs: 1500, onlineSpeakerId: 'S2' }}
            ]);
            assert.deepEqual(result.observationSpeakerIds, ['S1', 'S1', 'S2', 'S2']);
            assert.equal(result.clusterCount, 2);
            assert.deepEqual(result.speakerRemap, {{ S1: 'S1', S2: 'S2' }});

            const crossed = clusterer.cluster([
              {{ embedding: [1, 0], durationMs: 6000, onlineSpeakerId: 'S1' }},
              {{ embedding: [1, 0], durationMs: 5000, onlineSpeakerId: 'S2' }},
              {{ embedding: [0, 1], durationMs: 5000, onlineSpeakerId: 'S1' }}
            ]);
            assert.equal(new Set(crossed.observationSpeakerIds).size, 2);
            assert.notEqual(crossed.observationSpeakerIds[0], crossed.observationSpeakerIds[2]);

            const longSession = [];
            for (let i = 0; i < 3000; i++) {{
              longSession.push({{
                embedding: i % 2 === 0 ? [1, 0] : [0, 1],
                durationMs: 2000,
                onlineSpeakerId: i % 2 === 0 ? 'S1' : 'S2'
              }});
            }}
            assert.equal(clusterer.cluster(longSession).clusterCount, 2);
            """
        )

    def test_finish_barrier_orders_final_callbacks_and_degrades_on_timeout(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};

            const events = [];
            const barrier = new SpeakerDiarizationFinishBarrier(100, result => events.push(result));
            barrier.begin();
            barrier.resolveSpeaker({{ degraded: false, value: 'diarization-final' }});
            assert.deepEqual(events, []);
            barrier.resolveAsr('asr-last');
            assert.deepEqual(events,
              [{{ asr: 'asr-last', speaker: 'diarization-final', degraded: false }}]);
            barrier.resolveAsr('duplicate');
            assert.equal(events.length, 1);

            const timedOut = [];
            const timeoutBarrier = new SpeakerDiarizationFinishBarrier(20, result => timedOut.push(result));
            timeoutBarrier.begin();
            timeoutBarrier.resolveAsr('tail');
            await new Promise(resolve => setTimeout(resolve, 40));
            assert.deepEqual(timedOut, [{{ asr: 'tail', speaker: undefined, degraded: true }}]);
            timeoutBarrier.resolveSpeaker({{ degraded: false, value: 'late' }});
            assert.equal(timedOut.length, 1);

            // The deadline runs from stop, so a slow ASR tail spends it. Nothing is
            // emitted while ASR drains, and what finally lands is degraded: the
            // budget was consumed, not extended.
            const missingAsr = [];
            const missingAsrBarrier = new SpeakerDiarizationFinishBarrier(
              20, result => missingAsr.push(result));
            missingAsrBarrier.begin();
            await new Promise(resolve => setTimeout(resolve, 40));
            assert.deepEqual(missingAsr, [], 'accepted PCM must drain before last/complete');
            missingAsrBarrier.resolveAsr('actual-tail');
            assert.deepEqual(missingAsr, [{{
              asr: 'actual-tail', speaker: undefined, degraded: true
            }}]);
            missingAsrBarrier.resolveSpeaker({{ degraded: false, value: 'speakers' }});
            assert.equal(missingAsr.length, 1);
            """
        )

    def test_finish_timeout_waits_boundedly_for_salvaged_speakers(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};
            const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
            // undefined: diarization does not answer within the salvage grace period.
            for (const salvage of [{{ degraded: true, value: 'front-frozen' }},
              {{ degraded: false, value: 'complete-in-grace' }}, undefined]) {{
              const outputs = [];
              let timeouts = 0;
              // 220 total with 200 reserved: the salvage is asked at 20 ms and the
              // grace ends at 220 ms, so the whole finish still costs 220 ms.
              const barrier = new SpeakerDiarizationFinishBarrier(220, result => outputs.push(result), 200,
                () => {{ timeouts++; if (salvage !== undefined) barrier.resolveSpeaker(salvage); }});
              barrier.begin();
              barrier.resolveAsr('last');
              await sleep(60);
              assert.equal(timeouts, 1);
              if (salvage === undefined) {{
                assert.deepEqual(outputs, [], 'the grace period still waits for salvaged speakers');
                await sleep(240);
              }}
              assert.deepEqual(outputs, [{{ asr: 'last', speaker: salvage?.value,
                degraded: salvage?.degraded ?? true }}]);
              barrier.resolveSpeaker({{ degraded: false, value: 'late' }});
              await sleep(240);
              assert.equal(outputs.length, 1);
            }}
            """
        )

    def test_unknown_text_after_inferred_evidence_is_not_backfilled(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          function state(limit, tail=21000) {{
            const s=new SpeakerDiarizationTranscriptState();
            s.addUtterance({{rawText:'你好',text:'你好',tokens:['你','好'],tokenTimesMs:[18000,tail],
              beginTime:17000,endTime:tail+500}});
            s.applySpeakerTurns([{{beginTime:15000,endTime:20000,speakerId:'S1',secondarySpeakerIds:[],confidence:0.9}}]);
            if (limit !== undefined) s.limitEvidence(limit);
            return s.sentenceUtterances()[0];
          }}
          assert.equal(state().speakerId,'S1','a gap the model saw keeps the authorized bounded backfill');
          const limited=state(20000);
          assert.equal(limited.speakerId,'UNKNOWN','audio never inferred is not evidence of silence');
          assert.equal(limited.confidence,0);
          // Within the emission lag, a turn cut at the evidence end still cannot claim later tokens.
          assert.equal(state(undefined,20300).speakerId,'S1');
          assert.equal(state(20000,20300).speakerId,'UNKNOWN');
        """)

    def test_stopped_fallback_preserves_real_tail_waiting_for_speaker_decoration(self) -> None:
        from asr.tools.tests.test_harmony_speaker_inference_threading import method_body

        stopped = method_body(ADAPTER.read_text(), "handleSessionStopped").replace("(): void =>", "() =>")
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};
            const STOP_FALLBACK_DELAY_MS = 1500;
            let timers = [];
            globalThis.setTimeout = (fn,ms) => {{ timers.push({{fn,ms}}); return timers.length; }};
            globalThis.clearTimeout = () => {{}};
            class SpeechRecognitionResult {{ result=''; isFinal=false; isLast=false; speakerIndex=-1; }}
            class AsrResult {{ isLast=false; }}
            class Engine {{
              generation=1; busy=true; finishRequested=true; completeSent=false;
              currentSessionId='s1'; finalResultSent=true; targetSpeakerEnhancementEnabled=false;
              sessionStartGate={{isCurrent: generation => generation===this.generation}};
              speakerDiarizationSession; speakerDiarizationFinishBarrier;
              listener={{onResult: (_id,value) => this.published.push(value)}};
              observed=[]; published=[]; tail;
              diagnosticResult() {{}}
              completeCurrentSession() {{ this.completeSent=true; }}
              tearDownSession() {{ this.busy=false; }}
              handleSessionStopped(generation) {{ {stopped} }}
            }}
            for (const arrival of ['before-stop','before-fallback','missing','cancelled']) {{
              timers=[];
              const engine=new Engine();
              const barrier=new SpeakerDiarizationFinishBarrier(15000, result => {{
                engine.published.push(result.asr); engine.completeCurrentSession();
              }});
              engine.speakerDiarizationFinishBarrier=barrier;
              engine.speakerDiarizationSession={{observeAsrFinal: value => {{
                engine.observed.push(value); engine.tail=value;
              }}}};
              barrier.begin();
              const real=new SpeechRecognitionResult(); real.result='真实尾句'; real.isLast=true;
              const arrive=() => {{ engine.speakerDiarizationSession.observeAsrFinal(real);
                barrier.resolveAsr(real); }};
              if (arrival==='before-stop') arrive();
              engine.handleSessionStopped(1);
              if (arrival==='before-fallback') arrive();
              if (arrival==='cancelled') {{ engine.generation=2; engine.currentSessionId='s2'; }}
              timers.find(timer => timer.ms===1500).fn();
              if (arrival==='cancelled') {{
                assert.deepEqual(engine.observed,[]); assert.deepEqual(engine.published,[]); continue;
              }}
              assert.equal(engine.observed.length,1,'fallback replaced an already available ASR tail');
              if (arrival!=='missing') assert.equal(engine.tail,real);
              else assert.equal(engine.tail.result,'','missing ASR tail still needs the stopped fallback');
              engine.tail.speakerIndex=2;
              assert.deepEqual(engine.published,[],'speaker work still pending');
              barrier.resolveSpeaker({{degraded:false,value:'final-speakers'}});
              assert.equal(engine.published.length,1);
              assert.equal(engine.published[0].speakerIndex,2,'decoration applied to the wrong tail');
              assert.equal(engine.published[0].result,arrival==='missing'?'':'真实尾句');
              assert.equal(engine.completeSent,true);
            }}
            timers=[];
            const plain=new Engine(); plain.handleSessionStopped(1); timers[0].fn();
            assert.equal(plain.published.length,1,'non-diarization stopped fallback changed');
            assert.equal(plain.published[0].isLast,true);
            assert.equal(plain.completeSent,true);
            """
        )

    def test_preview_cadence_is_a_bounded_config_not_a_recluster(self) -> None:
        """Provisional roles come from the engine's preview pass at a fixed cadence."""
        # The windowed chain re-clustered the whole meeting for a preview and had to
        # throttle itself against the commit period. The Sortformer chain previews
        # one chunk prefix against the live speaker cache, so the only knob is the
        # cadence, and it has to stay inside the chunk and above the point where a
        # preview costs more than the chunk it precedes.
        config = (ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/AsrSchedulingConfig.ts").read_text(encoding="utf-8")
        default = int(re.search(r"diarizationPreviewMs: number = (\d+)", config).group(1))
        self.assertEqual(default, 5000)
        self.assertIn("diarizationPreviewMs < 2500", config)
        self.assertIn("diarizationPreviewMs > 9920", config)
        source = SESSION.read_text(encoding="utf-8")
        self.assertNotIn("PREVIEW_COST_RATIO", source)
        self.assertIn("refreshProvisional", source)
        clock = (DIARIZATION / "DiarizationCommitClock.ts").read_text(encoding="utf-8")
        commit_period = int(re.search(r"commitPeriodMs: number = (\d+)", clock).group(1))
        self.assertLess(default, commit_period)
    def test_diarization_timeout_never_replaces_pending_asr_tail(self) -> None:
        """A spent deadline still cannot publish before the recognizer's tail."""
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};
            const timers = [];
            globalThis.setTimeout = (fn, delay) => {{ timers.push({{ fn, delay }}); return timers.length; }};
            globalThis.clearTimeout = () => {{}};
            for (const speakerFirst of [false, true]) {{
              timers.length = 0;
              const events = [];
              const barrier = new SpeakerDiarizationFinishBarrier(
                15000, result => events.push(result));
              barrier.begin();
              // Anchored at stop, so the deadline is armed by begin() and not by
              // the ASR tail: that is what keeps the whole finish inside it.
              assert.equal(timers.length, 1, 'the deadline runs from stop');
              assert.equal(timers[0].delay, 15000);
              if (speakerFirst) barrier.resolveSpeaker({{ degraded: false, value: 'speakers' }});
              assert.deepEqual(events, [], 'accepted PCM must drain before last/complete');
              if (!speakerFirst) {{
                // Firing it while ASR is still draining degrades diarization and
                // nothing else. ASR is never the thing that gets dropped.
                timers[0].fn();
                assert.deepEqual(events, [], 'a spent deadline cannot publish without the tail');
              }}
              barrier.resolveAsr('actual-tail-after-draining');
              assert.deepEqual(events, [{{
                asr: 'actual-tail-after-draining',
                speaker: speakerFirst ? 'speakers' : undefined,
                degraded: !speakerFirst,
              }}]);
              barrier.resolveAsr('duplicate');
              barrier.resolveSpeaker({{ degraded: false, value: 'late-speakers' }});
              assert.equal(events.length, 1);
            }}
            """
        )
        self.assertNotIn("createSpeakerDiarizationTimeoutLastResult", ADAPTER.read_text())

    def test_spent_deadline_defers_the_salvage_until_the_recognizer_tail(self) -> None:
        """Blocked on ASR, freezing roles buys no latency, so it waits for the tail."""
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};
            const timers = [];
            globalThis.setTimeout = (fn, delay) => {{ timers.push({{ fn, delay }}); return timers.length; }};
            globalThis.clearTimeout = () => {{}};

            let salvages = 0;
            const events = [];
            const barrier = new SpeakerDiarizationFinishBarrier(
              15000, result => events.push(result), 3000, () => {{ salvages += 1; }});
            barrier.begin();
            assert.equal(timers[0].delay, 12000);

            // Deadline reached with the recognizer still draining.
            timers[0].fn();
            assert.equal(salvages, 0, 'a blocked callback must not pay for a salvage');
            assert.equal(timers.length, 1, 'the reserve is not spent while ASR drains');
            assert.deepEqual(events, []);

            // Clustering keeps the time it was going to spend blocked anyway, so a
            // session that finishes in that window still reports complete roles.
            barrier.resolveSpeaker({{ degraded: false, value: 'complete-while-blocked' }});
            assert.deepEqual(events, [], 'accepted PCM must drain before last/complete');
            barrier.resolveAsr('late-tail');
            assert.deepEqual(events, [{{
              asr: 'late-tail', speaker: 'complete-while-blocked', degraded: false
            }}]);
            assert.equal(salvages, 0);

            // Unfinished at the tail: the salvage it was owed starts there.
            let lateSalvages = 0;
            const lateEvents = [];
            timers.length = 0;
            const late = new SpeakerDiarizationFinishBarrier(
              15000, result => lateEvents.push(result), 3000, () => {{ lateSalvages += 1; }});
            late.begin();
            timers[0].fn();
            late.resolveAsr('tail-after-deadline');
            assert.equal(lateSalvages, 1, 'the salvage is deferred, not skipped');
            assert.equal(timers[1].delay, 3000);
            assert.deepEqual(lateEvents, []);
            timers[1].fn();
            assert.deepEqual(lateEvents, [{{
              asr: 'tail-after-deadline', speaker: undefined, degraded: true
            }}]);
            const timings = late.timings();
            assert.equal(timings.timedOut, true);
            assert.equal(timings.salvaged, true);
            assert.ok(timings.stopToSalvageMs >= timings.stopToAsrTailMs,
              'a deferred salvage is visible as starting at or after the tail');
            """
        )

    def test_finish_deadline_reserves_the_salvage_instead_of_extending(self) -> None:
        """Stop to roles stays inside the deadline; the reserve is carved out of it."""
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationFinishBarrier }} from {BARRIER.as_uri()!r};
            const timers = [];
            globalThis.setTimeout = (fn, delay) => {{ timers.push({{ fn, delay }}); return timers.length; }};
            globalThis.clearTimeout = () => {{}};

            let salvages = 0;
            const events = [];
            const barrier = new SpeakerDiarizationFinishBarrier(
              15000, result => events.push(result), 3000, () => {{ salvages += 1; }});
            barrier.begin();
            barrier.resolveAsr('tail');
            // Ask for the salvage with the reserve still unspent, then expire at the
            // deadline itself. The two delays sum to the deadline, never past it.
            assert.equal(timers[0].delay, 12000, 'salvage is asked inside the deadline');
            timers[0].fn();
            assert.equal(salvages, 1);
            assert.equal(timers[1].delay, 3000, 'the reserve is the remainder');
            assert.equal(timers[0].delay + timers[1].delay, 15000);
            assert.deepEqual(events, [], 'the grace period still waits for salvaged speakers');
            timers[1].fn();
            assert.deepEqual(events,
              [{{ asr: 'tail', speaker: undefined, degraded: true }}]);
            const timings = barrier.timings();
            assert.equal(timings.timedOut, true);
            assert.equal(timings.salvaged, true);

            // A reserve that cannot fit inside the deadline is a configuration error,
            // not a budget that silently grows.
            assert.throws(() => new SpeakerDiarizationFinishBarrier(
              3000, () => {{}}, 3000, () => {{}}));
            """
        )

    def test_diarization_runtime_release_waits_for_active_native_work(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationRuntimeLeaseRegistry }} from {RUNTIME_LEASE.as_uri()!r};

            assert.equal(SpeakerDiarizationRuntimeLeaseRegistry.hasActiveLeases(), false);
            const lease = SpeakerDiarizationRuntimeLeaseRegistry.acquire();
            assert.equal(SpeakerDiarizationRuntimeLeaseRegistry.hasActiveLeases(), true);
            let released = false;
            const waiting = SpeakerDiarizationRuntimeLeaseRegistry.beginRelease().then(() => {{
              released = true;
              SpeakerDiarizationRuntimeLeaseRegistry.endRelease();
            }});
            await new Promise(resolve => setTimeout(resolve, 10));
            assert.equal(released, false);
            assert.throws(() => SpeakerDiarizationRuntimeLeaseRegistry.acquire());
            lease.release();
            await waiting;
            assert.equal(released, true);
            assert.equal(SpeakerDiarizationRuntimeLeaseRegistry.hasActiveLeases(), false);
            const next = SpeakerDiarizationRuntimeLeaseRegistry.acquire();
            next.release();
            """
        )

    def test_secondary_changes_do_not_fragment_primary_speech(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          const state=new SpeakerDiarizationTranscriptState();
          state.addUtterance({{rawText:'你叫什么名字',text:'你叫什么名字。',
            tokens:['你','叫','什','么','名','字'],tokenTimesMs:[100,300,500,700,900,1100],
            beginTime:0,endTime:1200}});
          const turns=[
            {{beginTime:0,endTime:250,speakerId:'S1',secondarySpeakerIds:[]}},
            {{beginTime:250,endTime:450,speakerId:'S1',secondarySpeakerIds:['UNKNOWN_SECONDARY'],overlap:true}},
            {{beginTime:450,endTime:650,speakerId:'S1',secondarySpeakerIds:['S2'],overlap:true}},
            {{beginTime:650,endTime:1200,speakerId:'S1',secondarySpeakerIds:[]}}
          ];
          state.applySpeakerTurns(turns);
          const before=state.allTurns();
          const result=state.finalUtterances();
          assert.deepEqual(result.map(x=>x.text),['你叫什么名字。'],
            'a secondary identity change must not split a word spoken by the same primary speaker');
          assert.equal(result[0].speakerId,'S1');
          assert.deepEqual(result[0].secondarySpeakerIds,['UNKNOWN_SECONDARY','S2']);
          assert.equal(result[0].overlap,true);
          assert.deepEqual(state.allTurns(),before,'exact overlap intervals must remain available');

          // Brief overlap between token timestamps must also survive paragraph grouping.
          const short=new SpeakerDiarizationTranscriptState();
          short.addUtterance({{rawText:'嗯好',text:'嗯，好。',tokens:['嗯','好'],
            tokenTimesMs:[100,700],beginTime:0,endTime:1000}});
          short.applySpeakerTurns([
            {{beginTime:0,endTime:250,speakerId:'S1',secondarySpeakerIds:[]}},
            {{beginTime:250,endTime:300,speakerId:'S1',secondarySpeakerIds:['S2'],overlap:true}},
            {{beginTime:300,endTime:600,speakerId:'S1',secondarySpeakerIds:[]}},
            {{beginTime:600,endTime:1000,speakerId:'S2',secondarySpeakerIds:[]}}
          ]);
          const split=short.commitThrough(1000);
          assert.deepEqual(split.map(x=>[x.text,x.speakerId]),[['嗯，','UNKNOWN'],['好。','S2']],
            'punctuation may expose the supported short answer but cannot resolve the overlapping clause');
          assert.deepEqual(split[0].secondarySpeakerIds,['S1','S2']);
          assert.equal(split[0].overlap,true);
          assert.deepEqual(short.finalUtterances(),[]);
        """)

    def test_bounded_unknown_backfill_preserves_real_changes_and_acoustic_evidence(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          const turn=(beginTime,endTime,speakerId,extra={{}})=>
            ({{beginTime,endTime,speakerId,secondarySpeakerIds:[],confidence:0.9,...extra}});
          function state(text,times,endTime,turns) {{
            const s=new SpeakerDiarizationTranscriptState();
            s.addUtterance({{rawText:text,text:text+'。',tokens:[...text],tokenTimesMs:times,
              beginTime:0,endTime}});
            s.applySpeakerTurns(turns); return s;
          }}
          const s=state('张三',[100,500],900,[turn(0,500,'S1'),turn(500,900,'UNKNOWN')]);
          const before=s.allTurns();
          const fixed=s.commitThrough(900);
          assert.deepEqual(fixed.map(x=>[x.text,x.speakerId]),[['张三。','S1']],
            'a short uncertain name ending should stay with its adjacent speaker');
          assert.equal(fixed[0].speakerInferred,true);
          assert.equal(fixed[0].confidence,0,'backfill must not inherit acoustic confidence');
          assert.equal(before[1].speakerId,'UNKNOWN');
          assert.deepEqual(s.finalUtterances(),[],'committed text must not be emitted again');
          for (const turns of [
            [turn(0,500,'UNKNOWN'),turn(500,900,'S1')],
            [turn(0,200,'S1'),turn(200,500,'UNKNOWN'),turn(500,900,'S1')]
          ]) {{
            const sample=state('你好啊',[100,300,600],900,turns);
            const original=sample.allTurns();
            assert.deepEqual(sample.finalUtterances().map(x=>x.speakerId),['S1']);
            assert.equal(sample.finalUtterances()[0].speakerInferred,true);
            assert.deepEqual(sample.allTurns(),original);
          }}
          for (const tail of [2500,2501]) {{
            const sample=state('甲乙',[100,500],500+tail,
              [turn(0,500,'S1'),turn(500,500+tail,'UNKNOWN')]);
            assert.deepEqual(sample.finalUtterances().map(x=>x.speakerId),
              tail===2500?['S1']:['S1','UNKNOWN'],'do not propagate identity through long unknown speech');
          }}
          const between=state('甲嗯乙',[100,500,900],1200,
            [turn(0,500,'S1'),turn(500,900,'UNKNOWN'),turn(900,1200,'S2')]);
          assert.deepEqual(between.finalUtterances().map(x=>x.speakerId),['S1','UNKNOWN','S2']);
          for (const extra of [{{overlap:true}},{{secondarySpeakerIds:['S2']}}]) {{
            const overlap=state('甲乙',[100,500],900,
              [turn(0,500,'S1'),turn(500,900,'UNKNOWN',extra)]);
            assert.deepEqual(overlap.finalUtterances().map(x=>x.speakerId),['S1','UNKNOWN']);
          }}
          const brief=state('甲乙',[100,500],900,[turn(0,500,'S1'),
            turn(500,600,'UNKNOWN'),turn(600,650,'S2'),turn(650,900,'UNKNOWN')]);
          assert.deepEqual(brief.finalUtterances().map(x=>x.speakerId),['S1','UNKNOWN'],
            'a real short turn between token timestamps blocks backfill');
          const alone=state('甲',[100],900,[turn(0,900,'UNKNOWN')]);
          alone.addUtterance({{rawText:'乙',text:'乙',tokens:['乙'],tokenTimesMs:[1000],
            beginTime:900,endTime:1200}});
          alone.applySpeakerTurns([turn(900,1200,'S1')]);
          assert.deepEqual(alone.finalUtterances().map(x=>x.speakerId),['UNKNOWN','S1']);
        """)

    def test_unknown_background_and_endpoint_tokens_do_not_split_words(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          const turn=(beginTime,endTime,speakerId,secondarySpeakerIds=[])=>
            ({{beginTime,endTime,speakerId,secondarySpeakerIds,overlap:secondarySpeakerIds.length>0}});
          function split(times,endTime,turns) {{
            const s=new SpeakerDiarizationTranscriptState();
            s.addUtterance({{rawText:'角色',text:'角色。',tokens:['角','色'],tokenTimesMs:times,
              beginTime:0,endTime}});
            s.applySpeakerTurns(turns);
            const before=s.allTurns(), result=s.finalUtterances();
            assert.deepEqual(s.allTurns(),before,'text inference must not rewrite acoustic evidence');
            return result;
          }}
          for (const turns of [
            [turn(0,400,'S1'),turn(400,700,'UNKNOWN')],
            [turn(0,400,'S1',['UNKNOWN_SECONDARY']),turn(400,700,'UNKNOWN')]
          ]) {{
            const result=split([100,500],500,turns);
            assert.deepEqual(result.map(x=>[x.text,x.speakerId]),[['角色。','S1']]);
            assert.equal(result[0].speakerInferred,true);
            assert.equal(result[0].confidence,0);
            assert.equal(result[0].overlap,turns[0].overlap);
          }}
          const head=split([100,500],800,[turn(0,150,'UNKNOWN'),
            turn(150,800,'S1',['UNKNOWN'])]);
          assert.deepEqual(head.map(x=>x.text),['角色。']);
          assert.equal(head[0].speakerInferred,true);
          assert.equal(head[0].overlap,true);
          assert.deepEqual(head[0].secondarySpeakerIds,['UNKNOWN']);
          for (const turns of [
            [turn(0,400,'S1',['S2']),turn(400,700,'UNKNOWN')],
            [turn(0,300,'S1'),turn(300,350,'S2'),turn(350,700,'UNKNOWN')],
            [turn(0,400,'S1'),turn(400,700,'S2')]
          ]) assert.equal(split([100,500],500,turns).length,2,
            'a real known speaker or overlap must still block inferred merging');
          assert.equal(split([100,3001],3001,[turn(0,400,'S1'),turn(400,3200,'UNKNOWN')]).length,2,
            'zero-duration endpoint must not bridge an arbitrarily long acoustic gap');
        """)

    def test_unanimous_speaker_and_bounded_backfill_keep_conflicting_or_overlapping_turns(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          function split(turns) {{
            const state=new SpeakerDiarizationTranscriptState();
            state.addUtterance({{rawText:'甲乙丙',text:'甲乙丙。',tokens:['甲','乙','丙'],
              tokenTimesMs:[100,600,1100],beginTime:0,endTime:1200}});
            state.applySpeakerTurns(turns);
            return state.finalUtterances();
          }}
          const first={{beginTime:0,endTime:500,speakerId:'S1',secondarySpeakerIds:[]}};
          const second={{beginTime:700,endTime:1000,speakerId:'S1',secondarySpeakerIds:[]}};
          assert.deepEqual(split([first,second]).map(x=>x.speakerId),['S1']);
          const unknown={{beginTime:500,endTime:1200,speakerId:'UNKNOWN',secondarySpeakerIds:[]}};
          assert.deepEqual(split([first,unknown]).map(x=>x.speakerId),['S1']);
          // '乙'/'丙' are stamped 100 ms after S1/S2 end: the ASR emission lag keeps each owner.
          assert.deepEqual(split([first,{{...second,speakerId:'S2'}}]).map(x=>x.speakerId),
            ['S1','S2']);
          // Beyond the lag, an uncovered token between different speakers is not backfilled.
          const distant=new SpeakerDiarizationTranscriptState();
          distant.addUtterance({{rawText:'甲乙丙',text:'甲乙丙。',tokens:['甲','乙','丙'],
            tokenTimesMs:[100,1200,1500],beginTime:0,endTime:1600}});
          distant.applySpeakerTurns([first,{{beginTime:1450,endTime:1800,speakerId:'S2',secondarySpeakerIds:[]}}]);
          assert.deepEqual(distant.finalUtterances().map(x=>x.speakerId),['S1','UNKNOWN','S2']);
          // Overlap does not establish a unanimous single speaker for uncovered tokens
          // ('丙' is stamped 700 ms after the turn, beyond the ASR emission lag).
          assert.deepEqual(split([{{...first,endTime:400,overlap:true,secondarySpeakerIds:['S2']}}])
            .map(x=>x.speakerId),['S1','UNKNOWN']);
          assert.deepEqual(split([]).map(x=>x.speakerId),['UNKNOWN']);
        """)

    def test_bbpe_alignment_keeps_multibyte_characters_whole(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          const state = new SpeakerDiarizationTranscriptState();
          state.addUtterance({{rawText:'你好啊',text:'你好，啊。',
            tokens:['▁Ƌ','ţŅƌŋţ','▁ƌĸī'],tokenTimesMs:[100,300,1200],beginTime:0,endTime:2000}});
          state.applySpeakerTurns([
            {{beginTime:0,endTime:200,speakerId:'S1',secondarySpeakerIds:[]}},
            {{beginTime:200,endTime:1000,speakerId:'S2',secondarySpeakerIds:[]}},
            {{beginTime:1000,endTime:2000,speakerId:'S3',secondarySpeakerIds:[]}}
          ]);
          const split=state.finalUtterances();
          assert.deepEqual(split.map(x=>x.rawText),['你','好','啊']);
          assert.deepEqual(split.map(x=>x.text),['你','好，','啊。']);
          assert.deepEqual(split.map(x=>x.speakerId),['S1','S2','S3']);
          // Native BBPE separators insert spaces after printable ASCII only.
          const english = new SpeakerDiarizationTranscriptState();
          english.addUtterance({{rawText:'HELLO WORLD',text:'HELLO, WORLD.',
            tokens:['▁HELLO','▁WORLD'],tokenTimesMs:[100,1100],beginTime:0,endTime:2000}});
          english.applySpeakerTurns([
            {{beginTime:0,endTime:1000,speakerId:'S1',secondarySpeakerIds:[]}},
            {{beginTime:1000,endTime:2000,speakerId:'S2',secondarySpeakerIds:[]}}
          ]);
          assert.equal(english.finalUtterances().map(x=>x.text).join(''),'HELLO, WORLD.');
          assert.deepEqual(english.finalUtterances().map(x=>x.speakerId),['S1','S2']);
        """)

    def test_punctuation_does_not_disable_timed_speaker_splitting(self) -> None:
        run_node(f"""
          import assert from 'node:assert/strict';
          import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};
          for (const text of ['甲乙丙丁', '甲乙，丙丁。', ' 甲乙！丙丁？']) {{
            const state = new SpeakerDiarizationTranscriptState();
            state.addUtterance({{rawText:'甲乙丙丁', text,
              tokens:['甲','乙','丙','丁'], tokenTimesMs:[100,500,1000,1500],
              beginTime:0, endTime:2000}});
            state.applySpeakerTurns([
              {{beginTime:0,endTime:900,speakerId:'S1',secondarySpeakerIds:[]}},
              {{beginTime:900,endTime:2000,speakerId:'UNKNOWN',secondarySpeakerIds:['S2'],overlap:true}}
            ]);
            const split = state.commitThrough(2000);
            assert.deepEqual(split.map(x => x.speakerId),
              text === '甲乙丙丁' ? ['UNKNOWN'] : ['UNKNOWN','UNKNOWN'], text);
            assert.equal(split.map(x => x.text).join(''), text);
            assert.equal(split.map(x => x.rawText).join(''), '甲乙丙丁');
            assert.deepEqual(split.map(x => [x.beginTime,x.endTime]),
              text === '甲乙丙丁' ? [[0,2000]] : [[0,1000],[1000,2000]]);
            assert.ok(split.every(x => x.sourceUtteranceId === 'u1' && x.overlap));
            assert.deepEqual(state.finalUtterances(), []);
            assert.deepEqual(split.map(x => x.text), text === '甲乙丙丁' ? [text] :
              text === '甲乙，丙丁。' ? ['甲乙，','丙丁。'] : [' 甲乙！','丙丁？']);
          }}
          // Lexical edits (ITN or rewritten words) have no safe character mapping.
          for (const text of ['23。', '甲戊，丙丁。']) {{
            const state = new SpeakerDiarizationTranscriptState();
            state.addUtterance({{rawText:'甲乙丙丁',text,tokens:['甲','乙','丙','丁'],
              tokenTimesMs:[100,500,1000,1500],beginTime:0,endTime:2000}});
            assert.deepEqual(state.finalUtterances().map(x => x.text), [text]);
          }}
        """)

    def test_transcript_revision_is_monotonic_and_token_split_conserves_text(self) -> None:
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};

            const timeline = new SpeakerDiarizationTranscriptState();
            const id = timeline.addUtterance({{
              rawText: '甲乙丙丁', text: '甲乙丙丁',
              tokens: ['甲', '乙', '丙', '丁'], tokenTimesMs: [200, 700, 1200, 1700],
              beginTime: 0, endTime: 2000
            }});
            assert.equal(id, 'u1');
            const first = timeline.applySpeakerTurns([
              {{ beginTime: 0, endTime: 1000, speakerId: 'S1', secondarySpeakerIds: [] }},
              {{ beginTime: 1000, endTime: 2000, speakerId: 'S2', secondarySpeakerIds: ['S1'] }}
            ]);
            assert.deepEqual(first.map(update => [update.utteranceId, update.revision, update.speakerId]),
              [['u1', 1, 'UNKNOWN']]);
            assert.deepEqual(timeline.applySpeakerTurns([]), []);
            const split = timeline.finalUtterances();
            assert.equal(split.map(item => item.text).join(''), '甲乙丙丁');
            assert.deepEqual(split.map(item => item.speakerId), ['S1', 'S2']);
            assert.deepEqual(split[1].secondarySpeakerIds, ['S1']);

            const fallback = new SpeakerDiarizationTranscriptState();
            fallback.addUtterance({{
              rawText: '二十三', text: '23', tokens: ['二', '十', '三'],
              tokenTimesMs: [100, 200, 300], beginTime: 0, endTime: 400
            }});
            fallback.applySpeakerTurns([
              {{ beginTime: 0, endTime: 200, speakerId: 'S1', secondarySpeakerIds: [] }},
              {{ beginTime: 200, endTime: 400, speakerId: 'S2', secondarySpeakerIds: [] }}
            ]);
            const unsplit = fallback.finalUtterances();
            assert.equal(unsplit.length, 1);
            assert.equal(unsplit[0].text, '23');

            const recent = new SpeakerDiarizationTranscriptState();
            recent.addUtterance({{
              rawText: '旧', text: '旧', tokens: ['旧'], tokenTimesMs: [100],
              beginTime: 0, endTime: 1000
            }});
            recent.addUtterance({{
              rawText: '新', text: '新', tokens: ['新'], tokenTimesMs: [70100],
              beginTime: 70000, endTime: 71000
            }});
            recent.applySpeakerTurns([
              {{ beginTime: 0, endTime: 1000, speakerId: 'S1', secondarySpeakerIds: [] }},
              {{ beginTime: 70000, endTime: 71000, speakerId: 'S1', secondarySpeakerIds: [] }}
            ]);
            const corrected = recent.applySpeakerRemap({{ S1: 'S2' }}, 11000);
            assert.deepEqual(corrected.map(update => update.utteranceId), ['u2']);
            assert.equal(recent.currentAssignment('u1').speakerId, 'S1');
            assert.equal(recent.currentAssignment('u2').speakerId, 'S2');

            const evidence = new SpeakerDiarizationTranscriptState();
            evidence.addUtterance({{
              rawText: '甲乙', text: '甲乙', tokens: ['甲', '乙'], tokenTimesMs: [250, 750],
              beginTime: 0, endTime: 1000
            }});
            evidence.applySpeakerTurns([
              {{ beginTime: 0, endTime: 500, speakerId: 'S1', secondarySpeakerIds: [],
                 evidenceKey: 'w1:0' }},
              {{ beginTime: 500, endTime: 1000, speakerId: 'S1', secondarySpeakerIds: [],
                 evidenceKey: 'w2:0' }}
            ]);
            evidence.applyEvidenceRemap({{ 'w1:0': 'S1', 'w2:0': 'S2' }});
            assert.deepEqual(evidence.finalUtterances().map(item => item.speakerId), ['S1', 'S2']);
            """
        )

    def test_same_identity_multi_slot_overlap_does_not_demote_utterances_to_unknown(self) -> None:
        """客户 #29/#36：双人会话中，同一说话人被 Sortformer 拆入两个重叠槽位且声纹均解析为
        同一身份时，SpeakerTimeline 不得将其标为未知来源重叠，否则第 2 人出现后整句退化为 UNKNOWN。
        同时保护真实不同人重叠与双 UNKNOWN 重叠仍标记 overlap=true。"""
        speaker_timeline = DIARIZATION / "SpeakerTimeline.ts"
        run_node(
            f"""
            import assert from 'node:assert/strict';
            import {{ timelineTurns }} from {speaker_timeline.as_uri()!r};
            import {{ SpeakerDiarizationTranscriptState }} from {TIMELINE.as_uri()!r};

            const turns = timelineTurns(
              [
                [1000, 5000, 0, 0],   // 说话人 1（槽位 0）-> S1
                [3500, 6000, 1, 0],   // 说话人 1（槽位 1，与槽位 0 重叠 1.5 s）-> 声纹仍为 S1
                [7000, 10000, 1, 1],  // 说话人 2 -> S2
                [11000, 13000, 0, 0], // 真正不同人重叠：S1 + S2
                [11500, 13500, 1, 1],
                [14000, 16000, 0, -1], // 双 UNKNOWN 重叠
                [14500, 16500, 1, -1],
              ],
              [0, 1, -1, -1],
              0,
              18000,
            );
            const sameOverlap = turns.find(t => t.beginTime <= 3500 && t.endTime >= 5000);
            assert.ok(sameOverlap, '应存在覆盖同人双槽重叠区间的连续段');
            assert.equal(sameOverlap.speakerId, 'S1');
            assert.deepEqual(sameOverlap.secondarySpeakerIds, []);
            assert.equal(sameOverlap.overlap, false, '同人多槽解析为同一已知身份不是多人重叠');

            const realOverlap = turns.find(t => t.beginTime === 11500 && t.endTime === 13000);
            assert.ok(realOverlap, '应存在真双人重叠区间');
            assert.equal(realOverlap.overlap, true, '不同已知身份重叠必须保持 overlap=true');

            const unknownOverlap = turns.find(t => t.beginTime === 14500 && t.endTime === 16000);
            assert.ok(unknownOverlap, '应存在双 UNKNOWN 重叠区间');
            assert.equal(unknownOverlap.overlap, true, '双 UNKNOWN 重叠必须保持 overlap=true');

            const state = new SpeakerDiarizationTranscriptState();
            state.addUtterance({{
              rawText: '我是赵明汇报值班情况', text: '我是赵明汇报值班情况。',
              tokens: ['我', '是', '赵', '明', '汇', '报', '值', '班', '情', '况'],
              tokenTimesMs: [1500, 1800, 2100, 2400, 2800, 3200, 3800, 4200, 4600, 5200],
              beginTime: 1500, endTime: 5200,
            }});
            state.addUtterance({{
              rawText: '我是孙丽补充情况', text: '我是孙丽补充情况。',
              tokens: ['我', '是', '孙', '丽', '补', '充', '情', '况'],
              tokenTimesMs: [7200, 7500, 7800, 8100, 8400, 8700, 9000, 9400],
              beginTime: 7200, endTime: 9400,
            }});
            state.applySpeakerTurns(turns, true);
            assert.equal(state.currentAssignment('u1').speakerId, 'S1',
              '第 2 人出现后 u1 必须保持 S1，不得因同人多槽重叠退化为 UNKNOWN');
            assert.equal(state.currentAssignment('u2').speakerId, 'S2');
            """
        )

    def test_voiceprint_preview_tracks_do_not_inject_raw_slot_identities(self) -> None:
        """客户 #29/#36：声纹身份模式下，preview 轨道必须标为未解析而非回落到原始模型槽位。"""
        session_src = SESSION.read_text(encoding="utf-8")
        self.assertIn("const unresolvedPreview = this.identityResolver !== undefined;", session_src)
        self.assertIn("tracks.push([run[0], run[1], slot, IDENTITY_UNRESOLVED]);", session_src)


if __name__ == "__main__":
    unittest.main()
