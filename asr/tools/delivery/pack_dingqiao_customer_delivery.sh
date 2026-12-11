#!/usr/bin/env bash
# 鼎桥正式交付包（默认 fat AAR + 对齐 Demo；--sdk-only 仅交付中英 fat AAR）。
#
# 用法（AmphionRuntime 仓库根目录）:
#   bash asr/tools/delivery/pack_dingqiao_customer_delivery.sh [--sdk-only] [--preview] [交付版本号]
#
# Demo APK 签名：
#   正式交付应让 Gradle Release 直接产出已签名 APK，或提供以下环境变量对 unsigned APK 签名：
#     DINGQIAO_DEMO_KEYSTORE=/path/to.jks
#     DINGQIAO_DEMO_KEY_ALIAS=alias
#     DINGQIAO_DEMO_STORE_PASS=...
#     DINGQIAO_DEMO_KEY_PASS=...        # 可选，默认等于 STORE_PASS
#   本地验收可显式使用 debug keystore：
#     DINGQIAO_DEMO_SIGN_DEBUG=1 bash asr/tools/delivery/pack_dingqiao_customer_delivery.sh
#
# Demo 授权由授权负责人预先提供到 Demo 的运行资产目录。本脚本不签发、导出或替换授权。
# DINGQIAO_LICENSE_PYTHON 可指定已安装 cryptography 的 Python；打包器不会安装依赖。
# DINGQIAO_GRADLE_OFFLINE=1 只使用已有 Gradle 缓存。
# 产物: ../delivery/amphion-dingqiao-v<版本>-customer/
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=dingqiao_build_provenance.sh
source "$SCRIPT_DIR/dingqiao_build_provenance.sh"

REPO_ROOT="$(dingqiao_repo_root_from_script)"
DQ_ROOT="$(cd "$REPO_ROOT/.." && pwd)"
AR_ROOT="$(dingqiao_ar_root_from_repo "$REPO_ROOT")"
CUSTOMER_DOCS="$AR_ROOT/docs/customer"
BUILD_DATE="$(date +%Y%m%d)"
SDK_ONLY=false
PREVIEW=false
STAGE_RELEASE=""
VERSION_ARG=""

usage() {
  cat <<'EOF'
Usage: pack_dingqiao_customer_delivery.sh [--sdk-only] [--preview | --stage-release DIR] [VERSION]

Options:
  --sdk-only  Package only the zh-en fat AAR and public customer documents.
  --preview   Mark every artifact layer PREVIEW / NON-CANONICAL. Required until
              the exact version and source commit exist in the release ledger.
  --stage-release DIR
              Build a new release into an empty private qualification directory.
              This is NOT authorization to deliver: qualify the final ZIP and
              record/verify its evidence before moving it out of staging.
  -h, --help  Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sdk-only) SDK_ONLY=true; shift ;;
    --preview) PREVIEW=true; shift ;;
    --stage-release)
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { usage >&2; exit 2; }
      STAGE_RELEASE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "[ERROR] unknown argument: $1" >&2; usage >&2; exit 2 ;;
    *)
      [[ -z "$VERSION_ARG" ]] || { echo "[ERROR] multiple versions provided" >&2; exit 2; }
      VERSION_ARG="$1"
      shift
      ;;
  esac
