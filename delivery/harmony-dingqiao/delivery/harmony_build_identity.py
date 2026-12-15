#!/usr/bin/env python3
"""Write and verify the source/artifact identity for a Harmony demo build."""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
import tarfile
import zipfile
from datetime import datetime, timezone
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[2]
sys.path.insert(0, str(REPO_ROOT))

HAP = SCRIPT_DIR.parent / (
    "samples/dingqiao-demo/entry/build/default/outputs/default/"
    "amphion_asr_demo-default-signed.hap"
)
ARTIFACT_DIRS = {
    "amphion_asr.har": REPO_ROOT / "asr/harmony/sdk/build/default/outputs/default",
    "amphion_police.har": REPO_ROOT / "asr/harmony/sdk-police/build/default/outputs/default",
    "amphion_dingqiao.har": REPO_ROOT / "asr/harmony/sdk-dingqiao/build/default/outputs/default",
    "sherpa_onnx.har": REPO_ROOT / (
        "third_party/.derived/sherpa-onnx/harmony-os/SherpaOnnxHar/sherpa_onnx/"
        "build/default/outputs/default"
    ),
}
MODEL_MANIFEST = REPO_ROOT / (
    "asr/harmony/sdk/src/main/resources/rawfile/amphion-models/manifest.json"
)
NATIVE_LIBRARIES = {
    "libamphion_audio_processing.so": REPO_ROOT
    / "asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libamphion_audio_processing.so",
    "libsherpa-onnx-c-api.so": REPO_ROOT
    / "asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libsherpa-onnx-c-api.so",
    "libonnxruntime.so": REPO_ROOT
    / "asr/harmony/sdk/src/main/cpp/libs/arm64-v8a/libonnxruntime.so",
}
OPTIONAL_HAP_MODELS = {
    "speaker_complementary_embedding":
        "resources/rawfile/amphion-dingqiao/campplus.onnx",
    "target_speaker_separator":
        "resources/rawfile/amphion-dingqiao/convtasnet_16k.onnx",
    "speaker_turn_segmentation":
        "resources/rawfile/amphion-dingqiao/pyannote-segmentation-3.0.onnx",
    "sortformer_pre_encode":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/pre_encode.onnx",
    "sortformer_encoder_layers_int8":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/encoder_layers.int8.onnx",
    "sortformer_speaker_head":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/speaker_head.onnx",
    "sortformer_spkcache_update":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/spkcache_update.onnx",
    "sortformer_learnable_sil_emb":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/learnable_sil_emb.npy",
    "sortformer_mel_window":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/mel_window_hann400_periodic_false.npy",
    "sortformer_mel_filterbank":
        "resources/rawfile/amphion-dingqiao/sortformer-66M-4spk/mel_filterbank_128x257_slaney.npy",
}
TRACKED_BUILD_INPUTS = (
    "asr/harmony",
    "asr/native/audio-processing",
    "asr/tools/03_build_agc_native.sh",
    "asr/tools/04_build_harmony_so.sh",
    "asr/tools/build_harmony_onnxruntime.py",
    "asr/tools/harmony_onnxruntime_flags.cmake",
    "asr/tools/05_package_har_libs.sh",
    "asr/tools/apply_sherpa_patches.sh",
    "asr/tools/prepare_sherpa_source.sh",
    "shared/models/asr",
    "delivery/harmony-dingqiao/samples",
    "delivery/harmony-dingqiao/AppScope",
    "delivery/harmony-dingqiao/build-profile.json5",
    "delivery/harmony-dingqiao/hvigor",
    "delivery/harmony-dingqiao/hvigorfile.ts",
    "delivery/harmony-dingqiao/oh-package.json5",
    "third_party/patches/sherpa-amphion",
    "third_party/patches/onnxruntime-amphion",
)


class IdentityFailure(RuntimeError):
    pass


def run(command: list[str], *, cwd: Path = REPO_ROOT) -> bytes:
    return subprocess.run(command, cwd=cwd, check=True, stdout=subprocess.PIPE).stdout


def sha256_file(path: Path) -> str:
    if not path.is_file():
        raise IdentityFailure(f"missing build identity input: {path}")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def sole_har(directory: Path) -> Path:
    candidates = sorted(path for path in directory.glob("*.har") if path.is_file())
    if len(candidates) != 1:
        raise IdentityFailure(f"expected one HAR in {directory}, found {len(candidates)}")
    return candidates[0]


def artifact_dirs(zh_en_only: bool = False) -> dict[str, Path]:
    # ZH_EN narrows model payload, not the public police-enhancement module. The self-contained
    # customer HAR always consumes all four component HARs, so every one must be source-bound.
    del zh_en_only
    return dict(ARTIFACT_DIRS)


def add_path(digest: "hashlib._Hash", relative: str, path: Path) -> None:
    digest.update(relative.encode("utf-8"))
    digest.update(b"\0")
    digest.update(path.read_bytes())
    digest.update(b"\0")


def sherpa_source_fingerprint(submodule: Path, base_ref: str = "v1.13.1") -> str:
    """Hash the applied patch result independently of local git-am commit identities."""
    digest = hashlib.sha256()
    digest.update(run(["git", "rev-parse", f"{base_ref}^{{commit}}"], cwd=submodule).strip())
    digest.update(b"\0")
    digest.update(run(["git", "diff", "--binary", base_ref, "--"], cwd=submodule))
    untracked = run(
        ["git", "ls-files", "--others", "--exclude-standard", "-z"], cwd=submodule
    )
    for encoded in sorted(item for item in untracked.split(b"\0") if item):
        relative = encoded.decode("utf-8")
        if relative == ".amphion-patches-applied" or relative.startswith("build-"):
            continue
        path = submodule / relative
        if path.is_file():
            add_path(digest, relative, path)
    return digest.hexdigest()


