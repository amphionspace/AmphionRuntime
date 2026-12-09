"""标准库 unittest：python3 -m unittest test_review_agent"""
import io
import types
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import checks  # noqa: E402
import llm_anthropic  # noqa: E402
import platform_github  # noqa: E402
import tools_fs  # noqa: E402
from classify import classify, counterparts, tier_of  # noqa: E402

import runner  # noqa: E402

PACKAGED = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8"))


def make_rules_root():
    """写一份样例的 `.review-agent/`（按路径分级、对端映射、多端同步、已裁定事项）并返回它所在的目录。

    agent 本体是仓库无关的，所以测试不能去读「外面那个仓库」的规则——那样换个版式就挂。
    下面这份照 AmphionRuntime 的覆盖裁剪而来，既是分层覆盖的被测样本，也是接入方写 `.review-agent/config.json`
    的参照。
    """
    d = tempfile.mkdtemp()
    os.makedirs(os.path.join(d, ".review-agent"))
    overlay = {
        "tiers": [
            {"name": "skip", "globs": ["*License*.xlsx", "License*", "*.png", "*.jpg", "*.svg"]},
            {"name": "full", "globs": [
                "asr/android/sdk*/src/main/**", "asr/harmony/sdk*/src/main/**", "asr/native/**",
                "shared/**", "tts/**/src/main/**", "third_party/patches/**",
                "asr/tools/*.sh", "asr/tools/*.py", ".github/workflows/**", ".gitlab-ci.yml",
            ]},
            {"name": "light", "globs": ["docs/**", "**/*.md", "**/*.xlsx", "**/*.json"]},
        ],
        "forbidden_allowlist": ["asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libonnxruntime.provenance.json"],
        "counterparts": [
            {"from": r"^asr/android/(sdk[^/]*)/src/main/java/.*/([A-Za-z0-9_]+)\.kt$",
             "search_root": "asr/harmony/{1}/src/main/ets", "stem": 2, "exts": [".ets", ".ts"]},
            {"from": r"^asr/harmony/(sdk[^/]*)/src/main/ets/.*/([A-Za-z0-9_]+)\.(ets|ts)$",
             "search_root": "asr/android/{1}/src/main/java", "stem": 2, "exts": [".kt"]},
            {"from": r"^asr/android/(sdk[^/]*)/src/main/cpp/([A-Za-z0-9_]+)\.(cpp|cc|h)$",
             "search_root": "asr/harmony/sdk*/src/main/cpp", "stem": 2, "exts": [".cpp", ".cc", ".h"],
             "alt_suffixes": ["_jni"]},
            {"from": r"^asr/harmony/(sdk[^/]*)/src/main/cpp/([A-Za-z0-9_]+)\.(cpp|cc|h)$",
             "search_root": "asr/android/sdk*/src/main/cpp", "stem": 2, "exts": [".cpp", ".cc", ".h"],
             "alt_suffixes": ["_jni"]},
        ],
        "context_docs": ["AGENTS.md", "docs/engineering/ASR_CONTRACTS.md"],
        "platform_sync": {
            "paths": ["asr/android/", "asr/harmony/", "tts/"],
            "keywords": "鸿蒙|harmony|安卓|android|两端|双端|ohos",
            "title": "PR 说明未写受影响平台",
            "rule": "双端同名逻辑需说明是否同步；只改一端要写原因",
            "evidence": "正文未出现鸿蒙/安卓/两端",
        },
    }
    with open(os.path.join(d, ".review-agent", "config.json"), "w", encoding="utf-8") as f:
        json.dump(overlay, f, ensure_ascii=False)
    with open(os.path.join(d, ".review-agent", "repo_facts.md"), "w", encoding="utf-8") as f:
        f.write("# 仓库事实与已裁定事项（审查时视为已知，不要再作为问题提出）\n\n- 样例条目\n")
    return d


RULES_ROOT = make_rules_root()
# 接入方的实际配置 = 打包默认 + 它自己的 .review-agent/config.json（下面的分级与对端断言都按上面那份样例）
CFG = runner.load_cfg(None, RULES_ROOT)


