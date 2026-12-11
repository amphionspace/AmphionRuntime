#!/usr/bin/env bash
# 鼎桥 Demo 参考工程源码交付（方案：纯 demo 模块 + fat AAR + 客户文档，脱敏）。
#
# 用法（AmphionRuntime 仓库根目录）:
#   bash asr/tools/delivery/pack_dingqiao_demo_source_delivery.sh [SDK版本号]
#
# 环境变量（可选，供 pack_dingqiao_customer_delivery.sh 嵌入调用）:
#   DINGQIAO_FAT_AAR           已构建的 fat AAR 路径（跳过 AAR 编译）
#   DINGQIAO_DEMO_SRC_OUT_ROOT 输出目录（默认 ../delivery/amphion-dingqiao-demo-src-v<版本>/）
#   DINGQIAO_DEMO_SRC_SKIP_ZIP=1  不生成 zip
#
# 产物: ../delivery/amphion-dingqiao-demo-src-v<版本>/
#       ../delivery/amphion-dingqiao-demo-src-v<版本>-<date>.zip
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=dingqiao_build_provenance.sh
source "$SCRIPT_DIR/dingqiao_build_provenance.sh"

REPO_ROOT="$(dingqiao_repo_root_from_script)"
DQ_ROOT="$(cd "$REPO_ROOT/.." && pwd)"
AR_ROOT="$(dingqiao_ar_root_from_repo "$REPO_ROOT")"
CUSTOMER_DOCS="$AR_ROOT/docs/customer"
BUILD_DATE="$(date +%Y%m%d)"
DEMO_SRC="$AR_ROOT/samples/dingqiao-demo"

VERSION="$(dingqiao_resolve_delivery_version "$AR_ROOT" "${1:-}")"
FAT_AAR_NAME="dingqiao-asr-v${VERSION}.aar"
if [[ "${DINGQIAO_DELIVERY_STATUS_CODE:-formal}" == "preview-non-canonical" ]]; then
  DELIVERY_STATUS="PREVIEW / NON-CANONICAL"
  NAME_SUFFIX="-PREVIEW-NON-CANONICAL"
else
  DELIVERY_STATUS="FORMAL"
  NAME_SUFFIX=""
fi
AAR_NAME="dingqiao-asr-v${VERSION}${NAME_SUFFIX}.aar"
FAT_AAR="${DINGQIAO_FAT_AAR:-$AR_ROOT/build/dingqiao-delivery/$FAT_AAR_NAME}"

PKG_NAME="amphion-dingqiao-demo-src-v${VERSION}${NAME_SUFFIX}"
OUT_ROOT="${DINGQIAO_DEMO_SRC_OUT_ROOT:-$DQ_ROOT/delivery/$PKG_NAME}"
ZIP_PATH="$DQ_ROOT/delivery/${PKG_NAME}-${BUILD_DATE}.zip"

if [[ -z "${DINGQIAO_FAT_AAR:-}" ]]; then
  echo "[0/5] build fat AAR (align demo-src with SDK delivery) ..."
  cd "$AR_ROOT"
  ./gradlew :sdk:assembleRelease :sdk-police:assembleRelease :sdk-dingqiao:assembleRelease
  dingqiao_assert_sdk_version_consistent "$AR_ROOT"
  bash "$REPO_ROOT/asr/tools/delivery/merge_dingqiao_fat_aar.sh" "$VERSION"
fi
[[ -f "$FAT_AAR" ]] || { echo "[ERROR] missing $FAT_AAR" >&2; exit 1; }

echo "[1/5] stage public demo source tree ..."
# 不覆盖其他批次、失败现场或已验收的文件。
[[ ! -e "$OUT_ROOT" && ! -L "$OUT_ROOT" ]] || { echo '[ERROR] source output must be new' >&2; exit 1; }
mkdir -p "$OUT_ROOT"/{libs,gradle/wrapper,sample-dingqiao-demo,docs}
cp "$FAT_AAR" "$OUT_ROOT/libs/$AAR_NAME"

# Gradle wrapper + version catalog（可独立编译的最小工程）
cp "$AR_ROOT/gradlew" "$AR_ROOT/gradlew.bat" "$OUT_ROOT/"
cp "$AR_ROOT/gradle/wrapper/"{gradle-wrapper.jar,gradle-wrapper.properties} "$OUT_ROOT/gradle/wrapper/"
cp "$AR_ROOT/gradle/libs.versions.toml" "$OUT_ROOT/gradle/"

# 仅导出 Git 跟踪的生产 Kotlin/Java 和界面资源。不要复制本机资产、debug、
# androidTest、评测语料或签名材料；拒绝指向允许范围以外内容的符号链接。
python3 - "$DEMO_SRC" "$OUT_ROOT/sample-dingqiao-demo" <<'PY'
from pathlib import Path
import shutil, subprocess, sys