def source_fingerprint() -> str:
    digest = hashlib.sha256()
    inputs = run(["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", *TRACKED_BUILD_INPUTS])
    paths = {item.decode("utf-8") for item in inputs.split(b"\0") if item}
    # The Sortformer runtime assets are ignored by Git but are the role-separation
    # payload; bind the bytes the manifest names so a swapped model changes identity.
    for name in sortformer_asset_names():
        path = SORTFORMER_SHARED_DIR / name
        if (REPO_ROOT / path).is_file():
            paths.add(str(path))
    for relative in sorted(paths):
        path = REPO_ROOT / relative
        if path.is_file():
            add_path(digest, relative, path)

    submodule = REPO_ROOT / "third_party/.derived/sherpa-onnx"
    digest.update(sherpa_source_fingerprint(submodule).encode("ascii"))
    digest.update(b"\0")
    return digest.hexdigest()


SORTFORMER_MANIFEST = REPO_ROOT / "delivery/harmony-dingqiao/delivery/sortformer_diarization_v2.json"
SORTFORMER_SHARED_DIR = Path("shared/models/asr/dingqiao/sortformer-66M-4spk-onnx")


def sortformer_asset_names() -> list[str]:
    try:
        manifest = json.loads(SORTFORMER_MANIFEST.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []
    return [str(entry["file"]) for entry in manifest.get("files", []) if "file" in entry]


def optional_hap_models(dingqiao_har: Path | None = None) -> dict[str, dict[str, object]]:
    models: dict[str, dict[str, object]] = {}
    del dingqiao_har  # every optional model is read from the HAP itself
    with zipfile.ZipFile(HAP) as archive:
        names = set(archive.namelist())
        for logical_name, member in OPTIONAL_HAP_MODELS.items():
            if member not in names:
                continue
            digest = hashlib.sha256()
            size = 0
            with archive.open(member) as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(chunk)
                    size += len(chunk)
            models[logical_name] = {
                "hap_path": member,
                "sha256": digest.hexdigest(),
                "size_bytes": size,
            }
    return models


def current_identity(
    zh_en_only: bool = False, build_mode: str = "debug"
) -> dict[str, object]:
    artifacts: dict[str, dict[str, object]] = {
        "amphion_asr_demo.hap": {
            "path": str(HAP.relative_to(REPO_ROOT)),
            "sha256": sha256_file(HAP),
            "size_bytes": HAP.stat().st_size,
        }
    }
    dingqiao_har = None
    for logical_name, directory in artifact_dirs(zh_en_only).items():
        path = sole_har(directory)
        if logical_name == "amphion_dingqiao.har":
            dingqiao_har = path
        artifacts[logical_name] = {
            "path": str(path.relative_to(REPO_ROOT)),
            "sha256": sha256_file(path),
            "size_bytes": path.stat().st_size,
        }
    return {
        "schema_version": 3,
        "source_fingerprint_algorithm": "build-inputs+sortformer-assets+isolated-sherpa-v1.13.1-diff-v4",
        "zh_en_only": zh_en_only,
        "build_mode": build_mode,
        "git_commit": run(["git", "rev-parse", "HEAD"]).decode().strip(),
        "source_fingerprint_sha256": source_fingerprint(),
        "model_manifest_sha256": sha256_file(MODEL_MANIFEST),
        "native_sha256": {
            name: sha256_file(path) for name, path in sorted(NATIVE_LIBRARIES.items())
        },
        "optional_models": optional_hap_models(dingqiao_har),
        "artifacts": artifacts,
    }


def write_identity(
    output: Path, zh_en_only: bool = False, build_mode: str = "debug"
) -> None:
    identity = current_identity(zh_en_only, build_mode)
    identity["created_at"] = datetime.now(timezone.utc).isoformat()
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_name(f".{output.name}.tmp")
    temporary.write_text(json.dumps(identity, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    temporary.replace(output)
    print(f"[OK] wrote Harmony build identity: {output}")


def verify_identity(identity_path: Path, expected_build_mode: str = "debug") -> None:
    try:
        recorded = json.loads(identity_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise IdentityFailure(f"cannot read Harmony build identity: {error}") from error
    recorded.pop("created_at", None)
    if recorded.get("build_mode") != expected_build_mode:
        raise IdentityFailure(
            "Harmony HAR/HAP build mode mismatch: "
            f"expected {expected_build_mode}, recorded {recorded.get('build_mode', 'missing')}"
        )
    current = current_identity(
        bool(recorded.get("zh_en_only", False)), expected_build_mode
    )
    if recorded != current:
        raise IdentityFailure(
            "Harmony HAR/HAP build identity is stale; rerun build_install_smoke.sh before packaging"
        )
    print("[OK] Harmony HAR/HAP build identity matches current source and artifacts")


def main() -> int:
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--write", type=Path)
    group.add_argument("--verify", type=Path)
    parser.add_argument("--zh-en-only", action="store_true")
    parser.add_argument("--build-mode", choices=("debug", "diagnostics"), default="debug")
    args = parser.parse_args()
    try:
        if args.write is not None:
            write_identity(args.write, args.zh_en_only, args.build_mode)
        else:
            verify_identity(args.verify, args.build_mode)
        return 0
    except (IdentityFailure, subprocess.SubprocessError) as error:
        print(f"[ERROR] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
