# proguard-rules.pro：仅在开发态启用 minify 时使用
# release 默认 isMinifyEnabled = false（AAR 是不混淆的；客户启用混淆时由 consumer-rules.pro 接管）
#
# 这里的内容与 consumer-rules.pro 完全一致，便于本地 sample 启用 minify 时复现客户行为。

# 直接 include consumer-rules.pro（AGP 8 支持）
-include consumer-rules.pro

# Cross-AAR audio boundary metadata (also retained by consumer-rules.pro).
-keep public class com.amphion.asr.internal.ResultAudioTimeline { *; }

# Release unit tests instantiate this internal state tracker directly. Keep the class boundary in
# the minified test artifact instead of letting R8 inline it into SessionImpl and remove the class.
-keep class com.amphion.asr.internal.InitialAcousticActivityTracker { *; }
-keep class com.amphion.asr.internal.FinalTailFlushPlanner { *; }
-keep class com.amphion.asr.internal.EffectiveSpeechBuffer { *; }
-keep class com.amphion.asr.internal.EffectiveSpeechFinalDecision { *; }
-keep class com.amphion.asr.internal.SpeakerScoreSelection { *; }
-keep class com.amphion.asr.internal.SpeakerScoreSource { *; }
-keep class com.amphion.asr.internal.EffectiveSpeechBufferKt { *; }
# 换人切分与句级门：release 单测直接调它们，顶层函数编进 SpeakerTurnFinalizerKt。
-keep class com.amphion.asr.internal.SpeakerTurnFinalizer { *; }
-keep class com.amphion.asr.internal.SpeakerTurnFinalizerKt { *; }
-keep class com.amphion.asr.internal.SpeakerTurnSplit { *; }
-keep class com.amphion.asr.internal.SpeakerTurnScoreState { *; }
# 声纹身份分配：release 单测直接实例化，并对照主机参考做逐条等价性校验。
-keep class com.amphion.asr.internal.EncoderIdleGate { *; }
-keep class com.amphion.asr.internal.IdleEnergyProbe { *; }
-keep class com.amphion.asr.internal.SpeakerTailWindowKt { *; }
-keep class com.amphion.asr.internal.SpeakerIdentityAssigner { *; }
-keep class com.amphion.asr.internal.SpeakerIdentityAssigner$Companion { *; }
-keep class com.amphion.asr.internal.SpeakerIdentityDecision { *; }
-keep class com.amphion.asr.internal.RecognizerResetGeneration { *; }
-keep class com.amphion.asr.internal.NativeEndpointTransition { *; }
-keep class com.amphion.asr.internal.NativeEndpointTransitionPolicy { *; }
-keep class com.k2fsa.sherpa.onnx.OnlineEndpointReason { *; }
-keep class com.k2fsa.sherpa.onnx.OnlineEndpointReason$Companion { *; }
# 分段模板切窗规则由 release 单测直接调用；companion 类名被混淆会让测试引用的
# 字段描述符对不上（NoSuchFieldError），与上面同类规则的处理一致。
-keep class com.amphion.asr.SpeakerEnroller$Companion { *; }
-keep class com.amphion.asr.internal.SpeakerPcmBuffers { *; }
-keep class com.amphion.asr.internal.SpeakerVadScoreScheduler { *; }
# 语音进行中投机 final 打分（窗缓存 + 调度策略）：release 单测直接驱动；仅在开发态
# proguard-rules.pro 保留，consumer-rules 不保留（交付 AAR 仍按内部实现混淆）。
-keep class com.amphion.asr.internal.SpeakerFinalScoreSpeculator { *; }
-keep class com.amphion.asr.internal.SpeakerSpeculationPolicy { *; }
-keep class com.amphion.asr.internal.SpeakerSpeculationPolicy$* { *; }
-keep class com.amphion.asr.internal.SpeakerWindowEmbeddingCache { *; }
-keep class com.amphion.asr.internal.SpeakerWindowEmbeddingCacheKt { *; }
-keep class com.amphion.asr.internal.SpeakerVadFinalGateKt { *; }
-keep class com.amphion.asr.internal.AssetRegistry { *; }
-keep class com.amphion.asr.internal.AssetRegistry$Bundle { *; }
-keep class com.amphion.asr.internal.LicenseVerifier { *; }
# Release unit tests drive the quota-chain verifier and its dispatch directly (QuotaChainVerifierTest).
# Security relies on signature checks, not on obfuscating these names.
-keep class com.amphion.asr.internal.LicenseVerifier$Result { *; }
-keep class com.amphion.asr.internal.LicenseClock { *; }
-keep class com.amphion.asr.internal.QuotaChainVerifier { *; }
-keep class com.amphion.asr.internal.QuotaChainVerifier$* { *; }
-keep class com.amphion.asr.internal.StrictJson { *; }
-keep class com.amphion.asr.internal.StrictJson$* { *; }
-keep class com.amphion.asr.internal.FinalCallbackOrderGate { *; }
-keep class com.amphion.asr.AsrConfig { *; }
-keep class com.amphion.asr.internal.StreamingAgcProcessor { *; }
-keep class com.amphion.asr.internal.AsrCpuPlacement { *; }
-keep class com.amphion.asr.internal.SpeakerVerifier { *; }
-keep class com.amphion.asr.internal.SpeakerVerifier$Companion { *; }
-keep class com.amphion.asr.internal.StreamingAgcIngress { *; }
-keep class com.amphion.asr.internal.AgcFrameProcessor { *; }
-keep class com.amphion.asr.internal.ProcessedAudioFrame { *; }
-keep class com.amphion.asr.internal.AgcBackend { *; }
-keep class com.amphion.asr.internal.DecoderSubmissionFence { *; }
-keep class com.amphion.asr.internal.NativeGuard { *; }
-keep class com.amphion.asr.internal.NativeResult { *; }
-keep class com.amphion.asr.internal.NativeResult$Ok { *; }
-keep class com.amphion.asr.internal.NativeResult$Err { *; }
-keep class com.amphion.asr.internal.Logger { *; }
-keep class com.amphion.asr.internal.PcmSubmissionLimiter { *; }
# 机主模式后台预热与换人前缀预解码：release 单测直接驱动（交接、放弃与只释放一次）。
-keep class com.amphion.asr.internal.RestartStreamPrewarmer { *; }
-keep class com.amphion.asr.internal.SpeakerPrefixPredecoder { *; }
-keep class com.amphion.asr.internal.SpeakerPrefixPredecoder$* { *; }
# 每句指标的端点口径：release 单测直接驱动（注入时钟）。
-keep,includedescriptorclasses class com.amphion.asr.internal.MetricsCollector { *; }

# Exercise the real postprocessing fence in Release unit tests.
-keep,includedescriptorclasses class com.amphion.asr.internal.PostProcessor { *; }

# Release unit tests invoke HotwordEncoderNormalizer directly; keep the class boundary intact.
-keep class com.amphion.asr.internal.HotwordEncoderNormalizer { *; }