src, dst = (Path(arg).resolve() for arg in sys.argv[1:])
entries = subprocess.check_output(['git', '-C', str(src), 'ls-files', '-z', '--', 'src/main'])
for rel in entries.decode().split('\0'):
    if not rel:
        continue
    path = Path(rel)
    code = rel.startswith('src/main/java/com/amphion/dingqiao/demo/') and path.suffix in {'.kt', '.java'}
    ui = (len(path.parts) == 5 and path.parts[:3] == ('src', 'main', 'res') and
          path.parts[3].split('-')[0] in {'color', 'drawable', 'layout', 'menu', 'mipmap', 'values'} and
          path.suffix == '.xml')
    if rel != 'src/main/AndroidManifest.xml' and not (code or ui):
        continue
    file = src / rel
    if file.resolve() != file or not file.is_file():
        raise SystemExit('[ERROR] non-regular public source input')
    (dst / rel).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(file, dst / rel)
PY

dingqiao_stage_customer_docs "$OUT_ROOT/docs" "$CUSTOMER_DOCS" "$DQ_ROOT"

cat > "$OUT_ROOT/settings.gradle.kts" <<'EOF'
pluginManagement {
    repositories {
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/central") }
        maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/central") }
        google()
        mavenCentral()
    }
}

rootProject.name = "dingqiao-demo-reference"
include(":sample-dingqiao-demo")
EOF

cat > "$OUT_ROOT/build.gradle.kts" <<'EOF'
plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
}

tasks.register("clean", Delete::class) {
    delete(rootProject.layout.buildDirectory)
}
EOF

cat > "$OUT_ROOT/gradle.properties" <<EOF
org.gradle.jvmargs=-Xmx4g -Dfile.encoding=UTF-8
android.useAndroidX=true
kotlin.code.style=official
android.nonTransitiveRClass=true
dingqiaoSdkAar=libs/${AAR_NAME}
dingqiaoDemoVersion=${VERSION}
EOF

cat > "$OUT_ROOT/sample-dingqiao-demo/build.gradle.kts" <<'EOF'
import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
}

val localProps = Properties().apply {
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}

val sdkAar = providers.gradleProperty("dingqiaoSdkAar").get()
val demoVersion = providers.gradleProperty("dingqiaoDemoVersion").get()
val versionParts = demoVersion.split('.').map(String::toInt)
// 授权由调用方经安全渠道取得；不注入目录中的其他私有文件。
val demoAssetDir = providers.gradleProperty("dingqiaoDemoAssetDir").orNull
val runtimeLicense = layout.buildDirectory.dir("generated/demoRuntimeLicense")
val stageDemoLicense by tasks.registering(Sync::class) {
    if (demoAssetDir != null) {
        val license = rootProject.file(demoAssetDir).resolve("amphion-license.lic")
        require(license.isFile) { "指定的外部目录中未找到 amphion-license.lic" }
        from(license)
    }
    into(runtimeLicense)
}

