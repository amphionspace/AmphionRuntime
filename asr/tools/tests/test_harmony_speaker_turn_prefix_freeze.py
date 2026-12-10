"""鸿蒙机主识别：切分提交前必须冻结预解码前缀流的扩展并等完所有挂起任务（M5 崩溃，2026-12-03）。

Runtime.ets 不能在主机上执行（依赖 NAPI），这里以文本契约锁住修法：
- 声学解析器每轮打分前调用 extendSpeakerTurnPrefixPreparationAsync，预解码仍 pending 时把扩展挂在它后面；
- commitCleanSpeakerTurnAsync 若只 `await` 一次，延迟扩展会在同一 tick 先续行并对同一条 OnlineStream 再起一个
  decodeAsync，与提交路径的 decodeAsync 并发 → 原生 DecodeOnlineStream 同流并发 SIGSEGV（Mate 80 三次复现）。
"""
import re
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


class HarmonySpeakerTurnPrefixFreezeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.source = RUNTIME.read_text(encoding="utf-8")

    def test_commit_freezes_extensions_and_drains_every_pending_prefix_task(self) -> None:
        commit = method_body(self.source, "commitCleanSpeakerTurnAsync")
        freeze = commit.index("this.svPrefixExtensionFrozen = true;")
        drain = re.search(r"while \(this\.svPreparedPrefixTask !== undefined\) await this\.svPreparedPrefixTask;", commit)
        self.assertIsNotNone(drain, "commit must loop until no prefix task is pending")
        self.assertLess(freeze, drain.start(), "freeze before draining, or a deferred extension can still start")
        self.assertLess(drain.start(), commit.index("prefixStream = this.svPreparedPrefixStream"),
                        "the prepared stream may only be taken after every task on it settled")
        self.assertNotRegex(commit, r"if \(this\.svPreparedPrefixTask !== undefined\) await",
                            "a single await re-opens the race with the deferred extension")

    def test_extension_refuses_to_run_once_frozen(self) -> None:
        extend = method_body(self.source, "extendSpeakerTurnPrefixPreparationAsync")
        self.assertLess(extend.index("if (this.svPrefixExtensionFrozen) return;"),
                        extend.index("candidatePrefixEndSample()"), "direct extension must check the freeze first")
        deferred = extend[extend.index("pending.then("):]
        self.assertIn("!this.svPrefixExtensionFrozen", deferred.split("this.extendSpeakerTurnPrefixPreparationAsync(finalizer)")[0],
                      "the deferred continuation must re-check the freeze before extending")

    def test_finish_settles_and_discards_an_unused_prepared_prefix(self) -> None:
        # Mate 80 M5 收尾实测 liveStreams=2：最后一个 below 窗起的预解码仍在飞，fail-open 没丢弃它。
        finish = method_body(self.source, "commitSpeakerTurnAtFinishAsync")
        self.assertIn("await this.settlePreparedSpeakerTurnPrefixAsync();", finish)
        self.assertLess(finish.index("settlePreparedSpeakerTurnPrefixAsync"), finish.index("commitCleanSpeakerTurnAsync"))
        self.assertIn("if (!committed && !this.callbackGate.isClosed()) this.discardPreparedSpeakerTurnPrefix();", finish)
        settle = method_body(self.source, "settlePreparedSpeakerTurnPrefixAsync")
        self.assertIn("this.svPrefixExtensionFrozen = true;", settle)
        self.assertRegex(settle, r"while \(this\.svPreparedPrefixTask !== undefined\) await this\.svPreparedPrefixTask;")
        sync_finish = method_body(self.source, "commitSpeakerTurnAtFinish")
        self.assertIn("if (!committed) this.discardPreparedSpeakerTurnPrefix();", sync_finish)

    def test_freeze_is_released_for_the_next_preparation_cycle(self) -> None:
        start = method_body(self.source, "startSpeakerTurnPrefixPreparationAsync")
        discard = method_body(self.source, "discardPreparedSpeakerTurnPrefix")
        self.assertIn("this.svPrefixExtensionFrozen = false;", start)
        self.assertIn("this.svPrefixExtensionFrozen = false;", discard)

    def test_discarded_in_flight_prefix_tasks_are_settled_before_finish(self) -> None:
        """discardPreparedSpeakerTurnPrefix 清掉当前句柄后，仍在飞的 decodeAsync 仍须在 finish 收尾时等完。"""
        start = method_body(self.source, "startSpeakerTurnPrefixPreparationAsync")
        extend = method_body(self.source, "extendSpeakerTurnPrefixPreparationAsync")
        settle = method_body(self.source, "settlePreparedSpeakerTurnPrefixAsync")
        self.assertIn("this.svInFlightPrefixTasks.push(task);", start)
        self.assertIn("this.svInFlightPrefixTasks.push(task);", extend)
        self.assertIn("this.svInFlightPrefixTasks.splice(idx, 1);", start)
        self.assertIn("this.svInFlightPrefixTasks.splice(idx, 1);", extend)
        self.assertIn("while (this.svInFlightPrefixTasks.length > 0)", settle)
        self.assertIn("await Promise.all(this.svInFlightPrefixTasks.slice());", settle)

    def test_clean_turn_emits_endpoint_after_prefix_decode_and_skips_subchunk_extension(self) -> None:
        trigger = method_body(self.source, "triggerSpeakerVadEndpointAsync")
        commit = method_body(self.source, "commitCleanSpeakerTurnAsync")
        extend = method_body(self.source, "extendSpeakerTurnPrefixPreparationAsync")
        self.assertIn("await this.commitCleanSpeakerTurnAsync(false, false)", trigger)
        self.assertLess(
            commit.index("await Promise.all([cleanPrefixScoreTask, decodeTask]);"),
            commit.index("this.emitSpeakerVadEndpoint()"),
            "clean split must emit onEndpoint only after prefix decode finishes",
        )
        self.assertIn("safeEnd - this.svPreparedPrefixSamples < Math.round(ASR_SAMPLE_RATE_HZ * 0.64)", extend)


if __name__ == "__main__":
    unittest.main()