def make_repo(files):
    """建一个临时 git 仓库并提交 files（{path: content}），返回目录。测试不依赖真实仓库的其它文件。"""
    d = tempfile.mkdtemp()
    subprocess.run(["git", "init", "-q", d], check=True)
    for rel, content in files.items():
        full = os.path.join(d, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(content)
    subprocess.run(["git", "-C", d, "add", "."], check=True)
    subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"], check=True)
    return d


REPO = make_repo({
    "AGENTS.md": "# rules\n- `isFinal` 表示句末\n",
    "docs/a.md": "x\n",
    "asr/android/sdk/src/main/java/com/amphion/asr/internal/SpeakerTurnFinalizer.kt": "class SpeakerTurnFinalizer\n",
    "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerTurnFinalizer.ts": "export class SpeakerTurnFinalizer {}\n",
    "asr/android/sdk-police/src/main/cpp/lac_person_ner_jni.cpp": "//\n",
    "asr/harmony/sdk/src/main/cpp/lac_person_ner.cpp": "//\n",
})


class ClassifyTest(unittest.TestCase):
    def test_tiers(self):
        self.assertEqual(tier_of("asr/android/sdk/src/main/java/a/B.kt", CFG), "full")
        self.assertEqual(tier_of("asr/android/sdk-dingqiao/src/main/java/a/B.kt", CFG), "full")
        self.assertEqual(tier_of("asr/harmony/sdk/src/main/ets/com/amphion/asr/Runtime.ets", CFG), "full")
        self.assertEqual(tier_of("third_party/patches/sherpa-amphion/0037.patch", CFG), "full")
        self.assertEqual(tier_of("asr/tools/05_package_har_libs.sh", CFG), "full")
        self.assertEqual(tier_of("asr/android/sdk/src/test/java/T.kt", CFG), "light")
        self.assertEqual(tier_of("docs/a.md", CFG), "light")
        self.assertEqual(tier_of("License对账表-20261127.xlsx", CFG), "skip")

    def test_overall(self):
        self.assertEqual(classify(["docs/a.md", "asr/android/sdk/src/main/java/X.kt"], CFG)[1], "full")
        self.assertEqual(classify(["docs/a.md", "a.png"], CFG)[1], "light")
        self.assertEqual(classify(["a.png"], CFG)[1], "skip")

    def test_counterparts(self):
        pairs = counterparts(["asr/android/sdk/src/main/java/com/amphion/asr/internal/SpeakerTurnFinalizer.kt"], CFG, REPO)
        self.assertEqual(pairs[0][1], "asr/harmony/sdk/src/main/ets/com/amphion/asr/SpeakerTurnFinalizer.ts")
        self.assertFalse(pairs[0][2])
        cpp = counterparts(["asr/android/sdk-police/src/main/cpp/lac_person_ner_jni.cpp"], CFG, REPO)
        self.assertEqual(cpp[0][1], "asr/harmony/sdk/src/main/cpp/lac_person_ner.cpp")
        back = counterparts(["asr/harmony/sdk/src/main/cpp/lac_person_ner.cpp"], CFG, REPO)
        self.assertEqual(back[0][1], "asr/android/sdk-police/src/main/cpp/lac_person_ner_jni.cpp")


class ChecksTest(unittest.TestCase):
    def test_forbidden(self):
        got = checks.check_forbidden_files([("x/lib.so", "A"), ("a.wav", "M"), (".secure/k.json", "A"),
                                            ("docs/a.md", "A"), ("m.onnx", "D"),
                                            ("asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libonnxruntime.provenance.json", "M")], CFG)
        self.assertEqual(sorted(f["file"] for f in got), [".secure/k.json", "a.wav", "x/lib.so"])

    def test_pr_metadata(self):
        titles = [f["title"] for f in checks.check_pr_metadata("Add Claude review", "", "full", CFG)]
        self.assertIn("PR 标题含 AI/工具品牌词", titles)
        self.assertTrue(any(t.startswith("PR 说明为空") for t in titles))
        self.assertEqual(checks.check_pr_metadata("feat: x", "鸿蒙与安卓真机回归通过", "full", CFG), [])
        self.assertIn("PR 说明未写验证方式", [f["title"] for f in checks.check_pr_metadata("feat: x", "鸿蒙侧未做测试，安卓尚未验证", "full", CFG)])
        self.assertEqual(checks.check_pr_metadata("docs: x", "", "light", CFG), [])
        only_tools = checks.check_pr_metadata("feat: x", "单测通过", "full", CFG, ["runner.py"])
        self.assertNotIn("PR 说明未写受影响平台", [f["title"] for f in only_tools])
        sdk = checks.check_pr_metadata("feat: x", "单测通过", "full", CFG, ["asr/android/sdk/src/main/java/X.kt"])
        self.assertIn("PR 说明未写受影响平台", [f["title"] for f in sdk])

    def test_secrets_in_temp_repo(self):
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "init", "-q", d], check=True)
            subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init"], check=True)
            base = subprocess.run(["git", "-C", d, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
            open(os.path.join(d, "c.kt"), "w").write('val t = "ghp_' + "a" * 36 + '"\nval ok = 1\n')
            subprocess.run(["git", "-C", d, "add", "."], check=True)
            subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "feat: add"], check=True)
            got = checks.check_secrets([("c.kt", "A")], CFG, base, "HEAD", d)
            self.assertEqual(len(got), 1)
            self.assertEqual((got[0]["file"], got[0]["line"]), ("c.kt", 1))
            self.assertNotIn("ghp_", json.dumps(got))
            bc = checks.check_branch_and_commits("Feature_X", base, "HEAD", CFG, d)
            self.assertIn("分支名不符合前缀约定", [f["title"] for f in bc])


