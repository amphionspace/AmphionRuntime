#!/usr/bin/env python3
"""测试专用信任公钥的护栏与鸿蒙测试构建开关。

测试环境的签发 Worker（如国内 cn-test-formal-v1）用的签名密钥不在正式 SDK 信任集里，
设备会拒绝测试环境签出的授权。为在设备上验证离线额度证书等流程，需要「测试专用构建」：
在正式信任集之后追加测试公钥。正式信任集与正式交付物里不允许出现任何测试公钥。

  check-sources            检查四处源码信任集（安卓 ASR/TTS gradle.properties、鸿蒙 ASR/TTS License.ets）
                           不含测试公钥；正式交付前运行，发现即退出码 1。
  check-artifact PATH...   扫描 AAR/APK/HAR/HAP/ZIP（含嵌套压缩包）里是否带测试公钥；带则退出码 1。
  harmony-apply --key ID   在当前检出里把测试公钥追加到两处鸿蒙 License.ets，只用于测试专用构建，不要提交。
  harmony-revert           把两处 License.ets 还原为 HEAD 版本。

安卓不用本脚本：构建时加 -PAMPHION_LICENSE_TEST_TRUST=cn-test-formal-v1（见 asr/tts 的 build.gradle.kts）。
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import re
import subprocess
import sys
import zipfile
from pathlib import Path
from typing import Dict, Iterable, List

REGISTRY = Path(__file__).with_name("test_trust_keys.json")

ANDROID_SOURCES = {
    "androidAsr": "asr/android/gradle.properties",
    "androidTts": "tts/android/gradle.properties",
}
HARMONY_SOURCES = {
    "harmonyAsr": "asr/harmony/sdk/src/main/ets/com/amphion/asr/License.ets",
    "harmonyTts": "tts/harmony/sdk/src/main/ets/License.ets",
}
_PROPERTIES_RE = re.compile(r"^AMPHION_LICENSE_PUBLIC_KEY=([^\s]*)$", re.MULTILINE)
_ETS_RE = re.compile(
    r"^(const LICENSE_PUBLIC_KEY_B64(?:\s*:\s*string)?\s*=\s*')([^']*)(';)$", re.MULTILINE
)
_ARCHIVE_SUFFIXES = (".aar", ".apk", ".har", ".hap", ".hsp", ".zip", ".jar", ".app")


class TrustGuardError(Exception):
    pass


def load_registry(path: Path = REGISTRY) -> Dict[str, str]:
    """返回 {id: spkiB64}，并校验登记的指纹与公钥一致。"""
    data = json.loads(path.read_text(encoding="utf-8"))
    keys: Dict[str, str] = {}
    for entry in data["keys"]:
        spki = entry["spkiB64"].strip()
        digest = hashlib.sha256(base64.b64decode(spki, validate=True)).hexdigest()
        if digest != entry["spkiSha256"]:
            raise TrustGuardError(f"测试公钥登记指纹不符：{entry['id']}")
        keys[entry["id"]] = spki
    return keys


def split_trust(value: str) -> List[str]:
    return [item.strip() for item in value.split(",") if item.strip()]


def test_keys_in(trust_values: Iterable[str], registry: Dict[str, str]) -> List[str]:
    reverse = {spki: key_id for key_id, spki in registry.items()}
    return sorted({reverse[v] for v in trust_values if v in reverse})


def source_trust_sets(repo: Path) -> Dict[str, List[str]]:
    result: Dict[str, List[str]] = {}
    for label, rel in {**ANDROID_SOURCES, **HARMONY_SOURCES}.items():
        text = (repo / rel).read_text(encoding="utf-8")
        regex = _PROPERTIES_RE if rel.endswith(".properties") else _ETS_RE
        match = regex.search(text)
        if match is None:
            raise TrustGuardError(f"找不到信任集：{label}")
        result[label] = split_trust(match.group(1) if regex is _PROPERTIES_RE else match.group(2))
    return result


def check_sources(repo: Path, registry: Dict[str, str]) -> List[str]:
    problems = []
    for label, values in source_trust_sets(repo).items():
        found = test_keys_in(values, registry)
        if found:
            problems.append(f"{label} 信任集含测试公钥 {','.join(found)}")
    return problems


def _scan_bytes(name: str, data: bytes, needles: Dict[str, bytes], hits: List[str], depth: int = 0) -> None:
    for key_id, needle in needles.items():
        if needle in data:
            hits.append(f"{name}: {key_id}")
    if depth < 4 and data[:2] == b"PK":
        try:
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                for info in archive.infolist():
                    if not info.is_dir():
                        _scan_bytes(f"{name}!{info.filename}", archive.read(info), needles, hits, depth + 1)
        except zipfile.BadZipFile:
            pass


def check_artifact(paths: Iterable[Path], registry: Dict[str, str]) -> List[str]:
    # 安卓 BuildConfig / 鸿蒙 abc 里公钥以字面量保存，按 base64 原文和 UTF-16LE 两种编码查。
    needles: Dict[str, bytes] = {}
    for key_id, spki in registry.items():
        needles[key_id] = spki.encode("ascii")
        needles[key_id + "(utf16)"] = spki.encode("utf-16-le")
    hits: List[str] = []
    for path in paths:
        _scan_bytes(str(path), path.read_bytes(), needles, hits)
    return hits


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


def harmony_apply(repo: Path, key_ids: List[str], registry: Dict[str, str]) -> None:
    branch = _git(repo, "rev-parse", "--abbrev-ref", "HEAD").strip()
    if branch == "main" or branch.startswith("release/"):
        raise TrustGuardError(f"拒绝在 {branch} 上改信任集；请在临时 worktree 里做测试专用构建")
    unknown = [k for k in key_ids if k not in registry]
    if unknown:
        raise TrustGuardError("未登记的测试公钥：" + ",".join(unknown))
    for label, rel in HARMONY_SOURCES.items():
        path = repo / rel
        text = path.read_text(encoding="utf-8")
        match = _ETS_RE.search(text)
        if match is None:
            raise TrustGuardError(f"找不到信任集：{label}")
        values = split_trust(match.group(2))
        if not values:
            raise TrustGuardError(f"{label} 正式信任集为空，测试构建也必须在正式公钥之后追加")
        values += [registry[k] for k in key_ids if registry[k] not in values]
        new_text = text[: match.start(2)] + ",".join(values) + text[match.end(2):]
        path.write_text(new_text, encoding="utf-8")
        print(f"[test-trust] {label} 已追加 {','.join(key_ids)}（测试专用构建，勿提交）")


def harmony_revert(repo: Path) -> None:
    _git(repo, "checkout", "HEAD", "--", *HARMONY_SOURCES.values())
    print("[test-trust] 鸿蒙 License.ets 已还原为 HEAD")


def main(argv: List[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("check-sources")
    artifact = sub.add_parser("check-artifact")
    artifact.add_argument("paths", nargs="+", type=Path)
    apply = sub.add_parser("harmony-apply")
    apply.add_argument("--key", action="append", required=True, dest="keys")
    sub.add_parser("harmony-revert")
    args = parser.parse_args(argv)

    try:
        registry = load_registry()
        if args.command == "check-sources":
            problems = check_sources(args.repo, registry)
        elif args.command == "check-artifact":
            problems = check_artifact(args.paths, registry)
        elif args.command == "harmony-apply":
            harmony_apply(args.repo, args.keys, registry)
            return 0
        else:
            harmony_revert(args.repo)
            return 0
    except TrustGuardError as error:
        print(f"[test-trust] 错误：{error}", file=sys.stderr)
        return 2
    if problems:
        for problem in problems:
            print(f"[test-trust] 不得进入正式交付：{problem}", file=sys.stderr)
        return 1
    print("[test-trust] 未发现测试公钥")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
