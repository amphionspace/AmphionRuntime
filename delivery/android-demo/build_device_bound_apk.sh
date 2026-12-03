#!/usr/bin/env bash
# 为指定设备标识签发 license 并打进 Demo APK（装上即用，换机失效）。
#
#   build_device_bound_apk.sh <设备标识> <产物名> [有效期 yyyy-MM-dd] [登记备注]
#   build_device_bound_apk.sh --cert-only <产物名> <有效期> [登记备注]   # 探测包：不绑设备
#
# 设备标识从目标机上取：装任意一版 Demo，主界面「设备标识：」那一行，或
#   adb shell run-as com.amphion.dingqiao.demo cat files/device-identity.txt
#
# 为什么不是 SN：Android 10 起 Build.getSerial() 需要 READ_PRIVILEGED_PHONE_STATE，
# 只有系统应用拿得到。BRA-AL00/Android 12 与 OnePlus PHK110/Android 16 实测，普通安装的
# 应用读 ro.serialno / ro.boot.serialno / ro.vendor.serialno 全为空。所以普通安装统一用
# ANDROID_ID（按「设备 + 用户 + 应用签名密钥」生成，重启重装不变，恢复出厂会变）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ASSET="$ROOT/asr/android/samples/dingqiao-demo/src/main/assets/amphion-license.lic"
OUTDIR="$ROOT/delivery/demo-device-bound-$(date +%Y%m%d)"
KEY="$ROOT/.secure/amphion-license-private.pem"
# Demo 的 release 签名证书，license 同时绑它，换签名也不通过
CERT_SHA256="8d9de5c78e1f31358608f828e61c6240c6f88073591bd0b7d0dfb687ca946698"
WORK="$ROOT/.secure/license-deliveries/$(date +%Y%m%d)-demo-device-bound"
mkdir -p "$WORK" "$OUTDIR"

if [[ "${1:-}" == "--cert-only" ]]; then
  NAME="$2"; EXPIRES="${3:-}"; NOTE="${4:-}"
  [[ -n "$EXPIRES" ]] || { echo "探测包必须给有效期（建议 7 天内）" >&2; exit 1; }
  DEVICE_ARGS=()
  LICENSE_ID="AMPHION-DEMO-PROBE-$(date +%Y%m%d)"
  CUSTOMER="Amphion Demo 探测包（不绑设备）${NOTE:+ / $NOTE}"
else
  IDENTITY="$1"; NAME="$2"; EXPIRES="${3:-$(date -v+3m +%Y-%m-%d)}"; NOTE="${4:-}"
  printf '%s\n' "$IDENTITY" > "$WORK/$NAME.id.txt"
  DEVICE_ARGS=(--device-id-file "$WORK/$NAME.id.txt")
  LICENSE_ID="AMPHION-DEMO-DEV-$(date +%Y%m%d)-$NAME"
  CUSTOMER="Amphion Demo / $NAME${NOTE:+ / $NOTE}"
fi

"$ROOT/tools/license/.venv/bin/python" "$ROOT/tools/license/issue_license.py" \
  --private-key "$KEY" --customer "$CUSTOMER" --license-id "$LICENSE_ID" \
  --issued "$(date +%Y-%m-%d)" --expires "$EXPIRES" \
  --install-tier LE_100K --features ASR --cert-sha256 "$CERT_SHA256" \
  ${DEVICE_ARGS[@]+"${DEVICE_ARGS[@]}"} --out "$WORK/$NAME.lic" >/dev/null

BACKUP="$(mktemp)"; cp "$ASSET" "$BACKUP"
trap 'cp "$BACKUP" "$ASSET"; rm -f "$BACKUP"' EXIT
cp "$WORK/$NAME.lic" "$ASSET"
( cd "$ROOT/asr/android" && unset JAVA_HOME && \
  ./gradlew :samples:dingqiao-demo:assembleDebug -PdingqiaoDebugUseReleaseSigning=true --console=plain -q )
cp "$ROOT/asr/android/samples/dingqiao-demo/build/outputs/apk/debug/dingqiao-demo-debug.apk" "$OUTDIR/$NAME.apk"
echo "[ok] $OUTDIR/$NAME.apk"
echo "     license=$WORK/$NAME.lic  expires=$EXPIRES"
shasum -a 256 "$OUTDIR/$NAME.apk" | awk '{print "     sha256="$1}'