class ToolsFsTest(unittest.TestCase):
    def test_read_and_grep(self):
        out = tools_fs.run_tool(REPO, "read_file", {"path": "AGENTS.md", "start_line": 1, "end_line": 2})
        self.assertTrue(out.startswith("1\t"))
        out = tools_fs.run_tool(REPO, "grep", {"pattern": "isFinal", "path": "AGENTS.md"})
        self.assertIn("AGENTS.md:", out)
        self.assertEqual(tools_fs.run_tool(REPO, "grep", {"pattern": "zzz_no_such" + "_token_zzz"}), "(无匹配)")

    def test_escape(self):
        self.assertIn("工具错误", tools_fs.run_tool(REPO, "read_file", {"path": "../" + os.path.basename(REPO) + "-old/x"}))
        self.assertIn("工具错误", tools_fs.run_tool(REPO, "read_file", {"path": "/etc/passwd"}))


class AnthropicLoopTest(unittest.TestCase):
    def test_tool_loop_then_json(self):
        calls = []

        def fake_post(payload):
            calls.append(payload)
            if len(calls) == 1:
                return {"stop_reason": "tool_use", "usage": {"input_tokens": 10, "output_tokens": 5},
                        "content": [{"type": "tool_use", "id": "t1", "name": "read_file", "input": {"path": "AGENTS.md", "end_line": 1}}]}
            return {"stop_reason": "end_turn", "usage": {"input_tokens": 20, "output_tokens": 5},
                    "content": [{"type": "text", "text": '```json\n{"findings": [], "unknowns": []}\n```'}]}
        with mock.patch.object(llm_anthropic, "_post", fake_post):
            text, usage = llm_anthropic.review("sys", "user", "m", 5, 100, REPO, lambda m: None)
        self.assertEqual(json.loads(text), {"findings": [], "unknowns": []})
        self.assertEqual((usage["input"], usage["output"], usage["billable"]), (30, 10, 40))
        self.assertEqual(calls[1]["messages"][2]["content"][0]["tool_use_id"], "t1")

    def test_budget_exhausted_keeps_tools(self):
        calls = []

        def fake_post(payload):
            calls.append(payload)
            if payload.get("tool_choice"):
                return {"stop_reason": "end_turn", "usage": {}, "content": [{"type": "text", "text": '{"findings": []}'}]}
            return {"stop_reason": "tool_use", "usage": {"input_tokens": 500, "output_tokens": 1},
                    "content": [{"type": "tool_use", "id": "t", "name": "list_dir", "input": {"path": "docs"}}]}
        with mock.patch.object(llm_anthropic, "_post", fake_post):
            text, _ = llm_anthropic.review("s", "u", "m", 10, 100, REPO, lambda m: None, token_budget=600)
        self.assertEqual(json.loads(text), {"findings": []})
        self.assertIn("tools", calls[-1])
        self.assertLessEqual(len(calls), 4)


class GithubTest(unittest.TestCase):
    def test_upsert_updates_existing_on_second_page(self):
        reqs = []

        def fake_req(method, path, body=None):
            reqs.append((method, path))
            if method == "GET" and "&page=1" in path:
                return [{"id": i, "body": "x"} for i in range(100)]
            if method == "GET" and "&page=2" in path:
                return [{"id": 999, "body": CFG["comment_marker"] + " old"}]
            return {}
        with mock.patch.object(platform_github, "_req", fake_req):
            how = platform_github.upsert_summary("o/r", 1, CFG["comment_marker"], "new")
        self.assertEqual(how, "updated")
        self.assertEqual(reqs[-1], ("PATCH", "/repos/o/r/issues/comments/999"))



