import shutil
import subprocess
import textwrap
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
ENCODER_NORMALIZER = ROOT / (
    "asr/harmony/sdk/src/main/ets/com/amphion/asr/HotwordEncoderNormalizer.ts"
)
MIXED_TERM_NORMALIZER = ROOT / (
    "asr/harmony/sdk-police/src/main/ets/com/amphion/police/LexiconMixedTermNormalizer.ts"
)
TS_LOADER = ROOT / "asr/tools/tests/ts_extension_loader.mjs"
NODE = shutil.which("node")


class HarmonyHotwordEncoderAndMixedTermNormalizerTest(unittest.TestCase):
    def run_node(self, body: str) -> None:
        if NODE is None:
            self.skipTest("node is not available on PATH")
        script = textwrap.dedent(
            f"""
            import assert from 'node:assert/strict';
            import {{ normalizeHotwordsForRecognizer }} from {ENCODER_NORMALIZER.as_uri()!r};
            import {{ LexiconMixedTermNormalizer }} from {MIXED_TERM_NORMALIZER.as_uri()!r};
            {body}
            """
        )
        subprocess.run(
            [
                NODE,
                "--experimental-strip-types",
                "--experimental-loader",
                TS_LOADER.as_uri(),
                "--input-type=module",
                "-e",
                script,
            ],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )

    def test_expands_mixed_hotwords_and_preserves_non_zh_en(self) -> None:
        self.run_node(
            """
            assert.deepEqual(
              normalizeHotwordsForRecognizer(
                [
                  '骁龙8Gen2 :3.0',
                  '6G研发 :3.0',
                  'USB3.0 :3.0',
                  '辽B88849 :3.0',
                  'e警保',
                  'Android Auto :3.0',
                  '华为 mate :3.0',
                  '吴昶 :3.0',
                  '__placeholder__',
                ],
                true
              ),
              [
                '骁龙 八 GEN 二 :3.0',
                '骁龙 八 G E N 二 :3.0',
                '六 G 研发 :3.0',
                'USB 三 点 零 :3.0',
                'U S B 三 点 零 :3.0',
                '辽 B 八 八 八 四 九 :3.0',
                'E 警保',
                'ANDROID AUTO :3.0',
                '华为 MATE :3.0',
                '华为 M A T E :3.0',
                '吴昶 :3.0',
                '__placeholder__',
              ]
            );
            assert.deepEqual(
              normalizeHotwordsForRecognizer(['骁龙8Gen2 :3.0', '6G研发'], false),
              ['骁龙8Gen2 :3.0', '6G研发']
            );
            """
        )

    def test_canonicalizes_mixed_terms_and_respects_boundaries(self) -> None:
        self.run_node(
            """
            const normalizer = new LexiconMixedTermNormalizer([
              '吴昶',
              '谢旻',
              '骁龙8Gen2',
              '6G研发',
              'Android Auto',
              '华为 mate',
              'USB3.0',
              '辽B88849',
            ]);
            assert.equal(normalizer.normalize('信息已发送到骁龙八GEN 二。'), '信息已发送到骁龙8Gen2。');
            assert.equal(normalizer.normalize('信息已发送到骁龙八G E N 二。'), '信息已发送到骁龙8Gen2。');
            assert.equal(normalizer.normalize('系统显示六G 研发。'), '系统显示6G研发。');
            assert.equal(normalizer.normalize('请打开ANDROID AUTO。'), '请打开Android Auto。');
            assert.equal(normalizer.normalize('我的华为MATE。'), '我的华为 mate。');
            assert.equal(normalizer.normalize('使用USB 3 . 0接口。'), '使用USB3.0接口。');
            assert.equal(normalizer.normalize('使用U S B三点零接口。'), '使用USB3.0接口。');
            assert.equal(normalizer.normalize('查询辽B 88849车辆。'), '查询辽B88849车辆。');
            assert.equal(normalizer.normalize('系统显示六级研发。'), '系统显示六级研发。');

            const asciiOnly = new LexiconMixedTermNormalizer(['GEN']);
            assert.equal(asciiOnly.normalize('GENERAL info gen'), 'GENERAL info GEN');
            """
        )


if __name__ == "__main__":
    unittest.main()
