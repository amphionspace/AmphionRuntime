"""鸿蒙 speechAlignedTail：与安卓 SpeakerTailWindowTest 相同的三组用例。"""
import subprocess
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
TAIL = REPO_ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerTailWindow.ts"
TS_LOADER = REPO_ROOT / "asr/tools/tests/ts_extension_loader.mjs"


class HarmonySpeakerTailWindowTest(unittest.TestCase):
    def run_tail(self, body: str) -> None:
        script = textwrap.dedent(
            f"""
            import assert from 'node:assert/strict';
            import {{ speechAlignedTail }} from {TAIL.as_uri()!r};
            const frame = 160; // 10 ms @16 kHz
            const tone = (n, amplitude) => Float32Array.from({{length: n}}, (_, i) => i % 2 === 0 ? amplitude : -amplitude);
            {body}
            """
        )
        subprocess.run(
            ["node", "--experimental-strip-types", "--experimental-loader", TS_LOADER.as_uri(),
             "--input-type=module", "-e", script],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_window_ends_at_last_active_frame_instead_of_trailing_silence(self) -> None:
        self.run_tail(
            """
            const segment = new Float32Array(64_000);
            segment.set(tone(32_000, 0.2));
            assert.ok(segment.slice(64_000 - 19_200).every((v) => v === 0), 'raw tail must be silence');
            const tail = speechAlignedTail(segment, 19_200, frame);
            assert.equal(tail.length, 19_200);
            assert.ok(tail.some((v) => v !== 0));
            assert.ok(tail.slice(-frame).some((v) => v !== 0));
            """
        )

    def test_plain_tail_is_returned_when_the_segment_ends_with_speech(self) -> None:
        self.run_tail(
            """
            const speech = tone(32_000, 0.3);
            assert.deepEqual(speechAlignedTail(speech, 19_200, frame), speech.slice(32_000 - 19_200));
            """
        )

    def test_no_active_audio_and_too_short_segments_are_rejected(self) -> None:
        self.run_tail(
            """
            assert.equal(speechAlignedTail(new Float32Array(40_000), 19_200, frame), undefined);
            assert.equal(speechAlignedTail(tone(10_000, 0.2), 19_200, frame), undefined);
            """
        )


if __name__ == "__main__":
    unittest.main()
