#!/usr/bin/env python3
"""Build the pinned OHOS runtime used by the ASR SDK (including bounded worker spin)."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import zipfile


REPO = Path(__file__).resolve().parents[2]
ORT_VERSION = "1.24.3"
ORT_COMMIT = "3a728b75062256951b6e19ce718907cf1a1d4cf0"  # v1.24.3
ORT_ARCHIVE_URL = f"https://github.com/microsoft/onnxruntime/archive/{ORT_COMMIT}.tar.gz"
PATCH = REPO / "third_party/patches/onnxruntime-amphion/0001-ohos-bounded-worker-spin.patch"
FLAGS = REPO / "asr/tools/harmony_onnxruntime_flags.cmake"
# Optional prefix for GitHub downloads (for example a regional mirror). Every
# file is still checked against the pinned commit or cmake/deps.txt checksum.
GITHUB_MIRROR = os.environ.get("AMPHION_GITHUB_MIRROR", "")
# Dependencies a CPU + XNNPACK arm64 build fetches; each is verified against
# cmake/deps.txt before ORT's own FetchContent verifies it again.
DEPS = ["abseil_cpp", "date", "dlpack", "eigen", "flatbuffers", "fp16", "fxdiv", "googlexnnpack",
        "json", "microsoft_gsl", "mp11", "onnx", "protobuf", "psimd", "pthreadpool",
        "pytorch_cpuinfo", "re2", "safeint", "kleidiai", "googletest", "cxxopts"]
# Public C/C++ API headers the sherpa-onnx C API compiles against.
HEADERS = "include/onnxruntime/core/session"


def run(*args, cwd=None, capture=False):
    return subprocess.run(
        [str(arg) for arg in args], cwd=cwd, check=True,
        env={**os.environ, "GIT_LFS_SKIP_SMUDGE": "1"},
        stdout=subprocess.PIPE if capture else None,
    ).stdout


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def sha1(path):
    return hashlib.sha1(Path(path).read_bytes()).hexdigest()


def fetch(url, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    if not dest.exists():
        partial = dest.with_name(dest.name + ".part")
        run("curl", "--fail", "--location", "--retry", "3", "-sS", "--output", partial, GITHUB_MIRROR + url)
        partial.rename(dest)


def source_diff(source):
    return run("git", "diff", "--binary", "HEAD", cwd=source, capture=True)


def prepare_source(root):
    """Unpack the pinned release archive into a local Git baseline.

    The archive's embedded commit id must match ORT_COMMIT; the local baseline
    commit only exists so the applied patch can be compared byte for byte.
    """
    archive = root / "dl" / f"onnxruntime-{ORT_COMMIT}.tar.gz"
    fetch(ORT_ARCHIVE_URL, archive)
    unpacked = subprocess.Popen(["gzip", "-dc", str(archive)], stdout=subprocess.PIPE)
    embedded = subprocess.run(["git", "get-tar-commit-id"], stdin=unpacked.stdout, check=True,
                              stdout=subprocess.PIPE).stdout.decode().strip()
    unpacked.stdout.close()
    unpacked.wait()
    if embedded != ORT_COMMIT:
        raise RuntimeError(f"ORT archive commit {embedded} differs from {ORT_COMMIT}: {archive}")
    source = root / "source"
    if not (source / ".git").exists():
        source.mkdir(parents=True, exist_ok=True)
        run("tar", "-xzf", archive, "-C", source, "--strip-components", "1")
        run("git", "init", "-q", cwd=source)
        run("git", "add", "-A", cwd=source)
        run("git", "-c", "user.name=amphion-build", "-c", "user.email=build@amphion.local",
            "commit", "-q", "-m", f"onnxruntime v{ORT_VERSION} ({ORT_COMMIT})", cwd=source)
    if (source / "VERSION_NUMBER").read_text().strip() != ORT_VERSION:
        raise RuntimeError(f"Unexpected ORT version in {source}")
    return source, archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="stripped libonnxruntime.so to write")
    parser.add_argument("--include-output", type=Path,
                        help="directory to receive the public C/C++ API headers")
    parser.add_argument("--jobs", default="4")
    args = parser.parse_args()
    sdk_value = os.environ.get("OHOS_SDK_NATIVE_DIR")
    if not sdk_value:
        parser.error("Source asr/tools/harmony_env.sh or run asr/tools/04_build_harmony_so.sh first")
    sdk = Path(sdk_value).resolve()
    patch_hash = sha256(PATCH)
    root = Path(os.environ.get("AMPHION_ORT_OHOS_ROOT", str(
        REPO / "third_party/.derived" / f"onnxruntime-ohos-{ORT_VERSION}-{patch_hash[:12]}"))).resolve()
    build = Path(os.environ.get("AMPHION_ORT_OHOS_BUILD_DIR", str(root / "build"))).resolve()
    source, ort_archive = prepare_source(root)
    if not source_diff(source):
        run("git", "apply", PATCH, cwd=source)
    if source_diff(source) != PATCH.read_bytes():
        raise RuntimeError(f"ORT source differs from the approved patch; preserve and inspect {source}")
    run(sys.executable, REPO / "asr/tools/verify_harmony_ort_completion.py", "--source", source)

    deps = {line.split(";")[0]: line.split(";") for line in (source / "cmake/deps.txt").read_text().splitlines()
            if line and not line.startswith("#")}
    mirror = root / "deps-mirror"
    for name in DEPS:
        _, url, digest = deps[name]
        local = mirror / url.removeprefix("https://")
        fetch(url, local)
        if sha1(local) != digest:
            raise RuntimeError(f"{name} checksum differs from pinned ORT dependency: {local}")

    host = (platform.system(), platform.machine().lower())
    protoc_key = {
        ("Darwin", "arm64"): "protoc_mac_universal",
        ("Darwin", "x86_64"): "protoc_mac_universal",
        ("Linux", "x86_64"): "protoc_linux_x64",
        ("Linux", "aarch64"): "protoc_linux_aarch64",
    }.get(host)
    if protoc_key is None:
        raise RuntimeError(f"Unsupported build host: {host}")
    _, protoc_url, protoc_sha1 = deps[protoc_key]
    archive = root / "dl" / protoc_url.rsplit("/", 1)[1]
    fetch(protoc_url, archive)
    if sha1(archive) != protoc_sha1:
        raise RuntimeError(f"Host protoc checksum differs from pinned ORT dependency: {archive}")
    protoc_root = root / "host-protoc"
    protoc = protoc_root / "bin/protoc"
    with zipfile.ZipFile(archive) as package:
        # Re-extracting an unchanged protoc updates its mtime and regenerates
        # every protobuf source, defeating incremental native builds.
        if not protoc.exists() or protoc.read_bytes() != package.read("bin/protoc"):
            package.extractall(protoc_root)
    protoc.chmod(0o755)

    # The publisher builds this release as Linux with the standalone OHOS
    # sysroot. Keep the installed toolchain untouched and use a local wrapper.
    wrapper = root / "ohos-linux-wrapper.cmake"
    wrapper.write_text(
        f'include("{sdk}/build/cmake/ohos.toolchain.cmake")\n'
        "set(CMAKE_SYSTEM_NAME Linux)\nset(CMAKE_SYSTEM_PROCESSOR aarch64)\n"
        "unset(CMAKE_C_COMPILER_EXTERNAL_TOOLCHAIN)\n"
        "unset(CMAKE_CXX_COMPILER_EXTERNAL_TOOLCHAIN)\n"
        "unset(CMAKE_ASM_COMPILER_EXTERNAL_TOOLCHAIN)\n")
    cmake = sdk / "build-tools/cmake/bin/cmake"
    run(cmake, "-S", source / "cmake", "-B", build, "-C", FLAGS,
        f"-DCMAKE_TOOLCHAIN_FILE={wrapper}", "-DCMAKE_BUILD_TYPE=Release", "-DOHOS_ARCH=arm64-v8a",
        "-DCMAKE_TLS_VERIFY=ON", "-DFETCHCONTENT_QUIET=OFF",
        f"-Donnxruntime_CMAKE_DEPS_MIRROR_DIR={mirror}",
        f"-DPython_EXECUTABLE={sys.executable}", f"-DPYTHON_EXECUTABLE={sys.executable}",
        f"-DONNX_CUSTOM_PROTOC_EXECUTABLE={protoc}",
        "-Dprotobuf_BUILD_PROTOC_BINARIES=OFF", "-DFLATBUFFERS_BUILD_FLATC=OFF",
        cwd=source)  # ORT derives its embedded Git identity from the working directory.
    run(cmake, "--build", build, "--target", "onnxruntime", "--parallel", args.jobs)
    if source_diff(source) != PATCH.read_bytes():
        raise RuntimeError("ORT source changed during the build")
    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    # Hvigor also uses full strip. Normalize before packaging so the existing
    # exact local-library/HAP identity check remains meaningful and unchanged.
    run(sdk / "llvm/bin/llvm-strip", "--strip-all", "-o", output, build / "libonnxruntime.so")
    if args.include_output:
        include = args.include_output.resolve()
        include.mkdir(parents=True, exist_ok=True)
        for header in sorted((source / HEADERS).glob("*.h")):
            shutil.copy2(header, include / header.name)
    provenance = {
        "runtimeVersion": ORT_VERSION, "sourceCommit": ORT_COMMIT,
        "sourceArchiveSha256": sha256(ort_archive),
        "patchSha256": patch_hash, "flagsSha256": sha256(FLAGS),
        "eigen": deps["eigen"][1], "eigenSha1": deps["eigen"][2],
        "protocArchiveSha256": sha256(archive), "librarySha256": sha256(output),
        "compiler": run(sdk / "llvm/bin/clang++", "--version", capture=True).decode().strip(),
        "workerSpinLog2": 14,
        "parallelCompletionWait": "mutex-predicate-notification",
        "compiledExecutionProviders": ["CPU", "XNNPACK"],
    }
    output.with_suffix(".provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps(provenance, indent=2))


if __name__ == "__main__":
    main()