done
if [[ -n "$STAGE_RELEASE" ]]; then
  [[ "$PREVIEW" == false && "$STAGE_RELEASE" == /* && ! -e "$STAGE_RELEASE" ]] || {
    echo "[ERROR] --stage-release requires a new absolute directory and cannot use --preview" >&2
    exit 2
  }
fi

dingqiao_load_git_provenance "$REPO_ROOT"
VERSION="$(dingqiao_resolve_delivery_version "$AR_ROOT" "$VERSION_ARG")"
if [[ "$PREVIEW" == true ]]; then
  dingqiao_assert_reproducible_build
  python3 "$REPO_ROOT/tools/delivery/asr_release_tracker.py" \
    --repo "$REPO_ROOT" verify-package \
    --platform android --version "$VERSION" --source-commit "$GIT_COMMIT_FULL"
  DELIVERY_STATUS="PREVIEW / NON-CANONICAL"
  DINGQIAO_DELIVERY_STATUS_CODE="preview-non-canonical"
  NAME_SUFFIX="-PREVIEW-NON-CANONICAL"
else
  if [[ "$GIT_DIRTY" == true ]]; then
    echo "[ERROR] formal delivery requires a clean worktree; dirty builds must use --preview." >&2
    exit 1
  fi
  if [[ -n "$STAGE_RELEASE" ]]; then
    python3 "$REPO_ROOT/tools/delivery/asr_release_tracker.py" \
      --repo "$REPO_ROOT" verify-package \
      --platform android --version "$VERSION" --source-commit "$GIT_COMMIT_FULL"
    mkdir -p "$STAGE_RELEASE"
    cat > "$STAGE_RELEASE/NOT-ACCEPTED.txt" <<EOF
待验收，禁止分发。包内 FORMAL 表示目标发布渠道，不表示已通过验收。
version=$VERSION
source_commit=$GIT_COMMIT_FULL
必须对最终 ZIP 执行真机/源码验收，再用 record-evidence 登记并 verify-evidence。
验收报告必须绑定最终 ZIP 的 SHA-256；不得从预览包去除标记后分发。
EOF
  else
    python3 "$REPO_ROOT/tools/delivery/asr_release_tracker.py" \
      --repo "$REPO_ROOT" verify-package --require-recorded \
      --platform android --version "$VERSION" --source-commit "$GIT_COMMIT_FULL"
  fi
  DELIVERY_STATUS="FORMAL"
  DINGQIAO_DELIVERY_STATUS_CODE="formal"
  NAME_SUFFIX=""
fi
export DINGQIAO_DELIVERY_STATUS_CODE

if [[ "$SDK_ONLY" == true ]]; then
  PKG_NAME="amphion-dingqiao-asr-sdk-v${VERSION}-${BUILD_DATE}${NAME_SUFFIX}"
  OUT_ROOT="$DQ_ROOT/delivery/$PKG_NAME"
  ZIP_PATH="$DQ_ROOT/delivery/${PKG_NAME}.zip"
else
  PKG_NAME="amphion-dingqiao-v${VERSION}-customer${NAME_SUFFIX}"
  OUT_ROOT="$DQ_ROOT/delivery/$PKG_NAME"
  ZIP_PATH="$DQ_ROOT/delivery/${PKG_NAME}-${BUILD_DATE}.zip"
fi
if [[ -n "$STAGE_RELEASE" ]]; then
  OUT_ROOT="$STAGE_RELEASE/$PKG_NAME"
  ZIP_PATH="$STAGE_RELEASE/$(basename "$ZIP_PATH")"
fi
FAT_AAR_NAME="dingqiao-asr-v${VERSION}.aar"
AAR_NAME="dingqiao-asr-v${VERSION}${NAME_SUFFIX}.aar"
FAT_AAR="$AR_ROOT/build/dingqiao-delivery/$FAT_AAR_NAME"
DEMO_APK_DIR="$AR_ROOT/samples/dingqiao-demo/build/outputs/apk/release"
DEMO_APK_SRC="$DEMO_APK_DIR/dingqiao-demo-release.apk"
DEMO_LIC_SRC="$AR_ROOT/samples/dingqiao-demo/src/main/assets/amphion-license.lic"
DEMO_APK_SIGNING="gradle-release"
DEMO_APK_CERT_SHA="${DINGQIAO_DEMO_CERT_SHA256:-}"
DEMO_SIGN_KEYSTORE=""
DEMO_SIGN_ALIAS=""
DEMO_SIGN_STORE_PASS=""
DEMO_SIGN_KEY_PASS=""

GRADLE=(./gradlew)
[[ "${DINGQIAO_GRADLE_OFFLINE:-}" != 1 ]] || GRADLE+=(--offline)
if [[ "$SDK_ONLY" != true ]]; then
  [[ -s "$DEMO_LIC_SRC" ]] || { echo '[ERROR] a separately authorized Demo trial is required' >&2; exit 1; }
  LICENSE_PYTHON="${DINGQIAO_LICENSE_PYTHON:-$REPO_ROOT/tools/license/.venv/bin/python}"
  "$LICENSE_PYTHON" -B -c 'import cryptography' >/dev/null 2>&1 || {
    echo '[ERROR] preinstalled Demo trial verifier is required' >&2; exit 1;
  }
fi
if [[ "$SDK_ONLY" != true && "${DINGQIAO_DEMO_SIGN_DEBUG:-}" == "1" ]]; then
  [[ "$PREVIEW" == true ]] || { echo '[ERROR] debug signer is not allowed for release' >&2; exit 1; }
  DEMO_SIGN_KEYSTORE="${DINGQIAO_DEMO_DEBUG_KEYSTORE:-$HOME/.android/debug.keystore}"
  DEMO_SIGN_ALIAS="${DINGQIAO_DEMO_DEBUG_KEY_ALIAS:-androiddebugkey}"
  DEMO_SIGN_STORE_PASS="${DINGQIAO_DEMO_DEBUG_STORE_PASS:-android}"
  DEMO_SIGN_KEY_PASS="${DINGQIAO_DEMO_DEBUG_KEY_PASS:-$DEMO_SIGN_STORE_PASS}"
  DEMO_APK_SIGNING="debug-keystore"
elif [[ "$SDK_ONLY" != true && -n "${DINGQIAO_DEMO_KEYSTORE:-}" ]]; then
  DEMO_SIGN_KEYSTORE="$DINGQIAO_DEMO_KEYSTORE"
  DEMO_SIGN_ALIAS="${DINGQIAO_DEMO_KEY_ALIAS:?DINGQIAO_DEMO_KEY_ALIAS required when DINGQIAO_DEMO_KEYSTORE is set}"
  DEMO_SIGN_STORE_PASS="${DINGQIAO_DEMO_STORE_PASS:?DINGQIAO_DEMO_STORE_PASS required when DINGQIAO_DEMO_KEYSTORE is set}"
  DEMO_SIGN_KEY_PASS="${DINGQIAO_DEMO_KEY_PASS:-$DEMO_SIGN_STORE_PASS}"
  DEMO_APK_SIGNING="provided-keystore"
fi

if [[ -n "$DEMO_SIGN_KEYSTORE" ]]; then
  DEMO_APK_CERT_SHA="$(dingqiao_cert_sha256_from_keystore "$DEMO_SIGN_KEYSTORE" "$DEMO_SIGN_ALIAS" "$DEMO_SIGN_STORE_PASS")"
  export DINGQIAO_DEMO_CERT_SHA256="$DEMO_APK_CERT_SHA"
fi

echo "[1/4] build release AARs + merge fat AAR ..."
AMPHION_REQUIRE_ANDROID_NATIVE_LIBS=1 \
  bash "$REPO_ROOT/asr/tools/05_package_aar_libs.sh" arm64-v8a
cd "$AR_ROOT"
"${GRADLE[@]}" :sdk:assembleRelease :sdk-police:assembleRelease :sdk-dingqiao:assembleRelease
dingqiao_assert_sdk_version_consistent "$AR_ROOT"
bash "$REPO_ROOT/asr/tools/delivery/merge_dingqiao_fat_aar.sh" "$VERSION"
[[ -f "$FAT_AAR" ]] || { echo "[ERROR] missing $FAT_AAR" >&2; exit 1; }

if [[ "$SDK_ONLY" != true ]]; then
  echo "[2/4] build Demo APK (fat AAR aligned) ..."
  "${GRADLE[@]}" :samples:dingqiao-demo:assembleRelease \
    -PdingqiaoUseFatAar=true \
    -PdingqiaoFatAarPath="$FAT_AAR"
  if [[ ! -f "$DEMO_APK_SRC" ]]; then
    unsigned_apk="$DEMO_APK_DIR/dingqiao-demo-release-unsigned.apk"
    if [[ -n "$DEMO_SIGN_KEYSTORE" && -f "$unsigned_apk" ]]; then
      signed_apk="$DEMO_APK_DIR/dingqiao-demo-release-delivery-signed.apk"
      echo "[INFO] signing unsigned Demo APK with $DEMO_APK_SIGNING"
      dingqiao_sign_apk "$unsigned_apk" "$signed_apk" \
        "$DEMO_SIGN_KEYSTORE" "$DEMO_SIGN_ALIAS" "$DEMO_SIGN_STORE_PASS" "$DEMO_SIGN_KEY_PASS"
      DEMO_APK_SRC="$signed_apk"
    elif [[ "${DINGQIAO_ALLOW_UNSIGNED_DEMO:-}" == "1" && -f "$unsigned_apk" ]]; then
      echo "[WARN] using unsigned Demo APK only because DINGQIAO_ALLOW_UNSIGNED_DEMO=1: $unsigned_apk" >&2
      DEMO_APK_SRC="$unsigned_apk"
      DEMO_APK_SIGNING="unsigned-preview"
    fi
  fi
  [[ -f "$DEMO_APK_SRC" ]] || { echo "[ERROR] missing $DEMO_APK_SRC" >&2; exit 1; }
  if [[ "$DEMO_APK_SIGNING" == "unsigned-preview" ]]; then
    echo "[ERROR] unsigned Demo APK is not allowed for customer delivery" >&2
    exit 1
  fi
  [[ -f "$DEMO_LIC_SRC" ]] || { echo "[ERROR] missing $DEMO_LIC_SRC" >&2; exit 1; }
  "$LICENSE_PYTHON" -B "$SCRIPT_DIR/verify_dingqiao_demo_trial.py" \
    --aar "$FAT_AAR" --apk "$DEMO_APK_SRC" --asset "$DEMO_LIC_SRC"
  # 身份字段必须来自实际签名 APK，而不是来自输入配置的预期值。
  DEMO_APK_CERT_SHA="$(dingqiao_apk_cert_sha256_from_apk "$DEMO_APK_SRC")"
  dingqiao_verify_apk_native_libs "$DEMO_APK_SRC"
  dingqiao_verify_apk_speaker_model "$DEMO_APK_SRC"
  dingqiao_verify_apk_asr_models "$DEMO_APK_SRC"
fi

echo "[3/4] assemble customer delivery tree ..."
rm -rf "$OUT_ROOT"
mkdir -p "$OUT_ROOT"/{aar,docs}
if [[ "$SDK_ONLY" != true ]]; then
  mkdir -p "$OUT_ROOT/demo"
fi

cp "$FAT_AAR" "$OUT_ROOT/aar/$AAR_NAME"
if [[ "$SDK_ONLY" != true ]]; then
  cp "$DEMO_APK_SRC" "$OUT_ROOT/demo/dingqiao-demo-release.apk"
fi

dingqiao_stage_customer_docs "$OUT_ROOT/docs" "$CUSTOMER_DOCS" "$DQ_ROOT"
# 台账的上次正式登记不一定等于客户实际收货；内部提交历史不外发。
upgrade="$OUT_ROOT/docs/UPGRADE_${SDK_VERSION}.md"
[[ -s "$upgrade" ]] || { echo '[ERROR] missing customer upgrade notes for this SDK version' >&2; exit 1; }
cp "$upgrade" "$OUT_ROOT/docs/CHANGELOG.md"

AAR_MB="$(du -m "$OUT_ROOT/aar/$AAR_NAME" | awk '{print $1}')"
if [[ "$SDK_ONLY" == true ]]; then
  dingqiao_write_version_txt "$OUT_ROOT/VERSION.txt" \
    "amphion-dingqiao-asr-sdk" "$VERSION" \
    "platform=android" \
    "delivery_status=$DELIVERY_STATUS" \
    "language=zh-en" \
    "abi=arm64-v8a" \
    "sdk_only=true" \
    "contains_demo=false" \
    "contains_tts=false" \
    "contains_license=false" \
    "product=amphion-dingqiao-asr" \
    "integration=scheme-a-fat-aar" \
    "aar_file=$AAR_NAME" \
    "aar_mb=$AAR_MB" \
    "voiceprint_model=embedded-in-aar" \
    "pack_script=asr/tools/delivery/pack_dingqiao_customer_delivery.sh --sdk-only"
else
  APK_MB="$(du -m "$OUT_ROOT/demo/dingqiao-demo-release.apk" | awk '{print $1}')"
  dingqiao_write_version_txt "$OUT_ROOT/VERSION.txt" \
    "amphion-dingqiao-customer" "$VERSION" \
    "delivery_status=$DELIVERY_STATUS" \
    "product=amphion-dingqiao-asr" \
    "integration=scheme-a-fat-aar" \
    "aar_file=$AAR_NAME" \
    "aar_mb=$AAR_MB" \
    "demo_apk_mb=$APK_MB" \
    "demo_apk_signing=$DEMO_APK_SIGNING" \
    "demo_apk_cert_sha256=${DEMO_APK_CERT_SHA:-not-set}" \
    "voiceprint_model=embedded-in-aar" \
    "pack_script=asr/tools/delivery/pack_dingqiao_customer_delivery.sh"
fi

bash "$REPO_ROOT/asr/tools/delivery/verify_dingqiao_delivery.sh" "$OUT_ROOT/VERSION.txt"
bash "$REPO_ROOT/asr/tools/delivery/verify_dingqiao_delivery.sh" "$OUT_ROOT/aar/$AAR_NAME"
if [[ "$SDK_ONLY" == true ]]; then
  cat > "$OUT_ROOT/README.txt" <<EOF
鼎桥 Android 离线 ASR SDK v${VERSION}
====================================

交付状态：${DELIVERY_STATUS}

本包为 SDK-only 中英交付，仅包含集成用 AAR、客户文档、版本信息和校验清单。
内置中英 ASR、标点、ITN、VAD、声纹及警务文本增强能力；警务增强默认开启，可按会话关闭。
不包含粤英模型，不包含 Demo APK 或 Demo 源码，不包含 TTS SDK、TTS 模型或授权文件。
公共商用授权文件 amphion-license.lic 继续沿用上次交付版本。

目录
----
  aar/$AAR_NAME    集成用 SDK（~${AAR_MB} MB）
  docs/             集成、接口、授权说明、更新日志和第三方声明
  VERSION.txt       版本信息
  CHECKSUMS.txt     全部交付文件 SHA-256

快速集成
--------
  1. 将 aar/$AAR_NAME 放入正式 App 的 libs/ 目录
  2. implementation(files("libs/$AAR_NAME"))
  3. 按 docs/DINGQIAO_INTEGRATION.md 初始化 SpeechRecognizeSdk
  4. 将既有 amphion-license.lic 放入正式 App 的 assets/ 目录
EOF
else
  bash "$REPO_ROOT/asr/tools/delivery/verify_dingqiao_delivery.sh" "$OUT_ROOT"

  echo "[3b/4] embed demo reference source (AAR-aligned, no SDK source) ..."
  DINGQIAO_FAT_AAR="$FAT_AAR" \
  DINGQIAO_DEMO_SRC_OUT_ROOT="$OUT_ROOT/demo-src" \
  DINGQIAO_DEMO_SRC_SKIP_ZIP=1 \
  bash "$REPO_ROOT/asr/tools/delivery/pack_dingqiao_demo_source_delivery.sh" "$VERSION"

  cat > "$OUT_ROOT/README.txt" <<EOF
鼎桥警务语音识别 SDK v${VERSION}
================================

交付状态：${DELIVERY_STATUS}

目录
----
  aar/$AAR_NAME              集成用 SDK（~${AAR_MB} MB）
  demo/dingqiao-demo-release.apk   参考 Demo（~${APK_MB} MB）
  demo-src/                  Demo 参考工程源码（独立 Gradle，默认依赖 libs/ 内同版 AAR）
  docs/                      集成、商用授权（LICENSE.md）、第三方声明（NOTICE）

快速集成
--------
  1. 将 aar/ 下文件放入工程 libs/
  2. implementation(files("libs/$AAR_NAME"))
  3. 按 docs/DINGQIAO_INTEGRATION.md 初始化 SpeechRecognizeSdk
  4. 向我方申请 amphion-license.lic（见 docs/LICENSE.md），放入 assets/

说明
----
  - SDK 已内置授权校验能力；交付包内不含验签公钥，请勿自行配置密钥。
  - 商用授权文件单独下发，不包含在本压缩包内；正式 App 授权可绑定 SN 清单，并可供 ASR/TTS 共用。
  - 声纹模型已内置于 SDK AAR，首次运行会自动解包到 setWorkPath，无需单独下发 models/eres2net.onnx。
  - 版本与 git 溯源见 VERSION.txt（含 git_commit_full / buildconfig_sdk_version）
  - Demo APK 内置限期、绑定 Demo 签名的 ASR 试用授权，不绑定设备 SN；此授权不以文件形式随源码分发。自编译运行前须经安全渠道取得与自有签名匹配的授权。
  - 第三方开源组件声明见 docs/NOTICE（sherpa-onnx / ONNX Runtime / silero-vad / 3D-Speaker 等）
  - 快速静态校验: bash asr/tools/delivery/verify_dingqiao_delivery.sh <本zip>
  - 最终验收: 按内部流程运行 tools/delivery/verify_delivery_zip_e2e.sh，以最终 zip 解压内容为唯一验收对象
EOF
fi

if [[ "$SDK_ONLY" == true ]]; then
  python3 - "$OUT_ROOT" <<'PY'
import hashlib
import sys
from pathlib import Path

root = Path(sys.argv[1])
lines = []
for path in sorted(item for item in root.rglob("*") if item.is_file()):
    relative = path.relative_to(root).as_posix()
    if relative == "CHECKSUMS.txt":
        continue
    lines.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  ./{relative}\n")
(root / "CHECKSUMS.txt").write_text("".join(lines), encoding="utf-8")
PY
fi

echo "[4/4] zip (UTF-8 EFS for Windows) ..."
rm -f "$ZIP_PATH"
dingqiao_zip_delivery "$OUT_ROOT" "$ZIP_PATH"
if [[ "$SDK_ONLY" == true ]]; then
  VALIDATE_ARGS=("$ZIP_PATH" --version "$VERSION")
  if [[ "$PREVIEW" == true ]]; then
    VALIDATE_ARGS+=(--preview)
  fi
  python3 "$REPO_ROOT/asr/tools/delivery/validate_android_sdk_only_delivery.py" \
    "${VALIDATE_ARGS[@]}"
fi

echo "[OK] tree: $OUT_ROOT"
echo "[OK] zip:  $ZIP_PATH"
if [[ -n "$STAGE_RELEASE" ]]; then
  echo "[PENDING] Qualification candidate only; final ZIP acceptance and release ledger evidence are required."
fi
du -sh "$OUT_ROOT" "$ZIP_PATH"
