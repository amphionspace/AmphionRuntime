#!/usr/bin/env bash
# 阶段 H.1：交叉编译 sherpa-onnx 的 HarmonyOS / OHOS native .so
#
# 用法（在 amphion-runtime 仓库根目录执行）：
#   bash asr/tools/04_build_harmony_so.sh
#
# 输出位于 third_party/.derived/ 的隔离 sherpa checkout。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SHERPA_ROOT="$(bash "$SCRIPT_DIR/prepare_sherpa_source.sh")"
export AMPHION_SHERPA_ROOT="$SHERPA_ROOT"

if [[ ! -f "$SHERPA_ROOT/CMakeLists.txt" ]]; then
  echo "[ERROR] 找不到隔离的 sherpa-onnx 源码目录：$SHERPA_ROOT"
  echo "        请先运行：bash asr/tools/prepare_sherpa_source.sh"
  exit 1
fi

source "$SCRIPT_DIR/harmony_env.sh"

_resolve_ohos_native() {
  local d
  for d in \
    "${OHOS_SDK_NATIVE_DIR:-}" \
    "${DEVECO_SDK_HOME:-}/default/openharmony/native" \
    "$HOME/Library/Huawei/Sdk/default/openharmony/native" \
    "$HOME/Library/OpenHarmony/Sdk/default/openharmony/native" \
    ; do
    [[ -n "$d" && -f "$d/build/cmake/ohos.toolchain.cmake" ]] && echo "$d" && return 0
  done
  return 1
}

if ! OHOS_SDK_NATIVE_DIR="$(_resolve_ohos_native)"; then
  echo "[ERROR] 找不到 OHOS native SDK（需含 build/cmake/ohos.toolchain.cmake）"
  echo "        请参考 asr/tools/HARMONY_TOOLCHAIN.md 设置 OHOS_SDK_NATIVE_DIR"
  exit 1
fi
export OHOS_SDK_NATIVE_DIR

echo "[INFO] Using OHOS native SDK: $OHOS_SDK_NATIVE_DIR"

export PATH="$OHOS_SDK_NATIVE_DIR/build-tools/cmake/bin:$OHOS_SDK_NATIVE_DIR/llvm/bin:$PATH"
export SHERPA_ONNX_ENABLE_TTS=ON
export SHERPA_ONNX_ENABLE_SPEAKER_DIARIZATION=OFF
export SHERPA_ONNX_ENABLE_BINARY=OFF
export SHERPA_ONNX_ENABLE_JNI=OFF
export SHERPA_ONNX_ENABLE_C_API=ON
export BUILD_SHARED_LIBS=ON

# 先编本仓固定的 ONNX Runtime（1.24.3 + OHOS 补丁），再让 C API 对着同一份头文件和库编译：
# 头文件与运行库版本必须一致（C API 的导入符号带 VERS_<version>），只换库会加载失败。
# Keep the public spinning switch and arithmetic partitioning unchanged, but
# bound unproductive worker polling during long simultaneous ASR/diarization.
ORT_STAGE="$SHERPA_ROOT/build-ohos-arm64-v8a/amphion-onnxruntime"
python3 "$SCRIPT_DIR/build_harmony_onnxruntime.py"   --output "$ORT_STAGE/lib/libonnxruntime.so" --include-output "$ORT_STAGE/include"
export SHERPA_ONNXRUNTIME_LIB_DIR="$ORT_STAGE/lib"
export SHERPA_ONNXRUNTIME_INCLUDE_DIR="$ORT_STAGE/include"

# 上游脚本（sherpa 补丁 0041）检测到上面两个变量就不再下载预编译 1.16.3。
(
  cd "$SHERPA_ROOT"
  bash build-ohos-arm64-v8a.sh
)

OUT_DIR="$SHERPA_ROOT/build-ohos-arm64-v8a/install/lib"
cp -f "$ORT_STAGE/lib/libonnxruntime.so" "$ORT_STAGE/lib/libonnxruntime.provenance.json" "$OUT_DIR/"
ls -lh "$OUT_DIR/libsherpa-onnx-c-api.so" "$OUT_DIR/libonnxruntime.so"
python3 "$SCRIPT_DIR/verify_harmony_sherpa_symbols.py" \
  --library "$OUT_DIR/libsherpa-onnx-c-api.so" \
  --nm "$OHOS_SDK_NATIVE_DIR/llvm/bin/llvm-nm"
# C API 导入的 OrtGetApiBase 版本必须等于运行库导出的版本，否则运行时加载失败。
ORT_EXPORT="$("$OHOS_SDK_NATIVE_DIR/llvm/bin/llvm-nm" -D --defined-only "$OUT_DIR/libonnxruntime.so" \
  | awk '$3 ~ /^OrtGetApiBase@@/ {sub(/.*@@/, "", $3); print $3}')"
CAPI_IMPORT="$("$OHOS_SDK_NATIVE_DIR/llvm/bin/llvm-nm" -D --undefined-only "$OUT_DIR/libsherpa-onnx-c-api.so" \
  | awk '$2 ~ /^OrtGetApiBase@/ {sub(/.*@/, "", $2); print $2}')"
if [[ -z "$ORT_EXPORT" || "$ORT_EXPORT" != "$CAPI_IMPORT" ]]; then
  echo "[ERROR] C API 链接的 ORT 版本（${CAPI_IMPORT:-无}）与运行库（${ORT_EXPORT:-无}）不一致" >&2
  exit 1
fi
echo "[CHECK] ORT ABI $ORT_EXPORT"

echo "[DONE] 接下来运行 asr/tools/05_package_har_libs.sh"