class OpenAICompatLoopTest(unittest.TestCase):
    def test_tool_loop_then_json(self):
        import llm_openai_compat
        calls = []

        def fake_post(base_url, key, payload):
            calls.append(json.loads(json.dumps(payload)))
            if len(calls) == 1:
                return {"usage": {"prompt_tokens": 10, "completion_tokens": 2}, "choices": [{"message": {
                    "role": "assistant", "content": None,
                    "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "grep", "arguments": json.dumps({"pattern": "isFinal", "path": "AGENTS.md"})}}]}}]}
            return {"usage": {"prompt_tokens": 30, "completion_tokens": 5}, "choices": [{"message": {
                "role": "assistant", "content": '{"findings": [], "unknowns": []}'}}]}
        with mock.patch.object(llm_openai_compat, "_post", fake_post), mock.patch.dict(os.environ, {"DEEPSEEK_API_KEY": "x"}):
            text, usage = llm_openai_compat.review("s", "u", "deepseek-chat", 5, 100, REPO, lambda m: None)
        self.assertEqual(json.loads(text), {"findings": [], "unknowns": []})
        self.assertEqual((usage["input"], usage["output"], usage["billable"]), (40, 7, 47))
        self.assertEqual(calls[1]["messages"][-1]["role"], "tool")
        self.assertIn("AGENTS.md:", calls[1]["messages"][-1]["content"])

    def test_turns_exhausted(self):
        import llm_openai_compat
        calls = []

        def fake_post(base_url, key, payload):
            calls.append(payload)
            if payload.get("tool_choice") == "none":
                return {"usage": {}, "choices": [{"message": {"role": "assistant", "content": '{"findings": []}'}}]}
            return {"usage": {"prompt_tokens": 1, "completion_tokens": 1}, "choices": [{"message": {
                "role": "assistant", "content": None,
                "tool_calls": [{"id": "c", "type": "function", "function": {"name": "list_dir", "arguments": "{}"}}]}}]}
        with mock.patch.object(llm_openai_compat, "_post", fake_post), mock.patch.dict(os.environ, {"DEEPSEEK_API_KEY": "x"}):
            text, _ = llm_openai_compat.review("s", "u", "m", 2, 100, REPO, lambda m: None)
        self.assertEqual(json.loads(text), {"findings": []})
        self.assertEqual(len(calls), 3)

    def test_missing_key(self):
        import llm_openai_compat
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(RuntimeError):
                llm_openai_compat.review("s", "u", "m", 1, 10, REPO, lambda m: None)


class OpenAICompatGatewayTest(unittest.TestCase):
    """网关（公司 AI 接口 Sub2API 一类）转给的上游不支持 function calling 时，要降级到无工具再给结论。"""

    def test_tools_rejected_falls_back_to_no_tools(self):
        import llm_openai_compat
        calls = []

        def fake_post(base_url, key, payload):
            calls.append(json.loads(json.dumps(payload)))
            if "tools" in payload:
                raise RuntimeError("LLM API 400: {\"error\": {\"message\": \"model does not support tool use\"}}")
            return {"usage": {"prompt_tokens": 3, "completion_tokens": 1},
                    "choices": [{"message": {"role": "assistant", "content": '{"findings": [], "unknowns": []}'}}]}
        with mock.patch.object(llm_openai_compat, "_post", fake_post), mock.patch.dict(os.environ, {"GW_KEY": "x"}):
            text, usage = llm_openai_compat.review("s", "u", "m", 3, 100, REPO, lambda m: None,
                                                   base_url="https://gw.example/v1", api_key_env="GW_KEY")
        self.assertEqual(json.loads(text), {"findings": [], "unknowns": []})
        self.assertIn("tools", calls[0])
        self.assertNotIn("tools", calls[1])
        self.assertNotIn("tool_choice", calls[1])
        self.assertIn("不支持工具调用", calls[1]["messages"][-1]["content"])

    def test_other_400_still_raises(self):
        import llm_openai_compat

        def fake_post(base_url, key, payload):
            raise RuntimeError("LLM API 400: {\"error\": {\"message\": \"insufficient quota\"}}")
        with mock.patch.object(llm_openai_compat, "_post", fake_post), mock.patch.dict(os.environ, {"GW_KEY": "x"}):
            with self.assertRaises(RuntimeError):
                llm_openai_compat.review("s", "u", "m", 2, 100, REPO, lambda m: None, api_key_env="GW_KEY")

    def test_list_models(self):
        import llm_openai_compat

        class Fake:
            def __enter__(self):
                return io.BytesIO(json.dumps({"data": [{"id": "a"}, {"id": "b"}, {"no_id": 1}]}).encode())

            def __exit__(self, *_):
                return False
        with mock.patch.object(llm_openai_compat.urllib.request, "urlopen", lambda *a, **k: Fake()), \
                mock.patch.dict(os.environ, {"GW_KEY": "x"}):
            self.assertEqual(llm_openai_compat.list_models("https://gw.example/v1", "GW_KEY"), ["a", "b"])

    def test_list_models_without_key(self):
        import llm_openai_compat
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(RuntimeError):
                llm_openai_compat.list_models("https://gw.example/v1", "GW_KEY")


class VerdictLineTest(unittest.TestCase):
    """Flow 的合并前评审按 sha 取这一行；截断时不能算通过。"""

    def test_pass_block_unknown(self):
        import runner
        sha = "0" * 40
        self.assertIn("verdict=pass blocking=0", runner.verdict_line(sha, [{"level": "提醒"}], {}))
        self.assertIn("verdict=block blocking=2", runner.verdict_line(sha, [{"level": "阻断"}] * 2, {}))
        self.assertIn("verdict=unknown", runner.verdict_line(sha, [], {"truncated": True}))

    def test_line_is_in_the_comment_and_carries_head_sha(self):
        import runner
        cfg = {"comment_marker": "<!-- m -->"}
        md = runner.render_markdown({"head": "f" * 40}, "full", [{"level": "阻断", "title": "t"}],
                                    {"findings": [], "unknowns": []}, {}, cfg, "openai", "gw")
        self.assertIn("<!-- ai-review-verdict sha=%s verdict=block blocking=1 -->" % ("f" * 40), md)


class RulesRootResolveTest(unittest.TestCase):
    """规则来源的优先级：显式 > CI 里 runner 旁边的基线副本 > 打包默认；CI 里绝不读被审分支。"""

    def test_explicit_wins(self):
        with mock.patch.dict(os.environ, {"CI": "true"}):
            self.assertEqual(runner.resolve_rules_root("/base", "/pr"), "/base")

    def test_local_run_reads_the_repo(self):
        env = {k: v for k, v in os.environ.items() if k != "CI"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(runner.resolve_rules_root(None, "/pr"), "/pr")

    def test_ci_without_flag_never_reads_the_reviewed_tree(self):
        """薄层忘了传 --rules-root 时，宁可用打包默认，也不读被审分支里的 .review-agent/。"""
        with mock.patch.dict(os.environ, {"CI": "true"}), \
                mock.patch.object(runner, "HERE", "/opt/review-agent"):
            self.assertIsNone(runner.resolve_rules_root(None, "/pr"))

    def test_ci_uses_rules_shipped_next_to_the_runner(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, ".review-agent"))
            here = os.path.join(d, "tools", "review-agent")
            os.makedirs(here)
            with mock.patch.dict(os.environ, {"CI": "true"}), mock.patch.object(runner, "HERE", here):
                self.assertEqual(runner.resolve_rules_root(None, "/pr"), os.path.abspath(d))


class GenericRulesTest(unittest.TestCase):
    """第一层检查不能带仓库私货：规则出处与多端同步检查都走配置。"""

    def test_rules_doc_follows_context_docs(self):
        self.assertEqual(checks.rules_doc({"context_docs": ["CONTRIBUTING.md"]}), "CONTRIBUTING.md")
        self.assertEqual(checks.rules_doc({"context_docs": []}), "仓库规则")
        self.assertEqual(checks.rules_doc({}), "仓库规则")

    def test_branch_rule_cites_the_repo_doc(self):
        cfg = dict(PACKAGED, context_docs=["CONTRIBUTING.md"])
        out = checks.check_branch_and_commits("WIP-something", "b", "h", cfg, REPO)
        self.assertTrue(any("CONTRIBUTING.md" in f["why"] for f in out), out)

    def test_platform_sync_off_by_default(self):
        """没配 platform_sync 的仓库不该收到「未写受影响平台」。"""
        out = checks.check_pr_metadata("feat: x", "改了点东西，已跑单测", "full", PACKAGED,
                                       ["src/a.kt", "ios/b.swift"])
        self.assertFalse([f for f in out if "受影响平台" in f["title"]], out)

    def test_platform_sync_on_when_configured(self):
        out = checks.check_pr_metadata("feat: x", "改了点东西，已跑单测", "full", CFG,
                                       ["asr/android/sdk/src/main/java/A.kt"])
        hit = [f for f in out if f["title"] == "PR 说明未写受影响平台"]
        self.assertEqual(len(hit), 1, out)
        self.assertIn("双端同名逻辑", hit[0]["why"])
        # 正文写了平台就不该再报
        ok = checks.check_pr_metadata("feat: x", "改了安卓侧，鸿蒙同名逻辑不变，已跑单测", "full", CFG,
                                      ["asr/android/sdk/src/main/java/A.kt"])
        self.assertFalse([f for f in ok if "受影响平台" in f["title"]], ok)

    def test_prompt_does_not_hardcode_this_repos_docs(self):
        text = open(os.path.join(HERE, "prompts", "review_system.md"), encoding="utf-8").read()
        self.assertNotIn("ASR_CONTRACTS", text)
        self.assertNotIn("AGENTS.md 与", text)


class ProbeTest(unittest.TestCase):
    """选型探针：网关上的型号没有先验知识，靠实测表格选，所以这几种结果都要分清。"""

    def _probe(self, handler):
        import llm_openai_compat
        with mock.patch.object(llm_openai_compat, "_post", handler), mock.patch.dict(os.environ, {"K": "x"}):
            return llm_openai_compat.probe("m", "https://gw/v1", "K")

    def test_good_model(self):
        out = self._probe(lambda b, k, p: {"usage": {"prompt_tokens": 90, "completion_tokens": 20}, "choices": [
            {"finish_reason": "stop", "message": {"content": '{"findings": [{"level": "阻断", "title": "超时设为 0"}]}'}}]})
        self.assertEqual((out["ok"], out["tools"], out["json"]), (True, "支持", True))
        self.assertEqual((out["input"], out["output"], out["finish"]), (90, 20, "stop"))
        self.assertIn("findings 1 条", out["note"])

    def test_tools_unsupported_is_reported_not_fatal(self):
        def handler(base, key, payload):
            if "tools" in payload:
                raise RuntimeError("LLM API 400: tool use is not supported")
            return {"usage": {}, "choices": [{"message": {"content": '{"findings": []}'}}]}
        out = self._probe(handler)
        self.assertEqual((out["ok"], out["tools"], out["json"]), (True, "不支持", True))

    def test_non_json_output(self):
        out = self._probe(lambda b, k, p: {"usage": {}, "choices": [{"message": {"content": "这个改动有风险"}}]})
        self.assertTrue(out["ok"])
        self.assertFalse(out["json"])
        self.assertIn("不是 JSON", out["note"])

    def test_unusable_model(self):
        def handler(base, key, payload):
            raise RuntimeError("LLM API 404: model not found")
        out = self._probe(handler)
        self.assertFalse(out["ok"])
        self.assertIn("404", out["note"])


class ModelPickTest(unittest.TestCase):
    """网关的模型 id 不写死在仓库里：先取环境变量，再回落 config，两边都空要报清楚。"""

    def setUp(self):
        import runner
        self.runner = runner
        self.cfg = {"llm": {"backend": "openai", "model_env": {"full": "REVIEW_MODEL_FULL"}, "models": {"full": ""}}}
        self.args = types.SimpleNamespace(backend=None, model=None)

    def test_env_wins(self):
        with mock.patch.dict(os.environ, {"REVIEW_MODEL_FULL": " gw-strongest "}):
            self.assertEqual(self.runner.pick_backend_and_model(self.args, self.cfg, "full"), ("openai", "gw-strongest"))

    def test_config_fallback(self):
        cfg = {"llm": {"backend": "openai", "model_env": {"full": "REVIEW_MODEL_FULL"}, "models": {"full": "in-config"}}}
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(self.runner.pick_backend_and_model(self.args, cfg, "full"), ("openai", "in-config"))

    def test_flag_wins(self):
        args = types.SimpleNamespace(backend=None, model="from-flag")
        self.assertEqual(self.runner.pick_backend_and_model(args, self.cfg, "full"), ("openai", "from-flag"))

    def test_missing_model_says_what_to_set(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(SystemExit) as caught:
                self.runner.pick_backend_and_model(self.args, self.cfg, "full")
        self.assertIn("REVIEW_MODEL_FULL", str(caught.exception))


class OpenAICompatTruncationTest(unittest.TestCase):
    def test_length_with_empty_content_reports_unknown(self):
        import llm_openai_compat

        def fake_post(base_url, key, payload):
            return {"usage": {"prompt_tokens": 1, "completion_tokens": 8000},
                    "choices": [{"finish_reason": "length", "message": {"role": "assistant", "content": ""}}]}
        with mock.patch.object(llm_openai_compat, "_post", fake_post), mock.patch.dict(os.environ, {"DEEPSEEK_API_KEY": "x"}):
            text, usage = llm_openai_compat.review("s", "u", "deepseek-reasoner", 3, 8000, REPO, lambda m: None)
        data = json.loads(text)
        self.assertEqual(data["findings"], [])
        self.assertIn("finish_reason=length", data["unknowns"][0]["missing"])



class GitlabTest(unittest.TestCase):
    def test_pr_info_and_upsert(self):
        import platform_gitlab
        reqs = []

        def fake_req(method, path, body=None):
            reqs.append((method, path, body))
            if method == "GET" and path.endswith("/merge_requests/7"):
                return {"title": "t", "description": "d", "source_branch": "fix/x", "draft": False, "project_id": 1, "source_project_id": 1,
                        "diff_refs": {"base_sha": "b", "start_sha": "s", "head_sha": "h"}, "author": {"username": "u"}}
            if method == "GET" and "/notes" in path:
                return [{"id": 5, "body": CFG["comment_marker"] + " old"}]
            return {}
        with mock.patch.object(platform_gitlab, "_req", fake_req):
            info = platform_gitlab.pr_info("group/proj", 7)
            self.assertEqual((info["head_sha"], info["fork"], info["branch"]), ("h", False, "fix/x"))
            self.assertEqual(platform_gitlab.upsert_summary("group/proj", 7, CFG["comment_marker"], "new"), "updated")
            n = platform_gitlab.post_inline("group/proj", 7, "h", [("a.kt", 3, "x")], {"a.kt"}, extra=info)
            stale = platform_gitlab.post_inline("group/proj", 7, "h2", [("a.kt", 3, "x")], {"a.kt"}, extra=info)
        self.assertEqual((n, stale), (1, 0))
        self.assertTrue(reqs[0][1].startswith("/projects/group%2Fproj/"))
        self.assertEqual(reqs[-2][0], "PUT")
        pos = reqs[-1][2]["position"]
        self.assertEqual(pos["new_line"], 3)
        # GitLab 的 text 位置要两个路径都在，只给 new_path 会 400（这条链路没在真实实例上跑过，先用单测钉住）
        self.assertEqual((pos["old_path"], pos["new_path"]), ("a.kt", "a.kt"))
        self.assertEqual(pos["position_type"], "text")
        self.assertNotIn("old_line", pos)

    def test_inline_without_diff_refs_is_skipped(self):
        import platform_gitlab
        with mock.patch.object(platform_gitlab, "_req", lambda *a, **k: {}):
            self.assertEqual(platform_gitlab.post_inline("p", 1, "h", [("a", 1, "x")], {"a"}, extra={}), 0)


class MetricsTest(unittest.TestCase):
    def test_parse_and_report(self):
        import metrics
        text = """### 2026-12-01 PR #1（全量）
| 条目 | 处置 | 依据 |
| --- | --- | --- |
| a（阻断） | 修 | x |
| b | 不采纳 | y |
| c | 部分采纳：z | w |
### 2026-12-02 PR #2（轻量）
| 条目 | 处置 | 依据 |
| --- | --- | --- |
| d | 修：q | x |
| e | 随上一条修复 | x |
| f | 不采纳，但补一句解释 | x |
"""
        rounds = metrics.parse(text)
        self.assertEqual([r["total"] for r in rounds], [3, 3])
        self.assertEqual((rounds[0]["rejected"], rounds[0]["partial"], rounds[0]["blocking"], rounds[0]["blocking_rejected"]), (1, 1, 1, 0))
        self.assertEqual((rounds[1]["fixed"], rounds[1]["derived"], rounds[1]["rejected"]), (1, 1, 1))
        out = metrics.report(rounds)
        self.assertIn("| **累计** | | 6 | 2 | 1 | 1 | 0 | 2（33%） | 1 / 0 |", out)


class PromptContextTest(unittest.TestCase):
    def test_repo_facts_included(self):  # 规则从 rules_root 取，默认就是被审仓库
        import runner
        meta = {"title": "t", "branch": "b", "base": "0" * 40, "head": "1" * 40, "body": ""}
        # rules_root 给本仓库根：读到的是 .review-agent/repo_facts.md
        user = runner.build_user_prompt(meta, {"docs/a.md": "light"}, "light", [], [], "diff", CFG, REPO,
                                        rules_root=RULES_ROOT)
        self.assertIn("已裁定事项", user)
        self.assertIn("本次为【轻量】审查", user)

    def test_rules_come_from_rules_root_not_the_reviewed_tree(self):
        """CI 里规则要从基线副本取：被审分支里放一份不同的规则不应生效。"""
        import runner
        with tempfile.TemporaryDirectory() as d:
            for root, facts in ((os.path.join(d, "base"), "基线口径"), (os.path.join(d, "pr"), "PR 自己塞的口径")):
                os.makedirs(os.path.join(root, ".review-agent"))
                with open(os.path.join(root, ".review-agent", "repo_facts.md"), "w", encoding="utf-8") as f:
                    f.write(facts)
            meta = {"title": "t", "branch": "b", "base": "0" * 40, "head": "1" * 40, "body": ""}
            cfg = dict(PACKAGED, context_docs=[])
            user = runner.build_user_prompt(meta, {}, "light", [], [], "d", cfg, os.path.join(d, "pr"),
                                            rules_root=os.path.join(d, "base"))
        self.assertIn("基线口径", user)
        self.assertNotIn("PR 自己塞的口径", user)

    def test_packaged_defaults_have_no_repo_specifics(self):
        """打包的默认配置要对任何仓库成立：不带按路径分级、对端映射和白名单。"""
        self.assertEqual(PACKAGED["counterparts"], [])
        self.assertEqual(PACKAGED["forbidden_allowlist"], [])
        self.assertEqual(PACKAGED["context_docs"], ["AGENTS.md"])
        for tier in PACKAGED["tiers"]:
            for g in tier["globs"]:
                self.assertNotIn("/", g, "打包默认的分级只按后缀，不按路径：%s" % g)

    def test_repo_overlay_wins(self):
        import runner
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, ".review-agent"))
            with open(os.path.join(d, ".review-agent", "config.json"), "w", encoding="utf-8") as f:
                json.dump({"_note": "忽略下划线开头的键", "context_docs": ["X.md"], "default_tier": "full"}, f)
            cfg = runner.load_cfg(None, d)
        self.assertEqual(cfg["context_docs"], ["X.md"])
        self.assertEqual(cfg["default_tier"], "full")
        self.assertNotIn("_note", cfg)
        self.assertEqual(cfg["secret_patterns"], PACKAGED["secret_patterns"])  # 没覆盖的仍是打包默认

    def test_llm_endpoint_prefers_the_env_base_url(self):
        """CI 下发的 AI_API_BASE 要覆盖仓库里的 base_url；没有这个变量时仍用仓库值。"""
        import runner
        llm = {"base_url": "https://in-repo.example/v1", "base_url_env": "AI_API_BASE",
               "api_key_env": "AI_API_KEY"}
        with mock.patch.dict(os.environ, {"AI_API_BASE": "https://from-ci.example/v1"}):
            self.assertEqual(("https://from-ci.example/v1", "AI_API_KEY"), runner.llm_endpoint(llm))
        with mock.patch.dict(os.environ, {"AI_API_BASE": ""}):
            self.assertEqual(("https://in-repo.example/v1", "AI_API_KEY"), runner.llm_endpoint(llm))
        env = dict(os.environ)
        env.pop("AI_API_BASE", None)
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(("https://in-repo.example/v1", "AI_API_KEY"), runner.llm_endpoint(llm))
        # 没配 base_url_env 的后端（alternatives 里的那些）不受环境变量影响
        with mock.patch.dict(os.environ, {"AI_API_BASE": "https://from-ci.example/v1"}):
            self.assertEqual(("https://api.deepseek.com", "DEEPSEEK_API_KEY"),
                             runner.llm_endpoint({"base_url": "https://api.deepseek.com",
                                                  "api_key_env": "DEEPSEEK_API_KEY"}))

    def test_packaged_llm_reads_the_service_account_vars(self):
        """打包默认必须读服务账号下发的两个变量名（12-08 起不再用个人 Key 的变量名）。"""
        self.assertEqual("AI_API_KEY", PACKAGED["llm"]["api_key_env"])
        self.assertEqual("AI_API_BASE", PACKAGED["llm"]["base_url_env"])

    def test_gitlab_ci_template_uses_literal_stage(self):
        """GitLab 不展开 stage 字段里的变量，模板必须写死字面量，并默认 allow_failure: true 不拦合并。"""
        with open(os.path.join(HERE, "ci", "review.gitlab-ci.yml"), encoding="utf-8") as f:
            active = "\n".join(line for line in f if not line.lstrip().startswith("#"))
        self.assertIn("\n  stage: test\n", active)
        self.assertNotIn("REVIEW_AGENT_STAGE", active)
        self.assertIn("\n  tags: [cn, verify]\n", active)
        self.assertIn("\n  allow_failure: true\n", active)

    def test_platform_of(self):
        import runner
        ns = type("A", (), {"gitlab_project": "g/p", "mr": 3, "github_repo": None, "pr": None})()
        self.assertEqual(runner.platform_of(ns)[0].__name__, "platform_gitlab")
        ns = type("A", (), {"gitlab_project": None, "mr": None, "github_repo": "o/r", "pr": 9})()
        self.assertEqual(runner.platform_of(ns)[0].__name__, "platform_github")
        ns = type("A", (), {"gitlab_project": None, "mr": None, "github_repo": None, "pr": None})()
        self.assertEqual(runner.platform_of(ns), (None, None, None))

    def test_draft_mr_reviewed_by_default_and_skippable_by_flag(self):
        """默认不跳过草稿 MR（Flow 新建的 MR 默认草稿），仅 --skip-draft 或 REVIEW_SKIP_DRAFT=1 时跳过。"""
        import runner
        draft_info = {"draft": True}
        ready_info = {"draft": False}
        default_args = type("A", (), {"skip_draft": False})()
        skip_args = type("A", (), {"skip_draft": True})()
        env = dict(os.environ)
        env.pop("REVIEW_SKIP_DRAFT", None)
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertFalse(runner.should_skip_draft(default_args, draft_info))
            self.assertTrue(runner.should_skip_draft(skip_args, draft_info))
            self.assertFalse(runner.should_skip_draft(skip_args, ready_info))
        with mock.patch.dict(os.environ, {"REVIEW_SKIP_DRAFT": "1"}):
            self.assertTrue(runner.should_skip_draft(default_args, draft_info))
            self.assertFalse(runner.should_skip_draft(default_args, ready_info))
        with mock.patch.dict(os.environ, {"REVIEW_SKIP_DRAFT": "0"}):
            self.assertFalse(runner.should_skip_draft(default_args, draft_info))


if __name__ == "__main__":
    unittest.main()
