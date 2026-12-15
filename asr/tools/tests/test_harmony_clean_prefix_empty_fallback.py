"""鸿蒙机主识别：换人切分的前缀重解码没有 ASR 证据时退回推测结果，不再报错关会话（P6，2026-12-15）。

客户 0.3.32 机主 VAD 短语音 7/7 复现：声学/角色分离都定不出换人点 → 保守包含只切出 0.5 s 前缀
（containment-safe-prefix:8000）→ 前缀重解码无 text/token → 抛 `clean prefix re-decode produced no
ASR evidence`，`catch` 回调 DECODE_FAILED 并 close()，整条无 final。安卓同一处退回推测结果
（clean-prefix-empty-fallback），由正常收尾的机主门控决定去留。

Runtime.ets 不能在主机上执行（依赖 NAPI），这里以文本契约锁住修法。
"""
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
RUNTIME = REPO_ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets"


def method_body(source: str, name: str) -> str:
    start = source.index(f" {name}(")
    depth = 0
    for index in range(source.index("{", start), len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"unterminated method {name}")


class HarmonyCleanPrefixEmptyFallbackTest(unittest.TestCase):
    def setUp(self) -> None:
        self.source = RUNTIME.read_text(encoding="utf-8")

    def test_empty_clean_prefix_never_throws_a_session_error(self) -> None:
        self.assertNotIn("clean prefix re-decode produced no ASR evidence", self.source)
        for name in ("commitCleanSpeakerTurn", "commitCleanSpeakerTurnAsync"):
            body = method_body(self.source, name)
            empty = body.index("clean.text.length === 0 && clean.tokens.length === 0")
            fallback = body.index("this.fallBackFromEmptyCleanPrefix(", empty)
            self.assertLess(fallback, body.index("return false;", fallback), name)
            # 回退必须发生在提交前缀（清缓冲、标记机主、关推测流）之前。
            self.assertLess(fallback, body.index("this.speakerPcmBuffers.clearAll();", empty), name)
            self.assertLess(fallback, body.index("speculativeStream.close();", empty), name)

    def test_async_fallback_does_not_keep_the_prefix_only_speaker_score(self) -> None:
        body = method_body(self.source, "commitCleanSpeakerTurnAsync")
        empty = body.index("clean.text.length === 0 && clean.tokens.length === 0")
        self.assertLess(empty, body.index("this.svCleanPrefixSpeakerScore = cleanPrefixScore;"),
                        "the prefix score may only be adopted after the prefix produced ASR evidence")

    def test_prepared_prefix_longer_than_the_cut_is_closed_not_dropped(self) -> None:
        # 客户日志：预解码到 24000 样本、保守切点 8000，预解码流整条作废；此前只置空引用不关闭，
        # 会话 complete 时仍数到 1 条原生流（真机 liveStreams=1）。
        for name in ("commitCleanSpeakerTurn", "commitCleanSpeakerTurnAsync"):
            body = method_body(self.source, name)
            take = body.index("prefixStream = this.svPreparedPrefixStream;")
            close = body.index("this.svPreparedPrefixStream?.close();", take)
            self.assertLess(close, body.index("this.svPreparedPrefixStream = undefined;", take), name)

    def test_fallback_restores_the_speculative_stream(self) -> None:
        helper = method_body(self.source, "fallBackFromEmptyCleanPrefix")
        self.assertIn("prefixStream.close();", helper)
        self.assertIn("this.stream = speculativeStream;", helper)
        self.assertIn("this.streamStartSample = speculativeStreamStartSample;", helper)
        self.assertIn("decision=clean-prefix-empty-fallback", helper)
        self.assertNotIn("onError", helper)
        self.assertNotIn("this.close()", helper)


if __name__ == "__main__":
    unittest.main()
