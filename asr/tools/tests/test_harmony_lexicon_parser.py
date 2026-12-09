import subprocess
import textwrap
import unittest
from pathlib import Path
import shutil


REPO_ROOT = Path(__file__).resolve().parents[3]
LEXICON_PARSER = (
    REPO_ROOT
    / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/LexiconParser.ts"
)
RECOGNITION_CONFIG = (
    REPO_ROOT
    / "asr/harmony/sdk-dingqiao/src/main/ets/com/amphion/dingqiao/RecognitionConfig.ets"
)
NODE = shutil.which("node")


class HarmonyLexiconParserTest(unittest.TestCase):
    def run_node(self, body: str) -> None:
        if NODE is None:
            self.skipTest("node is not available on PATH")
        script = textwrap.dedent(
            f"""
            import assert from 'node:assert/strict';
            import {{ parseLexiconValue, sanitizeLexiconEntry }} from {LEXICON_PARSER.as_uri()!r};
            {body}
            """
        )
        subprocess.run(
            [NODE, "--experimental-strip-types", "--input-type=module", "-e", script],
            check=True,
            cwd=REPO_ROOT,
        )

    def test_strips_tab_and_tone_marked_pinyin_columns_while_preserving_spaces(self) -> None:
        self.run_node(
            """
            const fromText = parseLexiconValue(
              '倪凯\\tní kāi\\r\\n刘洋\\tliú yáng\\t\\r\\n李楠 lǐ nán\\n\\tignored\\nAndroid Auto\\n警务 5G\\n华为 mate'
            );
            assert.deepEqual(
              fromText,
              ['倪凯', '刘洋', '李楠', 'Android Auto', '警务 5G', '华为 mate']
            );

            const fromArray = parseLexiconValue([
              '倪凯\\tní kāi',
              '刘洋\\tliú yáng\\t',
              '蓝妮 lán nī',
              '  \\t only-col2',
              'OK Google',
            ]);
            assert.deepEqual(fromArray, ['倪凯', '刘洋', '蓝妮', 'OK Google']);

            assert.deepEqual(parseLexiconValue('张三, 李四\\n王五，赵六'), ['张三', '李四', '王五', '赵六']);
            assert.equal(sanitizeLexiconEntry('林立\\tlin2 li4'), '林立');
            assert.deepEqual(parseLexiconValue(undefined), []);
            """
        )

    def test_recognition_config_delegates_parse_lexicon(self) -> None:
        config = RECOGNITION_CONFIG.read_text(encoding="utf-8")
        self.assertIn("import { parseLexiconValue } from './LexiconParser';", config)
        self.assertIn("return parseLexiconValue(value);", config)


if __name__ == "__main__":
    unittest.main()
