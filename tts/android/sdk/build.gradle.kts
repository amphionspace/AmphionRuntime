plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kotlin.android)
}

// 离线 license 公钥信任集（X.509 SubjectPublicKeyInfo DER 的 base64，多个以逗号分隔，单行）。
// 与 ASR 共用 AMPHION_LICENSE_PUBLIC_KEY。空 = SDK 不武装 license（开发 / 内部构建不校验）。
val amphionLicensePublicKey: String =
    (project.findProperty("AMPHION_LICENSE_PUBLIC_KEY") as String?)?.trim().orEmpty()

// 测试专用信任公钥（AF-480）：-PAMPHION_LICENSE_TEST_TRUST=cn-test-formal-v1[,...] 时，把
// tools/license/test_trust_keys.json 里登记的测试公钥追加到正式信任集之后，用于在设备上验证测试环境签出的授权。
// 不加该属性时产物与正式构建完全一致；正式信任集本身含测试公钥则直接失败。测试构建产物版本带 -testtrust，不得外发。
val licenseTestTrustIds: List<String> =
    providers.gradleProperty("AMPHION_LICENSE_TEST_TRUST").orElse("").get()
        .split(",").map { it.trim() }.filter { it.isNotEmpty() }.distinct()
@Suppress("UNCHECKED_CAST")
val licenseTestTrustRegistry: Map<String, String> =
    ((groovy.json.JsonSlurper().parse(file("../../../tools/license/test_trust_keys.json")) as Map<String, Any>)["keys"]
        as List<Map<String, String>>).associate { it.getValue("id") to it.getValue("spkiB64").trim() }
val licenseTrustSet: String = run {
    val base = amphionLicensePublicKey.split(",").map { it.trim() }.filter { it.isNotEmpty() }
    val leaked = licenseTestTrustRegistry.filterValues { it in base }.keys
    if (leaked.isNotEmpty()) {
        throw GradleException("AMPHION_LICENSE_PUBLIC_KEY 含测试公钥 $leaked：正式信任集不得加入测试公钥，请改用 -PAMPHION_LICENSE_TEST_TRUST。")
    }
    if (licenseTestTrustIds.isEmpty()) return@run base.joinToString(",")
    val unknown = licenseTestTrustIds.filter { it !in licenseTestTrustRegistry }
    if (unknown.isNotEmpty()) throw GradleException("AMPHION_LICENSE_TEST_TRUST 含未登记的测试公钥：$unknown")
    if (base.isEmpty()) throw GradleException("测试专用构建也必须带正式信任集（AMPHION_LICENSE_PUBLIC_KEY 为空）")
    logger.warn("[test-trust] 测试专用构建：信任集追加 $licenseTestTrustIds，产物不得外发")
    (base + licenseTestTrustIds.map { licenseTestTrustRegistry.getValue(it) }).distinct().joinToString(",")
}
val testTrustVersionSuffix: String = if (licenseTestTrustIds.isEmpty()) "" else "-testtrust"
val sdkMajor: String = providers.gradleProperty("AMPHION_SDK_MAJOR").orElse("1").get()
val sdkReleaseDate: String = providers.gradleProperty("AMPHION_SDK_RELEASE_DATE").orElse("2026-06-23").get()
val generatedAndroidTestAssets = layout.buildDirectory.dir("generated/androidTestAssets")
val stageAndroidTestAssets = tasks.register<Sync>("stageAndroidTestAssets") {
    from(rootProject.file("testdata/dingqiao_batch_cases")) {
        include("pronunciation-golden-round3-results-with-pinyin-fixed-round15.jsonl")
    }
    into(generatedAndroidTestAssets)
}

android {
    namespace = "com.lits.tts.sdk"
    compileSdk = 34
    ndkVersion = "27.2.12479018"

    defaultConfig {
        minSdk = 24
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")
        buildConfigField("int", "SDK_MAJOR", sdkMajor)
        buildConfigField("String", "SDK_RELEASE_DATE", "\"$sdkReleaseDate\"")
        buildConfigField("String", "LICENSE_PUBLIC_KEY_B64", "\"$licenseTrustSet\"")
        // 测试专用构建追加的测试公钥 ID（逗号分隔）；正式构建为空字符串。
        buildConfigField("String", "LICENSE_TEST_TRUST", "\"${licenseTestTrustIds.joinToString(",")}\"")
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            ndkBuild {
                arguments += listOf("APP_STL=c++_static")
            }
        }
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
        freeCompilerArgs += listOf("-Xjvm-default=all")
    }

    testOptions {
        unitTests.isIncludeAndroidResources = true
    }

    androidResources {
        noCompress += listOf("onnx")
    }

    externalNativeBuild {
        ndkBuild {
            path = file("src/main/jni/Android.mk")
        }
    }

    sourceSets["main"].jniLibs.srcDirs("src/main/jniLibs")
    sourceSets["androidTest"].assets.srcDir(generatedAndroidTestAssets)
}

dependencies {
    implementation(files("libs/onnxruntime-android-1.24.3-classes.jar"))

    testImplementation(libs.junit)
    testImplementation("org.json:json:20240303")

    androidTestImplementation(libs.junit)
    androidTestImplementation(libs.androidx.test.core)
    androidTestImplementation("androidx.test:runner:1.6.2")
}

tasks.matching { it.name == "mergeDebugAndroidTestAssets" }.configureEach {
    dependsOn(stageAndroidTestAssets)
}

// ONNX Runtime 的 .so 已不在 Git 里（tools/assets 的 tts-onnxruntime-android-v1）。AGP 对缺失的
// jniLibs 不报错，会打出加载即崩的 AAR，所以在 preBuild 前硬失败。
val verifyExternalOnnxRuntimeJniLibs = tasks.register("verifyExternalOnnxRuntimeJniLibs") {
    group = "verification"
    description = "Fail fast when the OBS-managed ONNX Runtime jniLibs were not fetched."
    val jniDir = layout.projectDirectory.dir("src/main/jniLibs/arm64-v8a")
    doLast {
        val missing = listOf("libonnxruntime.so", "libonnxruntime4j_jni.so")
            .filterNot { jniDir.file(it).asFile.isFile }
        require(missing.isEmpty()) {
            "ONNX Runtime jniLibs missing: ${missing.joinToString()} — run " +
                "`python3 tools/assets/sync.py fetch tts-onnxruntime-android-v1` (see tools/assets/README.md)"
        }
    }
}
tasks.named("preBuild") { dependsOn(verifyExternalOnnxRuntimeJniLibs) }