android {
    namespace = "com.amphion.dingqiao.demo"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.amphion.dingqiao.demo"
        minSdk = 24
        targetSdk = 34
        versionCode = versionParts[0] * 10000 + versionParts[1] * 100 + versionParts[2]
        versionName = demoVersion
        ndk { abiFilters += listOf("arm64-v8a") }
    }

    signingConfigs {
        create("release") {
            val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
            if (!storePath.isNullOrBlank()) {
                storeFile = rootProject.file(storePath)
                storePassword = localProps.getProperty("dingqiaoReleaseStorePassword")
                keyAlias = localProps.getProperty("dingqiaoReleaseKeyAlias")
                keyPassword = localProps.getProperty("dingqiaoReleaseKeyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            val storePath = localProps.getProperty("dingqiaoReleaseStoreFile")
            if (!storePath.isNullOrBlank()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        debug { isMinifyEnabled = false }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    if (demoAssetDir != null) {
        sourceSets.getByName("main").assets.srcDir(runtimeLicense)
    }
}

if (demoAssetDir != null) tasks.named("preBuild") { dependsOn(stageDemoLicense) }

dependencies {
    implementation(files(rootProject.file(sdkAar)))
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.appcompat)
    implementation(libs.androidx.activity)
    implementation(libs.androidx.constraintlayout)
    implementation(libs.androidx.recyclerview)
    implementation(libs.material)
}
EOF

cat > "$OUT_ROOT/sample-dingqiao-demo/proguard-rules.pro" <<'EOF'
# Demo Release 开启 R8；SDK 消费规则由 fat AAR 内 proguard.txt 自动合并。
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile
EOF

cat > "$OUT_ROOT/sample-dingqiao-demo/README.md" <<EOF
# 鼎桥语音识别 Demo（参考工程）

本模块为交付 Demo APK 的参考源码，默认通过 \`libs/${AAR_NAME}\` 调用 \`SpeechRecognizeSdk\`（不含 SDK 源码）。

- 集成说明见 \`docs/DINGQIAO_INTEGRATION.md\`
- 声纹模型部署见 \`docs/DINGQIAO_VOICEPRINT_MODEL.md\`
- 工程不附带授权。运行前经安全渠道取得匹配自有签名的 Demo 授权，使用 \`-PdingqiaoDemoAssetDir=/path/to/private/assets\` 指定其所在目录。
- 工程级说明见根目录 \`README.txt\`
EOF

cat > "$OUT_ROOT/local.properties.example" <<'EOF'
# 复制为 local.properties 并填写本机 Android SDK 路径（Android Studio 通常会自动生成）
sdk.dir=/path/to/Android/sdk

# 可选：打 Release APK 时填写签名（Debug 联调可跳过）
# dingqiaoReleaseStoreFile=keystore/your-release.jks
# dingqiaoReleaseStorePassword=
# dingqiaoReleaseKeyAlias=
# dingqiaoReleaseKeyPassword=
EOF

cat > "$OUT_ROOT/README.txt" <<EOF
鼎桥警务语音识别 SDK — Demo 参考工程源码 v${VERSION}
====================================================

交付状态：${DELIVERY_STATUS}

本包是仅依赖公开 fat AAR 的独立 Demo 工程，不含 APK、授权文件、签名材料、测试数据或 SDK 源码。

保密：仅供贵司 com.tdtech.tiassistant 项目内部集成参考，请勿对外传播或二次分发。

目录
----
  sample-dingqiao-demo/                  Demo App 源码（含自定义热词 UI）
  libs/${AAR_NAME}                       与 SDK 交付包同版本的 fat AAR
  docs/                                  集成说明、声纹说明、第三方声明
  gradle/ gradlew                        独立 Gradle 工程，JDK 17

快速体验（推荐）
----------------
  签名 Demo 仅在 Release SDK 子包的 demo/ 目录内，本源码目录不另附安装包。

自编译源码
----------
  1. 复制 local.properties.example → local.properties，填写 sdk.dir
  2. 编译：./gradlew :sample-dingqiao-demo:assembleDebug。不提供授权也能编译，但不能运行受授权保护的 SDK。
  3. 联调：使用安全渠道取得与应用签名匹配的授权，再以 -PdingqiaoDemoAssetDir=/path/to/private/assets 重新构建；只会读取该目录中的 amphion-license.lic。不要将授权或签名材料提交到代码库。
  4. 声纹模型内置于 libs/${AAR_NAME}，无需外置部署。

与正式 App 的区别
-----------------
  Demo 包名 com.amphion.dingqiao.demo；正式集成请用 com.tdtech.tiassistant 及贵司商用授权。

版本
----
  对齐 SDK 交付包 v${VERSION}；AAR 与交付包 aar/ 目录一致；打包日期 ${BUILD_DATE}
EOF

echo "[2/5] sanity check ..."
[[ -f "$OUT_ROOT/sample-dingqiao-demo/src/main/java/com/amphion/dingqiao/demo/MainActivity.kt" ]]
[[ -f "$OUT_ROOT/libs/$AAR_NAME" ]]
[[ -f "$OUT_ROOT/docs/DINGQIAO_INTEGRATION.md" ]]
if [[ -n "$(find "$OUT_ROOT" \( -type l -o -iname '*.lic' -o -iname '*.apk' -o -iname '*.pem' -o -iname '*.jks' -o -name androidTest -o -name internal-eval \) -print -quit)" ]]; then
  echo '[ERROR] non-public input in Demo source' >&2; exit 1
fi
grep -Eq 'project\(.*:sdk(-dingqiao|-police)?' "$OUT_ROOT/sample-dingqiao-demo/build.gradle.kts" && {
  echo "[ERROR] internal module reference leaked in demo-src package" >&2
  exit 1
}

echo "[3/5] verify AAR in delivery tree ..."
bash "$REPO_ROOT/asr/tools/delivery/verify_dingqiao_delivery.sh" "$OUT_ROOT/libs/$AAR_NAME"

if [[ "${DINGQIAO_DEMO_SRC_SKIP_ZIP:-}" != "1" ]]; then
  echo "[4/5] zip ..."
  rm -f "$ZIP_PATH"
  dingqiao_zip_delivery "$OUT_ROOT" "$ZIP_PATH"
  echo "[5/5] done"
  echo "[OK] tree: $OUT_ROOT"
  echo "[OK] zip:  $ZIP_PATH"
  du -sh "$OUT_ROOT" "$ZIP_PATH"
else
  echo "[4/5] skip zip (embedded in customer delivery)"
  echo "[5/5] done"
  echo "[OK] tree: $OUT_ROOT"
  du -sh "$OUT_ROOT"
fi
